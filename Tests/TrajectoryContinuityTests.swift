import Foundation

/// Synthetic caches only; provider I/O and the real application cache are unavailable.
@main
enum TrajectoryContinuityTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let reset = now.addingTimeInterval(2 * 86_400)
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func entry(used: Double = 30, minutes: Int? = 10_080, reset: Date? = reset) -> UsageEntry {
        UsageEntry(id: "main/week", bucketId: "main", bucketName: "Main",
                   window: RateLimitWindow(usedPercent: used, windowDurationMins: minutes,
                                           resetsAt: reset?.timeIntervalSince1970))
    }

    static func report(_ value: UsageEntry = entry(), account: String? = "sample@example.test",
                       workspace: String = "Sample", plan: String = "Team") -> UsageReport {
        UsageReport(entries: [value], plan: plan, accountType: "team", workspace: workspace, account: account)
    }

    static func sample(_ offset: Double, used: Double, reset: Date = reset) -> BurnHistory.Sample {
        .init(time: now.addingTimeInterval(offset), used: used, resetsAt: reset.timeIntervalSince1970)
    }

    static func legacyKey(_ value: UsageReport) -> String {
        "account/claude/" + CachedAccount.identity(value)!
    }

    static func temporaryCache() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("burn-history.plist")
    }

    static func write(_ samples: [String: [String: [BurnHistory.Sample]]], to url: URL) throws {
        try PropertyListEncoder().encode(samples).write(to: url)
    }

    @MainActor static func main() throws {
        try upgradeContinuity()
        try legacyIsolation()
        resetContinuity()
        unknownDuration()
        try restartContinuity()
        try predictionIsolation()
        print("Trajectory continuity: \(checks) synthetic checks passed.")
    }

    @MainActor static func upgradeContinuity() throws {
        let url = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let value = report()
        let old = [sample(-5_400, used: 10), sample(-3_600, used: 15), sample(-1_800, used: 20)]
        let older = [sample(-9_000, used: 5), sample(-7_200, used: 8)]
        let saved = [legacyKey(value): ["main/week": old], "claude": ["main/week": older + old]]
        try write(saved, to: url)
        let original = try Data(contentsOf: url)
        let history = BurnHistory(url: url, now: now)
        defer { history.flush() }
        let before = history.displayHistory(.claude, window: value.entries[0], report: value, observedAt: now)
        check(before.verified.isEmpty && before.legacyAccount == old, "Upgrade displays account history before the first v2 poll")
        check(before.providerReference == older, "Earlier provider-only data remains a separate unverified reference")
        check(history.current(.claude, window: value.entries[0], report: value).isEmpty, "Display recovery cannot become verified samples")
        check(history.cadenceHours(.claude, window: value.entries[0], report: value).isEmpty, "Legacy history never creates account cadence")
        check(tryData(url) == original, "Display lookup does not rewrite a legacy cache")

        history.record(.claude, report: value, at: now)
        let display = history.displayHistory(.claude, window: value.entries[0], report: value, observedAt: now)
        check(display.verified.map(\.used) == [30] && display.legacyAccount == old, "New recording preserves the visible legacy trajectory separately")
        check(history.samples[legacyKey(value)]?["main/week"] == old, "Legacy originals are unchanged")
        history.flush()
        let restarted = BurnHistory(url: url, now: now)
        defer { restarted.flush() }
        check(restarted.displayHistory(.claude, window: value.entries[0], report: value, observedAt: now) == display,
              "Display recovery is stable after restart")
        restarted.record(.claude, report: value, at: now)
        check(restarted.samples == history.samples, "Duplicate recording after restart does not duplicate history")
    }

    static func tryData(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    @MainActor static func legacyIsolation() throws {
        let url = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let value = report()
        let old = [sample(-3_600, used: 10), sample(-1_800, used: 20)]
        try write([legacyKey(value): ["main/week": old], "claude": ["main/week": old]], to: url)
        let history = BurnHistory(url: url, now: now)
        defer { history.flush() }
        for other in [report(account: "other@example.test"), report(workspace: "Elsewhere"), report(account: nil)] {
            let display = history.displayHistory(.claude, window: other.entries[0], report: other, observedAt: now)
            check(display.legacyAccount.isEmpty && display.verified.isEmpty, "A shared reset cannot establish legacy ownership")
        }
        let resetChanged = entry(reset: reset.addingTimeInterval(60))
        check(history.displayHistory(.claude, window: resetChanged, report: value, observedAt: now).legacyAccount.isEmpty,
              "A genuine reset cannot recover the preceding window")
        check(history.displayHistory(.claude, window: entry(used: 5), report: value, observedAt: now).legacyAccount.isEmpty,
              "A quota drop cannot bridge legacy and current usage")
        check(history.displayHistory(.claude, window: value.entries[0], report: value,
                                     observedAt: now.addingTimeInterval(3_600)).legacyAccount.isEmpty,
              "An unobserved upgrade gap beyond one hour is not joined")
        check(history.displayHistory(.claude, window: entry(minutes: 300), report: value, observedAt: now).legacyAccount.isEmpty,
              "Historical readings before a shorter window began cannot be reused")

        history.record(.claude, report: report(entry(used: 22), plan: "Other"), at: now.addingTimeInterval(-900))
        check(history.displayHistory(.claude, window: value.entries[0], report: value, observedAt: now).legacyAccount.isEmpty,
              "Recorded intervening plan evidence rejects an ambiguous legacy bridge")

        history.flush()
        try write([legacyKey(value): ["main/week": old]], to: url)
        let durationChanged = BurnHistory(url: url, now: now)
        defer { durationChanged.flush() }
        durationChanged.record(.claude, report: report(entry(used: 22, minutes: 20_160)), at: now.addingTimeInterval(-900))
        durationChanged.flush()
        check(durationChanged.displayHistory(.claude, window: value.entries[0], report: value, observedAt: now).legacyAccount.isEmpty,
              "Recorded intervening duration evidence rejects an ambiguous legacy bridge")
    }

    @MainActor static func resetContinuity() {
        for jitter in [-1.0, 1.0] {
            let history = BurnHistory(url: nil)
            let first = report(entry(used: 10))
            let second = report(entry(used: 12, reset: reset.addingTimeInterval(jitter)))
            history.record(.claude, report: first, at: now)
            history.record(.claude, report: second, at: now.addingTimeInterval(1_800))
            check(history.current(.claude, window: second.entries[0], report: second).map(\.used) == [10, 12],
                  "One-second reset rounding preserves the visible run in either direction")
            check(abs(history.cadenceHours(.claude, window: second.entries[0], report: second).reduce(0) { $0 + $1.points } - 2) < 1e-9,
                  "One-second reset rounding preserves observed cadence")
            let changed = report(entry(used: 13, reset: reset.addingTimeInterval(60)))
            history.record(.claude, report: changed, at: now.addingTimeInterval(3_600))
            check(history.current(.claude, window: changed.entries[0], report: changed).map(\.used) == [13],
                  "A real reset starts a new visible run")
            check(abs(history.cadenceHours(.claude, window: changed.entries[0], report: changed).reduce(0) { $0 + $1.points } - 2) < 1e-9,
                  "Cadence never measures a change across a reset")
        }
        let history = BurnHistory(url: nil)
        for index in 0...2 {
            history.record(.claude, report: report(entry(used: Double(10 + index), reset: reset.addingTimeInterval(Double(index)))),
                           at: now.addingTimeInterval(Double(index) * 1_800))
        }
        let drifted = report(entry(used: 12, reset: reset.addingTimeInterval(2)))
        check(history.current(.claude, window: drifted.entries[0], report: drifted).map(\.used) == [12],
              "Repeated one-second shifts do not transitively join a sliding reset")
        check(abs(history.cadenceHours(.claude, window: drifted.entries[0], report: drifted).reduce(0) { $0 + $1.points } - 1) < 1e-9,
              "Cadence also uses a stable instance anchor")
        for other in [report(account: "other@example.test"), report(plan: "Other"), report(workspace: "Elsewhere"), report(entry(minutes: 20_160))] {
            check(history.current(.claude, window: other.entries[0], report: other).isEmpty &&
                  history.cadenceHours(.claude, window: other.entries[0], report: other).isEmpty,
                  "Account, workspace, plan and duration namespaces remain separate")
        }
        let passed = BurnHistory(url: nil)
        passed.record(.claude, report: report(entry(used: 10, reset: now.addingTimeInterval(60))), at: now)
        passed.record(.claude, report: report(entry(used: 11, reset: now.addingTimeInterval(61))), at: now.addingTimeInterval(61))
        check(passed.cadenceHours(.claude, window: entry(), report: report()).isEmpty,
              "A one-second reset change cannot bridge an interval past the previous reset")
    }

    @MainActor static func unknownDuration() {
        let history = BurnHistory(url: nil)
        let first = report(entry(used: 10, minutes: nil))
        let exact = report(entry(used: 12, minutes: nil))
        let moved = report(entry(used: 13, minutes: nil, reset: reset.addingTimeInterval(1)))
        history.record(.claude, report: first, at: now)
        history.record(.claude, report: exact, at: now.addingTimeInterval(1_800))
        check(history.current(.claude, window: exact.entries[0], report: exact).count == 2, "Unknown duration permits exact reset matching")
        history.record(.claude, report: moved, at: now.addingTimeInterval(3_600))
        check(history.current(.claude, window: moved.entries[0], report: moved).map(\.used) == [13], "Unknown-duration resets receive no rounding tolerance")
        check(abs(history.cadenceHours(.claude, window: moved.entries[0], report: moved).reduce(0) { $0 + $1.points } - 2) < 1e-9,
              "Sliding unknown-duration resets never form a cadence interval")
    }

    @MainActor static func restartContinuity() throws {
        let url = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let history = BurnHistory(url: url, now: now)
        defer { history.flush() }
        let hour = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 3_600) * 3_600)
        for index in 0...4 {
            history.record(.claude, report: report(entry(used: Double(10 + index), reset: reset.addingTimeInterval(Double(index % 2)))),
                           at: hour.addingTimeInterval(Double(index) * 1_800))
        }
        history.flush()
        let expected = history.cadence
        let cadenceURL = url.deletingLastPathComponent().appendingPathComponent("burn-cadence.plist")
        var incomplete = expected
        for series in incomplete.keys {
            for window in incomplete[series]!.keys {
                incomplete[series]![window] = incomplete[series]![window]!.map {
                    BurnHistory.CadenceHour(start: $0.start, points: 0, coveredSeconds: 0)
                }
            }
        }
        try PropertyListEncoder().encode(incomplete).write(to: cadenceURL)
        let recovered = BurnHistory(url: url, now: hour.addingTimeInterval(7_200))
        defer { recovered.flush() }
        check(recovered.cadence == expected, "Retained readings repair missing jitter intervals in covered hours")
        recovered.flush()
        let once = try Data(contentsOf: cadenceURL)
        let restarted = BurnHistory(url: url, now: hour.addingTimeInterval(7_200))
        defer { restarted.flush() }
        restarted.flush()
        check(restarted.cadence == expected && tryData(cadenceURL) == once, "Cadence reconstruction is idempotent")
        try PropertyListEncoder().encode([String: [String: [BurnHistory.CadenceHour]]]()).write(to: cadenceURL)
        let missing = BurnHistory(url: url, now: hour.addingTimeInterval(7_200))
        defer { missing.flush() }
        missing.flush()
        check(missing.cadence == expected, "An empty cadence file recovers verified jitter continuity")
    }

    @MainActor static func predictionIsolation() throws {
        let url = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let value = report()
        try write([legacyKey(value): ["main/week": [sample(-3_600, used: 10), sample(-1_800, used: 20)]]], to: url)
        let history = BurnHistory(url: url, now: now)
        defer { history.flush() }
        history.record(.claude, report: value, at: now)
        let samples = history.current(.claude, window: value.entries[0], report: value)
        let cadence = history.cadenceHours(.claude, window: value.entries[0], report: value)
        let capacity = history.workCapacity(.claude, report: value, updatedAt: now, now: now)
        let prediction = CadenceForecast.make(window: value.entries[0].window, hours: cadence, now: now, fresh: true)
        for _ in 0..<3 { _ = history.displayHistory(.claude, window: value.entries[0], report: value, observedAt: now) }
        let after = CadenceForecast.make(window: value.entries[0].window,
            hours: history.cadenceHours(.claude, window: value.entries[0], report: value), now: now, fresh: true)
        check(history.current(.claude, window: value.entries[0], report: value) == samples, "Display lookup cannot alter current verified readings")
        check(history.cadenceHours(.claude, window: value.entries[0], report: value) == cadence, "Display lookup cannot alter predictive cadence")
        check(history.workCapacity(.claude, report: value, updatedAt: now, now: now) == capacity, "Display lookup cannot alter work capacity")
        check(after.quality == prediction.quality && after.exhausts == prediction.exhausts && after.atReset == prediction.atReset,
              "Display lookup cannot change a forecast or its exhaustion signal")
    }
}
