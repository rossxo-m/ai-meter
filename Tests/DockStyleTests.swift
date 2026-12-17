import Foundation

@main enum DockStyleTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func main() {
        check(DockStyle.tightestIndex([20, 80, 50]) == 1, "minimal shows the provider with the most used")
        check(DockStyle.tightestIndex([nil, 10, nil]) == 1, "unknown readings never win")
        check(DockStyle.tightestIndex([nil, nil]) == 0, "without readings, the first provider")
        check(DockStyle.tightestIndex([]) == nil, "no providers, nothing")
        check(DockStyle.glanceIndex([(used: 90, atLimit: false, current: true, relayed: false),
                                     (used: 45, atLimit: true, current: true, relayed: false)]) == 1,
              "minimal shows a login at its limit first")
        check(DockStyle.glanceIndex([(used: 95, atLimit: false, current: false, relayed: false),
                                     (used: 40, atLimit: false, current: true, relayed: false)]) == 1,
              "minimal prefers a current reading over an older one")
        check(DockStyle.glanceIndex([(used: 45, atLimit: true, current: false, relayed: true),
                                     (used: 60, atLimit: false, current: true, relayed: false)]) == 1,
              "a relayed at-limit reading does not outrank one made here")
        check(DockStyle.glanceIndex([(used: nil, atLimit: false, current: false, relayed: false)]) == 0, "without readings, the first")
        check(DockStyle.glanceIndex([]) == nil, "no providers, no glance")
        let now = Date(timeIntervalSince1970: 1_000)
        check(DockStyle.shortCountdown(1_000 + 45 * 60, now: now) == "45m", "minutes")
        check(DockStyle.shortCountdown(1_000 + 3 * 3600 + 12 * 60, now: now) == "3h 12m", "hours")
        check(DockStyle.shortCountdown(1_000 + 2 * 86_400 + 4 * 3600, now: now) == "2d 4h", "days")
        check(DockStyle.shortCountdown(1_000, now: now) == nil && DockStyle.shortCountdown(900, now: now) == nil, "only future resets")
        check(DockStyle.shortCountdown(nil, now: now) == nil, "no reset time")
        let credits = CodexCredits(hasCredits: true, unlimited: false, balance: "125.50")
        check(DockStyle.creditNote(credits) == "125.5 cr", "usable credits, trimmed")
        check(DockStyle.creditNote(CodexCredits(hasCredits: true, unlimited: true, balance: nil)) == "∞ cr", "unlimited")
        check(DockStyle.creditNote(CodexCredits(hasCredits: true, unlimited: false, balance: "0")) == nil, "zero balance is not shown")
        check(DockStyle.creditNote(credits.markingStale(true)) == nil, "stale credits are not shown as usable")
        check(DockStyle.creditNote(nil) == nil, "no credits")
        check(DockStyle(rawValue: "detailed") == .detailed && DockStyle(rawValue: "compact") == nil, "same values as Windows")
        print("Dock style tests passed: \(checks) synthetic checks.")
    }
}
