import Foundation

@main enum CodexAccountingTests {
    static let now = ISO8601DateFormatter().date(from: "2026-10-24T18:00:00Z")!
    static func line(input: Int = 1200, read: Int = 400, write: Int = 500, fallback: Bool = false, total: Int = 1300) -> String {
        let counts = "{\"input_tokens\":\(input),\"cached_input_tokens\":\(read),\"cache_write_input_tokens\":\(write),\"output_tokens\":100}"
        let payload = fallback ? "{\"type\":\"token_count\",\"info\":{\"last_token_usage\":\(counts),\"total_token_usage\":{\"total_tokens\":\(total)}}}" : "{\"usage\":\(counts)}"
        return "{\"timestamp\":\"2026-10-24T17:00:00Z\",\"type\":\"\(fallback ? "event_msg" : "token_usage_record")\",\"payload\":\(payload)}\n"
    }
    static func assertCounts(_ ledger: ActivityLedger, multiplier: Int64 = 1) {
        let count = ledger.counts(since: "")
        precondition(count.input == 300 * multiplier && count.cacheRead == 400 * multiplier && count.cacheWrite == 500 * multiplier)
        precondition(count.output == 100 * multiplier && count.total == 1300 * multiplier)
        let price = ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite: 3)
        precondition(abs(price.cost(count) - 0.0031 * Double(multiplier)) < 1e-12,
                     "API value prices disjoint categories, not duplicated input")
        precondition(ledger.dayBuckets.values.reduce(0) { $0 + $1.total } == count.total)
        precondition(ledger.projects.isEmpty && ledger.hours.isEmpty && ledger.fine.isEmpty)
        precondition(ledger.accountingDetailUnavailable == true)
        precondition(ledger.accountingRawEvidence?.count == 1)
        precondition(ledger.accountingRawEvidence?.first?.counts(since: "").total == 1800 * multiplier)
    }
    /// A synthetic Codex log with a running total, as Codex writes it.
    struct Log {
        let id: String
        var lines: [[String: Any]]
        var total = 0
        static func stamp(_ seconds: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(seconds - 7_200)) }
        init(_ id: String, at seconds: Double) {
            self.id = id
            lines = [["timestamp": Self.stamp(seconds), "type": "session_meta", "payload": ["id": id, "timestamp": Self.stamp(seconds)]]]
        }
        /// Codex rewrites the copied lines with the time of the copy.
        func fork(_ child: String, at seconds: Double) -> Log {
            var log = Log(child, at: seconds)
            log.lines[0]["payload"] = ["id": child, "forked_from_id": id, "timestamp": Self.stamp(seconds)]
            log.lines += lines.map { line -> [String: Any] in var copy = line; copy["timestamp"] = Self.stamp(seconds); return copy }
            log.total = total
            return log
        }
        mutating func count(_ input: Int, at seconds: Double) {
            total += input
            lines.append(["timestamp": Self.stamp(seconds), "type": "event_msg", "payload": ["type": "token_count", "info": [
                "last_token_usage": ["input_tokens": input], "total_token_usage": ["total_tokens": total]] as [String: Any]] as [String: Any]])
        }
        mutating func record(_ input: Int, at seconds: Double) {
            lines.append(["timestamp": Self.stamp(seconds), "type": "token_usage_record",
                          "payload": ["thread_id": id, "usage": ["input_tokens": input]] as [String: Any]])
        }
        func url(_ folder: URL) -> URL { folder.appendingPathComponent("rollout-2026-10-24T00-00-00-\(id).jsonl") }
        func save(_ folder: URL, lines kept: Int? = nil) throws {
            let text = try lines.prefix(kept ?? lines.count).map {
                String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) + "\n"
            }.joined()
            try Data(text.utf8).write(to: url(folder))
        }
    }

    static func folder(_ root: URL, _ name: String) throws -> (URL, () -> Int64) {
        let logs = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let cache = root.appendingPathComponent(name + "-cache")
        return (logs, {
            let result = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cache).scanResult(now: now)
            precondition(result.issues.isEmpty, "\(result.issues)")
            let again = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cache).scanResult(now: now)
            precondition(again.ledger == result.ledger && again.bytesRead == 0, "Scanning again changes nothing")
            return result.ledger.total(since: "")
        })
    }

    static func copiedForkUsage(_ root: URL) throws {
        let ids = ["a", "b", "c"].map { "00000000-0000-7000-8000-00000000000" + $0 }
        var parent = Log(ids[0], at: 0)
        parent.count(1_000, at: 60); parent.count(5_000, at: 120)
        var child = parent.fork(ids[1], at: 200)
        child.record(500, at: 260); child.count(500, at: 260)
        var grandchild = child.fork(ids[2], at: 300)
        grandchild.count(70, at: 360)

        let (logs, total) = try folder(root, "forks")
        for log in [parent, child, grandchild] { try log.save(logs) }
        precondition(total() == 6_570, "Copied usage counts once in forks and nested forks")
        child.count(30, at: 400); child.record(30, at: 400)
        try child.save(logs)
        precondition(total() == 6_600, "A fork that grows adds only its new usage")

        let (partial, partialTotal) = try folder(root, "partial-copy")
        try parent.save(partial)
        for kept in 1...child.lines.count {
            try child.save(partial, lines: kept)
            precondition(partialTotal() >= 6_000)
        }
        precondition(partialTotal() == 6_530, "A copy read in parts is still recognized")

        let (gone, goneTotal) = try folder(root, "parent-gone")
        try parent.save(gone)
        precondition(goneTotal() == 6_000)
        try FileManager.default.removeItem(at: parent.url(gone))
        try child.save(gone)
        precondition(goneTotal() == 6_530, "Saved totals stand in for a deleted parent log")

        let (alone, aloneTotal) = try folder(root, "parent-unknown")
        try child.save(alone)
        precondition(aloneTotal() == 6_530, "A copy that was never counted is the only evidence and stays")

        let (similar, similarTotal) = try folder(root, "not-forks")
        try parent.save(similar)
        var empty = Log(ids[0], at: 0).fork(ids[1], at: 200)
        empty.count(1_000, at: 230); empty.count(500, at: 260)
        try empty.save(similar)
        var unrelated = Log(ids[2], at: 200)
        unrelated.count(1_000, at: 200); unrelated.count(5_000, at: 201)
        try unrelated.save(similar)
        precondition(similarTotal() == 13_500, "Sessions that only look like forks keep all their usage")

        // The parent answered between the fork's creation time and the time its first line was written.
        let (late, lateTotal) = try folder(root, "late-parent")
        var busy = Log(ids[0], at: 0)
        busy.count(1_000, at: 60); busy.count(5_000, at: 201)
        var written = busy.fork(ids[1], at: 200)
        written.lines[0]["timestamp"] = Log.stamp(202)
        try busy.save(late); try written.save(late)
        precondition(lateTotal() == 6_000, "Usage up to the time the copy was written is compared")

        // The copy starts at a count that only repeats the total before it.
        let (repeated, repeatedTotal) = try folder(root, "repeated-total")
        var pausing = Log(ids[0], at: 0)
        pausing.count(1_000, at: 60)
        pausing.total -= 1; pausing.count(1, at: 70)
        pausing.count(5_000, at: 120)
        var middle = pausing.fork(ids[1], at: 200)
        middle.lines.removeSubrange(1...2)
        try pausing.save(repeated); try middle.save(repeated)
        precondition(repeatedTotal() == 6_000, "A copy can start at a repeated total")

        // The parent answers again and forks after its own size was listed.
        let (growing, growingTotal) = try folder(root, "growing-parent")
        var listed = Log(ids[0], at: 0)
        listed.count(1_000, at: 60)
        try listed.save(growing)
        var grown = listed
        grown.count(5_000, at: 120); grown.count(300, at: 130)
        try grown.fork(ids[1], at: 200).save(growing)
        let scanner = LocalLogScanner(source: .codex, roots: [growing], cacheURL: root.appendingPathComponent("growing-parent-cache"))
        scanner.beforeReadingSnapshot = { try! grown.save(growing) }
        _ = scanner.scanResult(now: now)
        precondition(growingTotal() == 6_300, "Usage the parent added after it was listed is still compared")
    }

    static func usageBeforeRecords(_ root: URL) throws {
        let id = "00000000-0000-7000-8000-00000000000a"
        for countFirst in [false, true] {
            var log = Log(id, at: 0)
            log.count(3_000, at: 60); log.count(300, at: 120)
            if countFirst { log.count(40, at: 900); log.record(40, at: 900) } else { log.record(40, at: 900); log.count(40, at: 900) }
            log.record(7, at: 960); log.count(7, at: 960)
            let (logs, total) = try folder(root, "upgrade-\(countFirst)")
            for kept in 1...log.lines.count { try log.save(logs, lines: kept); _ = total() }
            precondition(total() == 3_347, "Usage from before the first record is kept and the boundary response counts once")
            let (whole, wholeTotal) = try folder(root, "upgrade-whole-\(countFirst)")
            try log.save(whole)
            precondition(wholeTotal() == 3_347)
        }
    }

    @MainActor static func main() throws {
        // Small hostile plists must fail before decoder recursion can exhaust the stack.
        let open = "<dict><key>accountingRawEvidence</key><array>", close = "</array></dict>"
        let xml = "<?xml version=\"1.0\"?><plist version=\"1.0\">" + String(repeating: open, count: 10_000) + "<dict/>" + String(repeating: close, count: 10_000) + "</plist>"
        precondition((try? ActivityCacheDecoder.decode(ActivityLedger.self, from: Data(xml.utf8))) == nil,
                     "Deep saved evidence is rejected before recursive typed decoding")
        let wideXML = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>accountingRawEvidence</key><array>" + String(repeating: "<dict/>", count: 100_000) + "</array></dict></plist>"
        precondition((try? ActivityCacheDecoder.decode(ActivityLedger.self, from: Data(wideXML.utf8))) == nil,
                     "Wide original arrays are bounded before decoding their elements")
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("codex-accounting-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for fallback in [false, true] {
            let base = root.appendingPathComponent(fallback ? "fallback" : "records")
            let logs = base.appendingPathComponent("logs")
            let cache = base.appendingPathComponent("cache")
            try manager.createDirectory(at: logs, withIntermediateDirectories: true)
            let file = logs.appendingPathComponent("session.jsonl")
            let header = "{\"type\":\"turn_context\",\"payload\":{\"model\":\"synthetic-model\",\"cwd\":\"/synthetic/project\"}}\n"
            try (header + line(fallback: fallback)).write(to: file, atomically: true, encoding: .utf8)
            let scanner = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cache)
            let first = scanner.scanResult(now: now)
            assertCounts(first.ledger)
            precondition(first.coverageEvidence?.intervals(bucketMinutes: 60).isEmpty == true)
            let savedURL = cache.appendingPathComponent("activity-codex.day-v1.plist")
            let saved = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: savedURL))
            precondition(saved.version == 9 && saved.files["session.jsonl"]!.contribution.counts(since: "").total == 1800)
            precondition(saved.files["session.jsonl"]!.contribution.tokenAccountingBasis == nil)
            let restart = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cache).scanResult(now: now)
            assertCounts(restart.ledger)
            precondition(restart.bytesRead == 0 && restart.ledger == first.ledger)
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line(fallback: fallback, total: 2600).utf8))
            if fallback { try handle.write(contentsOf: Data(line(fallback: true, total: 2600).utf8)) }
            try handle.close()
            assertCounts(scanner.scanResult(now: now).ledger, multiplier: 2)
            try manager.removeItem(at: file)
            let archived = scanner.scanResult(now: now)
            assertCounts(archived.ledger, multiplier: 2)
            assertCounts(LocalLogScanner(source: .codex, roots: [logs], cacheURL: cache).scanResult(now: now).ledger, multiplier: 2)
            let rows = ActivityStore.prepareRetainedDayRows([.init(source: "Synthetic device · Codex", ledger: archived.ledger)])
            precondition(rows.contains { $0.source.contains("original Codex") && !$0.models.isEmpty })
            precondition(rows.contains { $0.label.contains("UTC hour") && !$0.accountingDetails.isEmpty })
            precondition(rows.contains { $0.label == "Codex accounting detail" && !$0.totalKnown })
            try peers(first.ledger)
        }
        try copiedForkUsage(root)
        try usageBeforeRecords(root)
        let scanner = LocalLogScanner(source: .codex, roots: [], cacheURL: nil)
        for fallback in [false, true] {
            var state = LocalLogScanner.FileState(), seen = Set<UInt64>()
            precondition(scanner.process(Data(line(input: 899, fallback: fallback).utf8), into: &state, seen: &seen, now: now) == .malformed)
            precondition(state.contribution.isEmpty && state.lastTotal == nil)
            precondition(scanner.process(Data(line(input: 900, fallback: fallback).utf8), into: &state, seen: &seen, now: now) == .accepted)
            precondition(state.contribution.codexAccountingProjection().counts(since: "").input == 0)
        }
        var state = LocalLogScanner.FileState(), seen = Set<UInt64>()
        scanner.process(Data(line(fallback: true).utf8), into: &state, seen: &seen, now: now)
        scanner.process(Data(line().utf8), into: &state, seen: &seen, now: now)
        assertCounts(state.contribution.codexAccountingProjection())
        var impossible = ActivityLedger(); impossible.add(day: "retained", model: "synthetic", TokenCounts(input: 1, cacheWrite: 2))
        let unknown = impossible.codexAccountingProjection()
        precondition(unknown.tokenAccountingBasis == "codex-accounting-unknown" && unknown.days.isEmpty && unknown.accountingRawEvidence?.first == impossible)
        var mixedOwnership = ActivityLedger()
        mixedOwnership.add(now.addingTimeInterval(-60), model: "synthetic", TokenCounts(input: 100, requests: 1), now: now)
        let label = mixedOwnership.dayBuckets.values.first!.label
        mixedOwnership.add(day: label, model: "synthetic", TokenCounts(cacheWrite: 90, requests: 1))
        precondition(mixedOwnership.hasValidDayEvidence)
        let rejectedOwnership = mixedOwnership.codexAccountingProjection()
        precondition(rejectedOwnership.tokenAccountingBasis == "codex-accounting-unknown")
        precondition(rejectedOwnership.accountingRawEvidence?.first == mixedOwnership)
        // A projected ledger cannot be appended as though it were the frozen raw basis.
        let guarded = root.appendingPathComponent("mixed-basis")
        try manager.createDirectory(at: guarded, withIntermediateDirectories: true)
        let logfile = guarded.appendingPathComponent("session.jsonl")
        try line().write(to: logfile, atomically: true, encoding: .utf8)
        var mixed = LocalLogScanner.Cache()
        mixed.archive = state.contribution.codexAccountingProjection()
        let cacheFile = guarded.appendingPathComponent("activity-codex.day-v1.plist")
        let originalBytes = try PropertyListEncoder().encode(mixed)
        try originalBytes.write(to: cacheFile)
        let refused = LocalLogScanner(source: .codex, roots: [guarded], cacheURL: guarded).scanResult(now: now)
        precondition(refused.bytesRead == 0 && refused.ledger.tokenAccountingBasis == "codex-accounting-unknown")
        let afterRefusal = try Data(contentsOf: cacheFile)
        precondition(afterRefusal == originalBytes)
        var malformed = unknown.dayHistoryWire as! [String: Any]
        malformed.removeValue(forKey: "accountingDetailUnavailable")
        precondition(ActivityLedger.decodeDayHistory(malformed) == nil)
        var nested = state.contribution.codexAccountingProjection().dayHistoryWire as! [String: Any]
        nested["accountingRawEvidence"] = [nested]
        precondition(ActivityLedger.decodeDayHistory(nested) == nil)
        print("Codex accounting tests passed")
    }
    static func peers(_ ledger: ActivityLedger) throws {
        func document(_ history: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["schema":"ai-meter.snapshot/1", "generated_at":"2026-10-24T18:00:00Z",
                "device":["id":"synthetic-device", "name":"Synthetic device", "platform":"macos"],
                "activity":["day_history_version":1, "device_day_history":["codex":history],
                            "device_hours":["2026-10-24T17Z":["codex":1800]],
                            "device_fine":["2026-10-24T17:00Z":["codex":["synthetic-model":1800]]]]])
        }
        let data = try document(ledger.dayHistoryWire)
        precondition(data.count < 16_777_216)
        let peer = PeerDevice.parse(data, fetchedAt: now)!
        assertCounts(peer.ledgers[.codex]!)
        precondition(peer.id == "synthetic-device" && peer.accounts.isEmpty)
        let again = PeerDevice.parse(try document(peer.ledgers[.codex]!.dayHistoryWire), fetchedAt: now)!
        assertCounts(again.ledgers[.codex]!)
        let raw = ledger.accountingRawEvidence!.first!
        let archived = PeerActivityArchive(PeerDevice(id: "cached-peer", name: "Cached", platform: "windows", generatedAt: now, fetchedAt: now, ledgers: [.codex: raw])).peer
        precondition(archived.ledgers[.codex]?.tokenAccountingBasis == "codex-accounting-unknown")
        precondition(archived.ledgers[.codex]?.accountingRawEvidence?.first == raw)
        let old = PeerDevice.parse(try document(raw.dayHistoryWire), fetchedAt: now)!
        precondition(old.ledgers[.codex]?.tokenAccountingBasis == "codex-accounting-unknown")
        precondition(old.ledgers[.codex]?.days.isEmpty == true)
        var earlierLedger = ledger
        earlierLedger.accountingRawEvidence?[0].hours["2026-10-24T16"] = 1700
        let earlier = PeerDevice.parse(try document(earlierLedger.dayHistoryWire), fetchedAt: now)!
        let rolling = peer.retainingActivity(from: earlier)
        precondition(rolling.ledgers[.codex]?.accountingRawEvidence?.first?.hours["2026-10-24T16"] == 1700)
        precondition(rolling.ledgers[.codex]?.hours.isEmpty == true)
        let retained = peer.retainingActivity(from: old)
        assertCounts(retained.ledgers[.codex]!)
        precondition(retained.ledgers[.codex]?.hours.isEmpty == true)
    }
}
