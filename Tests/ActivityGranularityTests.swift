import Foundation

@main enum ActivityGranularityTests {
    static var checks = 0
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message); checks += 1
    }

    @MainActor static func main() throws {
        let event = now.addingTimeInterval(-3600)
        var ledger = ActivityLedger()
        ledger.add(event, model: "unknown", TokenCounts(output: 10), now: now, project: "Scratch sessions")
        ledger.add(event.addingTimeInterval(60), model: "unknown", TokenCounts(output: 20), now: now)
        check(ledger.hourModels[hourKey(event)] == ["unknown": 30], "hour models retain real timestamp usage")
        check(ledger.hourProjects[hourKey(event)] == ["Scratch sessions": 10], "hour projects preserve attribution only")
        check(ledger.fineProjects[fineKey(event)] == ["Scratch sessions": 10], "fine projects retain five-minute timestamps")
        ledger.add(now.addingTimeInterval(-3 * 86400), model: "old", TokenCounts(output: 40), now: now, project: "old")
        ledger.add(now.addingTimeInterval(-91 * 86400), model: "expired", TokenCounts(output: 50), now: now, project: "expired")
        check(ledger.hourModels.values.contains { $0["old"] == 40 }, "90 days of hourly detail")
        check(!ledger.fineProjects.values.contains { $0["old"] != nil }, "fine project retention is 48 hours")
        check(!ledger.hourProjects.values.contains { $0["expired"] != nil }, "expired events remain daily only")
        var merged = ActivityLedger(); merged.merge(ledger)
        check(merged == ledger, "merging includes every new dimension")
        merged.trimHours(before: hourKey(now), now: now.addingTimeInterval(3 * 86400))
        check(merged.hourModels.isEmpty && merged.hourProjects.isEmpty && merged.fineProjects.isEmpty, "new dimensions trim with their totals")
        let old = try JSONDecoder().decode(ActivityLedger.self, from: Data(#"{"hours":{"2026-01-01T10":12},"fine":{},"projects":{}}"#.utf8))
        check(old.hourModels.isEmpty && old.hourProjects.isEmpty && old.fineProjects.isEmpty, "old caches decode without invented detail")
        let preferences = UserDefaults(suiteName: "granularity-\(UUID().uuidString)")!
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        store.deviceScope = "local"
        let run = ActivityCoverageInterval(since: event.addingTimeInterval(-3600), through: now)
        store.load(local: [.claude: ledger], cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", daily: run, hourly: run, fine: run)])
        for minutes in [5, 15, 60] {
            let projects = store.timedBreakdown(enabled: [.claude], since: event, bucketMinutes: minutes, split: .projects)
            let counts = projects.values.reduce(into: [String: Int64]()) { total, names in
                for (name, tokens) in names { total[name, default: 0] += tokens }
            }
            check(counts["Scratch sessions"] == 10, "projects use actual intraday counts")
            check(counts[ActivityRemainder(provider: .claude, reason: .projectNotRecorded).key] == 20, "missing projects stay explicit")
            check(counts.values.reduce(0, +) == 30, "project detail plus remainder conserves tokens")
        }
        let boundary = Date(timeIntervalSince1970: floor(event.timeIntervalSince1970 / 3600) * 3600 + 2220)
        var trailing = ActivityLedger()
        trailing.add(boundary.addingTimeInterval(-1200), model: "unknown", TokenCounts(output: 99), now: now, project: "before")
        trailing.add(boundary.addingTimeInterval(600), model: "unknown", TokenCounts(output: 11), now: now, project: "inside")
        store.load(local: [.claude: trailing], cursor: ActivityLedger())
        let precise = store.timedBreakdown(enabled: [.claude], since: boundary, bucketMinutes: 60, split: .projects, fineDetail: true)
        check(precise.values.reduce(0) { $0 + $1.values.reduce(0, +) } == 11, "hourly output of a trailing window excludes usage before its start")
        check(precise.values.allSatisfy { $0["before"] == nil }, "fine metadata supplies the partial first hour without prorating tokens")
        store.load(local: [.claude: ledger], cursor: ActivityLedger())
        let category = store.timedBreakdown(enabled: [.claude], since: event, bucketMinutes: 60, split: .category)
        check(category.values.contains { $0["Scratch"] == 10 }, "intraday category uses existing rules")
        let work = store.timedBreakdown(enabled: [.claude], since: event, bucketMinutes: 60, split: .workType)
        check(work.values.contains { $0["Unsorted"] == 10 }, "intraday work type uses existing rules")
        var legacy = ledger; legacy.hourModels = [:]; legacy.hourProjects = [:]; legacy.fineProjects = [:]
        store.load(local: [.claude: legacy], cursor: ActivityLedger())
        let missing = store.timedBreakdown(enabled: [.claude], since: event, bucketMinutes: 60, split: .models)
        check(missing.values.contains { $0[ActivityRemainder(provider: .claude, reason: .modelNotRecorded).key] == 30 }, "legacy hours display missing model detail")
        check(store.coverage(enabled: [.claude], since: event, through: now, bucketMinutes: 60, now: now).intervals.isEmpty, "observations alone never establish idle coverage")
        store.load(local: [.claude: ActivityLedger()], cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", hourly: run)])
        check(store.timedBreakdown(enabled: [.claude], since: event, bucketMinutes: 60, split: .projects).isEmpty, "idle usage does not invent named points")
        check(store.coverage(enabled: [.claude], since: event, through: now, bucketMinutes: 60, now: now).contains(since: event, through: now), "explicit coverage separately certifies idle intervals")
        store.codexAccount = "synthetic@example.com"; store.deviceScope = "all"
        store.load(local: [.codex: ledger], cursor: ActivityLedger())
        check(store.timedBreakdown(enabled: [.codex], since: event, bucketMinutes: 60, split: .models).isEmpty, "selected account daily history never becomes intraday usage")
        let wire = SnapshotWriter.granularActivityForTests(ledger, provider: .claude,
                     coverage: ActivityCoverage(status: "complete", hourly: run, fine: run), now: now)
        var root: [String: Any] = ["schema": "ai-meter.snapshot/1", "device": ["id": "synthetic"], "activity": wire]
        let peer = PeerDevice.parse(try JSONSerialization.data(withJSONObject: root))!
        check(peer.ledgers[.claude]?.hourModels[hourKey(event)] == ledger.hourModels[hourKey(event)], "hour models survive wire roundtrip")
        check(peer.ledgers[.claude]?.hourProjects[hourKey(event)] == ledger.hourProjects[hourKey(event)], "hour projects survive wire roundtrip")
        check(peer.ledgers[.claude]?.fineProjects[fineKey(event)] == ledger.fineProjects[fineKey(event)], "fine projects survive wire roundtrip")
        root["activity"] = ["device_hour_projects": [utcHourKey(event): ["claude": ["bad": -1]]]]
        let invalid = try JSONSerialization.data(withJSONObject: root)
        check(PeerDevice.parse(invalid) == nil, "invalid new wire counts reject snapshot")
        var correction = ledger
        let start = Calendar.current.startOfDay(for: event)
        var replacement = ActivityLedger()
        replacement.add(event, model: "corrected", TokenCounts(output: 2), now: now, project: "Corrected")
        correction.replaceDays(since: start, with: replacement)
        check(correction.hourModels[hourKey(event)] == ["corrected": 2], "replacement retracts old hourly model names")
        check(correction.hourProjects[hourKey(event)] == ["Corrected": 2] && correction.fineProjects[fineKey(event)] == ["Corrected": 2], "replacement retracts old timed projects")
        var cursor = ActivityLedger(); cursor.add(event, model: "cursor-model", TokenCounts(output: 4), now: now)
        store.codexAccount = nil; store.load(local: [:], cursor: cursor)
        let cursorParts = store.timedBreakdown(enabled: [.cursor], since: event, bucketMinutes: 60, split: .projects)
        check(cursorParts.values.contains { $0[ActivityRemainder(provider: .cursor, reason: .projectUnavailable).key] == 4 }, "Cursor project detail remains unavailable")
        var emptyRoot = root
        emptyRoot["activity"] = ["device_hour_models": [utcHourKey(event): ["claude": [:]]],
                                 "device_hour_projects": [utcHourKey(event): ["claude": [:]]],
                                 "device_fine_projects": [fineKey(event) + "Z": ["claude": [:]]]]
        let emptyPeer = PeerDevice.parse(try JSONSerialization.data(withJSONObject: emptyRoot))!.retainingActivity(from: peer)
        check(emptyPeer.ledgers[.claude]?.hourModels[hourKey(event)]?.isEmpty == true && emptyPeer.ledgers[.claude]?.hourProjects[hourKey(event)]?.isEmpty == true, "explicit empty named buckets retract previous names")
        var olderProtocol = root
        olderProtocol["activity"] = ["device_hours": [utcHourKey(event): ["claude": 5]],
                                    "device_fine": [fineKey(event) + "Z": ["claude": ["unknown": 5]]]]
        let downgraded = PeerDevice.parse(try JSONSerialization.data(withJSONObject: olderProtocol))!.retainingActivity(from: peer)
        check(downgraded.ledgers[.claude]?.hourModels[hourKey(event)] == nil && downgraded.ledgers[.claude]?.hourProjects[hourKey(event)] == nil && downgraded.ledgers[.claude]?.fineProjects[fineKey(event)] == nil, "older aggregate corrections invalidate stale named dimensions")
        try replayMigration()
        check(ActivityStore.rangeTitle(-6) == "6H" && ActivityStore.rangeTitle(-24) == "24H", "intraday range titles")
        print("Activity granularity tests passed: \(checks) synthetic checks.")
    }

    static func replayMigration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("granularity-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let logs = directory.appendingPathComponent("logs"), cacheDirectory = directory.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let event: [String: Any] = ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600)),
            "cwd": "/synthetic/project", "requestId": "request", "message": ["id": "message", "model": "synthetic-model", "usage": ["output_tokens": 10]]]
        var data = try JSONSerialization.data(withJSONObject: event); data.append(10)
        try data.write(to: logs.appendingPathComponent("test.jsonl"))
        let scanner = LocalLogScanner(source: .claude, roots: [logs], cacheURL: cacheDirectory)
        _ = scanner.scanResult(now: now)
        let cacheURL = cacheDirectory.appendingPathComponent("activity-claude.day-v1.plist")
        var cache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: cacheURL))
        cache.version = 8
        for key in cache.files.keys {
            cache.files[key]?.ledger.hourModels = [:]; cache.files[key]?.ledger.hourProjects = [:]; cache.files[key]?.ledger.fineProjects = [:]
        }
        cache.archive.add(day: dayKey(now.addingTimeInterval(-5 * 86400)), model: "deleted-model", TokenCounts(output: 7))
        try PropertyListEncoder().encode(cache).write(to: cacheURL)
        let rebuilt = scanner.scanResult(now: now)
        check(rebuilt.ledger.dailyTotals.values.reduce(0, +) == 17, "replay preserves deleted history without double counting retained logs")
        check(rebuilt.ledger.hourProjects[hourKey(now.addingTimeInterval(-3600))] == ["project": 10], "v8 replay recovers retained project timestamps")
        check(scanner.scanResult(now: now.addingTimeInterval(300)).ledger.dailyTotals.values.reduce(0, +) == 17, "repeated scan after migration is idempotent")
    }
}
