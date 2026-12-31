import Foundation
import CoreFoundation
import CryptoKit
import Darwin

struct QuotaRecoveredPoint: Codable, Equatable, Hashable, Sendable {
    let date: Date
    let used: Double
    let reset: Double?
}

/// An interior guide point based on session-local tokens between two logged readings.
struct QuotaEstimatedPoint: Codable, Equatable, Hashable, Sendable {
    let date: Date
    let used: Double
    let segment: String
}

struct QuotaRecoveredSeries: Codable, Equatable, Identifiable, Sendable {
    enum Provider: String, Codable, Sendable { case codex, claude }

    static let estimateLabel = "Estimated between readings · local tokens only"
    let id: String
    let provider: Provider
    let title: String
    let windowMinutes: Int
    var points: [QuotaRecoveredPoint]
    var estimatedPoints: [QuotaEstimatedPoint]
    /// Sorted unique lowercase SHA-256 digests of session `creator_account_id`/`account_id`
    /// when every recorded receipt in this series came from an identified session.
    var accountDigests: [String]? = nil
}

struct QuotaRecoveryResult: Codable, Equatable, Sendable {
    let series: [QuotaRecoveredSeries]
    let bytesRead: Int
    let filesRead: Int
    let invalidRecords: Int
    let unreadableFiles: Int
    let limited: Bool
    var isPartial: Bool { limited || invalidRecords > 0 || unreadableFiles > 0 }
}

/// Explicit local replay. None of these readings identify an account or constitute live quota.
enum QuotaLogRecovery {
    private static let mib = 1_024 * 1_024
    private static let maxBudget = 512 * mib
    private static let maxLine = mib
    private static let maxDesktop = 4 * mib
    private static let maxFiles = 4_096
    private static let maxEntries = 30_000
    private static let maxSeries = 128
    private static let maxPoints = 20_000
    private static let marker = Data(#""token_count""#.utf8)
    private static let sessionMarker = Data(#""session_meta""#.utf8)

    static func recover(home: URL, maximumBytes: Int = 64 * 1_024 * 1_024,
                        now: Date = Date()) -> QuotaRecoveryResult {
        let budget = min(maxBudget, max(0, maximumBytes))
        var recovery = Recovery(remaining: budget, now: now)
        guard let directory = try? openDirectory(home) else {
            recovery.unreadable += 1
            return recovery.result
        }
        defer { close(directory) }
        recoverDesktop(directory, recovery: &recovery)
        let files = discoverCodex(home, recovery: &recovery)
        for file in files {
            guard recovery.remaining > 0, recovery.count < maxPoints else { recovery.limited = true; break }
            let maximum = min(recovery.remaining, max(8 * mib, budget / 8))
            recoverCodex(directory, file: file, maximum: maximum, recovery: &recovery)
        }
        return recovery.result
    }

    static func isRetained(_ date: Date, now: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && date <= now && now.timeIntervalSince(date) < 400 * 86_400
    }

    private struct Accumulator {
        let provider: QuotaRecoveredSeries.Provider
        let title: String
        let minutes: Int
        var points: Set<QuotaRecoveredPoint> = []
        var estimates: Set<QuotaEstimatedPoint> = []
        var accountDigests: Set<String> = []
        var sawUnidentifiedAccount = false
    }

    private struct Recovery {
        var remaining: Int
        let now: Date
        var bytes = 0
        var files = 0
        var invalid = 0
        var unreadable = 0
        var limited = false
        var count = 0
        var series: [String: Accumulator] = [:]

        var result: QuotaRecoveryResult {
            let sorted = series.map { id, value in
                let digests = !value.sawUnidentifiedAccount && !value.accountDigests.isEmpty
                    ? value.accountDigests.sorted() : nil
                return QuotaRecoveredSeries(id: id, provider: value.provider, title: value.title,
                    windowMinutes: value.minutes, points: value.points.sorted(by: QuotaLogRecovery.pointOrder),
                    estimatedPoints: value.estimates.sorted(by: QuotaLogRecovery.estimateOrder),
                    accountDigests: digests)
            }.sorted { ($0.provider.rawValue, $0.title, $0.windowMinutes, $0.id) <
                       ($1.provider.rawValue, $1.title, $1.windowMinutes, $1.id) }
            return .init(series: sorted, bytesRead: bytes, filesRead: files, invalidRecords: invalid,
                         unreadableFiles: unreadable, limited: limited)
        }

        mutating func record(_ point: QuotaRecoveredPoint, id: String, provider: QuotaRecoveredSeries.Provider,
                             title: String, minutes: Int, accountDigest: String? = nil) {
            guard QuotaLogRecovery.isRetained(point.date, now: now) else { return }
            guard count < maxPoints, series[id] != nil || series.count < maxSeries else { limited = true; return }
            var bucket = series[id, default: .init(provider: provider, title: title, minutes: minutes)]
            if let accountDigest { bucket.accountDigests.insert(accountDigest) }
            else { bucket.sawUnidentifiedAccount = true }
            if bucket.points.insert(point).inserted {
                count += 1
            }
            series[id] = bucket
        }

        mutating func estimate(_ point: QuotaEstimatedPoint, id: String) {
            guard QuotaLogRecovery.isRetained(point.date, now: now) else { return }
            guard count < maxPoints else { limited = true; return }
            if series[id]?.estimates.insert(point).inserted == true { count += 1 }
        }

        mutating func consumed(_ size: Int) {
            remaining -= size
            bytes += size
        }
    }

    private static func pointOrder(_ left: QuotaRecoveredPoint, _ right: QuotaRecoveredPoint) -> Bool {
        (left.date, left.used, left.reset ?? -1) < (right.date, right.used, right.reset ?? -1)
    }

    private static func estimateOrder(_ left: QuotaEstimatedPoint, _ right: QuotaEstimatedPoint) -> Bool {
        (left.date, left.segment, left.used) < (right.date, right.segment, right.used)
    }

    private struct Candidate {
        let parts: [String]
        let modified: Date
    }

    private static func discoverCodex(_ home: URL, recovery: inout Recovery) -> [Candidate] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        var found: [Candidate] = []
        var visited = 0
        for name in ["sessions", "archived_sessions"] {
            let root = home.appendingPathComponent(".codex").appendingPathComponent(name)
            guard isDirectory(root.deletingLastPathComponent()), isDirectory(root) else { continue }
            var enumerationErrors = 0
            guard let entries = manager.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles], errorHandler: { _, _ in enumerationErrors += 1; return true }) else {
                recovery.unreadable += 1
                continue
            }
            for case let url as URL in entries {
                visited += 1
                guard visited <= maxEntries, found.count < maxFiles else { recovery.limited = true; break }
                guard entries.level <= 12 else { recovery.limited = true; entries.skipDescendants(); continue }
                guard let attributes = try? url.resourceValues(forKeys: keys) else {
                    recovery.unreadable += 1
                    entries.skipDescendants()
                    continue
                }
                guard attributes.isSymbolicLink != true else { entries.skipDescendants(); continue }
                guard attributes.isRegularFile == true, url.pathExtension == "jsonl" else { continue }
                // Foundation may canonicalize /var to /private/var in enumerated URLs.
                // The depth identifies relative components regardless of that spelling.
                let depth = entries.level, urlParts = url.pathComponents
                guard depth > 0, urlParts.count >= depth + 2,
                      Array(urlParts.dropLast(depth).suffix(2)) == [".codex", name] else {
                    recovery.unreadable += 1
                    continue
                }
                let parts = Array(urlParts.suffix(depth))
                found.append(.init(parts: [".codex", name] + parts, modified: attributes.contentModificationDate ?? .distantPast))
            }
            recovery.unreadable += enumerationErrors
            if recovery.limited && (visited > maxEntries || found.count >= maxFiles) { break }
        }
        return found.sorted {
            if $0.modified != $1.modified { return $0.modified > $1.modified }
            return $0.parts.lexicographicallyPrecedes($1.parts)
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let value = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return value.isDirectory == true && value.isSymbolicLink != true
    }

    private enum SourceError: Error { case missing, unavailable }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL else { throw SourceError.unavailable }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw errno == ENOENT ? SourceError.missing : SourceError.unavailable }
        return fd
    }

    /// Open every descendant relative to an already opened directory; never follow symlinks or read special files.
    private static func openRegular(_ parent: Int32, parts: ArraySlice<String>) throws -> (Int32, Int) {
        guard let name = parts.first, !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw SourceError.unavailable
        }
        let directory = parts.count > 1
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { throw errno == ENOENT ? SourceError.missing : SourceError.unavailable }
        if directory {
            defer { close(fd) }
            return try openRegular(fd, parts: parts.dropFirst())
        }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              let size = Int(exactly: attributes.st_size), size >= 0 else {
            close(fd)
            throw SourceError.unavailable
        }
        return (fd, size)
    }

    private static func readChunk(_ handle: FileHandle, count: Int, recovery: inout Recovery) throws -> Data {
        let data = try handle.read(upToCount: count) ?? Data()
        recovery.consumed(data.count)
        return data
    }

    private static func recoverDesktop(_ home: Int32, recovery: inout Recovery) {
        let file = ["Library", "Application Support", "Claude", "plan-usage-history.json"]
        do {
            let (fd, size) = try openRegular(home, parts: file[...])
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard size <= maxDesktop, size <= recovery.remaining else { recovery.limited = true; return }
            recovery.files += 1
            var data = Data()
            while data.count < size {
                let chunk = try readChunk(handle, count: min(size - data.count, 64 * 1_024), recovery: &recovery)
                guard !chunk.isEmpty else { recovery.unreadable += 1; return }
                data.append(chunk)
            }
            parseDesktop(data, recovery: &recovery)
        } catch SourceError.missing {
            return
        } catch {
            recovery.unreadable += 1
        }
    }

    private static func parseDesktop(_ data: Data, recovery: inout Recovery) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              numeric(object["version"]) == 2, let samples = object["samples"] as? [Any] else {
            recovery.invalid += 1
            return
        }
        for raw in samples {
            guard recovery.count < maxPoints else { recovery.limited = true; break }
            guard let sample = raw as? [String: Any], let millis = numeric(sample["t"]),
                  let date = timestamp(millis / 1_000, now: recovery.now),
                  let org = sample["org"] as? String, let uuid = UUID(uuidString: org),
                  let usage = sample["u"] as? [String: Any] else { recovery.invalid += 1; continue }
            var found = false
            let organization = fingerprint(uuid.uuidString)
            for (key, minutes, label) in [("fh", 300, "5 hours"), ("sd", 10_080, "Week")] {
                guard let value = usage[key], !(value is NSNull) else { continue }
                guard let used = percent(value) else { recovery.invalid += 1; continue }
                found = true
                recovery.record(.init(date: date, used: used, reset: nil), id: "claude/\(organization)/\(key)",
                                provider: .claude, title: "Claude Desktop · \(label) · organization \(organization.prefix(6))",
                                minutes: minutes)
            }
            if !found && usage.keys.allSatisfy({ $0 != "fh" && $0 != "sd" }) { recovery.invalid += 1 }
        }
    }

    private static func recoverCodex(_ home: Int32, file: Candidate, maximum: Int, recovery: inout Recovery) {
        do {
            let (fd, size) = try openRegular(home, parts: file.parts[...])
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            let length = min(size, maximum)
            let offset = size - length
            if offset > 0 { recovery.limited = true; try handle.seek(toOffset: UInt64(offset)) }
            recovery.files += 1
            var scanner = CodexScan(discardFirst: offset > 0)
            var remaining = length
            while remaining > 0 {
                guard recovery.count < maxPoints else { recovery.limited = true; return }
                let chunk = try readChunk(handle, count: min(64 * 1_024, remaining), recovery: &recovery)
                guard !chunk.isEmpty else { recovery.unreadable += 1; return }
                scanner.process(chunk, recovery: &recovery)
                remaining -= chunk.count
            }
            if scanner.line.range(of: marker) != nil { recovery.invalid += 1 }
        } catch {
            recovery.unreadable += 1
        }
    }

    private struct CodexScan {
        struct Scope: Equatable {
            let plan: String?
            let bucket: String
            let slot: String
            let minutes: Int
        }

        struct Anchor {
            let scope: Scope
            let point: QuotaRecoveredPoint
            let tokens: Double

            var evidence: String { "\(point.date.timeIntervalSinceReferenceDate.bitPattern)/\(point.used.bitPattern)/\(tokens.bitPattern)" }
        }

        struct UsageInstant {
            let date: Date
            let tokens: Double
        }

        var discardFirst: Bool
        var line = Data()
        private var oversized = false
        private var anchors: [String: Anchor] = [:]
        private var pending: [UsageInstant] = []
        private var lastDate: Date?
        private var currentAccountDigest: String?
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let whole = ISO8601DateFormatter()

        init(discardFirst: Bool) {
            self.discardFirst = discardFirst
        }

        mutating func process(_ chunk: Data, recovery: inout Recovery) {
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 0x0a)
                let end = newline ?? chunk.endIndex
                if !discardFirst && !oversized {
                    if line.count + end - start <= maxLine { line.append(chunk[start..<end]) }
                    else {
                        oversized = true
                        if line.range(of: marker) != nil || chunk[start..<end].range(of: marker) != nil { recovery.invalid += 1 }
                        line.removeAll(keepingCapacity: true)
                        clearContinuity()
                    }
                }
                guard let newline else { break }
                if !discardFirst && !oversized { parseLine(recovery: &recovery) }
                line.removeAll(keepingCapacity: true)
                oversized = false
                discardFirst = false
                start = newline + 1
            }
        }

        private mutating func parseLine(recovery: inout Recovery) {
            if line.range(of: sessionMarker) != nil {
                clearContinuity()
                if let session = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   session["type"] as? String == "session_meta" {
                    let payload = session["payload"] as? [String: Any]
                    let creator = (payload?["creator_account_id"] as? String) ?? (payload?["account_id"] as? String)
                    let trimmed = creator?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    currentAccountDigest = trimmed.isEmpty ? nil : QuotaLogRecovery.fingerprint(trimmed.lowercased())
                }
            }
            guard line.range(of: marker) != nil else { return }
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                recovery.invalid += 1
                clearContinuity()
                return
            }
            guard object["type"] as? String == "event_msg", let payload = object["payload"] as? [String: Any],
                  payload["type"] as? String == "token_count" else { return }
            guard let text = object["timestamp"] as? String, text.utf8.count <= 64,
                  let time = fractional.date(from: text) ?? whole.date(from: text),
                  let date = timestamp(time.timeIntervalSince1970, now: recovery.now) else {
                recovery.invalid += 1
                clearContinuity()
                return
            }
            let chronological = lastDate.map { date > $0 } ?? true
            if chronological { lastDate = date } else { clearContinuity() }
            let tokens = cumulative(payload)
            if let raw = payload["rate_limits"], !(raw is NSNull) {
                guard let limits = raw as? [String: Any] else {
                    recovery.invalid += 1
                    clearContinuity()
                    return
                }
                let bucket = identifier(limits["limit_id"])
                if bucket == nil, let rawBucket = limits["limit_id"], !(rawBucket is NSNull) {
                    recovery.invalid += 1
                }
                recordReceipt(limits, bucket: bucket, date: date, tokens: chronological ? tokens : nil, recovery: &recovery)
            } else if chronological, let tokens {
                appendUsage(date: date, tokens: tokens)
            } else {
                clearContinuity()
            }
        }

        private mutating func recordReceipt(_ limits: [String: Any], bucket: String?, date: Date, tokens: Double?,
                                            recovery: inout Recovery) {
            let plan = knownPlan(limits["plan_type"])
            var next: [String: Anchor] = [:]
            for slot in ["primary", "secondary"] {
                guard let raw = limits[slot], !(raw is NSNull) else { continue }
                guard let window = raw as? [String: Any], let used = percent(window["used_percent"]),
                      let rawMinutes = numeric(window["window_minutes"]),
                      let minutes = Int(exactly: rawMinutes), (1...525_600).contains(minutes) else {
                    recovery.invalid += 1
                    continue
                }
                let reset = validatedReset(window["resets_at"])
                if reset == nil, let rawReset = window["resets_at"], !(rawReset is NSNull) { recovery.invalid += 1 }
                let point = QuotaRecoveredPoint(date: date, used: used, reset: reset)
                let scope = Scope(plan: plan, bucket: bucket ?? "", slot: slot, minutes: minutes)
                let id = "codex/" + fingerprint([plan ?? "", scope.bucket, slot, String(minutes)].joined(separator: "/"))
                let label = minutes == 300 ? "5 hours" : minutes == 10_080 ? "Week" : "\(minutes) minutes"
                let limit = bucket.map { $0 == "codex" ? label : "Other limit · \(label) · \(fingerprint($0).prefix(6))" }
                    ?? "Unknown limit · \(label)"
                let title = ["Codex session logs", limit, plan, slot, "account unverified"].compactMap { $0 }.joined(separator: " · ")
                recovery.record(point, id: id, provider: .codex, title: title, minutes: minutes, accountDigest: currentAccountDigest)
                if let tokens, bucket == "codex", plan != nil, reset != nil {
                    let current = Anchor(scope: scope, point: point, tokens: tokens)
                    if let previous = anchors[slot] { emitGuide(from: previous, to: current, id: id, recovery: &recovery) }
                    next[slot] = current
                }
            }
            anchors = next
            pending.removeAll(keepingCapacity: true)
        }

        private mutating func appendUsage(date: Date, tokens: Double) {
            guard !anchors.isEmpty else { return }
            guard pending.count < 256,
                  let newest = anchors.values.map(\.point.date).max(),
                  date.timeIntervalSince(newest) <= 3_600,
                  pending.last.map({ tokens >= $0.tokens }) ?? true else { clearContinuity(); return }
            pending.append(.init(date: date, tokens: tokens))
        }

        private func emitGuide(from: Anchor, to: Anchor, id: String, recovery: inout Recovery) {
            guard !pending.isEmpty, from.scope == to.scope, let reset = from.point.reset,
                  to.point.reset == reset, to.point.date.timeIntervalSince1970 < reset,
                  from.point.date.timeIntervalSince1970 >= reset - Double(from.scope.minutes) * 60,
                  (0...3_600).contains(to.point.date.timeIntervalSince(from.point.date)),
                  to.point.used > from.point.used, to.tokens > from.tokens,
                  let first = pending.first, let last = pending.last,
                  first.tokens >= from.tokens, last.tokens <= to.tokens else { return }
            // A moved or copied log reports the same evidence. Include the full interval so
            // independent token streams with matching anchor times still stay separate.
            var evidence = "\(id)/\(reset.bitPattern)/\(from.evidence)/\(to.evidence)"
            for sample in pending { evidence += "/\(sample.date.timeIntervalSinceReferenceDate.bitPattern)/\(sample.tokens.bitPattern)" }
            let segment = fingerprint(evidence)
            for sample in pending where sample.tokens > from.tokens && sample.tokens < to.tokens {
                let portion = (sample.tokens - from.tokens) / (to.tokens - from.tokens)
                recovery.estimate(.init(date: sample.date, used: from.point.used + portion * (to.point.used - from.point.used),
                                        segment: segment), id: id)
            }
        }

        private mutating func clearContinuity() {
            anchors.removeAll(keepingCapacity: true)
            pending.removeAll(keepingCapacity: true)
        }
    }

    private static func cumulative(_ payload: [String: Any]) -> Double? {
        guard let info = payload["info"] as? [String: Any], let total = info["total_token_usage"] as? [String: Any],
              let tokens = numeric(total["total_tokens"]), (0...9_007_199_254_740_991).contains(tokens),
              tokens.rounded(.towardZero) == tokens else { return nil }
        return tokens
    }

    private static func identifier(_ raw: Any?) -> String? {
        guard let text = raw as? String, (1...80).contains(text.utf8.count), text.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }) else { return nil }
        return text
    }

    private static func knownPlan(_ raw: Any?) -> String? {
        guard let plan = identifier(raw)?.lowercased() else { return nil }
        return [
            "free": "Free", "free_trial": "Trial", "plus": "Plus", "pro": "Pro",
            "pro_plus": "Pro+", "proplus": "Pro+", "prolite": "Pro Lite", "team": "Team",
            "business": "Business", "enterprise": "Enterprise", "edu": "Edu", "edu_plus": "Edu+",
            "go": "Go",
        ][plan]
    }

    private static func validatedReset(_ raw: Any?) -> Double? {
        numeric(raw).flatMap { $0 > 0 && $0 <= 4_102_444_800 ? $0 : nil }
    }

    private static func numeric(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func percent(_ raw: Any?) -> Double? { numeric(raw).flatMap { (0...100).contains($0) ? $0 : nil } }

    private static func timestamp(_ epoch: Double, now: Date) -> Date? {
        guard epoch > 0, epoch.isFinite, epoch <= now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: epoch)
    }

    private static func fingerprint(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
