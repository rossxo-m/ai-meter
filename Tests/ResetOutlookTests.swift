import Foundation

@main
enum ResetOutlookTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let reset = now.addingTimeInterval(5 * 3_600)
    static func window(_ used: Double = 40, deadline: Date = reset) -> RateLimitWindow {
        .init(usedPercent: used, windowDurationMins: 300, resetsAt: deadline.timeIntervalSince1970)
    }
    static func forecast(through: Date = reset, exhausts: Date? = nil, atReset: Double? = 75,
                         quality: CadenceForecast.Quality = .ready) -> CadenceForecast {
        .init(quality: quality, points: [.init(time: now, used: 40), .init(time: through, used: atReset ?? 60)],
              evaluationPoints: [.init(time: now, used: 40), .init(time: through, used: atReset ?? 60)],
              exhausts: exhausts, atReset: atReset, coveredHours: 100, observedDays: 14,
              hourPattern: true, weekdayPattern: false, observedClockHours: 24, uncoveredFutureHours: atReset == nil ? 3 : 0)
    }
    static func outlook(_ cap: RateLimitWindow = window(), forecast: CadenceForecast = forecast(),
                        age: Double = 0, identified: Bool = true) -> ResetOutlook {
        .make(window: cap, forecast: forecast, observedAt: now.addingTimeInterval(-age), now: now, accountIdentified: identified)
    }
    static func main() {
        let lasting = outlook()
        precondition(lasting.state == .lastsUntilReset && lasting.remainingAtReset == 25)
        precondition(lasting.sustainablePointsPerHour == 12, "Remaining budget is quota points/hour, never tokens")
        let exhaustion = now.addingTimeInterval(3_600)
        let gap = outlook(forecast: forecast(through: now.addingTimeInterval(2 * 3_600), exhausts: exhaustion, atReset: nil))
        precondition(gap.state == .runsOut && gap.possibleWait == 4 * 3_600,
                     "Supported early exhaustion can be compared with reset despite later coverage gaps")
        precondition(gap.remainingAtReset == nil, "An early exhaustion estimate cannot invent coverage at reset")
        let partial = outlook(forecast: forecast(through: now.addingTimeInterval(3_600), atReset: nil))
        precondition(partial.state == .partial && partial.possibleWait == nil && partial.remainingAtReset == nil,
                     "Missing future coverage is neither zero usage nor a claim that quota lasts until reset")
        let unsupported = outlook(forecast: forecast(through: now.addingTimeInterval(3_600), exhausts: reset.addingTimeInterval(-1), atReset: nil))
        precondition(unsupported.state == .partial && unsupported.exhausts == nil,
                     "Exhaustion outside the supported prefix is not exposed")
        let boundary = outlook(forecast: forecast(exhausts: reset, atReset: 100))
        precondition(boundary.state == .lastsUntilReset && boundary.remainingAtReset == 0 && boundary.possibleWait == nil)
        precondition(outlook(forecast: forecast(quality: .lowConfidence)).early, "Early evidence keeps its qualifier")
        precondition(outlook(age: 601).state == .stale && outlook(age: -1).state == .stale)
        precondition(outlook(age: 600).state == .lastsUntilReset)
        precondition(outlook(identified: false).state == .unverified)
        precondition(outlook(window(deadline: now), forecast: forecast(quality: .unavailable)).state == .resetUnconfirmed,
                     "A past deadline stays pending without a fresh post-reset report")
        precondition(outlook(forecast: forecast(quality: .unavailable)).remainingAtReset == nil)
        precondition(outlook(forecast: forecast(quality: .learning)).state == .learning)
        precondition(outlook(window(100)).state == .exhausted && outlook(window(100)).possibleWait == 5 * 3_600)
        let unknown = RateLimitWindow(usedPercent: 40, windowDurationMins: 300, resetsAt: nil)
        precondition(outlook(unknown).state == .unknown)
        let noReading = ResetOutlook.make(window: window(), forecast: forecast(), observedAt: nil, now: now, accountIdentified: true)
        precondition(noReading.state == .stale && noReading.sustainablePointsPerHour == nil)
        print("Reset outlook tests passed: supported exhaustion, gaps, deadline boundaries, remaining pace, identity and freshness.")
    }
}
