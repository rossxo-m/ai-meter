import Foundation
import Network
import Darwin

/// Cross-device sync over the tailnet (docs/SNAPSHOT.md): serves this Mac's snapshot to peers and
/// reads theirs. Listeners bind to this Mac's Tailscale address and loopback (for Tailscale Serve)
/// and require the shared token in `~/.ai-meter/sync-token`.
enum SyncConfig {
    static let port: UInt16 = 47823
    static var directory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ai-meter") }

    static var token: String? {
        (try? String(contentsOf: directory.appendingPathComponent("sync-token"), encoding: .utf8))
            .flatMap(validToken)
    }

    /// Exactly 32 random bytes encoded as 64 ASCII hex digits. Whitespace from a file newline is ignored.
    static func validToken(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        return value
    }

    /// Hosts from `~/.ai-meter/peers.json`, e.g. `["100.101.102.103"]`.
    static var peers: [String] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("peers.json")),
              let hosts = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return hosts.compactMap(tailnetPeer)
    }

    /// A configured peer receives the bearer token, so only canonical Tailscale IPv4 hosts qualify.
    static func tailnetPeer(_ host: String) -> String? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]) else { return nil }
        return octets.map(String.init).joined(separator: ".")
    }

    /// This Mac's Tailscale IPv4 address (100.64.0.0/10) on a `utun` interface.
    static func tailscaleAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: pointer.pointee.ifa_name).hasPrefix("utun") else { continue }
            var ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let value = UInt32(bigEndian: ipv4.s_addr)
            // 100.64.0.0/10: first octet 100, second octet 64–127.
            guard value >> 24 == 100, (value >> 16) & 0xFF >= 64, (value >> 16) & 0xFF <= 127 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(INET_ADDRSTRLEN))
            return String(cString: buffer)
        }
        return nil
    }

    /// Constant-time comparison so response timing reveals nothing about the token.
    static func matches(_ header: String?, token: String) -> Bool {
        guard let header, header.hasPrefix("Bearer ") else { return false }
        let given = Array(header.dropFirst("Bearer ".count).utf8)
        let expected = Array(token.utf8)
        guard given.count == expected.count else { return false }
        return zip(given, expected).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// A disconnected client cannot force an accepted but not-yet-started assembly to run.
/// Keep the transport's cancellation handle with the sync code so it also remains
/// available to isolated history tests that compile Sync without the snapshot UI.
final class SnapshotCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

/// A minimal HTTP/1.1 server for `/v1/health` and `/v1/snapshot`.
@MainActor
final class SyncServer {
    private var listener: NWListener?
    private var loopbackListener: NWListener?
    private let snapshot: (SnapshotCancellation, @escaping (Data?) -> Void) -> Bool
    private let device: (@escaping ([String: Any]) -> Void) -> Bool
    private let readToken: () -> String?
    private(set) var address: String?

    init(snapshot: @escaping (SnapshotCancellation, @escaping (Data?) -> Void) -> Bool,
         device: @escaping (@escaping ([String: Any]) -> Void) -> Bool,
         readToken: @escaping () -> String? = { SyncConfig.token }) {
        self.snapshot = snapshot
        self.device = device
        self.readToken = readToken
    }

    /// Starts once a Tailscale address and a token exist; call again later if either was missing.
    /// Starts, or restarts when the Tailscale address changed (e.g. another tailnet).
    func startIfPossible() {
        let host = SyncConfig.tailscaleAddress()
        if loopbackListener != nil, host == address, host == nil || listener != nil { return }
        stop()
        guard SyncConfig.token != nil else { return }
        loopbackListener = makeListener(host: "127.0.0.1")
        if let host { listener = makeListener(host: host) }
        address = host
    }

    private func makeListener(host: String) -> NWListener? {
        guard let port = NWEndpoint.Port(rawValue: SyncConfig.port) else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: port)
        parameters.allowLocalEndpointReuse = true
        guard let result = try? NWListener(using: parameters) else { return nil }
        result.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.openConnections < 8 else { connection.cancel(); return }
                self.handle(connection)
            }
        }
        result.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                MainActor.assumeIsolated {
                    if host == "127.0.0.1" { self?.loopbackListener = nil }
                    else { self?.listener = nil }
                }
            }
        }
        result.start(queue: .main)
        return result
    }

    func stop() {
        listener?.cancel()
        listener = nil
        loopbackListener?.cancel()
        loopbackListener = nil
        address = nil
    }

    private var openConnections = 0

    private func handle(_ connection: NWConnection) {
        openConnections += 1
        var finished = false
        let cancellation = SnapshotCancellation()
        func close() {
            guard !finished else { return }
            finished = true
            cancellation.cancel()
            connection.stateUpdateHandler = nil
            openConnections -= 1
            connection.cancel()
        }
        connection.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                if case .failed = state { close() }
                if case .cancelled = state { close() }
            }
        }
        connection.start(queue: .main)
        // A client that sends nothing, or too slowly, is dropped after 5 seconds.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { close() } }
        var buffer = Data()
        func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
                MainActor.assumeIsolated {
                    guard let self, !finished else { return }
                    if let data { buffer.append(data) }
                    // Headers may arrive over several packets; wait for the blank line.
                    let headersDone = buffer.range(of: Data("\r\n\r\n".utf8)) != nil
                    if !headersDone && !isComplete && error == nil && buffer.count < 16_384 { receive(); return }
                    guard headersDone else { close(); return }
                    self.respond(to: String(decoding: buffer, as: UTF8.self), cancellation: cancellation) { status, payload in
                        guard !finished else { return }
                        var head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\n"
                        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
                        connection.send(content: Data(head.utf8) + payload, completion: .contentProcessed { _ in
                            MainActor.assumeIsolated { close() }
                        })
                    }
                }
            }
        }
        receive()
    }

    private func respond(to request: String, cancellation: SnapshotCancellation,
                         completion: @escaping (String, Data) -> Void) {
        func reply(_ status: String, _ body: [String: Any]) {
            completion(status, (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8))
        }
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2, parts[0] == "GET" else { reply("405 Method Not Allowed", ["error": "GET only"]); return }
        let authorization = lines.dropFirst().first { $0.lowercased().hasPrefix("authorization:") }
            .map { String($0.dropFirst("authorization:".count)).trimmingCharacters(in: .whitespaces) }
        guard let token = readToken(), SyncConfig.matches(authorization, token: token) else {
            reply("401 Unauthorized", ["error": "unauthorized"])
            return
        }
        switch parts[1] {
        case "/v1/health":
            let accepted = device { metadata in
                guard !cancellation.isCancelled else { return }
                reply("200 OK", ["ok": true, "device": metadata])
            }
            if !accepted { reply("503 Service Unavailable", ["error": "snapshot busy"]) }
        case "/v1/snapshot":
            let accepted = snapshot(cancellation) { payload in
                guard !cancellation.isCancelled else { return }
                if let payload { completion("200 OK", payload) }
                else { reply("503 Service Unavailable", ["error": "snapshot unavailable"]) }
            }
            if !accepted { reply("503 Service Unavailable", ["error": "snapshot busy"]) }
        default: reply("404 Not Found", ["error": "not found"])
        }
    }
    #if METER_TESTS
    func respondForTests(_ request: String, cancellation: SnapshotCancellation = SnapshotCancellation(),
                         completion: @escaping (String, Data) -> Void) {
        respond(to: request, cancellation: cancellation, completion: completion)
    }
    #endif
}

/// Account-wide event history reported by one device. No verified account
/// identity accompanies this cache; never infer one from its current quota login.
struct PeerAccountActivity: Codable, Equatable {
    let ledger: ActivityLedger
    let reportedReadAt: Date?
}

/// Another device's activity as read from its snapshot.
struct PeerDevice: Equatable {
    let id: String
    let name: String
    let platform: String
    let generatedAt: Date
    let fetchedAt: Date
    /// Local-log activity on that device (Claude Code, Codex CLI).
    let ledgers: [Provider: ActivityLedger]
    var coverage: [Provider: ActivityCoverage] = [:]
    /// Codex and Claude logins that device has read, with their windows.
    var accounts: [(Provider, UsageReport, Date)] = []
    /// Read-only evidence from this snapshot; never added to account caches or archives.
    var typedQuotaAccounts: [PeerQuotaReading] = []
    /// Email, Codex plan class (codexAccountKind), account-wide token history and read time.
    var codexHistories: [(String, String?, CodexTokenUsage, Date)] = []
    var accountActivity: [Provider: PeerAccountActivity] = [:]

    static func == (lhs: PeerDevice, rhs: PeerDevice) -> Bool {
        lhs.id == rhs.id && lhs.generatedAt == rhs.generatedAt && lhs.fetchedAt == rhs.fetchedAt
            && lhs.ledgers == rhs.ledgers && lhs.coverage == rhs.coverage
            && lhs.accountActivity == rhs.accountActivity && lhs.typedQuotaAccounts == rhs.typedQuotaAccounts
    }

    var stale: Bool { Date().timeIntervalSince(min(fetchedAt, generatedAt)) > 900 }

    /// A peer's `plan` may be its own manual correction; `reported_plan` then carries the provider's plan, so this
    /// device applies its own correction (or none) to the provider's plan rather than to the peer's label.
    private static func readPlanProvenance(_ report: inout UsageReport, from entry: [String: Any]) {
        report.quotaSource = entry["quota_source"] as? String
        guard entry["plan_corrected"] as? Bool == true else { return }
        report.planCorrected = true
        report.reportedPlan = entry["reported_plan"] as? String
    }

    /// Parses `device` and `activity.device` from a peer snapshot.
    static func parse(_ data: Data, fetchedAt: Date = Date(), requireTimestamp: Bool = false,
                      overrides: UserOverrides = .shared) -> PeerDevice? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["schema"] as? String == "ai-meter.snapshot/1",
              let device = root["device"] as? [String: Any], let id = device["id"] as? String else { return nil }
        let generated = parseTimestamp(root["generated_at"])
        guard !requireTimestamp || generated != nil, validPeerActivity(root["activity"]) else { return nil }
        var ledgers: [Provider: ActivityLedger] = [:]
        let days = (root["activity"] as? [String: Any])?["device"] as? [String: Any] ?? [:]
        for (day, providers) in days {
            for (key, models) in providers as? [String: Any] ?? [:] {
                guard let provider = Provider(rawValue: key) else { continue }
                // An explicitly empty bucket is a correction, not an omitted bucket.
                ledgers[provider, default: ActivityLedger()].days[day] = [:]
                for (model, value) in models as? [String: Any] ?? [:] {
                    let counts = value as? [String: Any] ?? [:]
                    func int(_ name: String) -> Int64 { safePeerCount(counts[name]) ?? 0 }
                    ledgers[provider, default: ActivityLedger()].add(day: day, model: model, TokenCounts(
                        input: int("input"), output: int("output"), cacheRead: int("cache_read"), cacheWrite: int("cache_write"),
                        requests: Int(int("requests")), cents: jsonNumber(counts["cents"]) ?? 0))
                }
            }
        }
        let hours = (root["activity"] as? [String: Any])?["device_hours"] as? [String: Any] ?? [:]
        for (hour, providers) in hours {
            guard hour.hasSuffix("Z"), let date = hourDate(String(hour.dropLast())) else { continue }
            for (key, tokens) in providers as? [String: Any] ?? [:] {
                guard let provider = Provider(rawValue: key), let value = jsonNumber(tokens) else { continue }
                guard let count = safePeerCount(value) else { continue }
                ledgers[provider, default: ActivityLedger()].hours[hourKey(date), default: 0] += count
            }
        }
        let projects = (root["activity"] as? [String: Any])?["device_projects"] as? [String: Any] ?? [:]
        for (day, providers) in projects {
            for (key, names) in providers as? [String: Any] ?? [:] {
                guard let provider = Provider(rawValue: key) else { continue }
                ledgers[provider, default: ActivityLedger()].projects[day] = [:]
                for (name, tokens) in names as? [String: Any] ?? [:] {
                    guard let value = jsonNumber(tokens) else { continue }
                    guard let count = safePeerCount(value) else { continue }
                    ledgers[provider, default: ActivityLedger()].projects[day, default: [:]][name, default: 0] += count
                }
            }
        }
        for field in ["device_hour_models", "device_hour_projects", "device_fine_projects"] {
            let buckets = (root["activity"] as? [String: Any])?[field] as? [String: Any] ?? [:]
            for (bucket, providers) in buckets {
                guard bucket.hasSuffix("Z") else { continue }
                let raw = String(bucket.dropLast())
                let date = field == "device_fine_projects" ? fineDate(raw) : hourDate(raw)
                guard let date else { continue }
                let key = field == "device_fine_projects" ? fineKey(date) : hourKey(date)
                for (name, values) in providers as? [String: Any] ?? [:] {
                    guard let provider = Provider(rawValue: name) else { continue }
                    var counts: [String: Int64] = [:]
                    for (label, tokens) in values as? [String: Any] ?? [:] {
                        if let count = safePeerCount(tokens) { counts[label] = count }
                    }
                    switch field {
                    case "device_hour_models": ledgers[provider, default: ActivityLedger()].hourModels[key] = counts
                    case "device_hour_projects": ledgers[provider, default: ActivityLedger()].hourProjects[key] = counts
                    default: ledgers[provider, default: ActivityLedger()].fineProjects[key] = counts
                    }
                }
            }
        }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let fine = (root["activity"] as? [String: Any])?["device_fine"] as? [String: Any] ?? [:]
        for (bucket, providers) in fine {
            guard bucket.hasSuffix("Z"), let date = fineDate(String(bucket.dropLast()), calendar: utc) else { continue }
            let local = fineKey(date)
            for (key, models) in providers as? [String: Any] ?? [:] {
                guard let provider = Provider(rawValue: key) else { continue }
                ledgers[provider, default: ActivityLedger()].fine[local] = [:]
                for (model, tokens) in models as? [String: Any] ?? [:] {
                    guard let value = jsonNumber(tokens) else { continue }
                    guard let count = safePeerCount(value) else { continue }
                    ledgers[provider, default: ActivityLedger()].fine[local, default: [:]][model, default: 0] += count
                }
            }
        }
        // UTC and legacy fields never imply a supplied authoritative civil set.
        for provider in ledgers.keys { ledgers[provider]?.daySchema = 0 }
        let activityObject = root["activity"] as? [String: Any] ?? [:]
        if let version = activityObject["day_history_version"] as? Int {
            guard version == 1, let histories = activityObject["device_day_history"] as? [String: Any] else { return nil }
            for (name, object) in histories {
                guard let provider = Provider(rawValue: name), let history = ActivityLedger.decodeDayHistory(object) else { return nil }
                var retained = ledgers[provider] ?? ActivityLedger()
                retained.priorPublisherDays.merge(retained.days) { _, new in new }
                retained.priorPublisherProjects.merge(retained.projects) { _, new in new }
                retained.tokenAccountingBasis = history.tokenAccountingBasis
                retained.accountingDetailUnavailable = history.accountingDetailUnavailable
                retained.accountingRawEvidence = history.accountingRawEvidence
                retained.days = history.days; retained.projects = history.projects
                retained.dailyTotalsOnly = history.dailyTotalsOnly
                retained.dayBuckets = history.dayBuckets; retained.daySchema = 1; retained.legacyDayLabels = history.legacyDayLabels
                retained.priorPublisherDays.merge(history.priorPublisherDays) { _, new in new }
                retained.priorPublisherProjects.merge(history.priorPublisherProjects) { _, new in new }
                retained.priorPublisherTotals.merge(history.priorPublisherTotals) { _, new in new }
                retained.overlappingDayBuckets = history.overlappingDayBuckets
                retained.overlappingLegacyDays = history.overlappingLegacyDays
                retained.overlappingLegacyProjects = history.overlappingLegacyProjects
                retained.overlappingLegacyTotals = history.overlappingLegacyTotals
                if provider == .codex && retained.accountingDetailUnavailable == true {
                    var original = retained.accountingRawEvidence?.first ?? ActivityLedger()
                    original.hours.merge(retained.hours) { saved, _ in saved }
                    original.fine.merge(retained.fine) { saved, _ in saved }
                    original.hourModels.merge(retained.hourModels) { saved, _ in saved }
                    original.hourProjects.merge(retained.hourProjects) { saved, _ in saved }
                    original.fineProjects.merge(retained.fineProjects) { saved, _ in saved }
                    original.accountingRawEvidence = nil
                    retained.accountingRawEvidence = [original]
                    retained.hours = [:]; retained.fine = [:]; retained.hourModels = [:]
                    retained.hourProjects = [:]; retained.fineProjects = [:]
                }
                ledgers[provider] = retained
            }
        } else {
            guard activityObject["day_history_version"] == nil, activityObject["device_day_history"] == nil, activityObject["account_day_history"] == nil else { return nil }
            for provider in ledgers.keys { ledgers[provider]?.daySchema = 0 }
        }
        // A peer's unmarked cache-write rows have no proven input basis. Keep them as
        // evidence rather than guessing whether the sender already subtracted writes.
        if let codex = ledgers[.codex], codex.tokenAccountingBasis == nil && codex.hasCacheWrites {
            ledgers[.codex] = codex.unknownCodexAccounting()
        }
        guard let accountActivity = parseAccountActivity(activityObject, fetchedAt: fetchedAt) else { return nil }
        var accounts: [(Provider, UsageReport, Date)] = []
        var codexHistories: [(String, String?, CodexTokenUsage, Date)] = []
        // Peers that predate Codex plan classes send no account type; classify their plan as a local read would,
        // so the same login keeps one identity across devices.
        func accountType(_ value: [String: Any], provider: String?) -> String? {
            value["account_type"] as? String
                ?? (provider == Provider.codex.rawValue ? codexAccountKind(value["plan"] as? String) : nil)
        }
        func claudeOrganization(_ value: [String: Any], provider: Provider, accountUuid: String?) -> String? {
            guard provider == .claude, let accountUuid, !accountUuid.isEmpty, accountUuid.utf8.count <= 128,
                  !accountUuid.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  let id = value["organization_uuid"] as? String, !id.isEmpty, id.utf8.count <= 128,
                  !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return id
        }
        func windows(_ list: Any?) -> [UsageEntry] {
            (list as? [[String: Any]] ?? []).compactMap { window in
                guard let id = window["id"] as? String else { return nil }
                let bucket = window["bucket"] as? String ?? String(id.split(separator: "/").first ?? "")
                return UsageEntry(id: id, bucketId: bucket, bucketName: bucket.prefix(1).uppercased() + bucket.dropFirst(),
                                  window: RateLimitWindow(usedPercent: jsonNumber(window["used_pct"]),
                                                          windowDurationMins: safePeerCount(window["duration_min"]).map(Int.init),
                                                          resetsAt: parseTimestamp(window["resets_at"])))
            }
        }
        func quota(_ entry: [String: Any], date: Double) -> (entries: [UsageEntry], announced: Date?, unconfirmed: Bool, cutoff: Date?) {
            func present(_ key: String) -> Any? { entry[key].flatMap { $0 is NSNull ? nil : $0 } }
            func literalBool(_ value: Any?) -> Bool? {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                return number.boolValue
            }
            let marker = present("announced_reset_at")
            let announced = jsonNumber(marker).flatMap {
                $0 > date && $0 <= fetchedAt.timeIntervalSince1970 ? Date(timeIntervalSince1970: $0) : nil
            }
            let conflict = present("quota_unconfirmed")
            let unconfirmed = conflict != nil && literalBool(conflict) != false
            let cutoff = jsonNumber(entry["quota_unconfirmed_at"]).flatMap {
                $0 >= date && $0 <= fetchedAt.timeIntervalSince1970 ? Date(timeIntervalSince1970: $0) : nil
            }
            let validConflict = literalBool(conflict) == true && literalBool(entry["source_unavailable"]) == true && cutoff != nil
            var result = windows(announced != nil || validConflict ? (entry["reported_windows"] ?? entry["windows"]) : entry["windows"])
            if (marker != nil && announced == nil) || (unconfirmed && !validConflict) {
                result = result.map { raw in
                    UsageEntry(id: raw.id, bucketId: raw.bucketId, bucketName: raw.bucketName,
                        window: RateLimitWindow(usedPercent: nil, windowDurationMins: raw.window.windowDurationMins,
                                                resetsAt: raw.window.resetsAt, periodName: raw.window.periodName))
                }
            }
            return (result, announced, unconfirmed, validConflict ? cutoff : nil)
        }
        func quotaIdentity(_ entry: [String: Any], provider: Provider, email: String) -> String {
            let account = entry["account_uuid"] as? String
            let organization = claudeOrganization(entry, provider: provider, accountUuid: account)
            return ClaudeQuotaOwner.ownerKey(account: account, organization: organization)
                .map(ClaudeQuotaOwner.scopedIdentity) ?? CachedAccount.identity(email: email,
                    accountType: accountType(entry, provider: provider.rawValue), workspace: entry["workspace"] as? String)
        }
        let liveEntries = root["providers"] as? [[String: Any]] ?? []
        let failedReadings: [(Provider, String, Double)] = liveEntries.compactMap { entry in
            guard let provider = Provider(rawValue: entry["provider"] as? String ?? ""), peerCreditReadUnavailable(entry),
                  entry["source_device"] == nil || entry["source_device"] is NSNull,
                  let email = entry["account"] as? String, let date = parseTimestamp(entry["observed_at"]) ?? parseTimestamp(entry["updated_at"]) else { return nil }
            return (provider, quotaIdentity(entry, provider: provider, email: email), date)
        }
        // Live readings on that device, plus the other logins it has cached.
        for entry in liveEntries {
            // A reading that device itself received from another device is not its own.
            if let source = entry["source_device"], !(source is NSNull) { continue }
            guard let provider = Provider(rawValue: entry["provider"] as? String ?? ""), provider == .codex || provider == .claude,
                  let email = entry["account"] as? String, let date = parseTimestamp(entry["observed_at"]) ?? parseTimestamp(entry["updated_at"]) else { continue }
            let evidence = quota(entry, date: date)
            let entries = evidence.entries
            let credits = provider == .codex ? CodexCredits.parse(entry["codex_credits"])?.markingStale(peerCreditReadUnavailable(entry)) : nil
            let resets = provider == .codex ? safePeerCount(entry["available_resets"]).map(Int.init) : nil
            guard !entries.isEmpty || credits != nil || resets != nil else { continue }
            var report = UsageReport(entries: entries, plan: entry["plan"] as? String,
                                     accountType: accountType(entry, provider: provider.rawValue),
                                     workspace: entry["workspace"] as? String, availableResetCount: resets,
                                     account: email, codexCredits: credits)
            report.observedAt = Date(timeIntervalSince1970: date)
            report.announcedResetAt = evidence.announced
            report.quotaUnconfirmed = evidence.unconfirmed
            report.quotaUnconfirmedAt = evidence.cutoff
            report.accountUuid = entry["account_uuid"] as? String
            report.calibrationOrganizationID = claudeOrganization(entry, provider: provider, accountUuid: report.accountUuid)
            report.sourceUnavailable = peerCreditReadUnavailable(entry)
            readPlanProvenance(&report, from: entry)
            accounts.append((provider, report, Date(timeIntervalSince1970: date)))
        }
        for (key, provider) in [("codex_accounts", Provider.codex), ("claude_accounts", .claude)] {
            for cached in root[key] as? [[String: Any]] ?? [] {
                guard cached["device"] == nil || cached["device"] is NSNull,  // only that device's own readings
                      let email = cached["email"] as? String, let date = parseTimestamp(cached["observed_at"]) ?? parseTimestamp(cached["updated_at"]) else { continue }
                if provider == .codex, let history = cached["history"] as? [String: Any],
                   let daily = history["daily"] as? [String: Any] {
                    var usage = CodexTokenUsage()
                    usage.daily = daily.compactMapValues(safePeerCount)
                    usage.lifetimeTokens = safePeerCount(history["lifetime_tokens"])
                    codexHistories.append((email, accountType(cached, provider: provider.rawValue), usage,
                                           Date(timeIntervalSince1970: date)))
                }
                let evidence = quota(cached, date: date)
                let entries = evidence.entries
                let identity = quotaIdentity(cached, provider: provider, email: email)
                let failedReading = failedReadings.contains { $0.0 == provider && $0.1 == identity && $0.2 == date }
                let legacyCredits = (cached["codex_credits"] as? [String: Any])?["stale"] == nil
                let credits = provider == .codex ? CodexCredits.parse(cached["codex_credits"])?.markingStale(failedReading && legacyCredits) : nil
                let resets = provider == .codex ? safePeerCount(cached["available_resets"]).map(Int.init) : nil
                guard !entries.isEmpty || credits != nil || resets != nil else { continue }
                var report = UsageReport(entries: entries, plan: cached["plan"] as? String,
                                         accountType: accountType(cached, provider: provider.rawValue),
                                         workspace: cached["workspace"] as? String, availableResetCount: resets,
                                         account: email, codexCredits: credits)
                report.observedAt = Date(timeIntervalSince1970: date)
                report.announcedResetAt = evidence.announced
                report.quotaUnconfirmed = evidence.unconfirmed
                report.quotaUnconfirmedAt = evidence.cutoff
                report.accountUuid = cached["account_uuid"] as? String
                report.calibrationOrganizationID = claudeOrganization(cached, provider: provider, accountUuid: report.accountUuid)
                readPlanProvenance(&report, from: cached)
                // Explicit health was computed with the producer's full-precision observation time.
                report.sourceUnavailable = cached["source_unavailable"] as? Bool ?? failedReading
                accounts.append((provider, report, Date(timeIntervalSince1970: date)))
            }
        }
        var peer = PeerDevice(id: id, name: device["name"] as? String ?? "Device", platform: device["platform"] as? String ?? "",
                              generatedAt: generated.map { Date(timeIntervalSince1970: $0) } ?? fetchedAt,
                              fetchedAt: fetchedAt, ledgers: ledgers)
        let hasDayHistory = activityObject["day_history_version"] as? Int == 1
        let dayCoverage = (hasDayHistory ? activityObject["device_day_coverage"] as? [String: Any] : nil) ?? [:]
        let utcCoverage = activityObject["device_coverage"] as? [String: Any] ?? [:]
        for provider in [Provider.claude, .codex, .antigravity] {
            let utc = ActivityCoverage.parse(utcCoverage[provider.rawValue])
            let hasDayEntry = hasDayHistory && dayCoverage[provider.rawValue] != nil
            var evidence = hasDayEntry ? ActivityCoverage.parse(dayCoverage[provider.rawValue]) : utc
            // Keep independent UTC hourly/fine proof even when civil-day history is unresolved or partial.
            if hasDayEntry {
                if evidence.hourly == nil { evidence.hourly = utc.hourly }
                if evidence.fine == nil { evidence.fine = utc.fine }
                if evidence.hourlyIntervals == nil { evidence.hourlyIntervals = utc.hourlyIntervals }
                if evidence.fineIntervals == nil { evidence.fineIntervals = utc.fineIntervals }
                if evidence.hourlyHorizon == nil { evidence.hourlyHorizon = utc.hourlyHorizon }
                if evidence.fineHorizon == nil { evidence.fineHorizon = utc.fineHorizon }
                if evidence.status == "unknown", utc.status == "complete" || utc.status == "partial" {
                    evidence.status = "partial"
                }
            }
            let horizon = PeerClock.horizon(after: fetchedAt)
            guard [1440, 60, 5].allSatisfy({ minutes in
                evidence.intervals(bucketMinutes: minutes).allSatisfy { $0.through <= horizon }
                    && (evidence.interval(bucketMinutes: minutes).map { $0.through <= horizon } ?? true)
                    && (evidence.horizon(bucketMinutes: minutes).map { $0.through <= horizon } ?? true)
            }) else { return nil }
            let qualified = (activityObject["device_day_history"] as? [String: Any])?[provider.rawValue] != nil
            if !hasDayHistory || !qualified || ledgers[provider]?.hasUnresolvedDays == true || ledgers[provider]?.hasPotentialOverlap == true {
                evidence.daily = nil; evidence.dailyIntervals = []
            }
            if provider == .codex, ledgers[provider]?.accountingDetailUnavailable == true {
                evidence.status = "partial"; evidence.reason = "Codex project and time detail has unknown accounting; original observations are retained separately"
                evidence.hourly = nil; evidence.fine = nil; evidence.hourlyIntervals = []; evidence.fineIntervals = []
                if ledgers[provider]?.tokenAccountingBasis == "codex-accounting-unknown" {
                    evidence.daily = nil; evidence.dailyIntervals = []
                }
            }
            peer.coverage[provider] = evidence
        }
        peer.typedQuotaAccounts = PeerQuotaFields.parse(root).readings(
            generatedAt: (root["generated_at"] as? String).flatMap(PeerQuotaFields.date), fetchedAt: fetchedAt, now: fetchedAt)
        // A peer's Claude sign-in can hold the same stale plan tier, so its readings get the same correction.
        peer.accounts = accounts.map { provider, report, date in
            guard provider == .claude else { return (provider, report, date) }
            var corrected = report
            corrected.applyPlanCorrection(overrides.plan(reported:email:))
            return (provider, corrected, date)
        }
        peer.codexHistories = codexHistories
        peer.accountActivity = accountActivity
        return peer
    }

    /// A peer sends rolling detail, so keep previously received buckets when they are omitted.
    /// Provided buckets replace the old bucket as a whole, including downward corrections.
    /// No receiver retention is imposed: only history actually received can be preserved.
    func retainingActivity(from previous: PeerDevice) -> PeerDevice {
        guard previous.id == id else { return self }
        let retained = Self.retainingLedgers(ledgers, from: previous.ledgers)
        var accountLedgers = Self.retainingLedgers(accountActivity.mapValues(\.ledger), from: previous.accountActivity.mapValues(\.ledger))
        for (provider, incoming) in accountActivity where incoming.ledger.daySchema == 1 {
            // Full account snapshots can belong to different logins. Identity is intentionally
            // absent from transport, so omitted subday detail cannot establish continuity.
            accountLedgers[provider]?.hours = incoming.ledger.hours
            accountLedgers[provider]?.fine = incoming.ledger.fine
            accountLedgers[provider]?.hourModels = incoming.ledger.hourModels
            accountLedgers[provider]?.hourProjects = incoming.ledger.hourProjects
            accountLedgers[provider]?.fineProjects = incoming.ledger.fineProjects
        }
        var accountsHistory: [Provider: PeerAccountActivity] = [:]
        for (provider, ledger) in accountLedgers {
            let readAt: Date?
            if let incoming = accountActivity[provider] { readAt = incoming.reportedReadAt }
            else { readAt = previous.accountActivity[provider]?.reportedReadAt }
            accountsHistory[provider] = PeerAccountActivity(ledger: ledger, reportedReadAt: readAt)
        }
        var evidence = coverage
        for (provider, old) in previous.coverage {
            var current = evidence[provider] ?? ActivityCoverage()
            // New evidence replaces its declared horizon, including newly discovered holes.
            // History outside that horizon survives the producer's rolling retention window.
            current.dailyIntervals = Self.retainedIntervals(old, replacingWith: current, minutes: 1440)
            current.hourlyIntervals = Self.retainedIntervals(old, replacingWith: current, minutes: 60)
            current.fineIntervals = Self.retainedIntervals(old, replacingWith: current, minutes: 5)
            current.daily = current.dailyIntervals?.last
            current.hourly = current.hourlyIntervals?.last
            current.fine = current.fineIntervals?.last
            if provider == .codex, retained[provider]?.accountingDetailUnavailable == true {
                current.status = "partial"; current.reason = "Codex derived detail has unknown accounting; original observations retained separately"
                current.hourly = nil; current.fine = nil; current.hourlyIntervals = []; current.fineIntervals = []
                if retained[provider]?.tokenAccountingBasis == "codex-accounting-unknown" { current.daily = nil; current.dailyIntervals = [] }
            }
            evidence[provider] = current
        }
        return PeerDevice(id: id, name: name, platform: platform, generatedAt: generatedAt, fetchedAt: fetchedAt,
                          ledgers: retained, coverage: evidence, accounts: accounts, typedQuotaAccounts: typedQuotaAccounts,
                          codexHistories: codexHistories, accountActivity: accountsHistory)
    }

    private static func retainingLedgers(_ incomingLedgers: [Provider: ActivityLedger],
                                         from previous: [Provider: ActivityLedger]) -> [Provider: ActivityLedger] {
        var retained = previous
        for (provider, incoming) in incomingLedgers {
            if provider == .codex, incoming.tokenAccountingBasis != nil,
               incoming.accountingDetailUnavailable == true || retained[provider]?.tokenAccountingBasis != incoming.tokenAccountingBasis {
                // Basis changes are authoritative corrections, including empty unknown results.
                // Never refill omitted, withheld dimensions from a legacy peer cache.
                var replacement = incoming
                if let older = retained[provider] {
                    var original = replacement.accountingRawEvidence?.first ?? ActivityLedger()
                    let prior = older.accountingRawEvidence?.first ?? older
                    if older.tokenAccountingBasis != incoming.tokenAccountingBasis {
                        original.priorPublisherDays.merge(prior.days) { _, new in new }
                        original.priorPublisherProjects.merge(prior.projects) { _, new in new }
                        original.priorPublisherTotals.merge(prior.dailyTotalsOnly) { _, new in new }
                    }
                    // Rolling omission cannot erase previously received original time evidence.
                    original.hours.merge(prior.hours) { current, _ in current }
                    original.fine.merge(prior.fine) { current, _ in current }
                    original.hourModels.merge(prior.hourModels) { current, _ in current }
                    original.hourProjects.merge(prior.hourProjects) { current, _ in current }
                    original.fineProjects.merge(prior.fineProjects) { current, _ in current }
                    original.accountingRawEvidence = nil
                    replacement.accountingRawEvidence = [original]
                }
                retained[provider] = replacement
                continue
            }
            var ledger = retained[provider] ?? ActivityLedger()
            if retained[provider] == nil { ledger.daySchema = incoming.daySchema }
            ledger.priorPublisherDays.merge(incoming.priorPublisherDays) { _, new in new }
            ledger.priorPublisherProjects.merge(incoming.priorPublisherProjects) { _, new in new }
            ledger.priorPublisherTotals.merge(incoming.priorPublisherTotals) { _, new in new }
            if incoming.daySchema == 1 {
                if ledger.daySchema == 0 {
                    ledger.priorPublisherDays.merge(ledger.days) { _, new in new }
                    ledger.priorPublisherProjects.merge(ledger.projects) { _, new in new }
                    ledger.priorPublisherTotals.merge(ledger.dailyTotalsOnly) { _, new in new }
                }
                ledger.days = incoming.days; ledger.projects = incoming.projects
                ledger.dailyTotalsOnly = incoming.dailyTotalsOnly
                ledger.dayBuckets = incoming.dayBuckets; ledger.daySchema = 1; ledger.legacyDayLabels = incoming.legacyDayLabels
                ledger.overlappingDayBuckets = incoming.overlappingDayBuckets
                ledger.overlappingLegacyDays = incoming.overlappingLegacyDays
                ledger.overlappingLegacyProjects = incoming.overlappingLegacyProjects
                ledger.overlappingLegacyTotals = incoming.overlappingLegacyTotals
            } else if ledger.daySchema == 1 {
                // Receiver-owned observations must survive the producer's next
                // full-set correction, including a rollback followed by an upgrade.
                ledger.priorPublisherDays.merge(incoming.days) { _, new in new }
                ledger.priorPublisherProjects.merge(incoming.projects) { _, new in new }
                ledger.priorPublisherTotals.merge(incoming.dailyTotalsOnly) { _, new in new }
            } else {
                // A changed legacy day cannot retain project attribution from its old total.
                // Unchanged and omitted days keep the dimensions already received.
                for (day, models) in incoming.days where incoming.projects[day] == nil && ledger.days[day] != models {
                    ledger.projects[day] = nil
                }
                ledger.days.merge(incoming.days) { _, new in new }
                ledger.dailyTotalsOnly.merge(incoming.dailyTotalsOnly) { _, new in new }
            }
            // An older sender may correct totals without supplying named dimensions.
            // Preserve omitted times, but do not attach stale names to a provided correction.
            for hour in incoming.hours.keys {
                if incoming.hourModels[hour] == nil { ledger.hourModels[hour] = nil }
                if incoming.hourProjects[hour] == nil { ledger.hourProjects[hour] = nil }
            }
            for bucket in incoming.fine.keys where incoming.fineProjects[bucket] == nil {
                ledger.fineProjects[bucket] = nil
            }
            ledger.hours.merge(incoming.hours) { _, new in new }
            ledger.fine.merge(incoming.fine) { _, new in new }
            if incoming.daySchema == 0 && ledger.daySchema == 0 { ledger.projects.merge(incoming.projects) { _, new in new } }
            ledger.hourModels.merge(incoming.hourModels) { _, new in new }
            ledger.hourProjects.merge(incoming.hourProjects) { _, new in new }
            ledger.fineProjects.merge(incoming.fineProjects) { _, new in new }
            retained[provider] = ledger
        }
        return retained
    }

    private static func parseAccountActivity(_ activity: [String: Any], fetchedAt: Date) -> [Provider: PeerAccountActivity]? {
        var ledgers: [Provider: ActivityLedger] = [:]
        if let raw = activity["account"], !(raw is NSNull) {
            guard let providers = raw as? [String: Any] else { return nil }
            for (name, days) in providers {
                guard let provider = Provider(rawValue: name), let ledger = legacyAccountDays(days) else { return nil }
                // Empty legacy maps from new publishers are compatibility placeholders.
                if !ledger.days.isEmpty { ledgers[provider] = ledger }
            }
        }
        if let raw = activity["account_day_history"], !(raw is NSNull) {
            guard activity["day_history_version"] as? Int == 1, let providers = raw as? [String: Any] else { return nil }
            for (name, object) in providers {
                guard let provider = Provider(rawValue: name), let ledger = ActivityLedger.decodeDayHistory(object) else { return nil }
                ledgers = retainingLedgers([provider: ledger], from: ledgers)
            }
        }
        let readTimes = activity["account_day_read_at"] as? [String: Any] ?? [:]
        var result: [Provider: PeerAccountActivity] = [:]
        for (provider, ledger) in ledgers {
            var readAt: Date?
            if let raw = readTimes[provider.rawValue], !(raw is NSNull) {
                guard let stamp = parseTimestamp(raw), stamp.isFinite,
                      stamp <= PeerClock.horizon(after: fetchedAt).timeIntervalSince1970 else { return nil }
                // A read cannot have happened after this device received it; a fast peer clock is pulled back.
                readAt = Date(timeIntervalSince1970: min(stamp, fetchedAt.timeIntervalSince1970))
            }
            result[provider] = PeerAccountActivity(ledger: ledger, reportedReadAt: readAt)
        }
        return result
    }

    private static func legacyAccountDays(_ object: Any) -> ActivityLedger? {
        guard let days = object as? [String: Any] else { return nil }
        var ledger = ActivityLedger(); ledger.daySchema = 0
        for (label, rawModels) in days {
            guard let models = rawModels as? [String: Any] else { return nil }
            ledger.days[label] = [:]
            for (model, raw) in models {
                guard let counts = raw as? [String: Any] else { return nil }
                let names = ["input", "output", "cache_read", "cache_write", "requests"]
                guard names.allSatisfy({ counts[$0] == nil || safePeerCount(counts[$0]) != nil }) else { return nil }
                let cents = jsonNumber(counts["cents"]) ?? 0
                guard cents.isFinite, cents >= 0, counts["cents"] == nil || jsonNumber(counts["cents"]) != nil else { return nil }
                ledger.days[label]?[model] = TokenCounts(input: safePeerCount(counts["input"]) ?? 0,
                    output: safePeerCount(counts["output"]) ?? 0, cacheRead: safePeerCount(counts["cache_read"]) ?? 0,
                    cacheWrite: safePeerCount(counts["cache_write"]) ?? 0, requests: Int(safePeerCount(counts["requests"]) ?? 0), cents: cents)
            }
        }
        ledger.legacyDayLabels = Set(days.keys)
        return ledger.hasValidDayEvidence ? ledger : nil
    }

    private static func retainedIntervals(_ old: ActivityCoverage, replacingWith current: ActivityCoverage,
                                          minutes: Int) -> [ActivityCoverageInterval] {
        let incoming = current.intervals(bucketMinutes: minutes)
        // Singular bounds can declare an inspected horizon even when explicit runs are empty.
        let bounds = incoming + (current.interval(bucketMinutes: minutes).map { [$0] } ?? [])
            + (current.horizon(bucketMinutes: minutes).map { [$0] } ?? [])
        guard let since = bounds.map(\.since).min(), let through = bounds.map(\.through).max() else {
            // Without a declared horizon, an empty report may only mean source retention.
            return old.intervals(bucketMinutes: minutes)
        }
        let horizon = ActivityCoverageInterval(since: since, through: through)
        let outside = ActivityCoverageInterval.subtracting([horizon], from: old.intervals(bucketMinutes: minutes))
        return ActivityCoverageInterval.merged(outside + incoming)
    }
}

private func peerCreditReadUnavailable(_ entry: [String: Any]) -> Bool {
    entry["source_unavailable"] as? Bool == true || entry["status"] as? String != "ok" || (entry["error"] != nil && !(entry["error"] is NSNull))
}

private func safePeerCount(_ value: Any?) -> Int64? {
    guard let number = jsonNumber(value), number.isFinite, (0...1_000_000_000_000_000).contains(number) else { return nil }
    return Int64(exactly: number)
}

private func validPeerTree(_ value: Any, depth: Int, leaf: (Any) -> Bool) -> Bool {
    if depth == 0 { return leaf(value) }
    guard let entries = value as? [String: Any] else { return false }
    return entries.values.allSatisfy { validPeerTree($0, depth: depth - 1, leaf: leaf) }
}

/// Invalid provided fields reject the document; they cannot silently become certified zeros.
private func validPeerActivity(_ value: Any?) -> Bool {
    guard let value else { return true }
    guard let activity = value as? [String: Any] else { return false }
    for (key, depth) in [("device_hours", 2), ("device_fine", 3), ("device_projects", 3), ("device_hour_models", 3), ("device_hour_projects", 3), ("device_fine_projects", 3)] {
        if let tree = activity[key], !validPeerTree(tree, depth: depth, leaf: { safePeerCount($0) != nil }) { return false }
    }
    guard let days = activity["device"] else { return true }
    return validPeerTree(days, depth: 3) { value in
        guard let counts = value as? [String: Any] else { return false }
        for name in ["input", "output", "cache_read", "cache_write", "requests"] {
            if let value = counts[name], safePeerCount(value) == nil { return false }
        }
        if let value = counts["cents"] {
            guard let cents = jsonNumber(value), cents.isFinite, cents >= 0 else { return false }
        }
        return true
    }
}

/// Historical metadata survives offline periods. Saved history never restores live quota readings.
struct PeerActivityArchive: Codable {
    let id: String
    let name: String
    let platform: String
    let generatedAt: Date
    let fetchedAt: Date
    let ledgers: [Provider: ActivityLedger]
    let coverage: [Provider: ActivityCoverage]
    var accountActivity: [Provider: PeerAccountActivity]? = nil

    init(_ peer: PeerDevice) {
        id = peer.id; name = peer.name; platform = peer.platform
        generatedAt = peer.generatedAt; fetchedAt = peer.fetchedAt
        ledgers = peer.ledgers; coverage = peer.coverage
        accountActivity = peer.accountActivity
    }

    var peer: PeerDevice {
        var safe = ledgers
        var evidence = coverage
        if let codex = safe[.codex], codex.tokenAccountingBasis == nil && codex.hasCacheWrites {
            safe[.codex] = codex.unknownCodexAccounting()
        }
        if safe[.codex]?.accountingDetailUnavailable == true {
            evidence[.codex] = ActivityCoverage(status: "partial", reason: "Retained Codex accounting detail is unknown; original observations are retained separately")
        }
        return PeerDevice(id: id, name: name, platform: platform, generatedAt: generatedAt, fetchedAt: fetchedAt,
                   ledgers: safe, coverage: evidence, accountActivity: accountActivity ?? [:])
    }
}

/// Process-local cadence for configured peers. Successful reads keep the five-minute cadence.
struct PeerPollSchedule {
    private static let retryIntervals: [TimeInterval] = [30, 60, 120, 300]

    private struct Attempt {
        let startedAt: Date
        var failures: Int
    }

    private var attempts: [String: Attempt] = [:]
    private var inFlight: Set<String> = []
    var isPolling: Bool { !inFlight.isEmpty }

    mutating func begin(hosts: [String], at now: Date, force: Bool = false) -> [String] {
        let configured = Set(hosts)
        attempts = attempts.filter { configured.contains($0.key) || inFlight.contains($0.key) }
        return configured.sorted().filter { host in
            guard !inFlight.contains(host) else {
                if force { attempts[host]?.failures = 0 }
                return false
            }
            let previous = attempts[host]
            if !force, let previous {
                let elapsed = now.timeIntervalSince(previous.startedAt)
                let interval = previous.failures == 0 ? 300 : Self.retryIntervals[previous.failures - 1]
                guard elapsed < 0 || elapsed >= interval else { return false }
            }
            attempts[host] = Attempt(startedAt: now, failures: force ? 0 : previous?.failures ?? 0)
            inFlight.insert(host)
            return true
        }
    }

    mutating func finish(host: String, success: Bool) {
        guard inFlight.remove(host) != nil, let attempt = attempts[host] else { return }
        attempts[host]?.failures = success ? 0 : min(attempt.failures + 1, Self.retryIntervals.count)
    }
}

/// Polls peers and stores usage metadata separately from in-memory quota readings.
@MainActor
final class SyncClient: ObservableObject {
    @Published private(set) var peers: [String: PeerDevice] = [:]
    @Published private(set) var lastErrors: [String: String] = [:]
    @Published private(set) var isPolling = false
    @Published private(set) var lastAttemptAt: Date?
    /// Only successful contacts in this process establish a host's device identity.
    @Published private(set) var peerIDByHost: [String: String] = [:]
    @Published private(set) var archiveError: String?
    @Published private(set) var historyLoading = true
    private var historyPersistenceBlocked = false
    /// Current local completion time, independent of peer and transport timestamps.
    var onSuccessfulRead: ((Date) -> Void)?
    private var pollSchedule = PeerPollSchedule()
    private let ownID: String
    private let historyURL: URL?
    private let clock: () -> Date
    private let overrides: UserOverrides?
    private var revisions: [String: Int] = [:]
    private let historyQueue = DispatchQueue(label: "ai-meter.peer-history", qos: .utility)
    private var savingHistory = false
    private var pendingHistory: [PeerActivityArchive]?

    init(ownID: String, cacheDirectory: URL? = LocalLogScanner.defaultCacheURL,
         clock: @escaping () -> Date = Date.init, overrides: UserOverrides? = nil) {
        self.ownID = ownID
        self.clock = clock
        self.overrides = overrides
        historyURL = cacheDirectory?.appendingPathComponent("peer-activity.day-v1.plist")
        guard let historyURL else { historyLoading = false; return }
        let legacy = cacheDirectory?.appendingPathComponent("peer-activity.plist")
        historyQueue.async { [weak self] in
            var saved: [PeerActivityArchive] = []
            var failed = false
            for url in [legacy, historyURL].compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
                guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 64 * 1_024 * 1_024,
                      let data = try? Data(contentsOf: url), let entries = try? ActivityCacheDecoder.decode([PeerActivityArchive].self, from: data) else {
                    failed = true; continue
                }
                saved += entries
            }
            let snapshots = saved.map(\.peer).sorted { $0.generatedAt < $1.generatedAt }
            Task { @MainActor [weak self] in
                await self?.adoptHydratedHistory(snapshots, failed: failed)
            }
        }
    }

    private func adoptHydratedHistory(_ snapshots: [PeerDevice], failed: Bool) async {
        while true {
            let previous = peers, capturedRevisions = revisions, ownID = ownID
            let merged = await Task.detached(priority: .utility) {
                var merged = previous
                for peer in snapshots where peer.id != ownID {
                    if let current = merged[peer.id] {
                        merged[peer.id] = current.generatedAt >= peer.generatedAt
                            ? current.retainingActivity(from: peer) : peer.retainingActivity(from: current)
                    } else { merged[peer.id] = peer }
                }
                return merged
            }.value
            guard capturedRevisions == revisions else { continue }
            for id in merged.keys { revisions[id, default: 0] += 1 }
            peers = merged
            historyLoading = false
            historyPersistenceBlocked = failed
            if failed { archiveError = "Some retained device history could not be read; original cache files are preserved." }
            if pendingHistory != nil { pendingHistory = peers.values.map(PeerActivityArchive.init); startHistoryWrite() }
            return
        }
    }

    private nonisolated static func writeHistory(_ archive: [PeerActivityArchive], to url: URL) -> Bool {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(archive)
            guard data.count <= 64 * 1_024 * 1_024 else { return false }
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch { return false }
    }

    private func saveHistory(asynchronously: Bool) {
        guard !historyPersistenceBlocked, let historyURL else { return }
        let archive = peers.values.map(PeerActivityArchive.init)
        if historyLoading { pendingHistory = archive; return }
        if !asynchronously && !savingHistory {
            archiveError = Self.writeHistory(archive, to: historyURL) ? nil : "Device history could not be saved. It remains available until the app closes."
            return
        }
        pendingHistory = archive
        startHistoryWrite()
    }

    /// At most one write plus the newest pending state; polling cannot grow a queue of archives.
    private func startHistoryWrite() {
        guard !historyLoading, !historyPersistenceBlocked, !savingHistory, let archive = pendingHistory, let historyURL else { return }
        pendingHistory = nil; savingHistory = true
        historyQueue.async { [weak self] in
            let saved = Self.writeHistory(archive, to: historyURL)
            DispatchQueue.main.async {
                guard let self else { return }
                self.archiveError = saved ? nil : "Device history could not be saved. It remains available until the app closes."
                self.savingHistory = false
                self.startHistoryWrite()
            }
        }
    }

    /// Synchronous entry point for offline import and regression fixtures.
    @discardableResult
    func ingest(_ data: Data, from host: String, fetchedAt: Date = Date()) -> Bool {
        guard let incoming = PeerDevice.parse(data, fetchedAt: fetchedAt, requireTimestamp: true,
                                             overrides: overrides ?? .shared) else {
            lastErrors[host] = "Unreadable snapshot"; return false
        }
        guard accepts(incoming, from: host, fetchedAt: fetchedAt) else { return false }
        let retained = peers[incoming.id].map { incoming.retainingActivity(from: $0) } ?? incoming
        adopt(retained, from: host, asynchronously: false)
        return true
    }

    /// Live polling parses and merges immutable usage metadata off the UI actor.
    @discardableResult
    func ingestAsync(_ data: Data, from host: String, fetchedAt: Date = Date()) async -> Bool {
        let overrides = self.overrides
        let incoming = await Task.detached(priority: .utility) {
            PeerDevice.parse(data, fetchedAt: fetchedAt, requireTimestamp: true, overrides: overrides ?? .shared)
        }.value
        guard let incoming else { lastErrors[host] = "Unreadable snapshot"; return false }
        for _ in 0..<3 {
            guard accepts(incoming, from: host, fetchedAt: fetchedAt) else { return false }
            let revision = revisions[incoming.id, default: 0]
            let previous = peers[incoming.id]
            let retained = await Task.detached(priority: .utility) {
                previous.map { incoming.retainingActivity(from: $0) } ?? incoming
            }.value
            guard revisions[incoming.id, default: 0] == revision else { continue }
            adopt(retained, from: host, asynchronously: true)
            return true
        }
        lastErrors[host] = "Device history changed during sync; retry pending"
        return false
    }

    private func accepts(_ incoming: PeerDevice, from host: String, fetchedAt: Date) -> Bool {
        guard !incoming.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { lastErrors[host] = "Unreadable snapshot"; return false }
        guard incoming.id != ownID else { lastErrors[host] = "Listed peer is this Mac"; return false }
        let horizon = PeerClock.horizon(after: fetchedAt)
        guard incoming.generatedAt <= horizon, validCoverageDates(incoming, through: horizon) else {
            lastErrors[host] = "Snapshot is dated in the future"; return false
        }
        guard peers[incoming.id].map({ !Self.keepsOut(incoming, retained: $0, at: fetchedAt) }) ?? true else {
            lastErrors[host] = "Older snapshot ignored"; return false
        }
        return true
    }

    /// A retained snapshot keeps an older one out only when its own stamp was not ahead of its receipt.
    /// A stamp after receipt came from a fast peer clock; once that clock is corrected, the peer's next
    /// snapshots carry earlier stamps and are accepted instead of ignored until real time catches up.
    /// Matches Windows `Peer::retaining_history`.
    private static func keepsOut(_ incoming: PeerDevice, retained: PeerDevice, at fetchedAt: Date) -> Bool {
        incoming.generatedAt < retained.generatedAt
            && retained.generatedAt <= min(retained.fetchedAt, fetchedAt).addingTimeInterval(1)
    }

    private func adopt(_ incoming: PeerDevice, from host: String, asynchronously: Bool) {
        revisions[incoming.id, default: 0] &+= 1
        if peers[incoming.id] != incoming { peers[incoming.id] = incoming; saveHistory(asynchronously: asynchronously) }
        if peerIDByHost[host] != incoming.id { peerIDByHost[host] = incoming.id }
        if lastErrors[host] != nil { lastErrors[host] = nil }
        let receivedAt = clock()
        onSuccessfulRead?(receivedAt)
    }

    #if METER_TESTS
    func waitForHistoryForTests() async {
        while historyLoading || savingHistory || (pendingHistory != nil && !historyPersistenceBlocked) { await Task.yield() }
    }
    #endif

    private func validCoverageDates(_ peer: PeerDevice, through now: Date) -> Bool {
        peer.coverage.values.allSatisfy { evidence in
            [1440, 60, 5].allSatisfy { minutes in
                evidence.intervals(bucketMinutes: minutes).allSatisfy { $0.through <= now }
                    && (evidence.interval(bucketMinutes: minutes).map { $0.through <= now } ?? true)
                    && (evidence.horizon(bucketMinutes: minutes).map { $0.through <= now } ?? true)
            }
        }
    }

    func poll(force: Bool = false) {
        guard let token = SyncConfig.token else { return }
        let startedAt = clock()
        let hosts = pollSchedule.begin(hosts: SyncConfig.peers, at: startedAt, force: force)
        guard !hosts.isEmpty else { return }
        lastAttemptAt = startedAt
        if !isPolling { isPolling = true }
        for host in hosts {
            Task {
                let success = await readPeer(host, token: token)
                pollSchedule.finish(host: host, success: success)
                if !pollSchedule.isPolling { isPolling = false }
            }
        }
    }

    private func readPeer(_ host: String, token: String) async -> Bool {
        guard let url = URL(string: "http://\(host):\(SyncConfig.port)/v1/snapshot") else { return false }
        do {
            let (data, status) = try await ProviderHTTP.get(url, headers: ["Authorization": "Bearer \(token)", "Accept": "application/json"],
                                                            service: host, maximumBytes: 16_777_216)
            guard status == 200 else {
                lastErrors[host] = status == 401 ? "Token rejected" : "HTTP \(status)"
                return false
            }
            return await ingestAsync(data, from: host)
        } catch {
            lastErrors[host] = "Unreachable"
            return false
        }
    }
}
