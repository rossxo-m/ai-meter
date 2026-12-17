import Foundation

/// Compares supported personal usage with a reported deadline. Global reset odds
/// and banked credits never enter this calculation.
struct ResetOutlook {
    enum State: Equatable {
        case unknown, stale, resetUnconfirmed, unverified, learning
        case exhausted, runsOut, lastsUntilReset, partial
    }

    let state: State
    let reset: Date?
    var sustainablePointsPerHour: Double? = nil
    var exhausts: Date? = nil
    var possibleWait: TimeInterval? = nil
    var remainingAtReset: Double? = nil
    var supportedThrough: Date? = nil
    var early = false

    static func make(window: RateLimitWindow, forecast: CadenceForecast, observedAt: Date?,
                     now: Date, accountIdentified: Bool) -> ResetOutlook {
        guard let timestamp = window.resetsAt, timestamp.isFinite else { return .init(state: .unknown, reset: nil) }
        let reset = Date(timeIntervalSince1970: timestamp)
        guard let observedAt, observedAt.timeIntervalSince1970.isFinite,
              (0...600).contains(now.timeIntervalSince(observedAt)) else {
            return .init(state: .stale, reset: reset)
        }
        guard reset > now else { return .init(state: .resetUnconfirmed, reset: reset) }
        guard accountIdentified else { return .init(state: .unverified, reset: reset) }
        guard forecast.quality != .unavailable else { return .init(state: .unknown, reset: reset) }
        guard let used = window.usedPercent, used.isFinite, (0...100).contains(used) else {
            return .init(state: .unknown, reset: reset)
        }
        var result = ResetOutlook(state: .learning, reset: reset,
            sustainablePointsPerHour: (100 - used) / (reset.timeIntervalSince(now) / 3_600),
            early: forecast.quality == .lowConfidence)
        if used >= 100 {
            result = ResetOutlook(state: .exhausted, reset: reset, sustainablePointsPerHour: 0,
                                  exhausts: now, possibleWait: reset.timeIntervalSince(now))
        } else if let through = forecast.supportedThrough, through > now,
                  through <= reset, forecast.quality == .ready || forecast.quality == .lowConfidence {
            result.supportedThrough = through
            if let exhausts = forecast.exhausts, exhausts >= now, exhausts < reset, exhausts <= through {
                result = ResetOutlook(state: .runsOut, reset: reset,
                    sustainablePointsPerHour: result.sustainablePointsPerHour, exhausts: exhausts,
                    possibleWait: reset.timeIntervalSince(exhausts), supportedThrough: through, early: result.early)
            } else if through == reset, let usedAtReset = forecast.atReset,
                      usedAtReset.isFinite, (0...100).contains(usedAtReset) {
                result = ResetOutlook(state: .lastsUntilReset, reset: reset,
                    sustainablePointsPerHour: result.sustainablePointsPerHour, remainingAtReset: 100 - usedAtReset,
                    supportedThrough: through, early: result.early)
            } else {
                result = ResetOutlook(state: .partial, reset: reset,
                    sustainablePointsPerHour: result.sustainablePointsPerHour, supportedThrough: through, early: result.early)
            }
        }
        return result
    }
}
