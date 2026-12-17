import Foundation

/// Budget and constant-pace estimates from the current limit snapshot.
/// Percentages are points of the whole window quota, not tokens or measured history.
struct ComputeBudget {
    let remainingPercent: Double
    let remainingSeconds: Double
    let elapsedFraction: Double?
    let averagePerDay: Double?
    let projectedExhaustion: Date?
    let projectedRemainingAtReset: Double?
    /// Positive means consumption is ahead of an even allowance across the window.
    let pacingDifference: Double?

    var budgetPerDay: Double { remainingPercent / (remainingSeconds / 86_400) }
    var budgetPerHour: Double { remainingPercent / (remainingSeconds / 3_600) }

    /// Whether elapsed-window arithmetic is available for display.
    /// This is not observed cadence, predictive confidence, or an alert/routing signal.
    var projectionReliable: Bool { averagePerDay != nil }

    init?(window: RateLimitWindow, now: Date) {
        guard let used = window.usedPercent, used.isFinite, (0...100).contains(used),
              let reset = window.resetsAt,
              now.timeIntervalSince1970.isFinite else { return nil }
        let secondsLeft = reset - now.timeIntervalSince1970
        guard secondsLeft.isFinite, secondsLeft > 0 else { return nil }

        remainingPercent = 100 - used
        remainingSeconds = secondsLeft

        // Duration is optional: the forward allowance needs only quota and reset.
        // An inferred start in the future makes elapsed-window estimates unavailable.
        let duration = window.windowDurationMins.map { Double($0) * 60 }
        guard let duration, duration > 0, secondsLeft <= duration else {
            elapsedFraction = nil
            averagePerDay = nil
            projectedExhaustion = used == 100 ? now : nil
            projectedRemainingAtReset = nil
            pacingDifference = nil
            return
        }

        let elapsedSeconds = duration - secondsLeft
        elapsedFraction = elapsedSeconds / duration
        pacingDifference = used - elapsedSeconds / duration * 100

        // Wait one hour, or 20% of a window shorter than five hours. Before this
        // threshold an initial burst divided by a few minutes would be misleading.
        guard elapsedSeconds >= min(3_600, duration * 0.2) else {
            averagePerDay = nil
            projectedExhaustion = used == 100 ? now : nil
            projectedRemainingAtReset = nil
            return
        }

        let ratePerSecond = used / elapsedSeconds
        averagePerDay = ratePerSecond * 86_400
        projectedRemainingAtReset = min(100, max(0, remainingPercent - ratePerSecond * secondsLeft))
        // Dates beyond reset describe a hypothetical unchanged pace without refill;
        // the UI can compare the date with reset and show the remaining quota instead.
        projectedExhaustion = ratePerSecond > 0
            ? now.addingTimeInterval(remainingPercent / ratePerSecond)
            : nil
    }
}

/// The five-hour window against an even burn to its reset: points of the window used beyond (or
/// short of) a uniform spread so far. Ahead means the average rate so far empties the window before
/// it resets. Descriptive arithmetic like `Runway`, never an alert or routing signal.
struct SessionPace: Equatable {
    enum Tone: Equatable { case ahead, even, under }
    static let minutes = 300
    /// Within this many points of an even burn the window reads as on pace.
    static let evenBand = 3.0
    /// A burst in the first minutes of a window would read as far ahead, so pace waits this long.
    static let minimumElapsedMinutes = 20.0

    /// Points used beyond an even burn so far; negative is under pace.
    let difference: Double
    let hoursToReset: Double

    init?(window: RateLimitWindow, now: Date) {
        // The first 20 minutes of a window say nothing about its pace; a used-up one is at limit instead.
        guard window.windowDurationMins == Self.minutes, let budget = ComputeBudget(window: window, now: now),
              budget.remainingPercent >= 0.5,
              let difference = budget.pacingDifference, let fraction = budget.elapsedFraction,
              fraction * Double(Self.minutes) >= Self.minimumElapsedMinutes else { return nil }
        self.difference = difference
        hoursToReset = budget.remainingSeconds / 3_600
    }

    var tone: Tone { abs(difference) < Self.evenBand ? .even : difference > 0 ? .ahead : .under }

    /// "12 pts ahead", "On pace", "8 pts under".
    var text: String {
        let points = Int(abs(difference).rounded())
        switch tone {
        case .even: return "On pace"
        case .ahead: return "\(points) pts ahead"
        case .under: return "\(points) pts under"
        }
    }

    /// The menu bar's few characters: "+12", "±0", "−8".
    var glance: String {
        let points = Int(abs(difference).rounded())
        switch tone {
        case .even: return "±0"
        case .ahead: return "+\(points)"
        case .under: return "−\(points)"
        }
    }

    static let help = "5-hour pace compares use so far with an even burn to the 5-hour reset. Ahead means the average rate so far would use the window up before it resets; under means it would last."
}
