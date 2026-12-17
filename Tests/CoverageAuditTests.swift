import Foundation

@main
enum CoverageAuditTests {
    @MainActor static func main() throws {
        let suite = "ai-meter-coverage-tests-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        let now = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000)).addingTimeInterval(12 * 3600)
        let since = now.addingTimeInterval(-3 * 86400)
        let bounds = ActivityCoverageInterval(since: since, through: now)
        let complete = ActivityCoverage(status: "complete", daily: bounds, hourly: bounds, fine: bounds)
        var ledger = ActivityLedger()
        ledger.dailyTotalsOnly[dayKey(since.addingTimeInterval(-86400))] = 23
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now)
        store.scope = .claude
        func assess(_ start: Date, _ end: Date, _ minutes: Int = 1440) -> ActivityCoverageAssessment {
            store.coverage(enabled: [.claude, .codex, .antigravity], since: start, through: end, bucketMinutes: minutes, now: now)
        }
        precondition(assess(since, now).knownThrough == nil, "observations and recent reads cannot invent a coverage interval")
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now, coverage: [.claude: complete])
        precondition(assess(since, now).knownThrough == nil,
                     "Unplaced total-only history cannot certify civil-day coverage")
        ledger = ActivityLedger()
        ledger.add(day: dayKey(since.addingTimeInterval(-86400)), model: "synthetic",
                   TokenCounts(input: 23, output: 0, cacheRead: 0, cacheWrite: 0))
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now, coverage: [.claude: complete])
        precondition(assess(since, now).knownThrough == now, "unselected missing Codex does not poison qualified Claude")
        precondition(assess(since.addingTimeInterval(-1), now).knownThrough == nil, "range begins before certified scan")
        precondition(assess(since, now, 5).knownThrough == now)
        var dailyOnly = complete
        dailyOnly.fine = nil
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now, coverage: [.claude: dailyOnly])
        precondition(assess(since, now, 5).knownThrough == nil, "daily evidence cannot certify fine resolution")
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now, coverage: [.claude: complete])
        store.scope = nil
        precondition(assess(since, now).knownThrough == nil, "All includes unknown Codex")
        store.scope = .claude
        precondition(store.selectedProviders(enabled: [.codex, .antigravity]).isEmpty, "disabled or unsupported scope has no source")

        func peer(_ evidence: ActivityCoverage) throws -> PeerDevice {
            let document: [String: Any] = ["schema": "ai-meter.snapshot/1", "generated_at": ISO8601DateFormatter().string(from: now),
                "device": ["id": "synthetic-peer", "name": "Other computer", "platform": "windows"],
                "activity": ["device": [:], "device_coverage": ["claude": evidence.snapshot],
                    "day_history_version": 1,
                    "device_day_history": ["claude": ["daySchema": 1, "days": [:], "projects": [:],
                        "dailyTotalsOnly": [:], "dayBuckets": [:]]],
                    "device_day_coverage": ["claude": evidence.snapshot]]]
            return PeerDevice.parse(try JSONSerialization.data(withJSONObject: document), fetchedAt: now)!
        }
        store.allDevices = true
        store.peers = [try peer(ActivityCoverage(status: "unknown"))]
        precondition(assess(since, now).knownThrough == nil, "unknown peer cannot supply idle zeros")
        store.peers = [try peer(ActivityCoverage(status: "partial", reason: "scan still running"))]
        precondition(assess(since, now).problems.contains { $0.contains("scan still running") })
        let historicalEnd = now.addingTimeInterval(-86400)
        let oldBounds = ActivityCoverageInterval(since: since, through: historicalEnd)
        store.peers = [try peer(ActivityCoverage(status: "complete", daily: oldBounds))]
        precondition(assess(since, historicalEnd).knownThrough == historicalEnd, "offline historical coverage remains useful")
        precondition(assess(since, now).knownThrough == nil, "old peer history cannot claim current coverage")
        store.peers = [try peer(ActivityCoverage(status: "complete"))]
        precondition(assess(since, now).knownThrough == nil, "legacy complete flag without bounds is unknown")
        let roundTrip = ActivityCoverage.parse(complete.snapshot)
        precondition(roundTrip == complete, "snapshot preserves exact source resolution provenance")
        precondition(ActivityCoverage.parse(["status":"complete", "daily":["since":"invalid", "through":"invalid"]]).daily == nil)

        let malformed: [String: Any] = ["schema":"ai-meter.snapshot/1", "device":["id":"bad-peer"],
            "activity":["device":["2026-09-29":["claude":["model":["input":"unreadable"]]]],
                        "device_coverage":["claude":complete.snapshot]]]
        let malformedData = try JSONSerialization.data(withJSONObject: malformed)
        precondition(PeerDevice.parse(malformedData) == nil, "malformed activity cannot become a certified zero")
        let malformedTree: [String: Any] = ["schema":"ai-meter.snapshot/1", "device":["id":"bad-peer"], "activity":["device_hours":[]]]
        let malformedTreeData = try JSONSerialization.data(withJSONObject: malformedTree)
        precondition(PeerDevice.parse(malformedTreeData) == nil)

        var direct = try peer(complete)
        direct.accounts = [(.claude, UsageReport(entries: [], account: "example@example.com"), now)]
        let archive = PeerActivityArchive(direct)
        let saved = try PropertyListEncoder().encode(archive)
        let restored = try PropertyListDecoder().decode(PeerActivityArchive.self, from: saved).peer
        precondition(restored.coverage == direct.coverage && restored.ledgers == direct.ledgers)
        precondition(restored.accounts.isEmpty && restored.codexHistories.isEmpty, "metadata archive never restores live account quotas")

        store.allDevices = false
        let first = Date(timeIntervalSince1970: floor(now.addingTimeInterval(-3600).timeIntervalSince1970 / 3600) * 3600)
        ledger.hours[hourKey(first)] = 21
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now, coverage: [.claude: complete])
        let bars = store.burnBars(enabled: [.claude], since: first.addingTimeInterval(60), bucketMinutes: 60, byModel: false)
        precondition(bars.first?.start == first && bars.first?.tokens == 21, "aligned first bucket retains all its observations")
        let today = dayKey(now)
        let yesterday = dayKey(daysAgo(1, from: now))
        #if !COVERAGE_CORE_TESTS
        let data = ActivityBarData(breakdown: [today:["model":12]], now: now, days: 3, knownDays: [yesterday])
        precondition(data.rows.last?.known == false && data.rows.last?.total == 12, "observed partial day remains visible")
        precondition(data.rows.first?.known == false && data.rows.first?.total == 0, "missing data stays unknown")
        precondition(data.rows[1].known && data.rows[1].total == 0, "only certified empty day is known zero")
        #endif
        store.deviceScope = "all"
        store.scope = .codex
        store.codexAccount = "single@example.com"
        var codexLogs = ActivityLedger()
        codexLogs.add(day: today, model: "local-model", TokenCounts(input: 123, output: 0, cacheRead: 0, cacheWrite: 0))
        codexLogs.hours[hourKey(first)] = 123
        codexLogs.projects[today] = ["other-login-project": 123]
        store.load(local: syntheticDayLedgers([.codex: codexLogs]), cursor: ActivityLedger(), at: now, coverage: [.codex: complete])
        precondition(store.models(enabled: [.codex], since: yesterday).isEmpty)
        precondition(store.projects(enabled: [.codex], since: yesterday).isEmpty)
        precondition(store.burnBars(enabled: [.codex], since: first, bucketMinutes: 60, byModel: false).isEmpty)
        precondition(store.detail(for: today, enabled: [.codex]).models.isEmpty, "selected login never borrows unowned local detail")
        print("Coverage audit tests passed: scope, intervals, resolution, offline peers, provenance, bounds and unknown daily gaps")
    }
}
