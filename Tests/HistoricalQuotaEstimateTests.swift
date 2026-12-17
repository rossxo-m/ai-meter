import Foundation

@main enum HistoricalQuotaEstimateTests {
    private static let context = ActivityDayContext(timeZone: TimeZone(identifier: "America/New_York")!)
    private static let start = date("2026-11-07T12:00:00Z")
    private static let now = date("2026-11-08T12:00:00Z")

    static func main() {
        let samples = [reading(0, 10), reading(2, 12), reading(4, 15), reading(6, 20)]
        let series = reference(samples)
        let ledger = activity()
        let coverage = covered(start, start.addingTimeInterval(6 * 3_600))
        let result = estimate(series, ledger, coverage)!
        precondition(result.referenceID == series.id && result.referenceTitle == series.title &&
                     result.referenceProvenance == series.provenance && result.timeZone == context.timeZone)
        precondition(result.calibration.intervals == 3 && result.calibration.quotaPoints == 10 &&
                     result.calibration.from == samples.first!.time && result.calibration.through == samples.last!.time)
        near(result.calibration.rate.points, 0.015)
        near(result.calibration.rate.low, 0.0125)
        near(result.calibration.rate.high, 0.02)
        let labels = result.days.map(\.label)
        precondition(labels == ["2026-10-27", "2026-10-28", "2026-10-29", "2026-10-30", "2026-10-31", "2026-11-01", "2026-11-02", "2026-11-04"],
                     "Unresolved, overlapping, other timezone, missing, unfinished, and future days cannot become dated estimates")
        precondition(result.days[0].tokens == 10_000)
        near(result.days[0].daily.points, 150)
        precondition(result.days[0].rolling == nil && result.days[5].rolling == nil && result.days[7].rolling == nil)
        let rolling = result.days[6].rolling!
        near(rolling.points, 900)
        near(rolling.low, 750)
        near(rolling.high, 1_200)
        precondition(result.days[2].tokens == 0 && result.days[2].daily.points == 0,
                     "Only an explicit owned zero becomes zero")

        // Series selection and missing or explicitly uncovered hourly detail.
        precondition(HistoricalQuotaEstimate.supports(reference(samples, provider: .claude, scope: "claude/weekly_all")))
        precondition(HistoricalQuotaEstimate.supports(reference(samples, scope: "codex/secondary")))
        precondition(HistoricalQuotaEstimate.supports(reference(samples, scope: "base_model_inference/primary")))
        precondition(!HistoricalQuotaEstimate.supports(reference(samples, provider: .claude, scope: "fable/weekly_scoped")))
        precondition(!HistoricalQuotaEstimate.supports(reference(samples, prefix: "unattributed-v2")))
        precondition(!HistoricalQuotaEstimate.supports(reference(samples, prefix: "recovered")))
        precondition(!HistoricalQuotaEstimate.supports(reference(samples, minutes: 300)))
        let legacy = QuotaArchiveSeries(id: "account-v2/claude/17:demo@example.test0:0:/4:team|claude/weekly_all/minutes:10080",
            provider: .claude, title: "Legacy reference", provenance: "Account unverified", minutes: 10_080, samples: samples)
        precondition(estimate(legacy, ledger, coverage) == nil,
                     "Legacy display identities can mix organizations and must not calibrate a plan")
        for plan in ["0:", "3:", "3:   "] {
            let unknown = QuotaArchiveSeries(id: "account-v2/codex/17:demo@example.test0:0:/\(plan)|codex/primary/minutes:10080",
                provider: .codex, title: "Unknown plan", provenance: "Test", minutes: 10_080, samples: samples)
            precondition(estimate(unknown, ledger, coverage) == nil, "A reference must name a valid nonempty plan")
        }
        let hole = ActivityCoverage(status: "partial", hourly: coverage.hourly,
                                    hourlyIntervals: [.init(since: start, through: reading(3, 0).time),
                                                      .init(since: reading(3.25, 0).time, through: reading(6, 0).time)])
        precondition(estimate(series, ledger, hole) == nil, "Verified endpoints do not establish verified coverage between them")
        precondition(estimate(series, ledger, ActivityCoverage(status: "partial", hourly: coverage.hourly)) == nil)
        precondition(estimate(series, ledger, ActivityCoverage(status: "complete", daily: coverage.hourly)) == nil)
        var missing = ledger
        missing.hours = [:]
        precondition(estimate(series, missing, coverage) == nil)
        precondition(estimate(reference([reading(0, 10), reading(2, 12), reading(4, 14), reading(6, 16)]), ledger, coverage) == nil,
                     "Three tiny changes are insufficient")
        precondition(estimate(reference([reading(0, 10), reading(1, 15), reading(2, 20), reading(3, 25)]), ledger, coverage) == nil,
                     "An interval cannot be reused for several ratios")

        // Every intervening reading matters, even when both endpoints are compatible.
        for invalid in [reading(1, 99, resetOffset: 10), reading(1, 9), reading(1, 100), reading(1, .nan),
                        BurnHistory.Sample(time: reading(1, 0).time, used: 11, resetsAt: nil)] {
            precondition(estimate(reference(samples + [invalid]), ledger, coverage) == nil)
        }
        precondition(estimate(reference(samples + [reading(2, 30)]), ledger, coverage) == nil,
                     "Conflicting readings at the same instant must not train")
        precondition(estimate(reference(Array(samples.reversed()) + [samples[1]]), ledger, coverage) == result,
                     "Ordering and exact duplicates cannot alter the fit")

        // Endpoints within UTC hours use proportional overlap; out-of-interval
        // tokens in the same edge hour do not all get charged to that interval.
        let half = [reading(0.5, 10), reading(2.5, 12), reading(4.5, 15), reading(6.5, 20)]
        var halfLedger = ledger
        halfLedger.hours[hourKey(start)] = 300
        halfLedger.hours[hourKey(reading(6, 0).time)] = 300
        let halfFit = estimate(reference(half), halfLedger, covered(start, reading(7, 0).time))!
        near(halfFit.calibration.rate.points, 3.0 / 200)
        near(halfFit.calibration.rate.high, (3.0 / 200 + 5.0 / 300) / 2)
        print("Historical quota estimate tests passed: coverage, ownership, stable resets, missing dates, DST, unbounded equivalents, and uncertainty")
    }

    private static func activity() -> ActivityLedger {
        var ledger = ActivityLedger()
        for hour in 0..<6 { ledger.hours[hourKey(reading(Double(hour), 0).time)] = 100 }
        let days = date("2026-10-27T16:00:00Z")
        for offset in 0..<7 {
            let context = ActivityDayContext(timeZone: TimeZone(identifier: self.context.timeZone)!, reconstruction: offset < 5)
            let day = context.calendar.date(byAdding: .day, value: offset, to: days)!
            ledger.add(day, model: "fixture", .init(input: offset == 2 ? 0 : 10_000), now: days.addingTimeInterval(100 * 86_400), context: context)
        }
        ledger.add(day: "2026-11-03", model: "raw", .init(input: 30_000))
        ledger.add(day: "2026-10-27", model: "raw", .init(input: 30_000))
        let oldEnough = days.addingTimeInterval(100 * 86_400)
        ledger.add(date("2026-11-04T16:00:00Z"), model: "fixture", .init(input: 1), now: oldEnough, context: context)
        ledger.add(date("2026-11-05T16:00:00Z"), model: "fixture", .init(input: 1), now: oldEnough,
                   context: ActivityDayContext(timeZone: TimeZone(identifier: "Europe/London")!))
        ledger.add(date("2026-11-08T11:00:00Z"), model: "fixture", .init(input: 1), now: oldEnough, context: context)
        ledger.add(date("2026-11-09T16:00:00Z"), model: "fixture", .init(input: 1), now: oldEnough, context: context)
        let overlap = ledger.dayBuckets.values.first { $0.label == "2026-11-04" }!
        ledger.overlappingDayBuckets[overlap.id] = overlap
        return ledger
    }

    private static func estimate(_ series: QuotaArchiveSeries, _ ledger: ActivityLedger, _ coverage: ActivityCoverage) -> HistoricalQuotaEstimate.Result? {
        HistoricalQuotaEstimate.make(series: series, ledger: ledger, coverage: coverage, context: context, now: now)
    }

    private static func reference(_ samples: [BurnHistory.Sample], provider: Provider = .codex, scope: String = "codex/primary",
                                  prefix: String = "account-v2", minutes: Int = 10_080) -> QuotaArchiveSeries {
        let identity = provider == .claude ? "claude-owner-v1/7:account12:organization" : "17:demo@example.test0:0:"
        return QuotaArchiveSeries(id: "\(prefix)/\(provider.rawValue)/\(identity)/3:pro|\(scope)/minutes:\(minutes)", provider: provider,
                           title: "Synthetic weekly plan", provenance: "Test provenance", minutes: minutes, samples: samples)
    }

    private static func covered(_ since: Date, _ through: Date) -> ActivityCoverage {
        ActivityCoverage(status: "partial", hourly: .init(since: since, through: through),
                         hourlyIntervals: [.init(since: since, through: through)])
    }

    private static func reading(_ hour: Double, _ used: Double, resetOffset: Double = 0) -> BurnHistory.Sample {
        .init(time: start.addingTimeInterval(hour * 3_600), used: used,
              resetsAt: start.addingTimeInterval(2 * 86_400 + resetOffset).timeIntervalSince1970)
    }

    private static func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private static func near(_ actual: Double, _ expected: Double) {
        precondition(abs(actual - expected) < 1e-9, "Expected \(expected), got \(actual)")
    }
}
