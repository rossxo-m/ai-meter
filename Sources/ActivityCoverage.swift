import Foundation

/// Evidence from a completed source scan, independent of whether that interval contained tokens.
struct ActivityCoverageInterval: Codable, Equatable {
    let since: Date
    let through: Date

    func contains(since start: Date, through end: Date) -> Bool {
        start <= end && since <= start && through >= end && through >= since
    }

    static func merged(_ intervals: [Self]) -> [Self] {
        var result: [Self] = []
        for interval in intervals.filter({ $0.since <= $0.through }).sorted(by: { $0.since < $1.since }) {
            if let last = result.last, interval.since <= last.through {
                result[result.count - 1] = Self(since: last.since, through: max(last.through, interval.through))
            } else { result.append(interval) }
        }
        return result
    }

    static func intersection(_ left: [Self], _ right: [Self]) -> [Self] {
        let lhs = merged(left), rhs = merged(right)
        var i = 0, j = 0
        var result: [Self] = []
        while i < lhs.count && j < rhs.count {
            let start = max(lhs[i].since, rhs[j].since), end = min(lhs[i].through, rhs[j].through)
            if start <= end { result.append(Self(since: start, through: end)) }
            if lhs[i].through < rhs[j].through { i += 1 } else { j += 1 }
        }
        return merged(result)
    }

    static func subtracting(_ holes: [Self], from intervals: [Self]) -> [Self] {
        holes.reduce(merged(intervals)) { remaining, hole in
            remaining.flatMap { interval -> [Self] in
                guard hole.since < interval.through, hole.through > interval.since else { return [interval] }
                var pieces: [Self] = []
                if interval.since < hole.since { pieces.append(Self(since: interval.since, through: hole.since)) }
                if hole.through < interval.through { pieces.append(Self(since: hole.through, through: interval.through)) }
                return pieces
            }
        }
    }
}

/// Resolution bounds are explicit: a daily total does not prove that hourly detail survived.
struct ActivityCoverage: Codable, Equatable {
    var status: String = "unknown"
    var reason: String? = nil
    var daily: ActivityCoverageInterval? = nil
    var hourly: ActivityCoverageInterval? = nil
    var fine: ActivityCoverageInterval? = nil
    /// Explicit complete runs remain useful when another time or resolution is partial.
    /// nil means an older report: only its global complete flag can certify singular bounds.
    var dailyIntervals: [ActivityCoverageInterval]? = nil
    var hourlyIntervals: [ActivityCoverageInterval]? = nil
    var fineIntervals: [ActivityCoverageInterval]? = nil

    /// An inspected correction horizon is independent of verified runs.
    var dailyHorizon: ActivityCoverageInterval? = nil
    var hourlyHorizon: ActivityCoverageInterval? = nil
    var fineHorizon: ActivityCoverageInterval? = nil

    func horizon(bucketMinutes: Int) -> ActivityCoverageInterval? {
        bucketMinutes >= 1440 ? dailyHorizon : bucketMinutes >= 60 ? hourlyHorizon : fineHorizon
    }

    func interval(bucketMinutes: Int) -> ActivityCoverageInterval? {
        bucketMinutes >= 1440 ? daily : bucketMinutes >= 60 ? hourly : fine
    }

    func intervals(bucketMinutes: Int) -> [ActivityCoverageInterval] {
        let explicit = bucketMinutes >= 1440 ? dailyIntervals : bucketMinutes >= 60 ? hourlyIntervals : fineIntervals
        if let explicit { return ActivityCoverageInterval.merged(explicit) }
        return status == "complete" ? interval(bucketMinutes: bucketMinutes).map { [$0] } ?? [] : []
    }

    /// A clean checkpoint only extends across a short uninterrupted scan interval.
    /// Older complete runs survive an offline gap, without connecting through it.
    mutating func recordScan(at now: Date, after checkpoint: Date?, dailyRetention: TimeInterval,
                             hourlyHoles: [ActivityCoverageInterval], fineHoles: [ActivityCoverageInterval]) {
        let start = checkpoint.flatMap { (0...900).contains(now.timeIntervalSince($0)) ? $0 : nil } ?? now
        let run = ActivityCoverageInterval(since: start, through: now)
        dailyIntervals = intervals(bucketMinutes: 1440).filter { $0.through <= now } + [run]
        hourlyIntervals = intervals(bucketMinutes: 60).filter { $0.through <= now } + [run]
        fineIntervals = intervals(bucketMinutes: 5).filter { $0.through <= now } + [run]
        trimIntervals(at: now, dailyRetention: dailyRetention, hourlyHoles: hourlyHoles, fineHoles: fineHoles)
    }

    /// Trimming detail must also trim its completeness claim, including on failed scans.
    mutating func trimIntervals(at now: Date, dailyRetention: TimeInterval,
                                hourlyHoles: [ActivityCoverageInterval], fineHoles: [ActivityCoverageInterval]) {
        func retained(_ minutes: Int, retention: TimeInterval, holes: [ActivityCoverageInterval]) -> [ActivityCoverageInterval] {
            let verified = intervals(bucketMinutes: minutes).filter { $0.through <= now }
            let retained = ActivityCoverageInterval.intersection(verified,
                [ActivityCoverageInterval(since: now.addingTimeInterval(-retention), through: now)])
            return ActivityCoverageInterval.subtracting(holes, from: retained)
        }
        dailyIntervals = retained(1440, retention: dailyRetention, holes: [])
        hourlyIntervals = retained(60, retention: min(dailyRetention, ActivityLedger.hourRetention), holes: hourlyHoles)
        fineIntervals = retained(5, retention: min(dailyRetention, ActivityLedger.fineRetention), holes: fineHoles)
        daily = dailyIntervals?.last
        hourly = hourlyIntervals?.last
        fine = fineIntervals?.last
    }

    static func parse(_ value: Any?) -> ActivityCoverage {
        guard let object = value as? [String: Any] else { return ActivityCoverage() }
        func interval(_ value: Any?) -> ActivityCoverageInterval? {
            guard let bounds = value as? [String: Any],
                  let since = parseTimestamp(bounds["since"]), let through = parseTimestamp(bounds["through"]),
                  since <= through else { return nil }
            return ActivityCoverageInterval(since: Date(timeIntervalSince1970: since), through: Date(timeIntervalSince1970: through))
        }
        func intervals(_ key: String) -> [ActivityCoverageInterval]? {
            guard let raw = object[key] else { return nil }
            guard let bounds = raw as? [Any] else { return [] }
            let parsed = bounds.compactMap(interval)
            return parsed.count == bounds.count ? ActivityCoverageInterval.merged(parsed) : []
        }
        let status = object["status"] as? String ?? "unknown"
        return ActivityCoverage(status: ["complete", "partial", "unknown"].contains(status) ? status : "unknown",
                                reason: object["reason"] as? String,
                                daily: interval(object["daily"]), hourly: interval(object["hourly"]), fine: interval(object["fine"]),
                                dailyIntervals: intervals("daily_intervals"), hourlyIntervals: intervals("hourly_intervals"),
                                fineIntervals: intervals("fine_intervals"), dailyHorizon: interval(object["daily_horizon"]),
                                hourlyHorizon: interval(object["hourly_horizon"]), fineHorizon: interval(object["fine_horizon"]))
    }

    /// Empty source runs revoke only supported recent history, never older received evidence.
    func syncSnapshot(now: Date) -> [String: Any] {
        var scoped = self
        if dailyIntervals?.isEmpty == true && daily == nil {
            scoped.dailyHorizon = .init(since: now.addingTimeInterval(-400 * 86400), through: now)
        }
        if hourlyIntervals?.isEmpty == true && hourly == nil {
            scoped.hourlyHorizon = .init(since: now.addingTimeInterval(-ActivityLedger.hourRetention), through: now)
        }
        if fineIntervals?.isEmpty == true && fine == nil {
            scoped.fineHorizon = .init(since: now.addingTimeInterval(-ActivityLedger.fineRetention), through: now)
        }
        return scoped.snapshot
    }

    var snapshot: [String: Any] {
        var result: [String: Any] = ["status": status]
        if let reason { result["reason"] = reason }
        let formatter = ISO8601DateFormatter()
        for (key, bounds) in [("daily", daily), ("hourly", hourly), ("fine", fine),
                              ("daily_horizon", dailyHorizon), ("hourly_horizon", hourlyHorizon), ("fine_horizon", fineHorizon)] {
            if let bounds {
                result[key] = ["since": formatter.string(from: bounds.since), "through": formatter.string(from: bounds.through)]
            }
        }
        for (key, intervals) in [("daily_intervals", dailyIntervals), ("hourly_intervals", hourlyIntervals), ("fine_intervals", fineIntervals)] {
            if let intervals {
                result[key] = intervals.map { ["since": formatter.string(from: $0.since), "through": formatter.string(from: $0.through)] }
            }
        }
        return result
    }
}

struct ActivityCoverageAssessment {
    let knownThrough: Date?
    let problems: [String]
    var intervals: [ActivityCoverageInterval] = []

    func contains(since start: Date, through end: Date) -> Bool {
        intervals.contains { $0.contains(since: start, through: end) }
    }
}

func hourDate(_ key: HourKey) -> Date? {
    var text = key
    if let fast = text.withUTF8({ bytes -> Date? in
        guard bytes.count == 13, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84 else { return nil }
        func number(_ start: Int, _ length: Int) -> Int? {
            var value = 0
            for index in start..<(start + length) {
                let digit = Int(bytes[index]) - 48
                guard digit >= 0, digit <= 9 else { return nil }
                value = value * 10 + digit
            }
            return value
        }
        guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2),
              (1...9999).contains(year), (1...12).contains(month), hour < 24 else { return nil }
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2: maxDay = (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        default: return nil
        }
        guard (1...maxDay).contains(day) else { return nil }
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = Int64(era * 146_097 + doe - 719_468)
        return Date(timeIntervalSince1970: Double(days * 86_400 + Int64(hour * 3_600)))
    }) {
        return fast
    }
    return hourDate(key, calendar: utcCalendar())
}

func hourDate(_ key: HourKey, calendar: Calendar) -> Date? {
    let parts = key.split { $0 == "-" || $0 == "T" }.compactMap { Int($0) }
    guard parts.count == 4 else { return nil }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3]))
}
