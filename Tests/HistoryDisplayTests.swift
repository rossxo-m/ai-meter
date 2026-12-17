import Foundation

/// Only synthetic observations; linked provider I/O fails closed in ForecastAuditSupport.
@main enum HistoryDisplayTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func entry(used: Double = 40, minutes: Int? = 300, reset: Date = now.addingTimeInterval(7_200),
                      id: String = "main/session") -> UsageEntry {
        UsageEntry(id: id, bucketId: "main", bucketName: "Main",
                   window: RateLimitWindow(usedPercent: used, windowDurationMins: minutes, resetsAt: reset.timeIntervalSince1970))
    }

    static func report(_ value: UsageEntry = entry(), account: String? = "sample@example.test",
                       plan: String = "Team", workspace: String = "Sample") -> UsageReport {
        UsageReport(entries: [value], plan: plan, accountType: "team", workspace: workspace, account: account)
    }

    static func sample(_ offset: Double, used: Double, resetOffset: Double = 7_200) -> BurnHistory.Sample {
        .init(time: now.addingTimeInterval(offset), used: used, resetsAt: now.addingTimeInterval(resetOffset).timeIntervalSince1970)
    }

    static func key(_ value: UsageReport, version: Int) -> String {
        let identity = CachedAccount.identity(value)!
        if version == 1 { return "account/claude/\(identity)" }
        let plan = value.plan!.lowercased()
        return "account-v2/claude/\(identity)/\(plan.utf8.count):\(plan)"
    }

    @MainActor static func main() throws {
        previousCycles()
        slidingResets()
        identityAndWindowIsolation()
        try provenanceAndBounds()
        print("Retained history display: \(checks) synthetic checks passed.")
    }

    @MainActor static func previousCycles() {
        let history = BurnHistory(url: nil)
        let before = report(entry(used: 80, reset: now.addingTimeInterval(-7_200)))
        let current = report()
        history.record(.claude, report: before, at: now.addingTimeInterval(-10_800))
        history.record(.claude, report: current, at: now)
        let cycle = history.displayHistory(.claude, window: current.entries[0], report: current, observedAt: now)
        let samples = history.samples, cadence = history.cadence
        let retained = history.retainedHistory(.claude, window: current.entries[0], report: current, observedAt: now, now: now)
        check(retained.verified.map(\.used) == [80, 40], "History preserves readings across a genuine reset and usage decrease")
        check(cycle.verified.map(\.used) == [40], "The existing cycle view remains limited to the current instance")
        check(history.displayHistory(.claude, window: current.entries[0], report: current, observedAt: now) == cycle,
              "Reading history cannot change the cycle display")
        check(history.samples == samples && history.cadence == cadence, "History lookup never changes samples or forecast cadence")
        check(history.workCapacity(.claude, report: current, updatedAt: now, now: now) == nil,
              "Displaying older cycles cannot create capacity evidence")
    }

    @MainActor static func slidingResets() {
        let history = BurnHistory(url: nil)
        for index in 0..<4 {
            let time = now.addingTimeInterval(Double(index - 3) * 300)
            let value = report(entry(used: Double(index + 10), minutes: nil, reset: time.addingTimeInterval(18_000)), account: nil)
            history.record(.antigravity, report: value, at: time)
        }
        let current = report(entry(used: 13, minutes: nil, reset: now.addingTimeInterval(18_000)), account: nil)
        let cycle = history.current(.antigravity, window: current.entries[0], report: current)
        let retained = history.retainedHistory(.antigravity, window: current.entries[0], report: current, now: now)
        check(retained.verified.count == 4, "Sliding-reset observations remain visible as provider history")
        check(cycle.count == 1 && history.current(.antigravity, window: current.entries[0], report: current) == cycle,
              "Sliding-reset history does not broaden exact matching in the current cycle")
        check(retained.legacyAccount.isEmpty, "An unidentified provider cannot acquire account provenance")
        check(history.cadenceHours(.antigravity, window: current.entries[0], report: current).isEmpty,
              "Unidentified history remains unavailable to account forecasts")
    }

    @MainActor static func identityAndWindowIsolation() {
        let history = BurnHistory(url: nil)
        let target = report()
        history.record(.claude, report: target, at: now)
        let others = [report(account: "other@example.test"), report(plan: "Other"), report(workspace: "Elsewhere"),
                      report(entry(minutes: 10_080)), report(entry(id: "main/week"))]
        for other in others {
            history.record(.claude, report: other, at: now.addingTimeInterval(-300))
            let retained = history.retainedHistory(.claude, window: other.entries[0], report: other, now: now)
            check(retained.verified.count == 1 && retained.verified[0].time == now.addingTimeInterval(-300),
                  "Verified history is scoped by account, workspace, plan, window id and duration")
        }
        check(history.retainedHistory(.claude, window: target.entries[0], report: target, now: now).verified.count == 1,
              "Other namespaces cannot expand the selected account history")
        check(history.retainedHistory(.codex, window: target.entries[0], report: target, now: now).verified.isEmpty,
              "Providers cannot borrow another provider's history")
    }

    @MainActor static func provenanceAndBounds() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("burn-history.plist")
        let target = report()
        let recent = sample(-600, used: 30), latest = sample(0, used: 40), future = sample(600, used: 50)
        let old = sample(-86_400, used: 75, resetOffset: -80_000)
        let oldest = sample(-172_800, used: 60, resetOffset: -160_000)
        let quarantine = sample(-1_800, used: 25)
        let stored: [String: [String: [BurnHistory.Sample]]] = [
            key(target, version: 2): ["main/session/minutes:300": [latest, recent, future, recent]],
            key(target, version: 1): ["main/session": [old, recent]],
            "claude": ["main/session": [latest, oldest, old, recent]],
            "unattributed-v2/claude": ["main/session/minutes:300": [quarantine]]
        ]
        try PropertyListEncoder().encode(stored).write(to: url)
        let history = BurnHistory(url: url, now: now)
        defer { history.flush() }
        history.flush()
        let fileBefore = try Data(contentsOf: url)
        let samplesBefore = history.samples, cadenceBefore = history.cadence
        let retained = history.retainedHistory(.claude, window: target.entries[0], report: target, observedAt: now, now: now)
        check(retained.verified == [recent, latest], "Verified samples are sorted, deduplicated and exclude future readings")
        check(retained.legacyAccount == [old], "Exact account history preserves earlier resets without duplicate verified timestamps")
        check(retained.providerReference == [oldest, quarantine], "Provider history is separate and excludes observations already shown with stronger provenance")
        let stale = history.retainedHistory(.claude, window: target.entries[0], report: target,
                                            observedAt: now.addingTimeInterval(-300), now: now)
        check(stale.verified == [recent], "A stale report cannot display subsequent observations")
        let futureReport = history.retainedHistory(.claude, window: target.entries[0], report: target,
                                                   observedAt: now.addingTimeInterval(1_800), now: now)
        check(futureReport == retained, "Now bounds history even if the supplied report time is in the future")
        let other = report(account: "other@example.test")
        let otherHistory = history.retainedHistory(.claude, window: other.entries[0], report: other, now: now)
        check(otherHistory.verified.isEmpty && otherHistory.legacyAccount.isEmpty,
              "Provider reference data never assigns account ownership to a different login")
        check(history.samples == samplesBefore && history.cadence == cadenceBefore, "All provenance lookups leave predictive storage unchanged")
        let fileAfter = try Data(contentsOf: url)
        check(fileAfter == fileBefore, "Historical display never rewrites the cache")
    }
}
