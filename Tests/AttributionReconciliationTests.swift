import Foundation

@main
enum AttributionReconciliationTests {
    static let firstDay = "2026-01-11"
    static let secondDay = "2026-01-12"
    static let now = Date(timeIntervalSince1970: 1_770_000_000)

    @MainActor static func main() async throws {
        try boundaryRepresentation()
        try mixedProviders()
        try freshnessAndRetention()
        try await failedReadAndSingleFlight()
        print("Attribution reconciliation tests passed: provider reasons, preserved totals, unresolved boundaries, account isolation and history freshness")
    }

    static func key(_ provider: Provider, _ reason: ActivityRemainder.Reason) -> String {
        ActivityRemainder(provider: provider, reason: reason).key
    }

    static func boundaryRepresentation() throws {
        let data = Data(#"{"dailyUsageBuckets":[{"startDate":"2026-01-11","tokens":11},{"startDate":"2026-01-12T00:00:00+02:00","tokens":"23"}],"summary":{"lifetimeTokens":34},"meterAccount":{"email":"synthetic@example.com"}}"#.utf8)
        let usage = try CodexTokenUsage.parse(data).usage
        precondition(usage.daily == [firstDay: 11, secondDay: 23])
        precondition(usage.dailyBucketStarts?[firstDay] == [firstDay])
        precondition(usage.dailyBucketStarts?[secondDay] == ["2026-01-12T00:00:00+02:00"],
                     "retain explicit boundary representation without shifting the provider's label")
        precondition(usage.lastLocalReadAt == nil, "parsing alone does not manufacture a read date")
        let saved = try JSONEncoder().encode(usage)
        let decoded = try JSONDecoder().decode(CodexTokenUsage.self, from: saved)
        precondition(decoded == usage)
        let legacy = try JSONDecoder().decode(CodexTokenUsage.self, from: Data(#"{"daily":{"2026-01-11":7}}"#.utf8))
        precondition(legacy.daily[firstDay] == 7 && legacy.lastLocalReadAt == nil && legacy.dailyBucketStarts == nil,
                     "legacy token totals remain readable with unknown provenance")
        for invalid in [#"{}"#, #"{"dailyUsageBuckets":{}}"#,
                        #"{"dailyUsageBuckets":[{"startDate":"2026-01-11","tokens":"unreadable"}]}"#] {
            do {
                _ = try CodexTokenUsage.parse(Data(invalid.utf8))
                preconditionFailure("Malformed history cannot count as a successful fresh read")
            } catch { }
        }

        let event = ISO8601DateFormatter().date(from: "2026-01-12T01:00:00Z")!
        var localCalendar = utcCalendar()
        localCalendar.timeZone = TimeZone(secondsFromGMT: -5 * 3600)!
        precondition(dayKey(event) == dayKey(event, calendar: .current))
        precondition(dayKey(event, calendar: localCalendar) == firstDay && dayKey(event, calendar: utcCalendar()) == secondDay,
                     "same event can have different calendar labels; a date-only account label does not choose either calendar")
    }

    @MainActor static func mixedProviders() throws {
        let suite = "attribution-mixed-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        var history = CodexTokenUsage()
        history.daily = [firstDay: 170, secondDay: 40]
        accounts.recordTokenUsage(history, account: "one@example.com", at: now)
        var codex = ActivityLedger()
        codex.add(day: firstDay, model: "codex-model", TokenCounts(input: 100))
        codex.projects[firstDay] = ["Shared project": 80]
        codex.add(day: secondDay, model: "codex-model", TokenCounts(input: 80))
        codex.projects[secondDay] = ["Shared project": 80]
        var claude = ActivityLedger()
        claude.add(day: firstDay, model: "claude-sonnet-4-5", TokenCounts(input: 30))
        claude.projects[firstDay] = ["Shared project": 30]
        var cursor = ActivityLedger()
        cursor.add(day: firstDay, model: "cursor-model", TokenCounts(input: 50))
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        store.scope = nil
        store.deviceScope = "all"
        store.load(local: syntheticDayLedgers([.codex: codex, .claude: claude]), cursor: syntheticDayLedger(cursor), at: now)
        let enabled: Set<Provider> = [.codex, .claude, .cursor]
        let totals = store.daily(enabled: enabled)
        precondition(totals == [firstDay: 180, secondDay: 80], "preserve every provider's displayed totals")
        let projects = store.dailyBreakdown(enabled: enabled, split: .projects)
        precondition(projects[firstDay] == ["Shared project": 110, key(.codex, .projectNotRecorded): 20, key(.cursor, .projectUnavailable): 50])
        let models = store.dailyBreakdown(enabled: enabled, split: .models)
        precondition(models[firstDay] == ["codex-model": 100, "Sonnet 4.5": 30, "cursor-model": 50])
        precondition(models[secondDay] == ["codex-model": 80], "local excess is not moved into a neighboring account day")
        for split in [projects, models] {
            precondition(split.mapValues { $0.values.reduce(0, +) } == totals, "reason separation never drops tokens")
            precondition(split.values.allSatisfy { $0["Unattributed"] == nil })
        }
        let since = hourDate(firstDay + "T00", calendar: .current)!
        let bars = store.burnBars(enabled: enabled, since: since, bucketMinutes: 1440, byModel: true)
        precondition(bars.map(\.tokens).reduce(0, +) == totals.values.reduce(0, +))
        precondition(!bars.contains { $0.series == key(.codex, .accountTotalOnly) })
        precondition(store.retainedDayRows(enabled: enabled).contains { $0.source.contains("one@example.com") && $0.label == firstDay && $0.total == 170 })
        for provider in Provider.allCases {
            for reason in ActivityRemainder.Reason.allCases {
                let value = ActivityRemainder(provider: provider, reason: reason)
                precondition(ActivityRemainder(key: value.key) == value)
            }
        }
        precondition(ActivityRemainder(key: "remainder/codex/not-a-reason") == nil)
        precondition(ActivityRemainder(key: "remainder/codex/account-total-only/extra") == nil)
        precondition(ActivityRemainder(provider: .codex, reason: .accountTotalOnly).explanation.contains("not a confirmed count of missing events"))
        precondition(ActivityRemainder(provider: .cursor, reason: .projectUnavailable).displayName == "Cursor · project unavailable")

        var second = CodexTokenUsage()
        second.daily = [firstDay: 9]
        accounts.recordTokenUsage(second, account: "two@example.com", at: now)
        store.scope = .codex
        store.codexAccount = "two@example.com"
        let selected = store.dailyBreakdown(enabled: enabled, split: .projects)
        precondition(selected.isEmpty)
        precondition(store.retainedDayRows(enabled: enabled).contains { $0.label == firstDay && $0.total == 9 })
        precondition(store.models(enabled: enabled, since: firstDay).isEmpty && store.projects(enabled: enabled, since: firstDay).isEmpty,
                     "selected accounts cannot borrow unverified local model or project detail")
    }

    @MainActor static func freshnessAndRetention() throws {
        let suite = "attribution-freshness-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        var initial = CodexTokenUsage()
        initial.daily = [firstDay: 70, secondDay: 60]
        initial.dailyBucketStarts = [firstDay: [firstDay], secondDay: [secondDay]]
        initial.lifetimeTokens = 130
        accounts.recordTokenUsage(initial, account: "one@example.com", at: now)
        var corrected = CodexTokenUsage()
        corrected.daily = [secondDay: 20]
        corrected.dailyBucketStarts = [secondDay: [secondDay + "T00:00:00Z"]]
        corrected.lifetimeTokens = 90
        accounts.recordTokenUsage(corrected, account: "one@example.com", at: now.addingTimeInterval(300))
        accounts.recordTokenUsage(initial, account: "one@example.com", at: now.addingTimeInterval(-300))
        let usage = accounts.accounts[0].tokenUsage!
        precondition(usage.daily == [firstDay: 70, secondDay: 20], "late responses never undo a downward correction")
        precondition(usage.lifetimeTokens == 90, "late responses cannot regress the summary either")
        precondition(usage.localDailyReadAt?[firstDay] == now && usage.localDailyReadAt?[secondDay] == now.addingTimeInterval(300),
                     "omitted days retain their own read age")
        precondition(usage.dailyBucketStarts?[firstDay] == [firstDay] && usage.dailyBucketStarts?[secondDay] == [secondDay + "T00:00:00Z"])
        precondition(usage.lastLocalReadAt == now.addingTimeInterval(300))
        let restarted = AccountCache(preferences: preferences)
        precondition(restarted.accounts[0].tokenUsage == usage, "restarting preserves history and provenance")
        restarted.mergePeerTokenUsage(initial, account: "one@example.com", at: now.addingTimeInterval(3600))
        precondition(restarted.accounts[0].tokenUsage == usage, "peer quota freshness cannot supersede local token observations")
        restarted.mergePeerTokenUsage(initial, account: "peer@example.com", at: now.addingTimeInterval(3600))
        let peer = restarted.accounts.first { $0.email == "peer@example.com" }!
        precondition(peer.tokenUsage?.daily == initial.daily && peer.tokenUsage?.lastLocalReadAt == nil,
                     "peer history remains visible with unverified token-read age")
    }

    enum ReadFailure: Error { case offline }

    @MainActor static func failedReadAndSingleFlight() async throws {
        let suite = "attribution-refresh-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        var history = CodexTokenUsage()
        history.daily = [firstDay: 15]
        accounts.recordTokenUsage(history, account: "one@example.com", at: now)
        let before = accounts.accounts
        var reads = 0
        var pendingRead: CheckedContinuation<Data, Error>?
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil,
                                  readCodexUsage: {
            reads += 1
            return try await withCheckedThrowingContinuation { pendingRead = $0 }
        })
        let first = Task { await store.refreshCodexHistory() }
        while pendingRead == nil { await Task.yield() }
        await store.refreshCodexHistory()
        precondition(reads == 1 && store.codexHistoryLoading)
        pendingRead?.resume(throwing: ReadFailure.offline)
        await first.value
        precondition(reads == 1 && !store.codexHistoryLoading, "one account-history request may run at a time")
        precondition(store.codexHistoryError != nil && accounts.accounts == before,
                     "failed reads retain history, summary, and token freshness")
        store.load(local: syntheticDayLedgers([.codex: ActivityLedger()]), cursor: ActivityLedger(), at: now.addingTimeInterval(3600))
        precondition(store.codexHistoryError != nil && accounts.accounts == before,
                     "a successful local-log read cannot clear an independent account-history failure")
        let noAccount = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil,
                                     readCodexUsage: { Data(#"{"dailyUsageBuckets":[{"startDate":"2026-01-11","tokens":900}]}"#.utf8) })
        await noAccount.refreshCodexHistory()
        precondition(noAccount.codexHistoryError != nil && accounts.accounts == before,
                     "an unidentified response never refreshes a saved account")
        pendingRead = nil
        let retried = Task { await store.refreshCodexHistory() }
        while pendingRead == nil { await Task.yield() }
        pendingRead?.resume(returning: Data(#"{"dailyUsageBuckets":[{"startDate":"2026-01-12","tokens":4}],"meterAccount":{"email":"one@example.com"}}"#.utf8))
        await retried.value
        let recovered = accounts.accounts[0].tokenUsage!
        precondition(store.codexHistoryError == nil && !store.codexHistoryLoading)
        precondition(recovered.daily == [firstDay: 15, secondDay: 4] && recovered.localDailyReadAt?[firstDay] == now,
                     "successful retry adds real data while retaining omitted historical observations")
    }
}
