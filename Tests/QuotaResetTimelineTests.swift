import Foundation

@main
enum QuotaResetTimelineTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }
    static func date(_ offset: Double) -> Date { now.addingTimeInterval(offset) }
    static func sample(_ offset: Double, _ used: Double, _ reset: Double? = nil) -> BurnHistory.Sample {
        .init(time: date(offset), used: used, resetsAt: reset.map { date($0).timeIntervalSince1970 })
    }
    static func markers(_ samples: [BurnHistory.Sample], legacy: [BurnHistory.Sample] = [],
                        provider: [BurnHistory.Sample] = [], minutes: Int? = 300,
                        current: RateLimitWindow? = nil, read: Date? = nil,
                        range: ClosedRange<Date> = date(-86_400)...date(3_600),
                        identified: Bool = true) -> [QuotaResetTimeline.Marker] {
        QuotaResetTimeline.markers(history: .init(verified: samples, legacyAccount: legacy, providerReference: provider),
            window: current ?? .init(usedPercent: nil, windowDurationMins: minutes, resetsAt: nil),
            observedAt: read, range: range, now: now, accountIdentified: identified)
    }

    static func main() {
        rolloverAndDrops()
        reportedSchedule()
        jitterAndRevisions()
        slidingAndGaps()
        provenance()
        staleAndFuture()
        malformedAndDuplicate()
        print("Quota reset timeline: \(checks) synthetic checks passed.")
    }

    static func rolloverAndDrops() {
        let actual = markers([sample(-900, 90, -600), sample(-300, 4, 17_400)])
        check(actual.count == 2, "A rollover has separate deadline and lower-reading evidence")
        let deadline = actual.first { $0.kind == .reportedReset }!
        check(deadline.time == date(-600) && deadline.scheduleState == .passedUnconfirmed,
              "A lower reading does not prove the exact deadline was the refill time")
        let drop = actual.first { $0.kind == .usageDrop }!
        check(drop.time == date(-300) && drop.observationBounds == date(-900)...date(-300),
              "The lower observation is the marker; the change time remains an interval")
        check(drop.usedBefore == 90 && drop.usedAfter == 4, "The evidence keeps the actual bounding values")
        let unscheduled = markers([sample(-900, 80, 1_800), sample(-300, 20, 1_800)])
        check(unscheduled.map(\.kind) == [.usageDrop], "A drop without a passed deadline is not a reset-credit redemption")
        check(unscheduled[0].detail.contains("cause are unknown"), "A drop does not claim a promo or banked reset")
        check(markers([sample(-900, 80), sample(-300, 81)]).isEmpty, "Nondecreasing usage creates no refill evidence")
    }

    static func reportedSchedule() {
        let values = markers([sample(-1_800, 70, -600)])
        check(values.count == 1 && values[0].kind == .reportedReset, "A deadline can be shown without a follow-up reading")
        check(values[0].scheduleState == .passedUnconfirmed && values[0].observationBounds == nil,
              "An elapsed deadline is unconfirmed, never an observed refill")
        let current = RateLimitWindow(usedPercent: 20, windowDurationMins: 300, resetsAt: date(1_800).timeIntervalSince1970)
        let future = markers([], current: current, read: date(-60))
        check(future.count == 1 && future[0].scheduleState == .upcoming, "The current report can supply one bounded future schedule")
        check(future[0].detail.contains("not a forecast"), "Upcoming reset schedule is explicit")
        check(markers([], current: current, read: now, range: date(-3_600)...date(600)).isEmpty,
              "Upcoming deadlines beyond the chart range are excluded")
        check(markers([sample(-900, 10, 1_800)]).isEmpty, "Old samples cannot invent an upcoming current schedule")
        let unknownUsage = RateLimitWindow(usedPercent: nil, windowDurationMins: 300, resetsAt: date(-600).timeIntervalSince1970)
        check(markers([], current: unknownUsage, read: date(-900)).count == 1,
              "A known reported deadline does not require a known usage percentage")
    }

    static func jitterAndRevisions() {
        let jitter = markers([sample(-2_000, 10, -600), sample(-1_500, 15, -600.8), sample(-1_000, 20, -599.4)])
        check(jitter.count == 1 && abs(jitter[0].time.timeIntervalSince(date(-599.4))) < 0.000_001,
              "Fixed-cycle rounding jitter has one actually reported deadline")
        check(jitter[0].reportedAt == date(-1_000), "Jitter keeps the newest evidence time")
        let revised = markers([sample(-2_000, 10, -1_000), sample(-1_500, 15, -500)])
        check(revised.count == 1 && revised[0].time == date(-500), "A revised pending schedule replaces its superseded deadline")
        let reverted = markers([sample(-2_000, 10, -1_800), sample(-1_500, 15, -500), sample(-900, 20, -1_800)])
        check(reverted.count == 1 && reverted[0].time == date(-1_800), "A reverted report also supersedes a pending schedule")
        let cycles = markers([sample(-3_000, 10, -2_500), sample(-2_000, 20, -1_500), sample(-1_000, 30, -500)])
        check(cycles.count == 3, "Individually reported historical boundaries survive")
        let missing = markers([sample(-80_000, 10, -79_000), sample(-500, 20, 1_000)])
        check(missing.count == 1, "A long gap never generates a periodic sequence of missed resets")
    }

    static func slidingAndGaps() {
        let sliding: [BurnHistory.Sample] = (0..<200).map { index in
            let offset = -20_000.0 + Double(index) * 60
            return sample(offset, 50, offset + 100)
        }
        check(markers(sliding, minutes: nil).isEmpty, "Unknown-duration sliding timestamps cannot become hundreds of resets")
        check(markers(sliding, minutes: 0).isEmpty, "Zero duration does not establish a fixed cycle")
        let current = RateLimitWindow(usedPercent: 50, windowDurationMins: nil, resetsAt: date(600).timeIntervalSince1970)
        check(markers(sliding, current: current, read: now).count == 1, "A sliding limit can show its one current reported future deadline")
        let long = markers([sample(-80_000, 90), sample(-60, 20)])
        check(long.count == 1 && long[0].observationBounds == date(-80_000)...date(-60),
              "A long-gap drop exposes the full uncertainty interval and does not estimate its time")
        let trimmed = markers([sample(-2_000, 90, -1_900), sample(-60, 20)], range: date(-300)...now)
        check(trimmed.count == 1 && trimmed.allSatisfy { (date(-300)...now).contains($0.time) }, "Only markers in the chart range are emitted")
        check(trimmed[0].observationBounds?.lowerBound == date(-2_000), "Trimming the chart does not falsify an observation time")
    }

    static func provenance() {
        let separated = markers([sample(-60, 5)], legacy: [sample(-600, 90)], provider: [sample(-1_200, 100)])
        check(separated.isEmpty, "A drop across provenance groups cannot establish a refill")
        let legacy = markers([], legacy: [sample(-900, 90, -600), sample(-300, 10, 1_000)])
        check(legacy.count == 1 && legacy[0].provenance == .earlierAccount, "Earlier account drops remain explicitly earlier-account evidence")
        check(legacy[0].kind == .usageDrop, "A current duration cannot establish fixed historical legacy deadlines")
        let unknown = markers([], provider: [sample(-900, 90, -600), sample(-300, 10, 1_000)])
        check(unknown.isEmpty, "Provider-reference readings may mix accounts and cannot support reset inference")
        check(markers([sample(-900, 90), sample(-300, 10)], identified: false).isEmpty,
              "An unidentified current provider series cannot establish account continuity")
        let deadline = markers([sample(-900, 90, -600)], identified: false)
        check(deadline.count == 1 && deadline[0].provenance == .providerReading,
              "An explicitly reported provider deadline retains its unverified ownership")
        let accountA = markers([sample(-900, 90)])
        let accountB = markers([sample(-300, 10)])
        check(accountA.isEmpty && accountB.isEmpty, "Separately scoped identities never compare their readings")
    }

    static func staleAndFuture() {
        let current = RateLimitWindow(usedPercent: 60, windowDurationMins: 300, resetsAt: date(-600).timeIntervalSince1970)
        let stale = markers([], current: current, read: date(-1_800))
        check(stale.count == 1 && stale[0].readingIsStale && stale[0].scheduleState == .passedUnconfirmed,
              "A stale current reading cannot confirm its elapsed reset")
        check(markers([sample(-900, 90), sample(60, 5, -600)]).isEmpty, "Future observations are ignored")
        check(markers([], current: current, read: date(60)).isEmpty, "A report from the future supplies no evidence")
        check(markers([sample(-900, 90), sample(-60, 5)], read: date(-600)).isEmpty,
              "Samples newer than the report age cannot leak into a saved-account chart")
        check(markers([], current: current).isEmpty, "A report with unknown read time supplies no timestamped evidence")
    }

    static func malformedAndDuplicate() {
        let duplicate = markers([sample(-900, 90), sample(-300, 5), sample(-300, 95)])
        check(duplicate.isEmpty, "Last valid duplicate wins without a fabricated same-instant drop")
        let overwritten = RateLimitWindow(usedPercent: 95, windowDurationMins: 300, resetsAt: nil)
        check(markers([sample(-900, 90), sample(-300, 5)], current: overwritten, read: date(-300)).isEmpty,
              "The actual report wins a duplicate timestamp over retained history")
        let bad: [BurnHistory.Sample] = [sample(-900, .nan), sample(-800, .infinity), sample(-700, -1), sample(-600, 101),
            .init(time: Date(timeIntervalSince1970: .nan), used: 90, resetsAt: nil),
            .init(time: date(-500), used: 90, resetsAt: .infinity), sample(-60, 20)]
        check(markers(bad).isEmpty, "Nonfinite timestamps, reset values, and invalid percentages cannot create evidence")
        let valid = markers([sample(-900, 90, -600), sample(-60, 5)])
        check(Set(valid.map(\.id)).count == valid.count, "Marker identifiers remain unique within one scoped limit")
        check(valid.allSatisfy { $0.time.timeIntervalSince1970.isFinite }, "All marker timestamps are finite")
    }
}
