import Foundation

/// Offline metadata-only recovery harness. --stage never writes its input cache or log roots.
@main enum HistoryRecoveryTests {
    static let now = ISO8601DateFormatter().date(from: "2026-09-29T18:00:00Z")!
    static let manager = FileManager.default

    @MainActor static func main() throws {
        if CommandLine.arguments.dropFirst().first == "--stage" { try stage(); return }
        let root = manager.temporaryDirectory.appendingPathComponent("ai-meter-recovery-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try legacyReplay(root)
        try malformedAndTail(root)
        try concurrentAppend(root)
        try deferredFutureUsage(root)
        try usageWrittenDuringScan(root)
        try cacheOverLimit(root)
        try correctRecordOvercount(root)
        try missingAndUnowned(root)
        try unrelatedIDLessHistory(root)
        try unreadableCache(root)
        try restoredCodex(root)
        try quarantinedCodexProgress(root)
        try migratedArchivedCursor(root)
        try deferredReplay(root)
        try archivedDayLabels(root)
        try archiveTransition(root)
        accountHistory()
        print("History recovery regression tests passed")
    }

    static func line(_ id: String, daysAgo: Double = 1, input: Int = 10) -> String {
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-daysAgo * 86_400))
        return "{\"type\":\"assistant\",\"timestamp\":\"\(stamp)\",\"message\":{\"id\":\"\(id)\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":\(input),\"output_tokens\":2}}}\n"
    }

    static func setup(_ root: URL, _ name: String) throws -> (URL, URL, LocalLogScanner) {
        let logs = root.appendingPathComponent(name + "-logs")
        let cache = root.appendingPathComponent(name + "-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        return (logs, cache, LocalLogScanner(source: .claude, roots: [logs], cacheURL: cache))
    }

    static func save(_ cache: LocalLogScanner.Cache, to directory: URL) throws {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(cache).write(to: directory.appendingPathComponent("activity-claude.day-v1.plist"))
    }
    static func load(_ directory: URL) throws -> LocalLogScanner.Cache {
        try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: directory.appendingPathComponent("activity-claude.day-v1.plist")))
    }
    static func write(_ contents: String, _ file: URL) throws { try contents.write(to: file, atomically: true, encoding: .utf8) }
    static func append(_ contents: String, _ file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(contents.utf8))
    }

    /// Legacy labels have no calendar/timezone provenance and cannot establish an expiry date.
    static func archivedDayLabels(_ root: URL) throws {
        for source in [LocalLogScanner.Source.claude, .codex] {
            let (logs, directory, _) = try setup(root, "archive-labels-\(source.rawValue)")
            let scanner = LocalLogScanner(source: source, roots: [logs], cacheURL: directory)
            let destination = directory.appendingPathComponent("activity-\(source.rawValue).day-v1.plist")
            var cache = LocalLogScanner.Cache()
            let labels = ["0001-01-01", "0037-09-29", "2020-02-29", "2025-01-01",
                          "2569-09-29", "not-a-date", "2026-09-29"]
            let counts = TokenCounts(input: 11, output: 7, cacheRead: 5, cacheWrite: 3, requests: 2, cents: 1.25)
            for label in labels {
                cache.archive.add(day: label, model: "synthetic-model", counts)
                cache.archive.projects[label] = ["Synthetic project": counts.total]
                cache.archive.dailyTotalsOnly[label] = counts.total + 9
            }
            cache.archive.add(day: "0002-01-01", model: "explicit-zero", TokenCounts())
            let old = now.addingTimeInterval(-500 * 86_400)
            let recent = now.addingTimeInterval(-3_600)
            for date in [old, recent] {
                cache.archive.hours[hourKey(date)] = 17
                cache.archive.hourModels[hourKey(date)] = ["synthetic-model": 17]
                cache.archive.hourProjects[hourKey(date)] = ["Synthetic project": 17]
                cache.archive.fine[fineKey(date)] = ["synthetic-model": 17]
                cache.archive.fineProjects[fineKey(date)] = ["Synthetic project": 17]
            }
            cache.seen = [stableHash("synthetic archived ID")]
            cache.archivedFiles = ["synthetic-deleted.jsonl"]
            var cursor = LocalLogScanner.FileState()
            cursor.offset = 123
            cursor.checkpoint = 456
            cursor.lastTotal = 789
            cursor.seen = cache.seen
            cache.archivedCursors = ["synthetic-deleted.jsonl": cursor]
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(cache).write(to: destination)
            let first = scanner.scanResult(now: now)
            let retained = first.ledger.accountingRawEvidence?.first ?? first.ledger
            let saved = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: destination))
            precondition(retained.days == cache.archive.days, "Raw daily labels and every count component survive expiry")
            precondition(retained.projects == cache.archive.projects && retained.dailyTotalsOnly == cache.archive.dailyTotalsOnly,
                         "Project and total-only evidence survives without rekeying or reinterpretation")
            precondition(saved.archive.days == cache.archive.days && saved.archive.projects == cache.archive.projects,
                         "Preservation must persist, not only appear in the current reading")
            precondition(saved.seen == cache.seen && saved.archivedFiles == cache.archivedFiles &&
                         saved.archivedCursors.map { Set($0.keys) } == cache.archivedCursors.map { Set($0.keys) } &&
                         saved.archivedCursors?["synthetic-deleted.jsonl"]?.offset == 123 &&
                         saved.archivedCursors?["synthetic-deleted.jsonl"]?.checkpoint == 456 &&
                         saved.archivedCursors?["synthetic-deleted.jsonl"]?.lastTotal == 789,
                         "Deduplication reservations, tombstones and archived cursors survive")
            precondition(retained.hours == [hourKey(recent): 17] &&
                         retained.hourModels == [hourKey(recent): ["synthetic-model": 17]] &&
                         retained.hourProjects == [hourKey(recent): ["Synthetic project": 17]] &&
                         retained.fine == [fineKey(recent): ["synthetic-model": 17]] &&
                         retained.fineProjects == [fineKey(recent): ["Synthetic project": 17]],
                         "Absolute UTC hour/minute retention remains bounded")
            let restart = LocalLogScanner(source: source, roots: [logs], cacheURL: directory).scanResult(now: now)
            precondition(restart.ledger == first.ledger && restart.bytesRead == 0,
                         "Restart conserves the archive without replaying transcripts")
            precondition(saved.version == 9 &&
                         first.coverageEvidence?.intervals(bucketMinutes: 1440).allSatisfy { $0.since >= now } == true,
                         "Preservation neither triggers a format replay nor certifies old idle days")
        }
    }

    static func archiveTransition(_ root: URL) throws {
        for source in [LocalLogScanner.Source.claude, .codex] {
            let (logs, directory, _) = try setup(root, "archive-transition-\(source.rawValue)")
            let scanner = LocalLogScanner(source: source, roots: [logs], cacheURL: directory)
            let file = logs.appendingPathComponent("session.jsonl")
            let originalLine = try (source == .claude ? line("synthetic-old", daysAgo: 500)
                : usageLine("records", seconds: -500 * 86_400, input: 10))
            try write(originalLine, file)
            let original = scanner.scanResult(now: now)
            precondition(original.ledger.total(since: "") == 12, "Old events in a recently modified transcript are recorded")
            try manager.removeItem(at: file)
            let archived = scanner.scanResult(now: now)
            precondition(archived.ledger == original.ledger, "Moving an owned contribution to the archive cannot shorten its history")
            let restart = LocalLogScanner(source: source, roots: [logs], cacheURL: directory)
            let later = restart.scanResult(now: now.addingTimeInterval(30 * 86_400))
            precondition(later.ledger == original.ledger && later.bytesRead == 0,
                         "Daily age advancement and restart preserve every contribution exactly once")
            let suffix = try (source == .claude ? line("synthetic-new", daysAgo: 1)
                : usageLine("records", seconds: -86_400, input: 10))
            try write(originalLine + suffix, file)
            let restored = restart.scanResult(now: now.addingTimeInterval(30 * 86_400))
            precondition(restored.ledger.total(since: "") == 24 &&
                         restored.ledger.days.filter { original.ledger.days[$0.key] != nil } == original.ledger.days,
                         "Restoring the archived prefix counts only its new suffix")
            precondition(restart.scanResult(now: now.addingTimeInterval(30 * 86_400)).bytesRead == 0,
                         "Restored unchanged transcripts remain incremental")
        }
    }

    static func legacyReplay(_ root: URL) throws {
        for version in [6, 7] {
            let (logs, cacheURL, scanner) = try setup(root, "legacy-\(version)")
            let file = logs.appendingPathComponent("a.jsonl")
            try write(line("retained", daysAgo: 25) + line("recent", daysAgo: 0.01), file)
            let expected = scanner.scan(now: now)
            var cache = try load(cacheURL)
            cache.version = version
            for key in cache.files.keys {
                cache.files[key]?.seen = nil
                cache.files[key]?.seenComplete = nil
                cache.files[key]?.ledger.hours = [:]
                cache.files[key]?.ledger.fine = [:]
            }
            cache.archive.add(now.addingTimeInterval(-100 * 86_400), model: "archived", TokenCounts(input: 77), now: now)
            let archivedID = stableHash("archived|")
            cache.seen.insert(archivedID)
            try save(cache, to: cacheURL)
            try write(line("archived", daysAgo: 100, input: 77), logs.appendingPathComponent("resumed.jsonl"))
            let recovered = scanner.scanResult(now: now)
            precondition(recovered.coverage == nil, "Fully recoverable retained history should complete: \(recovered.coverage ?? "")")
            precondition(recovered.ledger.hours == expected.hours && recovered.ledger.fine == expected.fine, "Replay restores exact UTC buckets")
            precondition(recovered.ledger.total(since: "") == expected.total(since: "") + 77, "Deleted archive and global dedup survive")
            let restarted = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cacheURL).scanResult(now: now)
            precondition(restarted.ledger == recovered.ledger && restarted.bytesRead == 0, "Restart is idempotent and incremental")
            // A different file replacement must not erase the legacy contribution.
            try write(line("other", daysAgo: 2), logs.appendingPathComponent("resumed.jsonl"))
            precondition(scanner.scan(now: now).total(since: "") == recovered.ledger.total(since: "") + 12)
        }
    }

    static func malformedAndTail(_ root: URL) throws {
        let (logs, cacheURL, scanner) = try setup(root, "malformed")
        let file = logs.appendingPathComponent("a.jsonl")
        let prefix = line("first") + "{\"usage\":broken}\n" + line("second")
        try write(prefix, file)
        let recovered = scanner.scanResult(now: now)
        precondition(recovered.ledger.total(since: "") == 24 && recovered.coverage?.contains("1 usage log line") == true)
        let restarted = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cacheURL).scanResult(now: now)
        precondition(restarted.ledger == recovered.ledger && restarted.bytesRead == 0 && restarted.coverage != nil)
        let third = line("third")
        let boundary = third.index(third.startIndex, offsetBy: third.count / 2)
        try append(String(third[..<boundary]), file)
        precondition(scanner.scan(now: now).total(since: "") == 24)
        try append(String(third[boundary...]), file)
        precondition(scanner.scan(now: now).total(since: "") == 36, "Incomplete tail is retried once complete")
        let (largeLogs, _, largeScanner) = try setup(root, "oversized")
        let large = largeLogs.appendingPathComponent("a.jsonl")
        try write(line("before") + String(repeating: "x", count: 9 * 1_024 * 1_024) + "\n" + line("after"), large)
        let ignored = largeScanner.scanResult(now: now)
        precondition(ignored.ledger.total(since: "") == 24 && ignored.coverage == nil, "Oversized unrelated line does not stall later usage")
        try append("\"usage\":" + String(repeating: "x", count: 9 * 1_024 * 1_024) + "\n" + line("last"), large)
        let missing = largeScanner.scanResult(now: now)
        precondition(missing.ledger.total(since: "") == 36 && missing.coverage != nil, "Oversized usage line advances with an unresolved gap")
    }

    static func concurrentAppend(_ root: URL) throws {
        let (logs, cacheURL, scanner) = try setup(root, "append")
        let file = logs.appendingPathComponent("a.jsonl")
        try write(line("old"), file)
        _ = scanner.scan(now: now)
        var cache = try load(cacheURL); cache.version = 7
        try save(cache, to: cacheURL)
        scanner.beforeReadingSnapshot = { try! append(line("appended"), file) }
        precondition(scanner.scan(now: now).total(since: "") == 12, "Snapshot bound excludes concurrent append")
        scanner.beforeReadingSnapshot = nil
        precondition(scanner.scan(now: now).total(since: "") == 24, "Next scan consumes append exactly once")
        precondition(scanner.scanResult(now: now).bytesRead == 0)
        let saved = try Data(contentsOf: cacheURL.appendingPathComponent("activity-claude.day-v1.plist"))
        scanner.beforeReadingSnapshot = { try! write(line("replacement"), file) }
        let raced = scanner.scanResult(now: now)
        precondition(raced.ledger.total(since: "") == 24 && raced.coverage != nil, "Racing replacement retains prior contribution")
        let unchanged = try Data(contentsOf: cacheURL.appendingPathComponent("activity-claude.day-v1.plist"))
        precondition(saved == unchanged, "Failed transaction cannot replace saved cache")
        scanner.beforeReadingSnapshot = nil
        precondition(scanner.scan(now: now).total(since: "") == 12, "Next scan retries the stable replacement")
    }

    static func usageLine(_ format: String, seconds: Double, input: Int) throws -> String {
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(seconds))
        let usage = ["input_tokens": input, "output_tokens": 2]
        var object: [String: Any] = ["timestamp": stamp]
        switch format {
        case "claude":
            object["type"] = "assistant"
            object["message"] = ["id": "event-\(input)", "model": "test-model", "usage": usage]
        case "records":
            object["type"] = "token_usage_record"
            object["payload"] = ["usage": usage]
        default:
            object["type"] = "event_msg"
            object["payload"] = ["type": "token_count", "info": ["last_token_usage": usage, "total_token_usage": ["total_tokens": input]]]
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self) + "\n"
    }

    /// A line stamped just after the scan began is ordinary usage, with its hourly and 5-minute detail.
    static func usageWrittenDuringScan(_ root: URL) throws {
        for format in ["claude", "records", "fallback"] {
            let (logs, cacheURL, _) = try setup(root, "during-\(format)")
            let scanner = LocalLogScanner(source: format == "claude" ? .claude : .codex, roots: [logs], cacheURL: cacheURL)
            let file = logs.appendingPathComponent("a.jsonl")
            try write(try usageLine(format, seconds: -60, input: 10) + usageLine(format, seconds: 2, input: 20), file)
            let during = scanner.scanResult(now: now)
            precondition(during.ledger.total(since: "") == 34 && during.coverage == nil && during.coverageEvidence?.status == "complete",
                         "A line written during the scan is counted and leaves coverage complete")
            precondition(during.ledger.hours.values.reduce(0, +) == 34)
            precondition(during.ledger.fine.values.reduce(Int64(0)) { $0 + $1.values.reduce(0, +) } == 34)
            let next = scanner.scanResult(now: now.addingTimeInterval(300))
            precondition(next.ledger == during.ledger && next.coverage == nil && next.bytesRead == 0)
        }
    }

    static func cacheOverLimit(_ root: URL) throws {
        let (logs, cacheURL, _) = try setup(root, "over-limit")
        let scanner = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cacheURL)
        let cacheFile = cacheURL.appendingPathComponent("activity-claude.day-v1.plist")
        let note = cacheURL.appendingPathComponent("activity-claude.day-v1.unsaved.json")
        defer { LocalLogScanner.maxSavedBytesForTests = nil }
        func add(_ input: Int) throws { try write(try usageLine("claude", seconds: -60, input: input), logs.appendingPathComponent("\(input).jsonl")) }
        func scan(_ minutes: Double) -> LocalLogScanner.ScanResult { scanner.scanResult(now: now.addingTimeInterval(minutes * 60)) }
        try add(10)
        precondition(scan(0).coverage == nil)
        let durable = try Data(contentsOf: cacheFile)

        LocalLogScanner.maxSavedBytesForTests = 10
        try add(20)
        let failed = scan(5)
        precondition(failed.ledger.total(since: "") == 34 && failed.bytesRead > 0 && failed.coverageEvidence?.status == "partial")
        for minutes in [10.0, 15] {
            let held = scan(minutes)
            precondition(held.ledger.total(since: "") == 34 && held.bytesRead == 0 && held.coverageEvidence?.status == "partial",
                         "Logs are not read again while the cache is too large")
        }
        try add(30)
        try manager.removeItem(at: logs.appendingPathComponent("20.jsonl"))
        precondition(scan(20).ledger.total(since: "") == 66, "New usage is read and a deleted log stays counted")
        let untouched = try Data(contentsOf: cacheFile)
        precondition(untouched == durable && manager.fileExists(atPath: note.path))

        LocalLogScanner.maxSavedBytesForTests = nil
        precondition(scan(25).coverage != nil, "The save waits for its time")
        let saved = scan(70)
        precondition(saved.ledger.total(since: "") == 66 && saved.coverage == nil && !manager.fileExists(atPath: note.path))

        // Stopping while the cache is held loses a message whose log is gone by the next start.
        LocalLogScanner.maxSavedBytesForTests = 10
        try add(40)
        precondition(scan(75).ledger.total(since: "") == 108)
        LocalLogScanner.forgetHeldCacheForTests(cacheFile)
        LocalLogScanner.maxSavedBytesForTests = nil
        try manager.removeItem(at: logs.appendingPathComponent("40.jsonl"))
        for minutes in [80.0, 85] {
            let lost = scan(minutes)
            precondition(lost.ledger.total(since: "") == 66 && lost.coverage?.hasPrefix("1 usage message(s) could not be saved") == true)
        }
    }

    static func deferredFutureUsage(_ root: URL) throws {
        for format in ["claude", "records", "fallback"] {
            let (logs, cacheURL, _) = try setup(root, "future-\(format)")
            let source: LocalLogScanner.Source = format == "claude" ? .claude : .codex
            let scanner = LocalLogScanner(source: source, roots: [logs], cacheURL: cacheURL)
            let file = logs.appendingPathComponent("a.jsonl")
            let cacheFile = cacheURL.appendingPathComponent("activity-\(source.rawValue).day-v1.plist")
            func saved() throws -> LocalLogScanner.Cache {
                try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
            }
            let prefix = try usageLine(format, seconds: -60, input: 10)
            let future = try usageLine(format, seconds: 360, input: 20)
            let behindFuture = try usageLine(format, seconds: -30, input: 25)
            try write(prefix, file)
            scanner.beforeReadingSnapshot = { try! append(future + behindFuture, file) }
            precondition(scanner.scan(now: now).total(since: "") == 12, "Concurrent append stays outside the snapshot")
            scanner.beforeReadingSnapshot = nil
            let before = try saved()
            let deferred = scanner.scanResult(now: now)
            let after = try saved()
            let old = before.files.values.first!, held = after.files.values.first!
            precondition(deferred.ledger.total(since: "") == 12 && deferred.coverage?.contains("retry pending") == true)
            precondition(deferred.coverageEvidence?.status == "partial")
            precondition(old.offset == held.offset && old.checkpoint == held.checkpoint && old.lastTotal == held.lastTotal)
            precondition(old.seen == held.seen && before.seen == after.seen && old.usesRecords == held.usesRecords)
            precondition(held.skippedUsageLines == nil, "A valid future record is deferred, never marked permanently skipped")
            let restarted = LocalLogScanner(source: source, roots: [logs], cacheURL: cacheURL)
            let stillDeferred = restarted.scanResult(now: now)
            precondition(stillDeferred.ledger == deferred.ledger && stillDeferred.coverage != nil)
            let fresh = restarted.scanResult(now: now.addingTimeInterval(60))
            precondition(fresh.ledger.total(since: "") == 61 && fresh.coverage == nil, "Fresh scan accepts the deferred record and its following usage exactly once and clears the transient gap")
            precondition(restarted.scanResult(now: now.addingTimeInterval(60)).bytesRead == 0)
            let malformed = try usageLine(format, seconds: 3_600, input: -1)
            let later = try usageLine(format, seconds: 40, input: 30)
            try append(malformed + later, file)
            let advanced = restarted.scanResult(now: now.addingTimeInterval(60))
            precondition(advanced.ledger.total(since: "") == 93 && advanced.coverage?.contains("1 usage log line") == true,
                         "Malformed complete usage advances even with a future timestamp")
            precondition(restarted.scanResult(now: now.addingTimeInterval(60)).bytesRead == 0)
        }
    }

    static func correctRecordOvercount(_ root: URL) throws {
        let (logs, cacheURL, _) = try setup(root, "record-overcount")
        let scanner = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cacheURL)
        let file = logs.appendingPathComponent("a.jsonl")
        let record = try usageLine("records", seconds: -86_400, input: 10)
        let fallback = try usageLine("fallback", seconds: -86_400, input: 10)
        try write(record + fallback, file)
        precondition(scanner.scan(now: now).total(since: "") == 12)
        let cacheFile = cacheURL.appendingPathComponent("activity-codex.day-v1.plist")
        var cache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
        cache.version = 7
        cache.files["a.jsonl"]?.ledger.add(now.addingTimeInterval(-86_400), model: "unknown", TokenCounts(input: 10, output: 2, requests: 1), now: now)
        cache.archive.add(now.addingTimeInterval(-86_400), model: "archived", TokenCounts(input: 77), now: now)
        try PropertyListEncoder().encode(cache).write(to: cacheFile)
        let corrected = scanner.scanResult(now: now)
        precondition(corrected.ledger.total(since: "") == 89 && corrected.coverage == nil,
                     "Replay may correct an inflated per-record cache downward while preserving archived history")
        let repaired = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
        precondition(repaired.files["a.jsonl"]?.ledger.days == repaired.files["a.jsonl"]?.fallback.days)
        precondition(scanner.scanResult(now: now).bytesRead == 0)
    }

    static func missingAndUnowned(_ root: URL) throws {
        let (logs, cacheURL, scanner) = try setup(root, "unowned")
        let file = logs.appendingPathComponent("a.jsonl")
        try write(line("old"), file)
        let original = scanner.scan(now: now)
        var cache = try load(cacheURL); cache.version = 7
        for key in cache.files.keys { cache.files[key]?.seen = nil; cache.files[key]?.seenComplete = nil }
        try save(cache, to: cacheURL)
        try write(line("new"), file)
        let frozen = scanner.scanResult(now: now)
        precondition(frozen.ledger.total(since: "") == 24 && frozen.coverage != nil, "Unreconciled legacy contributions and IDs remain preserved: \(frozen.ledger.total(since: "")) / \(frozen.coverage ?? "none")")
        precondition(scanner.scan(now: now) == frozen.ledger)
        let away = root.appendingPathComponent("away")
        try manager.moveItem(at: logs, to: away)
        let missing = scanner.scanResult(now: now)
        precondition(missing.ledger.total(since: "") >= original.total(since: "") && missing.coverage != nil)
        try manager.moveItem(at: away, to: logs)
        precondition(scanner.scan(now: now) == frozen.ledger, "Missing root return does not duplicate history")
    }

    static func unrelatedIDLessHistory(_ root: URL) throws {
        let (logs, cacheURL, scanner) = try setup(root, "unrelated-idless")
        let legacy = logs.appendingPathComponent("a.jsonl")
        let owned = logs.appendingPathComponent("b.jsonl")
        try write(line("legacy-old"), legacy)
        let unidentified = line("remove", input: 20).replacingOccurrences(of: "\"id\":\"remove\",", with: "")
        try write(unidentified, owned)
        precondition(scanner.scan(now: now).total(since: "") == 34)
        var cache = try load(cacheURL); cache.version = 7
        for key in cache.files.keys where key.hasSuffix("/a.jsonl") {
            cache.files[key]?.seen = nil
            cache.files[key]?.seenComplete = nil
        }
        try save(cache, to: cacheURL)
        try write(line("legacy-new"), legacy)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-20)], ofItemAtPath: legacy.path)
        try manager.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: owned.path)
        let recovered = scanner.scanResult(now: now)
        precondition(recovered.ledger.total(since: "") == 46, "Unresolved A cannot erase fully owned B without message IDs")
        precondition(scanner.scan(now: now) == recovered.ledger)
        // The global historical issue remains, but another ordinary replay must retain B too.
        try write(line("legacy-next"), legacy)
        precondition(scanner.scan(now: now).total(since: "") == 46)
    }

    static func unreadableCache(_ root: URL) throws {
        let (logs, cacheURL, scanner) = try setup(root, "damaged")
        try write(line("kept"), logs.appendingPathComponent("a.jsonl"))
        try manager.createDirectory(at: cacheURL, withIntermediateDirectories: true)
        let damaged = Data("unreadable".utf8)
        let original = cacheURL.appendingPathComponent("activity-claude.day-v1.plist")
        try damaged.write(to: original)
        let first = scanner.scanResult(now: now)
        let next = scanner.scanResult(now: now)
        precondition(first.ledger == next.ledger && next.bytesRead == 0 && next.coverage != nil)
        let preserved = try Data(contentsOf: original)
        precondition(preserved == damaged, "Unreadable original remains intact")
    }

    static func restoredCodex(_ root: URL) throws {
        let logs = root.appendingPathComponent("codex-restored")
        let cacheURL = root.appendingPathComponent("codex-restored-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent("session.jsonl")
        let record = "{\"type\":\"token_usage_record\",\"timestamp\":\"2026-09-29T12:00:00Z\",\"payload\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n"
        try write(record, file)
        let scanner = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cacheURL)
        precondition(scanner.scan(now: now).total(since: "") == 12)
        try manager.removeItem(at: file)
        precondition(scanner.scan(now: now).total(since: "") == 12)
        try write(record + record, file)
        precondition(scanner.scan(now: now).total(since: "") == 24, "Restored archived transcript resumes from the archived cursor")
        precondition(scanner.scanResult(now: now).bytesRead == 0)
        try write(record + record, file)
        precondition(scanner.scan(now: now).total(since: "") == 24, "Rewriting restored A+B never counts archived A twice")
        let restarted = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cacheURL)
        try write(record + record, file)
        precondition(restarted.scan(now: now).total(since: "") == 24, "Archived prefix provenance survives restart")
        try write("", file)
        let truncated = scanner.scanResult(now: now)
        precondition(truncated.ledger.total(since: "") == 24 && truncated.coverage != nil, "Unmatched archived prefix preserves the previous suffix too")
        try write(record + record, file)
        precondition(scanner.scan(now: now).total(since: "") == 24)
        let cacheFile = cacheURL.appendingPathComponent("activity-codex.day-v1.plist")
        var pending = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
        for key in pending.files.keys { pending.files[key]?.requiresReplay = true }
        try PropertyListEncoder().encode(pending).write(to: cacheFile)
        try write("{}\n", file)
        let failedReplay = scanner.scanResult(now: now)
        precondition(failedReplay.ledger.total(since: "") == 24 && failedReplay.coverage != nil, "Forced replay cannot erase the active suffix when its archived prefix differs")
        let afterFailure = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
        precondition(afterFailure.files["session.jsonl"]?.contribution == pending.files["session.jsonl"]?.contribution,
                     "Quarantined prefix mismatch preserves the previous suffix contribution")
        try write(record + record, file)
        precondition(scanner.scan(now: now).total(since: "") == 24)
        try append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":null}}\n", file)
        precondition(scanner.scanResult(now: now).coverage == nil, "Quota-only heartbeat is not a missing usage record")
        try append("{\"type\":\"event_msg\",\"timestamp\":\"2026-09-29T12:00:00Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":10}}}}\n", file)
        precondition(scanner.scanResult(now: now).coverage != nil, "Missing cumulative identity remains an explicit unresolved record")
        precondition(scanner.scan(now: now).total(since: "") == 24, "Unresolved fallback does not fabricate duplicate usage")
    }

    static func quarantinedCodexProgress(_ root: URL) throws {
        let logs = root.appendingPathComponent("codex-quarantine")
        let cacheURL = root.appendingPathComponent("codex-quarantine-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        let first = logs.appendingPathComponent("a.jsonl")
        let second = logs.appendingPathComponent("b.jsonl")
        let record = "{\"type\":\"token_usage_record\",\"timestamp\":\"2026-09-29T12:00:00Z\",\"payload\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n"
        let scanner = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cacheURL)
        try write(record, first)
        _ = scanner.scan(now: now)
        try manager.removeItem(at: first)
        _ = scanner.scan(now: now)
        try write(record + record, first)
        precondition(scanner.scan(now: now).total(since: "") == 24)
        let cacheFile = cacheURL.appendingPathComponent("activity-codex.day-v1.plist")
        var cache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
        cache.files["a.jsonl"]?.requiresReplay = true
        try PropertyListEncoder().encode(cache).write(to: cacheFile)
        try write("{}\n", first)
        try write(record, second)
        let partial = scanner.scanResult(now: now)
        precondition(partial.ledger.total(since: "") == 36 && partial.coverage != nil, "Quarantined A cannot block new usage in B")
        try append(record, second)
        let next = scanner.scanResult(now: now)
        precondition(next.ledger.total(since: "") == 48 && next.bytesRead == Int64(record.utf8.count),
                     "A's pending replay cannot force repeated full replays or suppress B's append")
        let restarted = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cacheURL)
        try append(record, second)
        precondition(restarted.scan(now: now).total(since: "") == 60, "Independent progress survives a restart while A remains quarantined")
        precondition(restarted.scanResult(now: now).bytesRead == 0)
    }

    static func migratedArchivedCursor(_ root: URL) throws {
        let logs = root.appendingPathComponent("codex-migrated-archive")
        let cacheURL = root.appendingPathComponent("codex-migrated-archive-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent("a.jsonl")
        let record = "{\"type\":\"token_usage_record\",\"timestamp\":\"2026-09-29T12:00:00Z\",\"payload\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n"
        let scanner = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cacheURL)
        try write(record, file)
        _ = scanner.scan(now: now)
        try manager.removeItem(at: file)
        let cacheFile = cacheURL.appendingPathComponent("activity-codex.day-v1.plist")
        var cache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheFile))
        cache.version = 7
        try PropertyListEncoder().encode(cache).write(to: cacheFile)
        precondition(scanner.scan(now: now).total(since: "") == 12)
        try write(record + record, file)
        precondition(scanner.scan(now: now).total(since: "") == 24)
        precondition(scanner.scanResult(now: now).bytesRead == 0, "A migrated deleted file must not retain a replay flag in its archived cursor")
        let restarted = LocalLogScanner(source: .codex, roots: [logs], cacheURL: cacheURL)
        precondition(restarted.scanResult(now: now).bytesRead == 0, "Restored migrated cursor remains incremental after restart")
    }

    static func deferredReplay(_ root: URL) throws {
        let (logs, cacheURL, scanner) = try setup(root, "deferred")
        try write(line("deferred", daysAgo: 25), logs.appendingPathComponent("a.jsonl"))
        let original = scanner.scan(now: now)
        var cache = try load(cacheURL); cache.version = 6
        for key in cache.files.keys { cache.files[key]?.seenComplete = nil; cache.files[key]?.seen = nil }
        try save(cache, to: cacheURL)
        let away = root.appendingPathComponent("deferred-away")
        try manager.moveItem(at: logs, to: away)
        precondition(scanner.scanResult(now: now).coverage != nil)
        try manager.moveItem(at: away, to: logs)
        let restored = scanner.scanResult(now: now)
        precondition(restored.ledger.hours == original.hours && restored.coverage == nil, "Returning root replays deferred legacy time detail")
        precondition(restored.coverageEvidence?.hourly?.since == now, "Historical events do not backdate completed scan evidence")
        let regular = scanner.scanResult(now: now.addingTimeInterval(300))
        precondition(regular.coverageEvidence?.hourly?.since == now, "Regular completed scans extend observed coverage")
        let returned = scanner.scanResult(now: now.addingTimeInterval(1_201))
        precondition(returned.coverageEvidence?.hourly?.since == now.addingTimeInterval(1_201), "Dormant app gaps do not become complete historical intervals")
    }

    @MainActor static func accountHistory() {
        let name = "history-recovery-\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: name)!
        defer { prefs.removePersistentDomain(forName: name) }
        let cache = AccountCache(preferences: prefs)
        var first = CodexTokenUsage(); first.daily = ["2026-01-01": 10, "2026-01-02": 20, "2026-01-03": 30]
        cache.recordTokenUsage(first, account: "test@example.com", at: now)
        var next = CodexTokenUsage(); next.daily = ["2026-01-02": 5, "2026-01-03": 0, "2026-01-04": 40]
        cache.recordTokenUsage(next, account: "test@example.com", at: now)
        let corrected: [DayKey: Int64] = ["2026-01-01": 10, "2026-01-02": 5, "2026-01-03": 0, "2026-01-04": 40]
        precondition(cache.accounts.first?.tokenUsage?.daily == corrected)
        cache.mergePeerTokenUsage(first, account: "test@example.com", at: now.addingTimeInterval(-60))
        precondition(cache.accounts.first?.tokenUsage?.daily == corrected, "Stale peer history cannot undo local downward corrections")
        let restarted = AccountCache(preferences: prefs)
        restarted.mergePeerTokenUsage(first, account: "test@example.com", at: now.addingTimeInterval(300))
        precondition(restarted.accounts.first?.tokenUsage?.daily == corrected, "Fresh quota timestamps cannot make stale peer history authoritative")
        var peerOnly = CodexTokenUsage(); peerOnly.daily = ["2025-12-31": 100]
        restarted.mergePeerTokenUsage(peerOnly, account: "test@example.com", at: now)
        precondition(restarted.accounts.first?.tokenUsage?.daily["2025-12-31"] == 100)
        precondition(restarted.accounts.first?.tokenUsage?.localDailyReadAt?["2025-12-31"] == nil, "Peer fills are never stamped as local reads")
        peerOnly.daily["2025-12-31"] = 50
        restarted.recordTokenUsage(peerOnly, account: "test@example.com", at: now)
        precondition(restarted.accounts.first?.tokenUsage?.daily["2025-12-31"] == 50)
        restarted.recordTokenUsage(first, account: "test@example.com", at: now.addingTimeInterval(-60))
        precondition(restarted.accounts.first?.tokenUsage?.daily["2026-01-02"] == 5, "Delayed local responses also preserve newer corrections")
    }

    struct LogMetadata: Equatable {
        let size: Int64
        let modified: Date
        let identity: UInt64?
    }

    /// Verification observes only filesystem metadata. A live source changing between passes
    /// cannot establish replay idempotence, even if its aggregate usage happens to be identical.
    static func logMetadata(_ roots: [URL]) -> [String: LogMetadata]? {
        var result: [String: LogMetadata] = [:]
        var failed = false
        for root in roots {
            guard manager.fileExists(atPath: root.path),
                  let files = manager.enumerator(at: root, includingPropertiesForKeys: nil,
                      options: [.skipsHiddenFiles], errorHandler: { _, _ in failed = true; return false }) else { return nil }
            for case let file as URL in files where file.pathExtension == "jsonl" {
                guard let attributes = try? manager.attributesOfItem(atPath: file.path) else { return nil }
                guard attributes[.type] as? FileAttributeType == .typeRegular else { continue }
                guard let size = attributes[.size] as? NSNumber,
                      let modified = attributes[.modificationDate] as? Date else { return nil }
                result[file.path] = LogMetadata(size: size.int64Value, modified: modified,
                    identity: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
            }
        }
        return failed ? nil : result
    }

    static func unchanged(_ first: [String: LogMetadata]?, _ second: [String: LogMetadata]?,
                          _ third: [String: LogMetadata]?) -> Bool {
        guard let first, let second, let third else { return false }
        return first == second && second == third
    }

    static func stage() throws {
        let args = Array(CommandLine.arguments.dropFirst(2))
        guard args.count >= 4, let source = LocalLogScanner.Source(rawValue: args[0]) else {
            throw NSError(domain: "HistoryRecovery", code: 1, userInfo: [NSLocalizedDescriptionKey: "Usage: --stage claude|codex INPUT_CACHE_FILE NEW_OUTPUT_DIRECTORY READ_ONLY_LOG_ROOT..."])
        }
        let input = URL(fileURLWithPath: args[1]).standardizedFileURL.resolvingSymlinksInPath()
        let output = URL(fileURLWithPath: args[2]).standardizedFileURL.resolvingSymlinksInPath()
        let roots = args.dropFirst(3).map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath() }
        guard !manager.fileExists(atPath: output.path), !roots.contains(where: { output.path.hasPrefix($0.path + "/") }) else {
            throw NSError(domain: "HistoryRecovery", code: 2, userInfo: [NSLocalizedDescriptionKey: "Output must be a new directory outside all input log roots"])
        }
        try manager.createDirectory(at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = output.appendingPathComponent("activity-\(source.rawValue).day-v1.plist")
        let inputBytes = try Data(contentsOf: input)
        let original = try? PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: inputBytes)
        var baseline = original?.archive ?? ActivityLedger()
        for state in original?.files.values ?? Dictionary<String, LocalLogScanner.FileState>().values { baseline.merge(state.contribution) }
        try manager.copyItem(at: input, to: destination)
        let scanner = LocalLogScanner(source: source, roots: roots, cacheURL: output)
        let before = logMetadata(roots)
        let result = scanner.scanResult()
        let afterFirst = logMetadata(roots)
        let repeated = scanner.scanResult()
        let afterRepeat = logMetadata(roots)
        let final = scanner.scanResult()
        let afterFinal = logMetadata(roots)
        let repeatStable = unchanged(before, afterFirst, afterRepeat)
        let finalStable = unchanged(afterFirst, afterRepeat, afterFinal)
        let repeatVerified = repeatStable && result.ledger == repeated.ledger
        let finalVerified = finalStable && repeated.ledger == final.ledger
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let fingerprint = stableHash(String(decoding: try encoder.encode(final.ledger), as: UTF8.self))
        let summary: [String: Any] = ["source": source.rawValue, "total_tokens": final.ledger.total(since: ""),
            "cached_tokens_before": baseline.total(since: ""), "cached_days_before": baseline.dailyTotals.count,
            "replay_source_version": original?.version ?? -1,
            "input_cache_unchanged": (try Data(contentsOf: input)) == inputBytes,
            "cached_days_with_lower_totals": baseline.dailyTotals.filter { day, tokens in (final.ledger.dailyTotals[day] ?? 0) < tokens }.count,
            "days": final.ledger.dailyTotals.count, "hours": final.ledger.hours.count, "fine_buckets": final.ledger.fine.count,
            "ledger_fingerprint": String(fingerprint, radix: 16), "usage_bytes_read": result.bytesRead,
            "repeat_usage_bytes_read": repeated.bytesRead, "third_usage_bytes_read": final.bytesRead,
            "repeat_ledger_identical": result.ledger == repeated.ledger, "third_ledger_identical": repeated.ledger == final.ledger,
            "repeat_input_metadata_unchanged": repeatStable, "third_input_metadata_unchanged": finalStable,
            "repeat_identical": repeatVerified, "third_identical": finalVerified,
            "stable_snapshot_noop_verified": finalVerified && final.bytesRead == 0,
            "coverage_issues": final.issues]
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("recovery-report.json"), options: .atomic)
        print(String(decoding: data, as: UTF8.self))
    }
}
