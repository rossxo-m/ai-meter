import Foundation

/// Display-only conversion of recorded device activity at the rate seen beside
/// one saved weekly quota series. It cannot establish account ownership, actual
/// historical quota, or reset times.
enum HistoricalQuotaEstimate {
    struct Value: Codable, Equatable, Sendable {
        let points: Double
        let low: Double
        let high: Double
    }

    struct Day: Codable, Equatable, Identifiable, Sendable {
        let date: Date
        let label: String
        let tokens: Int64
        let daily: Value
        let rolling: Value?
        var id: Date { date }
    }

    struct Calibration: Codable, Equatable, Sendable {
        let intervals: Int
        let quotaPoints: Double
        let from: Date
        let through: Date
        /// Median points per token and the middle half of observed rates.
        let rate: Value
    }

    struct Result: Codable, Equatable, Sendable {
        let referenceID: String
        let referenceTitle: String
        let referenceProvenance: String
        let calibration: Calibration
        let days: [Day]
        let timeZone: String
    }

    private struct Interval {
        let start: Date
        let end: Date
        let change: Double
        let tokens: Double
    }

    static func supports(_ series: QuotaArchiveSeries) -> Bool {
        guard series.minutes == 10_080,
              series.id.hasPrefix("account-v2/\(series.provider.rawValue)/"),
              let separator = series.id.lastIndex(of: "|"),
              let account = QuotaArchiveSeries.accountPlan(String(series.id[..<separator])),
              !account.plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let window = series.id[series.id.index(after: separator)...]
        switch series.provider {
        case .codex:
            return ["codex/primary/minutes:10080", "codex/secondary/minutes:10080",
                    "base_model_inference/primary/minutes:10080"].contains(String(window))
        case .claude:
            // Legacy display identities can contain readings from different
            // organizations. Keep them visible, but do not train a reference fit.
            return account.identity.hasPrefix("account-v2/claude/claude-owner-v1/") &&
                window == "claude/weekly_all/minutes:10080"
        default: return false
        }
    }

    static func make(series: QuotaArchiveSeries, ledger: ActivityLedger, coverage: ActivityCoverage,
                     context: ActivityDayContext, now: Date) -> Result? {
        guard supports(series), now.timeIntervalSince1970.isFinite,
              TimeZone(identifier: context.timeZone) != nil, !ledger.hours.isEmpty,
              ledger.accountingDetailUnavailable != true else { return nil }
        let intervals = calibrationIntervals(series.samples, hours: ledger.hours, coverage: coverage, now: now)
        let quotaPoints = intervals.reduce(0) { $0 + $1.change }
        guard intervals.count >= 3, quotaPoints >= 10,
              let first = intervals.first, let last = intervals.last else { return nil }
        let ratios = intervals.map { $0.change / $0.tokens }.sorted()
        let rate = Value(points: quantile(0.5, ratios), low: quantile(0.25, ratios), high: quantile(0.75, ratios))
        let calibration = Calibration(intervals: intervals.count, quotaPoints: quotaPoints,
                                      from: first.start, through: last.end, rate: rate)
        let days = estimateDays(ledger, context: context, now: now, rate: rate)
        guard !days.isEmpty else { return nil }
        return Result(referenceID: series.id, referenceTitle: series.title, referenceProvenance: series.provenance,
                      calibration: calibration, days: days, timeZone: context.timeZone)
    }

    private static func quantile(_ p: Double, _ sorted: [Double]) -> Double {
        let index = p * Double(sorted.count - 1)
        let lower = Int(index.rounded(.down)), upper = Int(index.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (index - Double(lower))
    }

    private static func calibrationIntervals(_ samples: [BurnHistory.Sample], hours: [HourKey: Int64],
                                             coverage: ActivityCoverage, now: Date) -> [Interval] {
        guard samples.allSatisfy({ $0.time.timeIntervalSince1970.isFinite }) else { return [] }
        let known = coverage.intervals(bucketMinutes: 60).filter {
            $0.since.timeIntervalSince1970.isFinite && $0.through <= now
        }
        guard !known.isEmpty else { return [] }
        let ordered = samples.sorted { $0.time < $1.time }
        var result: [Interval] = [], run: [BurnHistory.Sample] = []
        var index = 0, bound = 0
        while index < ordered.count && bound < known.count {
            let sample = ordered[index]
            var conflicts = false
            index += 1
            while index < ordered.count && ordered[index].time == sample.time {
                conflicts = conflicts || ordered[index] != sample
                index += 1
            }
            while bound < known.count && known[bound].through < sample.time { bound += 1 }
            let usable = !conflicts && valid(sample, now: now)
            if !run.isEmpty, (bound == known.count || !known[bound].contains(since: run[0].time, through: sample.time)
                || !usable || !continues(run, with: sample)) {
                fit(run, hours: hours, into: &result)
                run.removeAll(keepingCapacity: true)
            }
            if usable, bound < known.count, known[bound].since <= sample.time {
                run.append(sample)
            }
        }
        fit(run, hours: hours, into: &result)
        return result
    }

    private static func valid(_ sample: BurnHistory.Sample, now: Date) -> Bool {
        guard QuotaArchiveState.valid(sample, now: now), sample.used < 100,
              let reset = sample.resetsAt else { return false }
        let time = sample.time.timeIntervalSince1970
        return time <= reset && time >= reset - 604_801
    }

    private static func continues(_ run: [BurnHistory.Sample], with next: BurnHistory.Sample) -> Bool {
        guard let first = run.first, let last = run.last, let reset = next.resetsAt,
              let anchor = first.resetsAt, let previousReset = last.resetsAt else { return false }
        return (0..<100).contains(next.used) && next.used >= last.used && abs(anchor - reset) <= 1 &&
            abs(previousReset - reset) <= 1 && next.time.timeIntervalSince1970 <= min(anchor, previousReset, reset)
    }

    /// Find disjoint intervals in chronological order. Within a monotone run
    /// the earliest qualifying endpoint never moves backward as its start moves.
    private static func fit(_ run: [BurnHistory.Sample], hours: [HourKey: Int64], into result: inout [Interval]) {
        var first = 0, last = 1
        while first < run.count - 1 {
            last = max(last, first + 1)
            let start = run[first]
            while last < run.count, (run[last].time.timeIntervalSince(start.time) < 7_200 || run[last].used - start.used < 2) { last += 1 }
            guard last < run.count else { break }
            let end = run[last]
            if end.time.timeIntervalSince(start.time) <= 43_200,
               let tokens = hourlyTokens(hours, since: start.time, through: end.time), tokens > 0 {
                result.append(Interval(start: start.time, end: end.time, change: end.used - start.used, tokens: tokens))
                first = last
            } else { first += 1 }
        }
    }

    /// Partial first/last UTC hours assume a uniform pace within the bucket.
    /// Missing hours inside a verified interval contribute no recorded tokens.
    private static func hourlyTokens(_ hours: [HourKey: Int64], since start: Date, through end: Date) -> Double? {
        let calendar = utcCalendar()
        let first = floor(start.timeIntervalSince1970 / 3_600) * 3_600
        var hour = Date(timeIntervalSince1970: first), tokens = 0.0
        while hour < end {
            let next = hour.addingTimeInterval(3_600)
            let share = min(end, next).timeIntervalSince(max(start, hour)) / 3_600
            let count = hours[hourKey(hour, calendar: calendar)] ?? 0
            guard count >= 0 else { return nil }
            tokens += Double(count) * share
            hour = next
        }
        return tokens
    }

    private static func estimateDays(_ ledger: ActivityLedger, context: ActivityDayContext, now: Date, rate: Value) -> [Day] {
        guard ledger.hasValidDayEvidence else { return [] }
        let calendar = context.calendar
        var dated: [Date: (label: String, tokens: Int64)] = [:]
        var rejected: Set<Date> = []
        for bucket in ledger.dayBuckets.values where bucket.context.timeZone == context.timeZone && bucket.end <= now {
            guard !rejected.contains(bucket.start) else { continue }
            let (sum, overflow) = (dated[bucket.start]?.tokens ?? 0).addingReportingOverflow(bucket.total)
            if overflow { rejected.insert(bucket.start); dated[bucket.start] = nil }
            else { dated[bucket.start] = (bucket.label, sum) }
        }
        func equivalent(_ tokens: Int64) -> Value {
            let n = Double(tokens)
            return Value(points: n * rate.points, low: n * rate.low, high: n * rate.high)
        }
        return dated.keys.sorted().compactMap { date in
            guard let day = dated[date] else { return nil }
            var total = day.tokens, complete = true
            for offset in 1...6 {
                guard let earlier = calendar.date(byAdding: .day, value: -offset, to: date),
                      let recorded = dated[calendar.startOfDay(for: earlier)] else { complete = false; break }
                let (sum, overflow) = total.addingReportingOverflow(recorded.tokens)
                guard !overflow else { complete = false; break }
                total = sum
            }
            return Day(date: date, label: day.label, tokens: day.tokens, daily: equivalent(day.tokens),
                       rolling: complete ? equivalent(total) : nil)
        }
    }
}
