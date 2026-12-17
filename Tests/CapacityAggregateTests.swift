import Foundation

@main enum CapacityAggregateTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let range = now.addingTimeInterval(-86_400)...now.addingTimeInterval(21_600)
    static func check(_ value: @autoclosure () -> Bool, _ message: String) { precondition(value(), message) }
    static func entry(_ id: String = "session", used: Double? = 40, minutes: Int? = 300,
                      name: String? = nil, bucket: String = "main", reset: Double = 3_600) -> UsageEntry {
        .init(id: id, bucketId: bucket, bucketName: bucket,
              window: .init(usedPercent: used, windowDurationMins: minutes,
                            resetsAt: now.addingTimeInterval(reset).timeIntervalSince1970, periodName: name))
    }
    static func input(_ account: String = "a@example.test", provider: Provider = .codex,
                      workspace: String? = nil, entries: [UsageEntry] = [entry()],
                      age: Double = 0) -> CapacityOverviewModel.Input {
        .init(provider: provider, report: .init(entries: entries, plan: "Synthetic", accountType: workspace == nil ? nil : "team",
                                               workspace: workspace, account: account.isEmpty ? nil : account,
                                               accountIdentity: provider == .cursor && !account.isEmpty
                                                    ? ProviderAccountIdentity(cursorSubject: "synthetic-issuer|\(account)") : nil),
              observedAt: now.addingTimeInterval(-age), source: age > 0 ? .saved : .current, healthy: true)
    }
    static func sample(_ seconds: Double, used: Double, reset: Double = 3_600,
                       provenance: CapacityOverviewModel.Provenance = .observed) -> CapacityOverviewModel.Reading {
        .init(sample: .init(time: now.addingTimeInterval(seconds), used: used,
                           resetsAt: now.addingTimeInterval(reset).timeIntervalSince1970), provenance: provenance)
    }
    static func aggregate(_ inputs: [CapacityOverviewModel.Input]) -> [CapacityAggregate.Cohort] {
        CapacityAggregate.make(rows: CapacityOverviewModel.make(inputs, now: now).rows, now: now, range: range)
    }
    static func main() {
        comparableWindowsOnly()
        fixedMembershipAndIdentity()
        boundedAlignment()
        compactedIdleAlignment()
        provenanceAndBoundaries()
        missingAndZero()
        print("Capacity aggregate tests passed: comparable cohorts, fixed identities, bounded alignment, unknown coverage, provenance, and reset boundaries.")
    }
    static func comparableWindowsOnly() {
        let first = input(entries: [entry(used: 20), entry("week", used: 80, minutes: 10_080)])
        let second = input("b@example.test", provider: .claude,
                           entries: [entry(used: 60), entry("week", used: 40, minutes: 10_080)])
        let groups = aggregate([first, second])
        check(groups.count == 2 && groups.allSatisfy { $0.accountCount == 2 }, "5-hour and weekly windows have separate fixed cohorts")
        check(groups.first { $0.id == "standard/300" }?.points.last?.remaining == 60, "Session headroom averages 80 and 40, never sums")
        check(groups.first { $0.id == "standard/10080" }?.points.last?.remaining == 40, "Weekly headroom is independent of session")
        let billing = input("c@example.test", provider: .cursor, entries: [entry(minutes: 300, name: "Billing cycle")])
        check(aggregate([first, billing]).count == 3, "A named billing cycle cannot join a same-duration session cohort")
        let customA = input(entries: [entry(minutes: 43_200, name: "Billing cycle")])
        let customB = input("b@example.test", provider: .claude, entries: [entry(minutes: 43_200, name: "Billing cycle")])
        check(aggregate([customA, customB]).count == 2, "Arbitrary billing cohorts remain provider scoped")
        check(aggregate([input(entries: [entry(minutes: nil)])]).isEmpty, "Unspecified duration is not a comparable quota")
    }
    static func fixedMembershipAndIdentity() {
        let north = input(workspace: "North")
        let south = input(workspace: "South", entries: [entry(used: 80)])
        let group = aggregate([north, south])[0]
        check(group.accountCount == 2 && group.points.last?.remaining == 40, "Same-email independent workspaces each receive one weight")
        let absent = input("absent@example.test", entries: [entry(used: nil)])
        let partial = aggregate([north, absent])[0]
        check(partial.accountCount == 2 && partial.points.isEmpty, "An unknown member stays in the denominator without becoming zero or disappearing")
        let stale = input("stale@example.test", age: 7_200)
        check(aggregate([north, stale])[0].points.isEmpty, "Stale accounts with no aligned history block complete aggregate coverage")
        let anonymous = input("", entries: [entry(used: 100)])
        check(aggregate([north, anonymous])[0].accountCount == 1, "Unverified provider readings are not verified accounts")
        let multi = input(entries: [entry(used: 10), entry("second-session", used: 60)])
        check(aggregate([multi, input("b@example.test", entries: [entry(used: 20)])])[0].points.last?.remaining == 60,
              "Multiple same-period windows bind within one account without increasing its weight")
    }
    static func boundedAlignment() {
        var first = input(age: 60)
        var second = input("b@example.test")
        first.history["session"] = [sample(-600, used: 10), sample(-300, used: 20)]
        second.history["session"] = [sample(-590, used: 20), sample(-290, used: 30)]
        let points = aggregate([first, second])[0].points
        check(points.map(\.time) == [-590.0, -300, -290, -60].map { now.addingTimeInterval($0) },
              "Asynchronous observations align using past readings and stop at the earliest account cutoff")
        check(points.first?.remaining == 85 && points.allSatisfy { $0.time < now }, "No future reading or extrapolated now endpoint is invented")
        first = input(age: 1_200); second = input("b@example.test")
        second.history["session"] = [sample(-3_600, used: 20)]
        check(aggregate([first, second])[0].points.count == 1, "An offset at the compaction interval plus polling tolerance remains supported")
        second.history["session"] = [sample(-3_601, used: 20)]
        check(aggregate([first, second])[0].points.isEmpty, "An offset beyond the compaction interval plus polling tolerance stays unknown")
        let expired = input(entries: [entry(reset: 0)])
        check(aggregate([expired])[0].points.isEmpty, "A reset at the reading time is unconfirmed, not refilled capacity")
        first = input(entries: [entry(used: nil)])
        first.history["session"] = [sample(-200, used: 20, reset: -100)]
        second = input("b@example.test", age: 50)
        check(aggregate([first, second])[0].points.isEmpty, "Alignment never carries old usage through a reported reset")
    }
    static func compactedIdleAlignment() {
        var active = input(entries: [entry(used: 32)])
        active.history["session"] = stride(from: -3_600.0, through: -300, by: 300).enumerated().map {
            sample($0.element, used: 20 + Double($0.offset))
        }
        var idle = input("idle@example.test", entries: [entry(used: 10)])
        idle.history["session"] = [sample(-3_600, used: 10), sample(-1_800, used: 10)]
        let points = aggregate([active, idle])[0].points
        let expectedTimes = stride(from: -3_600.0, through: 0, by: 300).map { now.addingTimeInterval($0) }
        check(points.map(\.time) == expectedTimes,
              "Thirty-minute compacted idle samples support every five-minute active observation")
        check(Set(points.map(\.segment)).count == 1,
              "Compacted idle samples keep the complete cohort in one segment")
        check(points.first?.remaining == 85 && points.last?.remaining == 79,
              "Aligned cohort headroom averages current active and retained idle readings")

        idle.history["session"] = [sample(-3_600, used: 10)]
        let interrupted = aggregate([active, idle])[0].points
        check(!interrupted.contains { (-900.0 ... -300.0).contains($0.time.timeIntervalSince(now)) },
              "An idle gap beyond the compaction interval plus tolerance drops incomplete cohort points")
        check(interrupted.contains { $0.time == now.addingTimeInterval(-1_200) } && interrupted.last?.time == now,
              "The tolerance boundary stays supported and a new observed idle sample resumes the cohort")
        check(interrupted.first?.segment != interrupted.last?.segment,
              "An unsupported idle observation gap starts a new aggregate segment")
    }
    static func provenanceAndBoundaries() {
        var candidate = input()
        candidate.history["session"] = [sample(-5_400, used: 10), sample(-5_100, used: 20),
            sample(-4_800, used: 5), sample(-4_500, used: 10, reset: 3_000),
            sample(-4_200, used: 20, provenance: .legacy), sample(-3_900, used: 25), sample(-300, used: 30)]
        let points = aggregate([candidate])[0].points
        check(points.count == 7 && !points.contains { $0.time == now.addingTimeInterval(-4_200) }, "Legacy history never enters the average")
        check(points[0].segment == points[1].segment, "Contiguous verified readings stay connected")
        check(points[1].segment != points[2].segment, "A lower usage reading starts a new segment")
        check(points[2].segment != points[3].segment, "A changed reset cycle starts a new segment")
        check(points[3].segment != points[4].segment && points[4].segment != points[5].segment,
              "Provenance boundaries and unsupported observation gaps stay disconnected")
        candidate.history["session"] = [sample(-300, used: 20, provenance: .providerReading),
                                        sample(-200, used: 20, provenance: .earlierProvider)]
        check(aggregate([candidate])[0].points.count == 1, "Provider-only readings cannot enter an identified account average")
        candidate.forecasts["session"] = .init(quality: .ready, points: [.init(time: now.addingTimeInterval(300), used: 60)],
            evaluationPoints: [.init(time: now.addingTimeInterval(300), used: 60)],
            exhausts: nil, atReset: nil, coveredHours: 70, observedDays: 14, hourPattern: true, weekdayPattern: false,
            observedClockHours: 5, uncoveredFutureHours: 19)
        check(aggregate([candidate])[0].points.allSatisfy { $0.time <= now }, "Forecasts never enter observed headroom")
    }
    static func missingAndZero() {
        check(aggregate([]).isEmpty, "No accounts is not an aggregate zero")
        check(aggregate([input(entries: [entry(used: 100)])])[0].points.last?.remaining == 0,
              "A verified exhausted account is a genuine zero")
        var candidate = input(entries: [entry(used: nil)])
        candidate.history["session"] = [sample(-300, used: 30)]
        let points = aggregate([candidate])[0].points
        check(points.count == 1 && points[0].time < now, "An unknown latest reading does not reuse previous headroom as current")
        candidate.history["session"] = [sample(-400, used: .nan), sample(-300, used: 200)]
        check(aggregate([candidate])[0].points.isEmpty, "Invalid stored percentages cannot enter the average")
        candidate.history["session"] = [sample(-300, used: 20), sample(-300, used: 80)]
        check(aggregate([candidate])[0].points.isEmpty, "Conflicting same-time readings cannot choose an arbitrary account value")
        check(aggregate([input(age: -1)])[0].points.isEmpty, "Future-dated provider reads never enter history")
    }
}
