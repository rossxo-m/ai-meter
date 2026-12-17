import Foundation

@main enum ActivityLifetimeTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    @MainActor static func main() {
        let suite = "AIMeter.ActivityLifetime.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        store.deviceScope = "all"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func record(_ email: String, _ lifetime: Int64?) {
            var usage = CodexTokenUsage()
            usage.daily = ["2026-10-06": 100]
            usage.lifetimeTokens = lifetime
            accounts.recordTokenUsage(usage, account: email, at: now)
        }
        check(store.codexSummary == nil, "without history no summary is invented")
        check(!store.hasRead(.codex), "without logs or account history availability is unknown")
        record("first@example.invalid", nil)
        check(store.hasRead(.codex), "reported account history is visible before the local scan returns")
        check(store.local[.codex] == nil && store.daily(enabled: [.codex]).isEmpty && store.retainedDayRows(enabled: [.codex]).contains { $0.label == "2026-10-06" && $0.total == 100 },
              "provider-reported labels remain viewable separately without inferring dated boundaries")
        check(store.knownDays(enabled: [.codex], now: now, days: 30).isEmpty,
              "account availability cannot certify idle-day zeros")
        store.deviceScope = "local"
        check(!store.hasRead(.codex) && store.daily(enabled: [.codex]).isEmpty,
              "account history cannot make unread device-only logs available")
        store.deviceScope = "all"
        check(store.codexSummary?.lifetimeTokens == nil, "one unknown lifetime stays unknown")
        record("second@example.invalid", nil)
        check(store.codexSummary?.lifetimeTokens == nil, "two unknown lifetimes cannot become zero")
        record("first@example.invalid", 1_000)
        check(store.codexSummary?.lifetimeTokens == nil, "a mixed subtotal is not a complete lifetime")
        record("second@example.invalid", 500)
        check(store.codexSummary?.lifetimeTokens == 1_500, "all known lifetimes sum")
        record("first@example.invalid", 0)
        record("second@example.invalid", 0)
        check(store.codexSummary?.lifetimeTokens == 0, "explicitly reported zero remains a known zero")
        record("first@example.invalid", 1_000)
        accounts.record(UsageReport(entries: [], availableResetCount: 0, account: "unread@example.invalid"), at: now)
        check(accounts.accounts.count == 3, "fixture includes a cached account without token history")
        check(store.codexSummary?.lifetimeTokens == nil, "an unread account cannot disappear from combined completeness")
        store.codexAccount = "FIRST@example.invalid"
        check(store.codexSummary?.lifetimeTokens == 1_000, "selecting a known account retains its complete lifetime")
        check(store.hasRead(.codex), "account availability matches email case-insensitively")
        check(store.models(enabled: [.codex], since: "2026-10-06").isEmpty &&
              store.projects(enabled: [.codex], since: "2026-10-06").isEmpty &&
              store.hourly(enabled: [.codex], since: hourKey(now.addingTimeInterval(-86400))).isEmpty,
              "daily account availability does not manufacture model, project or intraday detail")
        store.codexAccount = "unread@example.invalid"
        check(store.codexSummary == nil, "selecting an unread account stays unknown")
        store.load(local: [.codex: ActivityLedger()], cursor: ActivityLedger(), at: now)
        check(!store.hasRead(.codex), "unrelated completed device scan cannot make an unread selected account available")
        store.codexAccount = "missing@example.invalid"
        check(!store.hasRead(.codex), "an unmatched account cannot fall back to other account or device observations")
        var empty = CodexTokenUsage()
        empty.lifetimeTokens = 0
        accounts.recordTokenUsage(empty, account: "empty@example.invalid", at: now)
        store.codexAccount = "empty@example.invalid"
        check(store.hasRead(.codex) && store.codexSummary?.lifetimeTokens == 0,
              "an explicitly reported empty history remains available with a genuine zero lifetime")
        check(store.knownDays(enabled: [.codex], now: now, days: 30).isEmpty,
              "empty account history still cannot certify missing days")
        store.codexAccount = nil
        store.deviceScope = "local"
        check(store.codexSummary == nil, "account lifetime is excluded from device-only scope")
        check(store.hasRead(.codex), "completed empty device scan remains a read independently of account selection")
        print("Activity lifetime tests passed: \(checks) synthetic checks.")
    }
}
