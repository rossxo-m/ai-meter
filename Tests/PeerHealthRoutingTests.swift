import Foundation

/// Peer failures retain historical quota but cannot certify current capacity.
@main enum PeerHealthRoutingTests {
    @MainActor static func main() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let entry = UsageEntry(id: "claude/week", bucketId: "claude", bucketName: "Claude",
            window: RateLimitWindow(usedPercent: 40, windowDurationMins: 10080,
                                    resetsAt: now.addingTimeInterval(3600).timeIntervalSince1970))
        var report = UsageReport(entries: [entry], plan: "Test", account: "peer@example.test")
        report.sourceUnavailable = true
        let stale = Router.liveSeat(.claude, report: report, now: now)
        precondition(stale?.stale == true && stale?.remaining == 60,
                     "A recent failed-origin reading is last-known quota, not a healthy seat")
        var healthy = report
        healthy.sourceUnavailable = false
        let fresh = Router.liveSeat(.claude, report: healthy, now: now)!
        precondition(abs(Router.availability(stale!) - Router.availability(fresh) * 0.85) < 0.0001,
                     "Failed-origin quota receives the existing stale availability penalty")
        report.account = nil
        precondition(Router.liveSeat(.claude, report: report, now: now) == nil,
                     "Failed-origin quota without account identity cannot route work")
        report.account = "peer@example.test"
        let input = CapacityOverviewModel.Input(provider: .claude, report: report, observedAt: now,
                                                source: .peer("Test PC"), healthy: true)
        let row = CapacityOverviewModel.make([input], now: now).rows[0]
        precondition(!row.fresh && row.remaining == nil && row.capacity == nil,
                     "Source failure overrides a recent timestamp and caller-supplied healthy flag")
        precondition(row.limits[0].reportedRemaining == 60 && row.reason.contains("Source unavailable"),
                     "Historical quota stays visible with explicit source failure")
        retryCadence(now: now)
        repeatedFailures(now: now)
        print("Peer health routing and polling tests passed")
    }

    private static func retryCadence(now: Date) {
        var schedule = PeerPollSchedule()
        let healthy = "100.64.0.1", recovering = "100.64.0.2"
        let hosts = [healthy, recovering, recovering]
        precondition(schedule.begin(hosts: hosts, at: now, force: true) == [healthy, recovering])
        precondition(schedule.isPolling)
        precondition(schedule.begin(hosts: hosts, at: now, force: true).isEmpty, "No duplicate in-flight request")
        schedule.finish(host: healthy, success: true)
        schedule.finish(host: recovering, success: false)
        precondition(!schedule.isPolling)
        precondition(schedule.begin(hosts: hosts, at: now.addingTimeInterval(29)).isEmpty)
        precondition(schedule.begin(hosts: hosts, at: now.addingTimeInterval(30)) == [recovering],
                     "A wake poll before the network returns retries at 30 seconds without repolling a healthy peer")
        schedule.finish(host: recovering, success: true)
        precondition(schedule.begin(hosts: hosts, at: now.addingTimeInterval(300)) == [healthy])
        schedule.finish(host: healthy, success: true)
        precondition(schedule.begin(hosts: hosts, at: now.addingTimeInterval(330)) == [recovering],
                     "A successful retry restores the healthy cadence")
        schedule.finish(host: recovering, success: true)

        precondition(schedule.begin(hosts: [healthy], at: now.addingTimeInterval(331)).isEmpty)
        precondition(schedule.begin(hosts: hosts, at: now.addingTimeInterval(332)) == [recovering],
                     "Removed hosts do not retain retry deadlines")
        schedule.finish(host: recovering, success: true)
        precondition(schedule.begin(hosts: [healthy], at: now.addingTimeInterval(299)) == [healthy],
                     "A backwards clock adjustment cannot delay polling indefinitely")
    }

    private static func repeatedFailures(now: Date) {
        var schedule = PeerPollSchedule()
        let host = "100.64.0.1"
        var startedAt = now
        precondition(schedule.begin(hosts: [host], at: startedAt) == [host])
        for delay in [30.0, 60.0, 120.0, 300.0, 300.0] {
            schedule.finish(host: host, success: false)
            precondition(schedule.begin(hosts: [host], at: startedAt.addingTimeInterval(delay - 1)).isEmpty)
            startedAt.addTimeInterval(delay)
            precondition(schedule.begin(hosts: [host], at: startedAt) == [host])
        }
        let wokeAt = startedAt.addingTimeInterval(5)
        precondition(schedule.begin(hosts: [host], at: wokeAt, force: true).isEmpty)
        schedule.finish(host: host, success: false)
        precondition(schedule.begin(hosts: [host], at: startedAt.addingTimeInterval(30)) == [host],
                     "Wake resets the backoff of a failed request already in flight")
    }
}
