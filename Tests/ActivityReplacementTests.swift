import Foundation

/// Real ledger aggregation and the Cursor refresh path, using only synthetic events.
@main enum ActivityReplacementTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), "\(Calendar.current.timeZone.identifier): \(message)")
        checks += 1
    }

    static func ledger(_ events: [(Date, Int64)], now: Date) -> ActivityLedger {
        var result = ActivityLedger()
        for (date, tokens) in events {
            result.add(date, model: "synthetic", TokenCounts(input: tokens), now: now, project: "Synthetic project")
        }
        return result
    }

    static func boundary(year: Int, month: Int, day: Int, age: Int = 0) {
        let calendar = Calendar.current
        let start = calendar.date(from: DateComponents(year: year, month: month, day: day))!
        let now = daysAgo(-age, from: start, calendar: calendar).addingTimeInterval(12 * 3_600)
        let events: [(Date, Int64)] = [
            (start.addingTimeInterval(-3_900), 40), (start.addingTimeInterval(-60), 100),
            (start, 200), (start.addingTimeInterval(60), 300), (start.addingTimeInterval(3_700), 400)
        ]
        let late = (start.addingTimeInterval(600), Int64(50))
        let fetchStart = ActivityLedger.replacementFetchStart(since: start)
        check(fetchStart <= start && start.timeIntervalSince(fetchStart) < 3_600, "fetch includes the full crossing hour")
        check(fetchStart.timeIntervalSince1970.truncatingRemainder(dividingBy: 3_600) == 0, "fetch cutoff is a UTC hour")
        let fetched = ledger((events + [late]).filter { $0.0 >= fetchStart }, now: now)
        var cached = ledger(events, now: now)
        let expected = ledger(events + [late], now: now)
        cached.replaceDays(since: start, with: fetched)
        check(cached == expected, "daily, project, hourly and fine counts survive replacement exactly")
        cached.replaceDays(since: start, with: fetched)
        check(cached == expected, "a repeated fetch cannot duplicate boundary history")
        check(cached.total(since: "") == 1_090, "late events are added exactly once")
        if age == 0 {
            check(cached.hours.values.reduce(0, +) == 1_090, "timed and daily totals agree")
            check(cached.fine.values.flatMap { $0.values }.reduce(0, +) == 1_090, "fine and daily totals agree")
        } else {
            check(cached.fine.isEmpty, "replacement does not need expired fine detail to reconstruct hours")
        }
        // An explicitly empty result retracts refreshed history while retaining older days.
        cached.replaceDays(since: start, with: ActivityLedger())
        check(cached.dailyTotals == [dayKey(events[0].0): 140], "empty replacement retains the previous local day")
    }

    @MainActor static func refreshIntegration() async {
        let suite = "AIMeter.ActivityReplacement.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Date()
        let cutoff = cursorRefreshStart(fetchedThrough: nil, coveredSince: nil, now: now)
        let fetchStart = ActivityLedger.replacementFetchStart(since: cutoff)
        let events: [(Date, Int64)] = [(cutoff.addingTimeInterval(-60), 100), (cutoff.addingTimeInterval(60), 200)]
        var requested: Date?
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences,
                                  cacheDirectory: nil, readCursor: { since in
            requested = since
            return ledger(events.filter { $0.0 >= since }, now: now)
        })
        store.load(local: [:], cursor: ledger(events, now: now), at: now)
        store.refresh(enabled: [.cursor], force: true)
        while store.loading.contains(.cursor) { await Task.yield() }
        check(requested == fetchStart, "Cursor requests the full boundary hour")
        check(store.cursor == ledger(events, now: now), "the production refresh preserves all bucket totals")
        check(store.errors[.cursor] == nil, "successful replacement reports success")
    }

    @MainActor static func main() async {
        boundary(year: 2026, month: 10, day: 6)
        boundary(year: 2026, month: 3, day: 9) // after the northern spring DST transition
        boundary(year: 2026, month: 11, day: 2) // after the northern autumn DST transition
        boundary(year: 2026, month: 10, day: 5) // after Lord Howe's half-hour DST transition
        boundary(year: 2026, month: 10, day: 6, age: 60) // hourly retained, fine expired
        await refreshIntegration()
        print("Activity replacement tests passed: \(checks) checks in \(Calendar.current.timeZone.identifier).")
    }
}
