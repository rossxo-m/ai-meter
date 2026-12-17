import Foundation

@main
enum IntervalCoverageTests {
    static let now = ISO8601DateFormatter().date(from: "2026-09-29T16:00:00Z")!
    static var failures = 0
    static let manager = FileManager.default

    static func check(_ value: Bool, _ reason: String) {
        if !value { print("FAIL: \(reason)"); failures += 1 }
    }

    @MainActor static func main() throws {
        let root = manager.temporaryDirectory.appendingPathComponent("interval-coverage-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try historicalWarnings(root)
        #if !LEGACY_COVERAGE_PROOF
        try badLineAndMissingRoot(root)
        try resolutionLossDuringScan(root)
        try resolutionAndScope()
        try wireAndLegacyCompatibility()
        #endif
        if failures > 0 { exit(1) }
        print("Interval coverage tests passed: historical warnings, verified scan checkpoints, independent resolution holes, retained gaps and source intersections")
    }

    static func setup(_ root: URL, _ name: String) throws -> (URL, URL, LocalLogScanner) {
        let logs = root.appendingPathComponent(name), caches = root.appendingPathComponent(name + "-cache")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        return (logs, caches, LocalLogScanner(source: .codex, roots: [logs], cacheURL: caches))
    }

    static func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }
    static func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    static func record(_ date: Date, tokens: Int = 12) -> String {
        "{\"type\":\"token_usage_record\",\"timestamp\":\"\(ISO8601DateFormatter().string(from: date))\",\"payload\":{\"usage\":{\"input_tokens\":\(tokens)}}}\n"
    }

    // Uses only the old public API so this exact regression can run against d1a024a.
    static func historicalWarnings(_ root: URL) throws {
        let (logs, caches, scanner) = try setup(root, "historical")
        let file = logs.appendingPathComponent("a.jsonl")
        try write(record(now.addingTimeInterval(-60)) + "{\"type\":\"token_usage_record\",\"payload\":{}}\n", to: file)
        let first = scanner.scanResult(now: now)
        let cacheURL = caches.appendingPathComponent("activity-codex.day-v1.plist")
        var cache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheURL))
        let oldDay = dayKey(now.addingTimeInterval(-20 * 86400))
        cache.archive.add(day: oldDay, model: "historical", TokenCounts(input: 77))
        cache.unresolvedHistory = true
        try PropertyListEncoder().encode(cache).write(to: cacheURL)
        let fresh = scanner.scanResult(now: now.addingTimeInterval(300))
        check(first.coverage != nil && fresh.coverage != nil, "historical warnings remain visible")
        check(fresh.ledger.total(since: "") == 89, "retain original daily-only history and observed tokens")
        for minutes in [1440, 60, 5] {
            check(fresh.coverageEvidence?.interval(bucketMinutes: minutes)?.contains(since: now, through: now.addingTimeInterval(300)) == true,
                  "old skipped records and old hourly deficits must not erase a later clean \(minutes)-minute scan interval")
        }
        check(fresh.coverageEvidence?.interval(bucketMinutes: 60)?.contains(since: now.addingTimeInterval(-86400), through: now) != true,
              "equal recent totals do not manufacture pre-checkpoint coverage")
    }

    #if !LEGACY_COVERAGE_PROOF
    static func badLineAndMissingRoot(_ root: URL) throws {
        let (logs, caches, scanner) = try setup(root, "new-bad-line")
        let file = logs.appendingPathComponent("a.jsonl")
        try write(record(now.addingTimeInterval(-30)), to: file)
        _ = scanner.scanResult(now: now)
        let clean = scanner.scanResult(now: now.addingTimeInterval(300))
        let firstRun = ActivityCoverageInterval(since: now, through: now.addingTimeInterval(300))
        check(clean.coverageEvidence?.intervals(bucketMinutes: 5) == [firstRun], "clean repeated scans extend a verified run")
        try append("{\"type\":\"token_usage_record\",\"payload\":{}}\n", to: file)
        let broken = scanner.scanResult(now: now.addingTimeInterval(600))
        check(broken.coverageEvidence?.intervals(bucketMinutes: 5) == [firstRun], "an unlocated new bad line cannot certify its scan interval")
        let resumed = scanner.scanResult(now: now.addingTimeInterval(900))
        let secondRun = ActivityCoverageInterval(since: now.addingTimeInterval(600), through: now.addingTimeInterval(900))
        check(resumed.coverageEvidence?.intervals(bucketMinutes: 5) == [firstRun, secondRun],
              "later clean scans resume after the consumed bad-line checkpoint without filling the gap")
        let away = root.appendingPathComponent("temporarily-away")
        try manager.moveItem(at: logs, to: away)
        let missing = scanner.scanResult(now: now.addingTimeInterval(1200))
        check(missing.coverageEvidence?.intervals(bucketMinutes: 5) == [firstRun, secondRun], "missing sources retain previously verified runs")
        try manager.moveItem(at: away, to: logs)
        let returned = scanner.scanResult(now: now.addingTimeInterval(1500))
        check(returned.coverageEvidence?.fine?.since == now.addingTimeInterval(1500), "a returning root starts a new checkpoint")
        check(returned.ledger == resumed.ledger, "missing roots do not replace retained observations with zero")
        let restarted = LocalLogScanner(source: .codex, roots: [logs], cacheURL: caches)
        let offline = restarted.scanResult(now: now.addingTimeInterval(3600))
        check(offline.coverageEvidence?.intervals(bucketMinutes: 5).contains(firstRun) == true, "restart and offline gap retain older verified runs")
        check(offline.coverageEvidence?.fine?.since == now.addingTimeInterval(3600), "offline time does not connect measured runs")
        try manager.moveItem(at: logs, to: away)
        let expired = restarted.scanResult(now: now.addingTimeInterval(3 * 86400))
        check(expired.coverageEvidence?.intervals(bucketMinutes: 5).isEmpty == true,
              "failed scans trim fine-coverage claims when fine observations expire")
        check(expired.coverageEvidence?.intervals(bucketMinutes: 60).contains(firstRun) == true,
              "fine retention does not erase retained hourly completeness")
    }

    @MainActor static func resolutionAndScope() throws {
        let suite = "interval-coverage-store-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        store.scope = .claude
        store.allDevices = false
        let start = now.addingTimeInterval(-3 * 86400)
        let wide = ActivityCoverageInterval(since: start, through: now)
        let hourlyHole = ActivityCoverageInterval(since: now.addingTimeInterval(-2 * 86400), through: now.addingTimeInterval(-86400))
        let fineHole = ActivityCoverageInterval(since: now.addingTimeInterval(-2 * 3600), through: now.addingTimeInterval(-3600))
        var evidence = ActivityCoverage(status: "complete", daily: wide, hourly: wide, fine: wide)
        evidence.recordScan(at: now, after: now.addingTimeInterval(-300), dailyRetention: 400 * 86400,
                            hourlyHoles: [hourlyHole], fineHoles: [fineHole])
        evidence.status = "partial"
        evidence.reason = "Historical hourly detail is incomplete"
        var ledger = ActivityLedger()
        ledger.add(now.addingTimeInterval(-120), model: "synthetic", TokenCounts(input: 9), now: now)
        store.load(local: [.claude: ledger], cursor: ActivityLedger(), at: now, coverage: [.claude: evidence])
        func assess(_ from: Date, _ to: Date, _ minutes: Int) -> ActivityCoverageAssessment {
            store.coverage(enabled: [.claude, .codex], since: from, through: to, bucketMinutes: minutes, now: now)
        }
        check(assess(start, now, 1440).knownThrough == now, "daily completeness survives a distinct hourly gap")
        check(assess(hourlyHole.since, hourlyHole.through, 60).knownThrough == nil, "missing hourly detail remains unknown")
        check(assess(fineHole.since, fineHole.through, 5).knownThrough == nil, "missing fine detail remains unknown")
        check(assess(fineHole.since, fineHole.through, 60).knownThrough == fineHole.through, "fine holes do not erase known hourly coverage")
        let recent = assess(now.addingTimeInterval(-1800), now, 5)
        check(recent.knownThrough == now && recent.problems.isEmpty, "historical partial status does not invalidate supported recent fine detail")
        let mixed = assess(start, now, 60)
        check(mixed.knownThrough == nil && mixed.intervals.count == 2, "mixed ranges return supported segments without claiming the whole range")
        check(mixed.problems.contains { $0.contains("verified scan interval") && $0.contains("2026-") }, "partial diagnostics identify the verified date range")
        check(mixed.contains(since: now.addingTimeInterval(-3600), through: now), "callers can draw the supported recent run")
        check(!mixed.contains(since: hourlyHole.since, through: hourlyHole.through), "callers cannot fill zeroes in the hourly hole")
        check(store.daily(enabled: [.claude])[dayKey(now)] == 9, "observations remain available independently of completeness")

        store.allDevices = true
        store.peers = [PeerDevice(id: "synthetic", name: "Peer", platform: "test", generatedAt: now, fetchedAt: now, ledgers: [.claude: ledger])]
        check(assess(start, now, 1440).intervals.isEmpty, "a peer missing coverage fields cannot certify idle zeros")
        let peerRun = ActivityCoverageInterval(since: now.addingTimeInterval(-600), through: now)
        store.peers[0].coverage[.claude] = ActivityCoverage(status: "partial", fineIntervals: [peerRun])
        let common = assess(now.addingTimeInterval(-1800), now, 5)
        check(common.intervals == [peerRun] && common.knownThrough == nil, "complete runs intersect across selected sources")
        store.scope = nil
        check(assess(now.addingTimeInterval(-600), now, 5).intervals.isEmpty, "a selected provider without evidence stays unknown")
        store.scope = .claude
        store.allDevices = false
        let future = ActivityCoverageInterval(since: start, through: now.addingTimeInterval(1))
        store.load(local: [.claude: ledger], cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "partial", fineIntervals: [future])])
        check(assess(start, now, 5).intervals.isEmpty, "future interval bounds never certify coverage")
    }

    static func resolutionLossDuringScan(_ root: URL) throws {
        for missingHours in [true, false] {
            let (logs, caches, scanner) = try setup(root, "resolution-\(missingHours)")
            try write(record(now.addingTimeInterval(-30)), to: logs.appendingPathComponent("a.jsonl"))
            _ = scanner.scanResult(now: now)
            let url = caches.appendingPathComponent("activity-codex.day-v1.plist")
            var cache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: url))
            if missingHours { cache.files["a.jsonl"]?.ledger.hours = [:] }
            else { cache.files["a.jsonl"]?.ledger.fine = [:] }
            try PropertyListEncoder().encode(cache).write(to: url)
            let next = scanner.scanResult(now: now.addingTimeInterval(300))
            check(next.coverage != nil && next.ledger.total(since: "") == 12, "missing resolution detail preserves aggregate observations and warning")
            check(next.coverageEvidence?.daily?.contains(since: now, through: now.addingTimeInterval(300)) == true,
                  "loss of time detail does not erase daily scan evidence")
            check(next.coverageEvidence?.intervals(bucketMinutes: missingHours ? 60 : 5).isEmpty == true,
                  "scanner removes verified runs that overlap the actual missing-detail day")
            check(next.coverageEvidence?.interval(bucketMinutes: missingHours ? 5 : 60)?.contains(since: now, through: now.addingTimeInterval(300)) == true,
                  "the other time resolution remains independently available")
        }
    }

    static func wireAndLegacyCompatibility() throws {
        let run = ActivityCoverageInterval(since: now.addingTimeInterval(-600), through: now)
        let legacy = ActivityCoverage(status: "complete", daily: run)
        check(legacy.intervals(bucketMinutes: 1440) == [run], "complete legacy bounds remain compatible")
        check(ActivityCoverage(status: "partial", daily: run).intervals(bucketMinutes: 1440).isEmpty,
              "a partial legacy report without explicit interval provenance remains unknown")
        let partial = ActivityCoverage(status: "partial", reason: "Older interval missing", dailyIntervals: [run], hourlyIntervals: [], fineIntervals: [run])
        check(ActivityCoverage.parse(partial.snapshot) == partial, "snapshot roundtrip preserves independent interval evidence")
        let restored = try PropertyListDecoder().decode(ActivityCoverage.self, from: PropertyListEncoder().encode(partial))
        check(restored == partial, "saved evidence survives restart")
        let malformed = ActivityCoverage.parse(["status": "complete", "daily": ["since": "2026-09-28T00:00:00Z", "through": "2026-09-29T00:00:00Z"], "daily_intervals": [["since": "broken", "through": "2026-09-29T00:00:00Z"]]])
        check(malformed.intervals(bucketMinutes: 1440).isEmpty, "malformed explicit intervals cannot fall back to broader legacy claims")
        check(ActivityCoverage.parse(["status": "complete"]).intervals(bucketMinutes: 1440).isEmpty,
              "a status without bounds cannot fabricate coverage")
        let future = ActivityCoverageInterval(since: now.addingTimeInterval(-600), through: now.addingTimeInterval(300))
        var futureEvidence = ActivityCoverage(status: "complete", daily: future)
        futureEvidence.recordScan(at: now, after: future.through, dailyRetention: 400 * 86400, hourlyHoles: [], fineHoles: [])
        check(futureEvidence.dailyIntervals == [ActivityCoverageInterval(since: now, through: now)],
              "a clock rollback discards future evidence instead of relabeling it as present coverage")
    }
    #endif
}
