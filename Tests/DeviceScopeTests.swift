import Foundation

/// Synthetic device ledgers only: no provider requests or personal caches are read.
@main enum DeviceScopeTests {
    static let now = ISO8601DateFormatter().date(from: "2026-10-05T16:00:00Z")!
    static let start = now.addingTimeInterval(-3600)
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func ledger(_ tokens: Int64, model: String, cents: Double = 0) -> ActivityLedger {
        var result = ActivityLedger()
        result.add(now.addingTimeInterval(-120), model: model,
                   TokenCounts(input: tokens, requests: 1, cents: cents), now: now, project: model + "-project")
        return result
    }

    static func evidence(through: Date = now) -> ActivityCoverage {
        let interval = ActivityCoverageInterval(since: start, through: through)
        return ActivityCoverage(status: "complete", daily: interval, hourly: interval, fine: interval)
    }

    static func peer(_ id: String, _ tokens: Int64, through: Date = now) -> PeerDevice {
        PeerDevice(id: id, name: "Device " + id, platform: "test", generatedAt: through, fetchedAt: now,
                   ledgers: [.claude: ledger(tokens, model: id), .codex: ledger(tokens * 10, model: id + "-codex")],
                   coverage: [.claude: evidence(through: through), .codex: evidence(through: through)])
    }

    @MainActor static func main() {
        let suite = "device-scope-tests-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        preferences.set(false, forKey: "activityAllDevices")
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        check(store.deviceScope == "local" && !store.allDevices, "migrate the local-only preference")
        check(preferences.string(forKey: "activityDeviceScope") == "local", "persist migration")
        store.allDevices = true
        check(store.deviceScope == "all", "legacy Bool setter selects combined history")
        store.load(local: [.claude: ledger(1, model: "local"), .codex: ledger(10, model: "local-codex")],
                   cursor: ledger(1000, model: "cursor-account", cents: 500), at: now,
                   coverage: [.claude: evidence(), .codex: evidence()])
        store.peers = [peer("pc", 2), peer("other", 3), peer("pc", 99, through: now.addingTimeInterval(-600))]
        check(store.availablePeers.count == 2, "duplicate stable IDs select the latest snapshot once")
        for (selection, expected) in [("all", Int64(66)), ("local", 11), ("peer:pc", 22), ("peer:other", 33)] {
            store.deviceScope = selection
            verifyViews(store, expected: expected)
            check(store.coverage(enabled: [.claude, .codex], since: start, through: now,
                                 bucketMinutes: 5, now: now).knownThrough == now, "selected sources certify coverage: \(selection)")
            check(store.lastSelectedRead(.claude) == now, "freshness follows selected sources: \(selection)")
        }
        syncFailureCoverage(store)
        overlays(store, accounts: accounts)
        missingAndCoverage(store, preferences: preferences, accounts: accounts)
        guidanceCoverage(store)
        print("Device scope tests passed: \(checks) synthetic checks.")
    }

    @MainActor static func verifyViews(_ store: ActivityStore, expected: Int64) {
        let enabled: Set<Provider> = [.claude, .codex]
        let day = dayKey(now)
        check(store.daily(enabled: enabled)[day] == expected, "daily totals follow device scope")
        check(store.models(enabled: enabled, since: day).reduce(0) { $0 + $1.counts.total } == expected,
              "model totals follow device scope")
        check(store.projects(enabled: enabled, since: day).reduce(0) { $0 + $1.tokens } == expected,
              "project totals follow device scope")
        check(store.counts(enabled: enabled, since: day).total == expected, "counts follow device scope")
        check(store.hourly(enabled: enabled, since: hourKey(start)).values.reduce(0) { $0 + $1.values.reduce(0, +) } == expected,
              "hourly totals follow device scope")
        for split in ActivitySplit.allCases {
            check(store.dailyBreakdown(enabled: enabled, split: split)[day]?.values.reduce(0, +) == expected,
                  "daily detail conserves selected totals")
        }
        for minutes in [5, 60, 1440] {
            for byModel in [false, true] {
                let rangeStart = minutes >= 1440 ? ActivityDayContext.current.calendar.startOfDay(for: now) : start
                check(store.burnBars(enabled: enabled, since: rangeStart, bucketMinutes: minutes, byModel: byModel)
                    .reduce(0) { $0 + $1.tokens } == expected, "burn detail follows device scope at its own resolution")
                if minutes >= 1440 {
                    check(store.burnBars(enabled: enabled, since: start, bucketMinutes: minutes, byModel: byModel).isEmpty,
                          "A whole civil-day observation cannot be assigned to a partial-day range")
                }
            }
        }
        let detail = store.detail(for: day, enabled: enabled)
        check(detail.total == expected && detail.devices.values.reduce(0, +) == expected,
              "day hover includes only selected devices")
        check(store.value(enabled: enabled, since: day, days: 1, capabilities: nil, plans: [:]).unpricedTokens == expected,
              "value uses selected model counts")
    }

    @MainActor static func syncFailureCoverage(_ store: ActivityStore) {
        store.syncProblems = ["Configured device is unavailable"]
        store.deviceScope = "all"
        let combined = store.coverage(enabled: [.claude], since: start, through: now, bucketMinutes: 5, now: now)
        check(combined.knownThrough == nil && combined.intervals.isEmpty && combined.problems == store.syncProblems,
              "an unfetched configured peer prevents combined completeness and zero claims")
        check(store.lastSelectedRead(.claude) == nil, "missing configured peer prevents combined freshness")
        check(store.daily(enabled: [.claude])[dayKey(now)] == 6, "sync failure retains actual observed totals")
        for selection in ["local", "peer:pc"] {
            store.deviceScope = selection
            let selected = store.coverage(enabled: [.claude], since: start, through: now, bucketMinutes: 5, now: now)
            check(selected.knownThrough == now && selected.problems.isEmpty,
                  "unrelated sync failure does not degrade selected healthy device coverage")
            check(store.lastSelectedRead(.claude) == now, "unrelated sync failure does not degrade selected freshness")
        }
        store.syncProblems = []
        store.deviceScope = "all"
        check(store.coverage(enabled: [.claude], since: start, through: now, bucketMinutes: 5, now: now).knownThrough == now,
              "resolved sync problem restores combined coverage")
    }

    @MainActor static func overlays(_ store: ActivityStore, accounts: AccountCache) {
        let day = dayKey(now)
        var history = CodexTokenUsage()
        history.daily = [day: 9999]
        history.lifetimeTokens = 9999
        accounts.recordTokenUsage(history, account: "sample@example.test", at: now)
        store.codexAccount = "sample@example.test"
        for (selection, expected) in [("local", Int64(11)), ("peer:pc", 22)] {
            store.deviceScope = selection
            verifyViews(store, expected: expected)
            check(store.codexSummary == nil, "account summary is unavailable for device selection")
            let deviceValue = store.value(enabled: [.claude, .codex], since: day, days: 1, capabilities: nil,
                                          plans: [.claude: "pro", .codex: "plus"])
            check(deviceValue.planCost.isEmpty && deviceValue.multiple == nil,
                  "device logs cannot be compared against unrelated local account plan prices")
            check(deviceValue.unpricedTokens == expected, "suppressing plan comparison preserves device token value inputs")
            check(!store.hasRead(.cursor) && store.ledger(for: .cursor).isEmpty, "Cursor is unavailable for a device")
            check(store.daily(enabled: [.cursor]).isEmpty && store.models(enabled: [.cursor], since: day).isEmpty,
                  "Cursor account tokens do not enter device views")
            check(store.detail(for: day, enabled: [.cursor]).cents == 0, "Cursor spend is excluded from day detail")
            check(store.hourly(enabled: [.cursor], since: hourKey(start)).isEmpty, "Cursor hours are excluded")
            check(store.burnBars(enabled: [.cursor], since: start, bucketMinutes: 5, byModel: true).isEmpty,
                  "Cursor fine history is excluded")
            let value = store.value(enabled: [.cursor], since: day, days: 1, capabilities: nil, plans: [.cursor: "pro"])
            check(value.byProvider.isEmpty && value.planCost.isEmpty, "Cursor spend and plan attribution are unavailable")
            let coverage = store.coverage(enabled: [.cursor], since: start, through: now, bucketMinutes: 60, now: now)
            check(coverage.knownThrough == nil && coverage.problems.contains { $0.contains("cannot be attributed") },
                  "unavailable Cursor history cannot certify zero usage")
            check(store.lastSelectedRead(.cursor) == nil, "Cursor local cache cannot make a device fresh")
            check(store.coverage(enabled: [.codex], since: start, through: now, bucketMinutes: 5, now: now).knownThrough == now,
                  "retained account filter cannot hide selected Codex device coverage")
        }
        store.deviceScope = "all"
        check(store.daily(enabled: [.codex]).isEmpty, "Provider-reported account labels do not establish civil-day totals")
        check(store.models(enabled: [.codex], since: day).isEmpty, "combined account selection retains attribution boundary")
        check(store.codexSummary?.lifetimeTokens == 9999, "combined account summary remains available")
        check(store.daily(enabled: [.cursor])[day] == 1000 && store.hasRead(.cursor), "combined Cursor account history remains available")
        store.codexAccount = nil
        check(store.value(enabled: [.claude, .codex], since: day, days: 1, capabilities: nil,
                          plans: [.claude: "pro", .codex: "plus"]).planCost.isEmpty,
              "combined logs cannot establish which subscriptions paid for usage")
        check(store.daily(enabled: [.codex])[day] == 60, "Combined daily charts retain qualified device observations without an account-label overlay")
        check(store.models(enabled: [.codex], since: day).reduce(0) { $0 + $1.counts.total } == 60,
              "combined local-log models remain independently available")
    }

    @MainActor static func missingAndCoverage(_ store: ActivityStore, preferences: UserDefaults, accounts: AccountCache) {
        store.peers = [peer("pc", 2), peer("other", 3, through: now.addingTimeInterval(-1800))]
        store.deviceScope = "peer:pc"
        let selected = store.coverage(enabled: [.claude], since: start, through: now, bucketMinutes: 5, now: now)
        check(selected.knownThrough == now && selected.problems.isEmpty, "unselected stale peer does not degrade coverage")
        store.deviceScope = "all"
        check(store.lastSelectedRead(.claude) == now.addingTimeInterval(-1800), "combined freshness includes the oldest peer")
        check(!store.coverage(enabled: [.claude], since: start, through: now, bucketMinutes: 5, now: now).problems.isEmpty,
              "combined view reports its stale included peer")
        store.deviceScope = "peer:missing"
        check(store.daily(enabled: [.claude, .codex, .cursor]).isEmpty, "missing selected device never falls back to local")
        check(!store.hasRead(.claude) && store.lastSelectedRead(.claude) == nil, "missing selection has no read freshness")
        check(store.selectedPeers.isEmpty && !store.includesLocalDevice && store.isDeviceScoped, "missing selection remains device scoped")
        check(store.deviceScopeLabel == "Unavailable device", "missing selection has an explicit label")
        let missing = store.coverage(enabled: [.claude], since: start, through: now, bucketMinutes: 5, now: now)
        check(missing.knownThrough == nil && missing.intervals.isEmpty && missing.problems.contains { $0.contains("unavailable") },
              "missing device cannot certify zero intervals")
        let restored = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        check(restored.deviceScope == "peer:missing", "missing selection persists across restart")
        store.peers = [peer("missing", 4)]
        check(store.deviceScopeLabel == "Device missing" && store.daily(enabled: [.claude])[dayKey(now)] == 4,
              "returning stable identity restores selected history")
        store.deviceScope = "peer:pc"
        store.peers = [peer("pc", 2)]
        store.load(local: [:], cursor: ActivityLedger(), at: now)
        check(store.coverage(enabled: [.codex], since: start, through: now, bucketMinutes: 60, now: now).knownThrough == now,
              "missing local coverage does not degrade peer-only history")
        check(store.selectedPeers.count == 1 && store.deviceScopeLabel == "Device pc", "peer selector metadata follows selection")
    }
    @MainActor static func guidanceCoverage(_ store: ActivityStore) {
        let since = Calendar.current.startOfDay(for: daysAgo(6, from: now))
        func device(_ runs: [ActivityCoverageInterval], status: String = "complete") -> PeerDevice {
            PeerDevice(id: "guidance", name: "PC", platform: "windows", generatedAt: now, fetchedAt: now,
                       ledgers: [.claude: ledger(42, model: "retained")],
                       coverage: [.claude: ActivityCoverage(status: status, dailyIntervals: runs)])
        }
        store.scope = .claude
        store.deviceScope = "peer:guidance"
        let oldEnd = now.addingTimeInterval(-3600)
        store.peers = [device([.init(since: since, through: oldEnd)])]
        check(store.lastSelectedRead(.claude) == oldEnd, "fresh envelope cannot advance provider scan freshness")
        check(!store.hasCompleteHistory(enabled: [.claude], since: since, now: now),
              "fresh peer contact with old scan evidence cannot qualify guidance")
        let middle = since.addingTimeInterval(86400)
        store.peers = [device([.init(since: since, through: middle),
                               .init(since: middle.addingTimeInterval(3600), through: now)], status: "partial")]
        check(!store.hasCompleteHistory(enabled: [.claude], since: since, now: now),
              "fresh partial scan with a seven-day history gap cannot qualify guidance")
        check(store.daily(enabled: [.claude])[dayKey(now)] == 42,
              "excluding partial history from guidance never erases observed usage")
        store.peers = [device([])]
        check(store.lastSelectedRead(.claude) == nil && !store.hasCompleteHistory(enabled: [.claude], since: since, now: now),
              "a fresh envelope with no scan coverage stays unknown")
        store.peers = [device([.init(since: since, through: now.addingTimeInterval(-120))])]
        check(store.hasCompleteHistory(enabled: [.claude], since: since, now: now),
              "continuous verified history permits normal peer polling lag")
        store.load(local: [.claude: ledger(1, model: "local")], cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", dailyIntervals: [.init(since: since, through: now)])])
        store.deviceScope = "all"
        check(store.hasCompleteHistory(enabled: [.claude], since: since, now: now),
              "combined guidance requires the complete selected-source intersection")
        store.peers = [device([.init(since: since, through: oldEnd)])]
        check(!store.hasCompleteHistory(enabled: [.claude], since: since, now: now),
              "a fresh local scan cannot qualify stale peer history in combined guidance")
        store.deviceScope = "local"
        check(store.hasCompleteHistory(enabled: [.claude], since: since, now: now),
              "unselected stale peers do not block local guidance")
    }

}
