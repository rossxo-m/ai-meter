import Foundation

/// A calendar axis is a logical domain, not an array of reports. Dates are materialized
/// only for inspection or visible heatmap cells. No calendar or wire key is rewritten.
struct ActivityDailyAxis: Equatable {
    let calendar: Calendar
    let start: Date
    let count: Int

    init(now: Date, days: Int, calendar: Calendar = ActivityDayContext.current.calendar) {
        self.calendar = calendar
        count = max(0, days)
        start = calendar.startOfDay(for: daysAgo(max(0, days - 1), from: now, calendar: calendar))
    }
    func date(at index: Int) -> Date {
        precondition((0..<count).contains(index))
        return calendar.startOfDay(for: calendar.date(byAdding: .day, value: index, to: start)!)
    }
    func key(at index: Int) -> DayKey { dayKey(date(at: index), calendar: calendar) }
    var hasUnambiguousKeys: Bool {
        guard count > 0 else { return true }
        // DayKey does not encode era or leap-month identity. A domain crossing eras
        // or a calendar with repeated month numbers cannot prove an inverse.
        return calendar.identifier != .chinese
            && calendar.component(.era, from: start) == calendar.component(.era, from: date(at: count - 1))
    }
    /// Find a logical boundary without assuming every midnight exists or that
    /// adding one day advances the numerical day field by exactly one.
    func lowerBound(for date: Date) -> Int {
        if count == 0 || date <= start { return 0 }
        if let estimate = calendar.dateComponents([.day], from: start, to: date).day {
            let approximate = min(count, max(0, estimate))
            // Validate both sides before accepting the estimate. Midnight gaps and
            // skipped dates can shift its day distance; binary search remains exact.
            for candidate in [approximate, approximate + 1, approximate - 1]
            where (0...count).contains(candidate) {
                let before = candidate == 0 || self.date(at: candidate - 1) < date
                let after = candidate == count || self.date(at: candidate) >= date
                if before && after { return candidate }
            }
        }
        var lower = 0
        var upper = count
        while lower < upper {
            let middle = (lower + upper) / 2
            if self.date(at: middle) < date { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }
    func index(for date: Date) -> Int? {
        let date = calendar.startOfDay(for: date)
        let index = lowerBound(for: date)
        return (0..<count).contains(index) && self.date(at: index) == date ? index : nil
    }
    func index(for key: DayKey) -> Int? {
        guard hasUnambiguousKeys else { return nil }
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
            let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
            dayKey(date, calendar: calendar) == key,
            calendar.component(.era, from: date) == calendar.component(.era, from: start)
        else { return nil }
        // The fast estimate is used only after exact round-trip validation.
        if let index = calendar.dateComponents([.day], from: start, to: date).day,
            (0..<count).contains(index), self.key(at: index) == key
        {
            return index
        }
        let index = lowerBound(for: calendar.startOfDay(for: date))
        return (0..<count).contains(index) && self.key(at: index) == key ? index : nil
    }
}

/// Half-open integer intervals. All operations scale with evidence, not calendar age.
struct ActivityKnownIndices: Equatable {
    let ranges: [Range<Int>]
    init(_ ranges: [Range<Int>] = []) {
        var result: [Range<Int>] = []
        for range in ranges.filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        self.ranges = result
    }
    func clamped(to count: Int) -> Self {
        Self(
            ranges.compactMap { range in
                let lower = max(0, range.lowerBound)
                let upper = min(count, range.upperBound)
                return lower < upper ? lower..<upper : nil
            })
    }
    var count: Int { ranges.reduce(0) { $0 + $1.count } }
    func contains(_ index: Int) -> Bool {
        var low = 0
        var high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].upperBound <= index { low = middle + 1 } else { high = middle }
        }
        return low < ranges.count && ranges[low].contains(index)
    }
    func contains(_ range: Range<Int>) -> Bool {
        guard !range.isEmpty else { return true }
        var low = 0
        var high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].upperBound <= range.lowerBound { low = middle + 1 } else { high = middle }
        }
        return low < ranges.count && ranges[low].lowerBound <= range.lowerBound
            && ranges[low].upperBound >= range.upperBound
    }
    func count(in range: Range<Int>) -> Int {
        ranges.reduce(0) { $0 + max(0, min(range.upperBound, $1.upperBound) - max(range.lowerBound, $1.lowerBound)) }
    }
    init(axis: ActivityDailyAxis, history: ActivityCoverageAssessment, current: ActivityCoverageAssessment) {
        guard axis.count > 0 else {
            self.init()
            return
        }
        let calendar = axis.calendar
        let historicalEnd = axis.count - 1
        let today = axis.date(at: historicalEnd)
        var ranges: [Range<Int>] = []
        for interval in history.intervals {
            guard interval.since < today, interval.through > axis.start else { continue }
            let since = max(interval.since, axis.start)
            var lower = calendar.startOfDay(for: since)
            if lower < since {
                lower = calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: lower)!)
            }
            let upper = calendar.startOfDay(for: min(interval.through, today))
            let first = axis.lowerBound(for: lower)
            let end = min(historicalEnd, axis.lowerBound(for: upper))
            if first < end { ranges.append(first..<end) }
        }
        if let through = current.knownThrough, through >= today,
            current.contains(since: today, through: through)
        {
            ranges.append(historicalEnd..<axis.count)
        }
        self.init(ranges)
    }
}
