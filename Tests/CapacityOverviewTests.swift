import Foundation

/// Synthetic account/plan observations only; no provider, credential, or cache reads.
@main
enum CapacityOverviewTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func entry(_ id: String = "main/session", used: Double? = 40, duration: Int? = 300,
                      reset: Date? = now.addingTimeInterval(5 * 3_600), bucket: String = "main", name: String = "Main") -> UsageEntry {
        .init(id: id, bucketId: bucket, bucketName: name,
              window: .init(usedPercent: used, windowDurationMins: duration, resetsAt: reset?.timeIntervalSince1970))
    }
    static func input(_ name: String = "a@example.test", plan: String = "Pro", workspace: String? = nil,
                      provider: Provider = .codex, entries: [UsageEntry] = [entry()],
                      age: Double = 0, source: CapacityOverviewModel.Source = .current,
                      healthy: Bool = true, hours: Double? = nil, deadline: Double = 5) -> CapacityOverviewModel.Input {
        .init(provider: provider, report: .init(entries: entries, plan: plan, accountType: workspace == nil ? nil : "team",
                                               workspace: workspace, account: name.isEmpty ? nil : name),
              observedAt: now.addingTimeInterval(-age), source: source, healthy: healthy,
              capacity: hours.map { .init(hours: $0, quality: "ready", observedHours: 16, observedDays: 4,
                                         through: now.addingTimeInterval(deadline * 3_600)) })
    }
    static func model(_ inputs: [CapacityOverviewModel.Input]) -> CapacityOverviewModel { .make(inputs, now: now) }

    @MainActor static func main() {
        independentLimitsStaySeparate()
        deduplicationPreservesDistinctPools()
        indexedDeduplicationKeepsObservationBoundaries()
        resetOrderCapsCombinedHours()
        unavailableEvidenceDoesNotBecomeZero()
        relayedHeadlinesPreserveTheirSource()
        modelCapsRemainExplicit()
        tracesPreserveGapsAndBoundaries()
        untimedModelResetBoundaries()
        projectedTracesRemainBounded()
        anonymousReadingsRemainVisible()
        evidenceTiersRemainIntact()
        completedReadsAdvanceDisplayClock()
        resetMarkersKeepProvenance()
        print("Capacity overview tests passed: independent limits, identity, reset ordering, freshness, model caps, and trace provenance.")
    }

    static func resetMarkersKeepProvenance() {
        var anonymous = input("", entries: [entry()])
        anonymous.history[entry().id] = [
            .init(sample: .init(time: now.addingTimeInterval(-3_600), used: 80,
                               resetsAt: now.addingTimeInterval(-1_800).timeIntervalSince1970), provenance: .earlierProvider),
            .init(sample: .init(time: now.addingTimeInterval(-900), used: 5,
                               resetsAt: resetAfterNow()), provenance: .providerReading)
        ]
        let anonymousRow = model([anonymous]).rows[0]
        check(anonymousRow.trace.count == 3, "Older provider readings remain visible")
        check(anonymousRow.resetMarkers.count == 1 && anonymousRow.resetMarkers[0].scheduleState == .upcoming,
              "Earlier provider readings cannot establish a historical fixed reset or an account refill")
        var identified = input(entries: [entry()], hours: 2)
        identified.history[entry().id] = [
            .init(sample: .init(time: now.addingTimeInterval(-3_600), used: 90,
                               resetsAt: now.addingTimeInterval(-1_800).timeIntervalSince1970)),
            .init(sample: .init(time: now.addingTimeInterval(-900), used: 5, resetsAt: resetAfterNow()))
        ]
        let accountRow = model([identified]).rows[0]
        check(accountRow.resetMarkers.filter { $0.kind == .usageDrop }.count == 1,
              "A lower reading in the same account remains a display-only change")
        check(model([identified]).feasibleHours == 2, "Reset markers cannot add estimated refills to capacity")
    }

    static func resetAfterNow() -> Double { now.addingTimeInterval(5 * 3_600).timeIntervalSince1970 }

    @MainActor static func completedReadsAdvanceDisplayClock() {
        let suite = "AIMeter.CapacityClock.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let store = MeterStore(preferences: preferences,
            activity: ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil), burn: BurnHistory(url: nil),
            officialUpdates: OfficialUpdates(cacheURL: nil))
        store.now = now
        let reading = input(age: -5)
        let meter = store.meter(.codex)
        meter.report = reading.report
        meter.updatedAt = reading.observedAt
        check(!CapacityOverviewModel.make([reading], now: store.now).rows[0].fresh,
              "Future timestamps remain invalid before an actual completed read")
        meter.onSample?(reading.report, reading.observedAt!)
        check(store.now == reading.observedAt && !meter.stale,
              "Completed provider reads advance the shared display clock immediately")
        check(CapacityOverviewModel.make([reading], now: store.now).rows[0].fresh,
              "Fresh cards must not wait for the periodic clock after a successful read")
    }

    static func independentLimitsStaySeparate() {
        let first = input(entries: [entry(used: 10), entry("main/week", used: 85, duration: 10_080)], hours: 2)
        let second = input("b@example.test", plan: "Team", entries: [entry(used: 65)], hours: 1)
        let result = model([first, second])
        check(result.rows.map(\.remaining) == [15, 35], "Each plan keeps its own percentage; every main window binds")
        check(result.feasibleHours == 3 && result.measuredCount == 2, "Only observed active-use hours are combined")
        check(result.rows.first?.mainLimits.count == 2, "Session and weekly limits both remain visible")
    }

    static func deduplicationPreservesDistinctPools() {
        let current = input(" SAME@example.test ", workspace: "North", provider: .claude, hours: 1)
        let saved = input("same@example.test", workspace: "North", provider: .claude, age: 30, source: .saved, hours: 4)
        let south = input("same@example.test", workspace: "South", provider: .claude, hours: 1)
        let olderPlan = input("same@example.test", plan: "Old plan", workspace: "North", provider: .claude, age: 60, hours: 4)
        let legacy = input("same@example.test", provider: .claude, age: 60, hours: 4)
        let duplicatePeer = input("same@example.test", workspace: "North", provider: .claude, source: .peer("Other device"), hours: 4)
        let result = model([saved, south, olderPlan, legacy, duplicatePeer, current])
        check(result.accountCount == 2 && result.rows.count == 2 && result.feasibleHours == 2,
              "Current/cache/peer duplicates and obsolete unidentified metadata do not multiply capacity")
        check(Set(result.rows.compactMap { $0.input.report.workspace }) == ["North", "South"],
              "Independent workspaces under the same login remain separate")
        let missingCurrent = input("", provider: .claude, entries: [], healthy: false)
        check(model([missingCurrent, saved]).rows.count == 1, "A failed initial read cannot create a phantom account beside retained accounts")
        let otherProvider = input("same@example.test", provider: .codex, hours: 1)
        check(model([current, otherProvider]).accountCount == 2, "Identical logins on different providers remain separate pools")
        let newerPeer = input("same@example.test", workspace: "North", provider: .claude, source: .peer("Peer"), hours: 4)
        let oldCurrent = input("same@example.test", workspace: "North", provider: .claude, age: 30, hours: 1)
        check(model([oldCurrent, newerPeer]).measuredCount == 0, "A newer peer reading does not inherit local modeled capacity")
    }

    static func indexedDeduplicationKeepsObservationBoundaries() {
        let legacy = input(" SAME@example.test ", provider: .claude, age: 10)
        let equal = input("same@example.test", workspace: "Equal", provider: .claude, age: 10)
        let older = input("same@example.test", workspace: "Older", provider: .claude, age: 30)
        let otherProvider = input("same@example.test", workspace: "Other", provider: .codex)
        let initial = [legacy, equal, older, otherProvider]
        check(Set(CapacityOverviewModel.deduplicated(initial).map(\.id)) == Set(initial.map(\.id)),
              "Equal/older scoped reads and different providers cannot erase a newer unscoped observation")
        let newer = input("same@example.test", workspace: "Newer", provider: .claude)
        let scoped = CapacityOverviewModel.deduplicated(initial + [newer])
        check(!scoped.contains { $0.id == legacy.id } && scoped.count == 4,
              "Only a strictly newer scoped read for the same normalized login replaces legacy scope")
        let incomparable = input("same@example.test", workspace: "Invalid time", provider: .claude, age: .nan)
        for order in [[incomparable, newer, legacy], [newer, incomparable, legacy]] {
            check(Set(CapacityOverviewModel.deduplicated(order).map(\.id)) == [incomparable.id, newer.id],
                  "An incomparable date cannot mask the finite scoped read that supersedes legacy metadata")
        }
        let failed = input("", provider: .claude, entries: [], healthy: false)
        let unconfigured = input("", provider: .antigravity, entries: [], healthy: false)
        check(Set(CapacityOverviewModel.deduplicated([failed, legacy, unconfigured]).map(\.id)) == [legacy.id, unconfigured.id],
              "An empty placeholder is hidden only for the provider with an actual quota observation")
        let current = input("tie@example.test")
        let saved = input("tie@example.test", source: .saved)
        let peer = input("tie@example.test", source: .peer("Synthetic peer"))
        for order in [[peer, saved, current], [current, peer, saved]] {
            check(CapacityOverviewModel.deduplicated(order).first?.source == .current,
                  "Same-time identity ties retain current over saved and peer regardless of order")
        }
    }

    static func resetOrderCapsCombinedHours() {
        let sooner = input("soon@example.test", entries: [entry(reset: now.addingTimeInterval(3_600))], hours: 2, deadline: 1)
        let later = input("later@example.test", entries: [entry(reset: now.addingTimeInterval(3 * 3_600))], hours: 3, deadline: 3)
        let result = model([later, sooner])
        check(result.rows.map { $0.input.report.account! } == ["soon@example.test", "later@example.test"], "Measured accounts are ordered by reset")
        check(result.rows.map(\.allocatedHours) == [1, 2] && result.feasibleHours == 3,
              "Combined work fits a sequential schedule before each reset, rather than naively totaling five hours")
        let overlap = model([input(hours: 5), input("b@example.test", hours: 5)])
        check(overlap.feasibleHours == 5 && overlap.rows.compactMap(\.allocatedHours).reduce(0, +) == 5,
              "Account rows reconcile to the combined headline when deadlines overlap")
    }

    static func unavailableEvidenceDoesNotBecomeZero() {
        let cases = [input(age: 601, hours: 3), input(age: -1, hours: 3), input(healthy: false, hours: 3),
                     input(source: .peer("Peer"), hours: 3), input(entries: [entry(used: nil)], hours: 3),
                     input(entries: [entry(reset: now)], hours: 3), input(entries: [entry(reset: nil)], hours: 3),
                     input(entries: [entry(duration: nil)], hours: 3), input(entries: [], hours: 3)]
        for candidate in cases {
            let result = model([candidate])
            check(result.measuredCount == 0 && result.feasibleHours == nil && result.rows.count == 1,
                  "Unknown, stale, reset, failed, peer, and unsupported sources remain visible without inventing available hours")
        }
        check(model([input(age: 600, hours: 1)]).measuredCount == 1, "The existing ten-minute freshness boundary is retained")
        let zero = model([input(entries: [entry(used: 100)], hours: 0)])
        check(zero.measuredCount == 1 && zero.feasibleHours == 0 && zero.rows[0].remaining == 0,
              "Measured exhausted capacity remains zero instead of becoming unknown")
        let partial = model([input(hours: 2), input("old@example.test", age: 601, hours: 2)])
        check(partial.accountCount == 2 && partial.measuredCount == 1 && partial.feasibleHours == 2,
              "Excluded accounts stay in the coverage denominator")
    }

    static func relayedHeadlinesPreserveTheirSource() {
        let local = input(hours: 3)
        var report = local.report
        report.sourceDevice = "Synthetic PC"
        let relayed = CapacityOverviewModel.Input(provider: local.provider, report: report,
            observedAt: local.observedAt, source: .current, healthy: true, capacity: local.capacity)
        let result = model([relayed])
        check(result.rows[0].input.source == .peer("Synthetic PC"),
              "Current headlines retain the device that actually supplied their reading")
        check(result.measuredCount == 0 && result.feasibleHours == nil,
              "Relayed headlines cannot reuse local cadence as measured peer capacity")
        check(result.rows[0].remaining == 60 && result.rows[0].fresh,
              "Excluding a peer forecast does not hide its fresh observed quota")
    }

    static func modelCapsRemainExplicit() {
        let cap = entry("sonnet/week", used: 100, duration: 10_080, bucket: "sonnet", name: "Sonnet")
        let result = model([input(provider: .claude, entries: [entry(used: 10), cap], hours: 3)])
        check(result.rows[0].remaining == 90 && result.rows[0].modelLimits[0].remaining == 0,
              "A model cap stays distinct from the whole account's main limits")
        check(result.feasibleHours == nil && result.rows[0].reason == "Model cap unknown or exhausted",
              "An exhausted model cap prevents an unqualified pooled work-hours claim")
        let unknown = entry("sonnet/week", used: nil, duration: 10_080, bucket: "sonnet", name: "Sonnet")
        check(model([input(provider: .claude, entries: [entry(), unknown], hours: 2)]).measuredCount == 0,
              "An unknown model cap also excludes pooled hours")
    }

    static func tracesPreserveGapsAndBoundaries() {
        var candidate = input()
        let reset = candidate.report.entries[0].window.resetsAt
        let dates = [-9_000.0, -8_400, -3_600, -3_000, -1_800]
        candidate.history["main/session"] = dates.enumerated().map { index, seconds in
            .init(sample: .init(time: now.addingTimeInterval(seconds), used: Double(index + 1) * 10,
                               resetsAt: index < 4 ? reset : reset! + 300), provenance: index == 0 ? .legacy : .observed)
        }
        candidate.history["main/session"]?.append(.init(sample: .init(time: now.addingTimeInterval(1), used: 99, resetsAt: reset)))
        let result = model([candidate]).rows[0]
        check(result.trace.count == 6 && result.trace.allSatisfy { $0.time <= now }, "Retained observed points and latest reading survive; future readings do not leak")
        check(result.trace[0].series != result.trace[1].series, "Unknown-plan legacy and verified readings never become one line")
        check(result.trace[1].series != result.trace[2].series, "A long observation gap is not bridged")
        check(result.trace[2].series == result.trace[3].series, "Contiguous observations remain a connected trace")
        check(result.trace[3].series != result.trace[4].series, "Distinct fixed reset cycles remain separate segments")
        candidate = input(age: 120)
        candidate.history["main/session"] = [.init(sample: .init(time: now.addingTimeInterval(-60), used: 99, resetsAt: reset))]
        check(model([candidate]).rows[0].trace.allSatisfy { $0.time <= now.addingTimeInterval(-120) },
              "A saved account cannot display readings after its own cutoff")
    }

    static func anonymousReadingsRemainVisible() {
        let limits = [entry("model-a", used: 20, duration: nil, name: "Model A"), entry("model-b", used: 85, duration: nil, name: "Model B")]
        var candidate = input("", provider: .antigravity, entries: limits, hours: 3)
        candidate.history["model-b"] = [.init(sample: .init(time: now.addingTimeInterval(-1_800), used: 70, resetsAt: nil), provenance: .providerReading)]
        let result = model([candidate])
        check(result.unverifiedCount == 1 && result.accountCount == 0 && result.feasibleHours == nil,
              "Unidentified providers remain visible without entering an account capacity pool")
        check(result.rows[0].modelLimits.map(\.remaining) == [80, 15] && result.rows[0].trace.count == 2,
              "Per-model percentages and retained provider readings stay available")
        check(result.rows[0].trace.allSatisfy { !$0.projected && $0.series.hasPrefix("providerReading") },
              "Provider readings cannot become a verified account forecast")
    }

    static func untimedModelResetBoundaries() {
        let modelID = "antigravity/model-v2/Gemini Flash (High)"
        let reset = now.addingTimeInterval(3_600).timeIntervalSince1970
        var candidate = input(provider: .antigravity,
            entries: [entry(modelID, used: 50, duration: nil, reset: Date(timeIntervalSince1970: reset), bucket: "antigravity")])
        candidate.history[modelID] = [
            .init(sample: .init(time: now.addingTimeInterval(-1_800), used: 10, resetsAt: reset - 0.5)),
            .init(sample: .init(time: now.addingTimeInterval(-1_200), used: 20, resetsAt: reset)),
            .init(sample: .init(time: now.addingTimeInterval(-600), used: 30, resetsAt: reset))
        ]
        let row = model([candidate]).rows[0]
        check(row.trace[0].series != row.trace[1].series, "Unknown duration uses exact reset continuity even for a subsecond change")
        check(row.trace[1].series == row.trace[2].series && row.trace[2].series == row.trace[3].series,
              "An unchanged model reset remains a connected trace")
        check(row.mainLimits.isEmpty && row.remaining == nil && row.capacity == nil,
              "Exact model traces do not imply account headroom or work-hour capacity")
        candidate.history[modelID]?[0] = .init(sample: .init(time: now.addingTimeInterval(-1_800), used: 10, resetsAt: nil))
        check(model([candidate]).rows[0].trace[0].series != model([candidate]).rows[0].trace[1].series,
              "A missing model reset cannot bridge into a known reset")
        var timed = input()
        timed.history["main/session"] = [
            .init(sample: .init(time: now.addingTimeInterval(-600), used: 20, resetsAt: timed.report.entries[0].window.resetsAt! - 0.5))
        ]
        check(model([timed]).rows[0].trace[0].series == model([timed]).rows[0].trace[1].series,
              "Timed provider windows retain their existing one-second reset tolerance")
    }

    static func projectedTracesRemainBounded() {
        var candidate = input()
        let end = now.addingTimeInterval(1_800)
        candidate.forecasts["main/session"] = .init(quality: .ready,
            points: [.init(time: now, used: 40), .init(time: end, used: 50)],
            evaluationPoints: [.init(time: now, used: 40), .init(time: end, used: 50)], exhausts: nil, atReset: nil,
            coveredHours: 70, observedDays: 14, hourPattern: true, weekdayPattern: false,
            observedClockHours: 5, uncoveredFutureHours: 19)
        let projected = model([candidate]).rows[0].trace.filter(\.projected)
        check(projected.count == 2 && projected.last?.time == end && projected.last?.remaining == 50,
              "A partial forecast ends at its supported prefix without extending to reset")
        candidate = .init(provider: candidate.provider, report: candidate.report, observedAt: candidate.observedAt,
                          source: .peer("Peer"), healthy: true, forecasts: candidate.forecasts)
        check(model([candidate]).rows[0].trace.allSatisfy { !$0.projected }, "Peer readings cannot reuse a local account forecast")
        candidate = .init(provider: candidate.provider, report: candidate.report, observedAt: now.addingTimeInterval(-601),
                          source: .saved, healthy: true, forecasts: candidate.forecasts)
        check(model([candidate]).rows[0].trace.allSatisfy { !$0.projected }, "Stale saved readings suppress forecast traces")
    }

    static func evidenceTiersRemainIntact() {
        var candidate = input(hours: 3)
        for hours in [Double.nan, -1] {
            candidate.capacity = .init(hours: hours, quality: "ready", observedHours: 16, observedDays: 4, through: now.addingTimeInterval(3_600))
            check(model([candidate]).feasibleHours == nil, "Invalid capacity values do not enter totals")
        }
        candidate.capacity = .init(hours: 1, quality: "ready", observedHours: 2.9, observedDays: 4, through: now.addingTimeInterval(3_600))
        check(model([candidate]).feasibleHours == nil, "The three observed-hour threshold remains intact")
        candidate.capacity = .init(hours: 1, quality: "ready", observedHours: 16, observedDays: 1, through: now.addingTimeInterval(3_600))
        check(model([candidate]).feasibleHours == nil, "The two observed-day threshold remains intact")
        candidate.capacity = .init(hours: 1, quality: "early", observedHours: 3, observedDays: 2, through: now.addingTimeInterval(3_600))
        check(model([candidate]).early && model([candidate]).feasibleHours == 1, "Qualified early evidence stays explicitly early")
    }
}
