import Foundation

/// Observed cadence for one identified account/plan/window. Evidence tiers describe
/// sample volume and coverage; they are not calibrated probabilities of future use.
struct CadenceForecast {
    enum Quality: Equatable { case unavailable, learning, lowConfidence, ready }
    struct Point: Identifiable, Equatable {
        var id: Date { time }
        let time: Date
        let used: Double
    }

    /// Evidence tier for the supported interval; it does not imply coverage through reset.
    let quality: Quality
    /// Decimated drawing points, preserving the existing display/metadata contract.
    let points: [Point]
    /// Every supported hourly boundary plus start/end for numerical evaluation.
    /// The 35-day horizon crosses at most 841 steps from a partial first hour: <=842 points.
    let evaluationPoints: [Point]
    /// End of the continuously supported forecast, or nil when the next interval is unknown.
    var supportedThrough: Date? { points.last?.time }
    let exhausts: Date?
    let atReset: Double?
    let coveredHours: Int
    let observedDays: Int
    let hourPattern: Bool
    let weekdayPattern: Bool
    /// Distinct local clock hours with repeated observed coverage.
    let observedClockHours: Int
    /// Future hourly steps without repeated observed coverage. Never filled with zero or a mean.
    let uncoveredFutureHours: Int

    static func make(window: RateLimitWindow, hours: [BurnHistory.CadenceHour], now: Date,
                     calendar: Calendar = .current, fresh: Bool = true) -> CadenceForecast {
        func result(_ quality: Quality, _ hours: Int = 0, _ days: Int = 0,
                    clockHours: Int = 0, uncovered: Int = 0) -> CadenceForecast {
            CadenceForecast(quality: quality, points: [], evaluationPoints: [], exhausts: nil, atReset: nil,
                            coveredHours: hours, observedDays: days, hourPattern: clockHours > 0,
                            weekdayPattern: false, observedClockHours: clockHours, uncoveredFutureHours: uncovered)
        }
        guard fresh, let used = window.usedPercent, let reset = window.resetsAt,
              used.isFinite, (0...100).contains(used), reset.isFinite,
              reset > now.timeIntervalSince1970, reset - now.timeIntervalSince1970 <= 35 * 86_400 else {
            return result(.unavailable)
        }
        // A partially aggregated hour may contain observations later than a historical
        // cutoff. Only closed hours are eligible, including when running a backtest.
        let evidence = hours.filter {
            $0.start.addingTimeInterval(3_600) <= now && now.timeIntervalSince($0.start) < 35 * 86_400 &&
            $0.coveredSeconds >= 900 && $0.coveredSeconds <= 3_600 &&
            $0.points.isFinite && $0.points >= 0 && $0.rate.isFinite && $0.rate <= 100
        }
        let covered = Int(evidence.reduce(0) { $0 + $1.coveredSeconds } / 3_600)
        let days = Set(evidence.map { dayKey($0.start, calendar: calendar) }).count
        guard covered >= 12, days >= 3 else { return result(.learning, covered, days) }

        let hourGroups = Dictionary(grouping: evidence) { calendar.component(.hour, from: $0.start) }
        let hourMeans = hourGroups.compactMapValues { group -> Double? in
            Set(group.map { dayKey($0.start, calendar: calendar) }).count >= 3
                ? weightedRate(group, now: now) : nil
        }
        // Weekday adjustment needs the same hour's evidence, rather than comparing a
        // mostly-awake Monday with an almost-idle Sunday and importing sampling bias.
        let weekdayGroups = Dictionary(grouping: evidence) { hour in
            calendar.component(.weekday, from: hour.start) * 24 + calendar.component(.hour, from: hour.start)
        }
        let weekdayMeans = weekdayGroups.compactMapValues { group -> Double? in
            Set(group.map { dayKey($0.start, calendar: calendar) }).count >= 3
                ? weightedRate(group, now: now) : nil
        }
        let end = Date(timeIntervalSince1970: reset)
        var steps: [(end: Date, rate: Double?)] = []
        var time = now
        while time < end {
            let boundary = Date(timeIntervalSince1970: (floor(time.timeIntervalSince1970 / 3_600) + 1) * 3_600)
            let next = min(end, boundary)
            let localHour = calendar.component(.hour, from: time)
            let weekday = calendar.component(.weekday, from: time)
            steps.append((next, weekdayMeans[weekday * 24 + localHour] ?? hourMeans[localHour]))
            time = next
        }
        let missing = steps.filter { $0.rate == nil }.count
        let supportedSteps = steps.prefix { $0.rate != nil }
        guard let supportedEnd = supportedSteps.last?.end else {
            return result(.lowConfidence, covered, days, clockHours: hourMeans.count, uncovered: missing)
        }
        // Later gaps do not invalidate an earlier supported interval. Stop at the first
        // unknown rate: neither zero nor a later covered hour can bridge that gap.
        let stride = max(1, (supportedSteps.count + 239) / 240)
        var points = [Point(time: now, used: used)]
        var evaluationPoints = points
        evaluationPoints.reserveCapacity(supportedSteps.count + 1)
        var predicted = used
        var exhausts: Date? = used >= 100 ? now : nil
        time = now
        for (index, step) in supportedSteps.enumerated() {
            guard let rate = step.rate else { break } // supported prefix only, never a zero fallback
            let increment = rate * step.end.timeIntervalSince(time) / 3_600
            if exhausts == nil, increment > 0, predicted + increment >= 100 {
                exhausts = time.addingTimeInterval((100 - predicted) / rate * 3_600)
            }
            predicted = min(100, predicted + increment)
            time = step.end
            let point = Point(time: time, used: predicted)
            evaluationPoints.append(point)
            if (index + 1) % stride == 0 || time == supportedEnd { points.append(point) }
        }
        return CadenceForecast(quality: covered >= 48 && days >= 7 ? .ready : .lowConfidence,
                               points: points, evaluationPoints: evaluationPoints, exhausts: exhausts, atReset: supportedEnd == end ? predicted : nil,
                               coveredHours: covered, observedDays: days,
                               hourPattern: !hourMeans.isEmpty, weekdayPattern: !weekdayMeans.isEmpty,
                               observedClockHours: hourMeans.count, uncoveredFutureHours: missing)
    }

    private static func weightedRate(_ hours: [BurnHistory.CadenceHour], now: Date) -> Double? {
        var total = 0.0, weight = 0.0
        for hour in hours {
            let age = max(0, now.timeIntervalSince(hour.start))
            let w = pow(0.5, age / (7 * 86_400)) * hour.coveredSeconds / 3_600
            total += hour.rate * w
            weight += w
        }
        return weight > 0 ? total / weight : nil
    }
}
