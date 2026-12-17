import Foundation

/// Peer clocks drift. A snapshot or coverage stamp up to this far past the receipt time is accepted;
/// anything later is still refused as dated in the future. Matches `PEER_CLOCK_SKEW` on Windows.
enum PeerClock {
    static let skewTolerance: TimeInterval = 300
    static func horizon(after receipt: Date) -> Date { receipt.addingTimeInterval(skewTolerance) }
}

/// Typed evidence received from a snapshot publisher. It does not enter local
/// account caches, planning, or activity history.
struct PeerQuotaReading: Equatable {
    enum Provider: String, CaseIterable, Decodable {
        case cursor, antigravity
        var title: String { self == .cursor ? "Cursor" : "Antigravity" }
        var kind: String { self == .cursor ? "cursor_jwt_subject" : "antigravity_user_status_email" }
    }

    struct Identity: Hashable, Decodable {
        let provider: Provider
        // Swift String equality treats some distinct Unicode spellings as equal.
        private let bytes: Data
        var value: String { String(decoding: bytes, as: UTF8.self) }
        var snapshot: [String: String] { ["provider": provider.rawValue, "kind": provider.kind, "value": value] }

        init?(provider: Provider, value: String) {
            let validated: String
            switch provider {
            case .cursor:
                guard PeerQuotaFields.bounded(value, bytes: 1024),
                      let suffix = value.split(separator: "|", omittingEmptySubsequences: false).last,
                      !suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                validated = value
            case .antigravity:
                guard let canonical = PeerQuotaFields.canonicalEmail(value) else { return nil }
                validated = canonical
            }
            self.provider = provider
            bytes = Data(validated.utf8)
        }

        private enum CodingKeys: String, CodingKey { case provider, kind, value }
        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            let provider = try keys.decode(Provider.self, forKey: .provider)
            let kind = try keys.decode(String.self, forKey: .kind)
            let value = try keys.decode(String.self, forKey: .value)
            guard kind == provider.kind, let identity = Self(provider: provider, value: value) else {
                throw PeerQuotaFields.Invalid.row
            }
            self = identity
        }

        func sortsBefore(_ other: Self) -> Bool {
            if provider != other.provider { return provider.rawValue < other.provider.rawValue }
            return bytes.lexicographicallyPrecedes(other.bytes)
        }
    }

    struct Window: Decodable, Equatable {
        let id: String
        let bucket: String
        let label: String
        let periodName: String?
        let usedPercent: Double?
        let durationMinutes: Int?
        let resetsAt: Date?

        private enum CodingKeys: String, CodingKey {
            case id, bucket, label
            case periodName = "period_name", usedPercent = "used_pct"
            case durationMinutes = "duration_min", resetsAt = "resets_at"
        }
        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            id = try keys.decode(String.self, forKey: .id)
            bucket = try keys.decode(String.self, forKey: .bucket)
            label = try keys.decode(String.self, forKey: .label)
            periodName = try keys.decodeIfPresent(String.self, forKey: .periodName)
            usedPercent = try keys.decodeIfPresent(Double.self, forKey: .usedPercent)
            durationMinutes = try keys.decodeIfPresent(Int.self, forKey: .durationMinutes)
            resetsAt = try keys.decodeIfPresent(String.self, forKey: .resetsAt).map { raw in
                guard let date = PeerQuotaFields.date(raw), date.timeIntervalSince1970 > 0 else {
                    throw PeerQuotaFields.Invalid.row
                }
                return date
            }
            guard PeerQuotaFields.bounded(label, bytes: 512),
                  periodName.map({ PeerQuotaFields.bounded($0, bytes: 512) }) ?? true,
                  usedPercent.map({ $0.isFinite && (0...100).contains($0) }) ?? true,
                  durationMinutes.map({ $0 > 0 }) ?? true else { throw PeerQuotaFields.Invalid.row }
        }

        fileprivate func matches(_ provider: Provider) -> Bool {
            switch provider {
            case .cursor: return Self.cursorWindows[id]?.0 == bucket
            case .antigravity:
                guard let periodName else { return false }
                return bucket == "antigravity" && durationMinutes == nil &&
                    id.utf8.elementsEqual("antigravity/model-v2/\(periodName)".utf8)
            }
        }

        var title: String { Self.cursorWindows[id]?.1 ?? periodName ?? label }
        func resetPassed(at now: Date) -> Bool { resetsAt.map { $0 <= now } ?? false }

        private static let cursorWindows = [
            "cursor/plan": ("cursor", "Included plan"), "cursor/requests": ("cursor", "Requests"),
            "auto/plan": ("auto", "Auto"), "api/plan": ("api", "API"), "on_demand/plan": ("on_demand", "On-demand")
        ]
    }

    let identity: Identity
    let plan: String?
    var observedAt: Date
    let sourceUnavailable: Bool
    let windows: [Window]

    func sourceIsCurrent(transportCurrent: Bool, at now: Date) -> Bool {
        transportCurrent && !sourceUnavailable && (0...600).contains(now.timeIntervalSince(observedAt))
    }

    func currentRemaining(_ window: Window, transportCurrent: Bool, at now: Date) -> Double? {
        guard sourceIsCurrent(transportCurrent: transportCurrent, at: now), !window.resetPassed(at: now) else { return nil }
        return window.usedPercent.map { 100 - $0 }
    }
}

/// Additive, lossy lanes: an invalid row cannot poison another row, or a legacy lane.
struct PeerQuotaFields: Decodable {
    fileprivate enum Invalid: Error { case row }
    private enum CodingKeys: String, CodingKey {
        case providers, cursor = "cursor_accounts", antigravity = "antigravity_accounts"
    }
    private let candidates: [Candidate]

    init() { candidates = [] }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        func rows(_ key: CodingKeys, _ provider: PeerQuotaReading.Provider? = nil) -> [Candidate] {
            guard var rows = try? keys.nestedUnkeyedContainer(forKey: key) else { return [] }
            var accepted: [Candidate] = []
            for _ in 0..<64 where !rows.isAtEnd {
                guard let row = try? rows.superDecoder() else { break }
                if let reading = try? Candidate(row, provider: provider) { accepted.append(reading) }
            }
            return accepted
        }
        candidates = rows(.cursor, .cursor) + rows(.antigravity, .antigravity) + rows(.providers)
    }

    static func parse(_ root: [String: Any]) -> Self {
        let fields = ["cursor_accounts", "antigravity_accounts", "providers"].reduce(into: [String: [Any]]()) { fields, key in
            if let rows = root[key] as? [Any] { fields[key] = Array(rows.prefix(64)) }
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: fields) else { return Self() }
        return (try? JSONDecoder().decode(Self.self, from: bytes)) ?? Self()
    }

    private init(candidates: [Candidate]) { self.candidates = candidates }

    func quarantiningFuture(through receipt: Date) -> Self {
        Self(candidates: candidates.filter { $0.reading.observedAt <= PeerClock.horizon(after: receipt) })
    }

    static func transportIsCurrent(generatedAt: Date?, fetchedAt: Date, now: Date) -> Bool {
        guard let generatedAt else { return false }
        // A peer clock running ahead cannot make a snapshot newer than its receipt.
        return [min(generatedAt, fetchedAt), fetchedAt].allSatisfy { (0...600).contains(now.timeIntervalSince($0)) }
    }

    func readings(generatedAt: Date?, fetchedAt: Date, now: Date) -> [PeerQuotaReading] {
        guard let generatedAt, generatedAt.timeIntervalSince1970 > 0 else { return [] }
        // A peer clock running ahead by up to `PeerClock.skewTolerance` shifts its own stamps back by that offset.
        let skew = max(0, generatedAt.timeIntervalSince(fetchedAt))
        guard skew <= PeerClock.skewTolerance else { return [] }
        let generated = generatedAt.addingTimeInterval(-skew)
        var newest: [PeerQuotaReading.Identity: PeerQuotaReading] = [:]
        for candidate in candidates {
            var next = candidate.reading
            next.observedAt = next.observedAt.addingTimeInterval(-skew)
            guard next.observedAt <= min(fetchedAt, now),
                  next.observedAt.timeIntervalSince(generated) <= 1 else { continue }
            if let old = newest[next.identity],
               old.observedAt > next.observedAt ||
                (old.observedAt == next.observedAt && (old.sourceUnavailable || !next.sourceUnavailable)) { continue }
            newest[next.identity] = next
        }
        return newest.values.sorted { $0.identity.sortsBefore($1.identity) }
    }

    private struct Candidate {
        let reading: PeerQuotaReading
        private enum CodingKeys: String, CodingKey {
            case provider, status, error, device, plan, windows
            case identity = "account_identity", sourceDevice = "source_device"
            case sourceUnavailable = "source_unavailable", quotaUnconfirmed = "quota_unconfirmed"
            case announcedReset = "announced_reset_at", resetUnconfirmed = "reset_unconfirmed"
            case reportedWindows = "reported_windows"
            case observedAt = "observed_at", updatedAt = "updated_at"
        }

        init(_ decoder: Decoder, provider: PeerQuotaReading.Provider?) throws {
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            for key in [CodingKeys.device, .sourceDevice] where keys.contains(key) {
                guard try keys.decodeNil(forKey: key) else { throw Invalid.row }
            }
            let identity = try keys.decode(PeerQuotaReading.Identity.self, forKey: .identity)
            let declared = try keys.decodeIfPresent(String.self, forKey: .provider)
            guard (provider?.rawValue ?? declared) == identity.provider.rawValue,
                  declared.map({ $0 == identity.provider.rawValue }) ?? true else { throw Invalid.row }
            let plan = try keys.decodeIfPresent(String.self, forKey: .plan)
            guard plan.map({ bounded($0, bytes: 128) }) ?? true else { throw Invalid.row }

            let stamp = try keys.decode(String.self, forKey: .updatedAt)
            guard let updatedAt = date(stamp), updatedAt.timeIntervalSince1970 > 0 else { throw Invalid.row }
            let exact = try keys.decodeIfPresent(Double.self, forKey: .observedAt) ?? updatedAt.timeIntervalSince1970
            guard exact.isFinite, exact > 0, abs(exact - updatedAt.timeIntervalSince1970) <= 1 else { throw Invalid.row }

            let invalidated = try Self.isInvalidated(keys)
            let windowKey: CodingKeys = invalidated && keys.contains(.reportedWindows) ? .reportedWindows : .windows
            let windows = try Self.windows(keys, key: windowKey, provider: identity.provider)
            let unavailable = try Self.isUnavailable(keys, direct: provider == nil) || invalidated
            reading = PeerQuotaReading(identity: identity, plan: plan, observedAt: Date(timeIntervalSince1970: exact),
                                       sourceUnavailable: unavailable, windows: windows)
        }

        private static func isUnavailable(_ keys: KeyedDecodingContainer<CodingKeys>, direct: Bool) throws -> Bool {
            let unavailable = try keys.decodeIfPresent(Bool.self, forKey: .sourceUnavailable) ?? false
            if !direct { return unavailable }
            let status = try keys.decodeIfPresent(String.self, forKey: .status)
            let error = try hasValue(keys, .error)
            return unavailable || status != "ok" || error
        }

        private static func isInvalidated(_ keys: KeyedDecodingContainer<CodingKeys>) throws -> Bool {
            if try hasValue(keys, .announcedReset) { return true }
            for key in [CodingKeys.quotaUnconfirmed, .resetUnconfirmed] where try hasValue(keys, key) {
                if (try? keys.decode(Bool.self, forKey: key)) != false { return true }
            }
            return false
        }

        private static func hasValue(_ keys: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Bool {
            if !keys.contains(key) { return false }
            return try !keys.decodeNil(forKey: key)
        }

        private static func windows(_ keys: KeyedDecodingContainer<CodingKeys>, key: CodingKeys,
                                    provider: PeerQuotaReading.Provider) throws -> [PeerQuotaReading.Window] {
            var rows = try keys.nestedUnkeyedContainer(forKey: key)
            guard let count = rows.count, (1...64).contains(count) else { throw Invalid.row }
            var windows: [PeerQuotaReading.Window] = []
            var ids = Set<Data>()
            while !rows.isAtEnd {
                let window = try rows.decode(PeerQuotaReading.Window.self)
                guard window.matches(provider), ids.insert(Data(window.id.utf8)).inserted else { throw Invalid.row }
                windows.append(window)
            }
            return windows
        }
    }

    static func bounded(_ value: String, bytes: Int) -> Bool {
        value.utf8.count <= bytes && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func canonicalEmail(_ value: String) -> String? {
        guard bounded(value, bytes: 254), value.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].utf8.count <= 64,
              !parts[0].hasPrefix("."), !parts[0].hasSuffix("."), !parts[0].contains(".."),
              parts[0].range(of: #"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+$"#, options: .regularExpression) != nil else { return nil }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 &&
            label.range(of: #"^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$"#, options: .regularExpression) != nil
        }) else { return nil }
        return value.lowercased()
    }

    private static let dateSyntax = try! NSRegularExpression(
        pattern: #"\A([0-9]{4})-([0-9]{2})-([0-9]{2})T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z"#
    )

    static func date(_ text: String) -> Date? {
        guard text.utf8.count <= 64,
              let match = dateSyntax.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let values = (1...3).compactMap { index in
            Range(match.range(at: index), in: text).flatMap { Int(text[$0]) }
        }
        guard values.count == 3 else { return nil }
        let (year, month, day) = (values[0], values[1], values[2])
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let monthLengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...12).contains(month), (1...monthLengths[month - 1]).contains(day) else { return nil }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text)
    }
}

struct PeerQuotaSource: Identifiable {
    let id: String
    let name: String
    let transportCurrent: Bool
    let readings: [PeerQuotaReading]
}
