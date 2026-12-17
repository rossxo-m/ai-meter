import Foundation

/// The Activity range, including "All time" (0), as on Windows. All data is synthetic.
@main enum ActivityRangeTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    @MainActor static func main() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 6, hour: 18))!

        let week = ActivityStore.span(range: 7, daily: [:], now: now, calendar: calendar)
        check(week == ActivityStore.Span(days: 7, start: "2026-09-30", label: "7 days"), "fixed ranges end today")
        let sixHours = ActivityStore.span(range: -6, daily: [:], now: now, calendar: calendar)
        let fullDay = ActivityStore.span(range: -24, daily: [:], now: now, calendar: calendar)
        check(sixHours == ActivityStore.Span(days: 1, start: "2026-10-06", label: "6 hours"), "6H covers its local calendar date")
        check(fullDay == ActivityStore.Span(days: 2, start: "2026-10-05", label: "24 hours"), "24H may span two calendar dates")
        let daily: [DayKey: Int64] = ["2026-04-18": 0, "2026-05-02": 10, "2026-10-06": 5, "2026-10-09": 7]
        let all = ActivityStore.span(range: 0, daily: daily, now: now, calendar: calendar)
        check(all.start == "2026-05-02", "All time starts at the first day with data; zero days and future days do not count")
        check(all.days == 158, "May 2 through Oct 6 inclusive is 158 days")
        check(all.label == "All time", "labelled like Windows")
        let empty = ActivityStore.span(range: 0, daily: [:], now: now, calendar: calendar)
        check(empty == ActivityStore.Span(days: 1, start: "2026-10-06", label: "All time"), "without data, All time is today")
        check(ActivityStore.ranges == [-6, -24, 7, 30, 90, 0], "6H, 24H, 7D, 30D, 90D and All time")
        check(ActivityStore.rangeTitle(0) == "All time" && ActivityStore.rangeTitle(30) == "30D", "picker titles")

        func store(_ saved: Any?) -> ActivityStore {
            let defaults = UserDefaults(suiteName: "activity-range-\(UUID().uuidString)")!
            if let saved { defaults.set(saved, forKey: "activityRange") }
            return ActivityStore(accounts: AccountCache(preferences: defaults), preferences: defaults, cacheDirectory: nil,
                                 scanLocal: { _ in LocalLogScanner.ScanResult(ledger: ActivityLedger(), coverage: nil) })
        }
        check(store(nil).rangeDays == 30, "a missing preference is 30 days, not All time")
        check(store(0).rangeDays == 0, "All time is restored after relaunch")
        check(store(90).rangeDays == 90, "fixed ranges are restored")
        check(store(45).rangeDays == 30, "an unknown saved range falls back to 30 days")
        let defaults = UserDefaults(suiteName: "activity-range-persist-\(UUID().uuidString)")!
        let persisted = ActivityStore(accounts: AccountCache(preferences: defaults), preferences: defaults, cacheDirectory: nil,
                                      scanLocal: { _ in LocalLogScanner.ScanResult(ledger: ActivityLedger(), coverage: nil) })
        persisted.rangeDays = 0
        check(defaults.object(forKey: "activityRange") as? Int == 0, "choosing All time saves 0, as Windows stores activity_range")
        print("Activity range tests passed: \(checks) synthetic checks.")
    }
}
