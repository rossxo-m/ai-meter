import Foundation

@main enum PlanYieldTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let reset = start.timeIntervalSince1970 + 30 * 86400
    static let ids = ["synthetic/short", "synthetic/week"]
    static let basis = "Completed input and output tokens"
    static func date(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    static func report(_ used: [Double?] = [0, 0], duration: Int = 300,
                       reset: Double? = reset) -> UsageReport {
        let entries = used.enumerated().map { index, value in
            UsageEntry(id: ids[index], bucketId: "synthetic", bucketName: "Synthetic",
                window: RateLimitWindow(usedPercent: value,
                    windowDurationMins: index == 0 ? duration : 10080, resetsAt: reset))
        }
        var result = UsageReport(entries: entries, plan: "Synthetic Plan", account: "reader@example.test")
        result.planYieldScopes = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, .all) })
        return result
    }
    static func reading(_ total: Double, at: Double, unit: PlanYieldUnit = .tokens,
                        basis: String = basis, generation: String = "synthetic-generation") -> PlanYieldReading {
        let counter = PlanYieldCounter(total: total, observedAt: date(at), generation: generation,
                                       unit: unit, basis: basis)
        return PlanYieldReading(counters: Dictionary(uniqueKeysWithValues: ids.map { ($0, counter) }))
    }
    @discardableResult static func step(_ state: inout PlanYieldState, _ used: [Double?], _ total: Double,
                                       at: Double, mutate: (inout UsageReport) -> Void = { _ in }) -> UsageReport {
        var source = report(used)
        source.planYieldReading = reading(total, at: at)
        mutate(&source)
        state.observe(provider: .codex, report: source, reading: source.planYieldReading, at: date(at))
        return source
    }
    static func values(_ state: PlanYieldState, _ source: UsageReport, at: Double = 180,
                       stale: Bool = false, paused: Bool = false) -> [LimitYieldEstimate] {
        state.estimates(provider: .codex, report: source, at: date(at), stale: stale, paused: paused)
    }
    static func trained() -> (PlanYieldState, UsageReport) {
        var state = PlanYieldState()
        var source = step(&state, [0, 0], 0, at: 0)
        for index in 1...3 {
            source = step(&state, [Double(index * 4), Double(index * 5)], Double(index * 400),
                          at: Double(index * 60))
            precondition((values(state, source, at: Double(index * 60))[0].fullAllowance != nil) == (index == 3))
        }
        return (state, source)
    }
    static func near(_ actual: Double?, _ expected: Double) {
        precondition(actual.map { abs($0 - expected) < 0.00001 } == true,
                     "Expected \(expected), got \(String(describing: actual))")
    }
    static func main() throws {
        try independentWindowsAndPersistence()
        try exactScopeIsolation()
        try thresholdsAndLag()
        try resetAndReplay()
        try interruptionsAndPartialCoverage()
        try unavailableAndExpiry()
        try boundsAndInvalidInput()
        fallbackExclusion()
        print("Plan yield: independent exact scopes, thresholds, lag, reset/replay, partial/failure/pause, metadata persistence and expiry passed")
    }

    static func fallbackExclusion() {
        var state = PlanYieldState()
        var source = step(&state, [0, 0], 0, at: 0)
        for index in 1...4 {
            source = step(&state, [Double(index * 4), Double(index * 4)], Double(index * 400), at: Double(index * 60)) {
                $0.quotaSource = "claude_desktop"
                $0.observedAt = date(0)
            }
        }
        precondition(values(state, source, at: 240).allSatisfy { $0.observations == 0 && $0.remainingAllowance == nil },
                     "Fallback quota cannot train yields or retain a usable baseline")
        source = step(&state, [20, 20], 2000, at: 300)
        precondition(values(state, source, at: 300).allSatisfy { $0.observations == 0 }, "API recovery starts a new baseline")
        source = step(&state, [24, 24], 2400, at: 360)
        precondition(values(state, source, at: 360).allSatisfy { $0.observations == 1 }, "Subsequent real API observations resume learning")
    }

    static func independentWindowsAndPersistence() throws {
        let (state, source) = trained()
        let estimates = values(state, source)
        precondition(estimates.count == 2 && estimates.allSatisfy { $0.state == .estimated })
        near(estimates[0].fullAllowance, 10000)
        near(estimates[0].remainingAllowance, 8800)
        near(estimates[1].fullAllowance, 8000)
        near(estimates[1].remainingAllowance, 6800)
        precondition(estimates[0].observations == 3 && estimates[1].observedQuotaPoints == 15)
        precondition(estimates[0].sourceUpdatedAt == date(180) && estimates[0].learnedAt == date(180))
        let data = try JSONEncoder().encode(state)
        let restored = try JSONDecoder().decode(PlanYieldState.self, from: data)
        precondition(values(restored, source) == estimates)
        precondition(!String(decoding: data, as: UTF8.self).contains("reader@example.test"),
                     "Persistent scope keys hash account and organization identifiers")
        let encoded = try JSONEncoder().encode(estimates)
        let decoded = try JSONDecoder().decode([LimitYieldEstimate].self, from: encoded)
        precondition(decoded == estimates)
        // These are two overlapping allowances, never one larger shared quota.
        precondition(estimates.map(\.id) == ids && estimates.count == source.entries.count)
    }

    static func exactScopeIsolation() throws {
        let (original, source) = trained()
        let mutations: [(inout UsageReport) -> Void] = [
            { $0.account = "other@example.test" }, { $0.plan = "Other Plan" },
            { $0.accountType = "business" }, { $0.workspace = "Synthetic workspace" },
            { $0.calibrationOrganizationID = "synthetic-org" },
            { $0.calibrationAccountID = "synthetic-backend-account" },
            { $0.antigravityMappingFingerprint = "synthetic-map" },
            { $0.planYieldScopes[ids[0]] = .model("synthetic-model") },
            { $0.planYieldScopes[ids[0]] = .family("synthetic-family") },
            { $0.planYieldReading = reading(1200, at: 180, basis: "Different token basis") },
            { $0.planYieldReading = reading(1200, at: 180, unit: .requests, basis: "Completed requests") }
        ]
        for mutation in mutations {
            var changed = source
            mutation(&changed)
            precondition(values(original, changed)[0].fullAllowance == nil)
            var state = original
            changed.planYieldReading = changed.planYieldReading.map { old in
                PlanYieldReading(counters: old.counters.mapValues {
                    PlanYieldCounter(total: $0.total + 400, observedAt: date(240), generation: $0.generation,
                                     unit: $0.unit, basis: $0.basis)
                })
            }
            state.observe(provider: .codex, report: changed, reading: changed.planYieldReading, at: date(240))
            precondition(values(state, changed, at: 240)[0].observations == 0)
        }
        var duration = report([12, 15], duration: 600)
        duration.planYieldReading = source.planYieldReading
        precondition(values(original, duration)[0].fullAllowance == nil)
        var correction = source
        correction.planCorrected = true
        correction.reportedPlan = source.plan
        correction.plan = "Manually displayed plan"
        near(values(original, correction)[0].fullAllowance, 10000)
        precondition(original.estimates(provider: .claude, report: source, at: date(180), stale: false)
            .allSatisfy { $0.fullAllowance == nil })
        var noPlan = correction
        noPlan.reportedPlan = nil
        precondition(values(original, noPlan)[0].state == .unavailable)
    }

    static func thresholdsAndLag() throws {
        var state = PlanYieldState()
        step(&state, [0, 0], 0, at: 0)
        var source = report()
        for (index, used) in [0.4, 0.8, 1.0].enumerated() {
            source = step(&state, [used, used], used * 100, at: Double((index + 1) * 60))
        }
        precondition(values(state, source)[0].observations == 1)
        near(values(state, source)[0].observedQuotaPoints, 1)
        source = step(&state, [4, 4], 400, at: 240)
        source = step(&state, [9, 9], 900, at: 300)
        precondition(values(state, source, at: 300)[0].fullAllowance == nil,
                     "Three intervals with only nine quota points cannot train")
        source = step(&state, [10, 10], 1000, at: 360)
        near(values(state, source, at: 360)[0].fullAllowance, 10000)

        state = PlanYieldState()
        step(&state, [0, 0], 0, at: 0)
        source = step(&state, [4, 4], 0, at: 60)
        precondition(values(state, source, at: 60)[0].observations == 0)
        source = step(&state, [4, 4], 400, at: 120)
        precondition(values(state, source, at: 120)[0].observations == 1,
                     "Quota drop remains pending until lagging metadata arrives")
        source = step(&state, [8, 8], 800, at: 180)
        source = step(&state, [12, 12], 1200, at: 240)
        near(values(state, source, at: 240)[0].fullAllowance, 10000)
        var requests = PlanYieldState()
        for index in 0...3 {
            source = report([Double(index * 4), Double(index * 4)])
            source.planYieldReading = reading(Double(index * 4), at: Double(index * 60),
                                             unit: .requests, basis: "Completed requests")
            requests.observe(provider: .codex, report: source, reading: source.planYieldReading,
                             at: date(Double(index * 60)))
        }
        near(values(requests, source)[0].fullAllowance, 100)
        precondition(values(requests, source)[0].unit == .requests)
    }

    static func resetAndReplay() throws {
        let (trained, original) = trained()
        var state = trained
        var source = step(&state, [0, 0], 1600, at: 240) {
            $0 = report([0, 0], reset: reset + 86400)
            $0.planYieldReading = reading(1600, at: 240)
        }
        near(values(state, source, at: 240)[0].fullAllowance, 10000)
        precondition(values(state, source, at: 240)[0].observations == 3,
                     "A changed reset retains learned weights but resets the baseline")
        state = trained
        source = step(&state, [8, 10], 1600, at: 240)
        precondition(values(state, source, at: 240)[0].fullAllowance == nil,
                     "A same-reset quota increase invalidates suspicious historical evidence")

        for generation in ["synthetic-generation", "new-generation"] {
            state = trained
            source = step(&state, [16, 20], 100, at: 240) {
                $0.planYieldReading = reading(100, at: 240, generation: generation)
            }
            precondition(values(state, source, at: 240)[0].observations == 3)
            source = step(&state, [20, 25], 500, at: 300) {
                $0.planYieldReading = reading(500, at: 300, generation: generation)
            }
            precondition(values(state, source, at: 300)[0].observations == 4)
        }
        state = trained
        state.observe(provider: .codex, report: original, reading: original.planYieldReading, at: date(180))
        source = step(&state, [16, 20], 1600, at: 240)
        precondition(values(state, source, at: 240)[0].observations == 3, "Replay breaks pending samples")
        source = step(&state, [20, 25], 2000, at: 300)
        precondition(values(state, source, at: 300)[0].observations == 4)
        state = trained
        source = step(&state, [16, 20], 800, at: 240) {
            $0.planYieldReading = reading(800, at: 150)
        }
        precondition(values(state, source, at: 240)[0].state == .unavailable)
        source = step(&state, [20, 25], 2000, at: 300)
        precondition(values(state, source, at: 300)[0].observations == 3,
                     "A late source counter cannot create an old-total baseline")
        state = trained
        source = step(&state, [16, 20], 1600, at: 781)
        precondition(values(state, source, at: 781)[0].observations == 3,
                     "An uncovered gap cannot train")
        state = trained
        state.observe(provider: .codex, report: report([8, 10]), reading: reading(800, at: 120), at: date(120))
        near(values(state, original)[0].fullAllowance, 10000)
        source = step(&state, [16, 20], 1600, at: 240)
        precondition(values(state, source, at: 240)[0].observations == 3,
                     "An out-of-order callback cannot erase weights or retain a pending baseline")
    }

    static func interruptionsAndPartialCoverage() throws {
        let interruptions: [(inout UsageReport) -> Void] = [
            { $0.account = nil }, { $0.account = "other@example.test" },
            { $0.sourceUnavailable = true }, { $0.sourceDevice = "Synthetic peer" },
            { $0.planYieldReading = nil },
            { $0.planYieldReading = PlanYieldReading(unavailable: Dictionary(uniqueKeysWithValues:
                ids.map { ($0, "Synthetic metadata source unavailable") })) }
        ]
        for interrupt in interruptions {
            var state = PlanYieldState()
            step(&state, [0, 0], 0, at: 0)
            step(&state, [4, 5], 400, at: 60)
            step(&state, [8, 10], 800, at: 90, mutate: interrupt)
            let source = step(&state, [12, 15], 1200, at: 120)
            precondition(values(state, source, at: 120)[0].observations == 1,
                         "A failure or switch cannot bridge usage into the returning account")
        }
        var state = PlanYieldState()
        step(&state, [0, 0], 0, at: 0)
        step(&state, [4, 5], 400, at: 60)
        state.invalidatePendingSamples()
        var source = step(&state, [8, 10], 800, at: 120)
        precondition(values(state, source, at: 120)[0].observations == 1)
        for index in 3...5 {
            source = step(&state, [Double(index * 4), Double(index * 5)], Double(index * 400),
                          at: Double(index * 60)) { $0.planYieldReading?.counters.removeValue(forKey: ids[1]) }
        }
        near(values(state, source, at: 300)[0].fullAllowance, 10000)
        precondition(values(state, source, at: 300)[1].observations == 1)
        precondition(values(state, source, at: 300)[1].state == .unavailable)
        state.reset(provider: .codex, report: source)
        precondition(values(state, source, at: 300).allSatisfy { $0.fullAllowance == nil })

        state = PlanYieldState()
        step(&state, [0, 0], 0, at: 0)
        step(&state, [4, 5], 400, at: 60)
        var onlyShort = report([8])
        onlyShort.planYieldReading = reading(800, at: 120)
        state.observe(provider: .codex, report: onlyShort, reading: onlyShort.planYieldReading, at: date(120))
        source = step(&state, [12, 15], 1200, at: 180)
        precondition(values(state, source)[1].observations == 1,
                     "A temporarily absent allowance cannot bridge training coverage")
    }

    static func unavailableAndExpiry() throws {
        let (trained, source) = trained()
        let stale = values(trained, source, stale: true)[0]
        near(stale.fullAllowance, 10000)
        precondition(stale.remainingAllowance == nil && stale.state == .unavailable)
        var missing = source
        missing.planYieldReading = PlanYieldReading(unavailable: [ids[0]: "Synthetic source coverage missing"])
        precondition(values(trained, missing)[0].reason == "Synthetic source coverage missing")
        precondition(values(trained, missing)[0].remainingAllowance == nil)
        var failed = source
        failed.sourceUnavailable = true
        near(values(trained, failed)[0].fullAllowance, 10000)
        precondition(values(trained, failed)[0].remainingAllowance == nil)
        let paused = values(trained, source, paused: true)[0]
        precondition(paused.state == .paused)
        near(paused.remainingAllowance, 8800)
        precondition(values(trained, source, at: 8 * 86400)[0].fullAllowance == nil)
        precondition(values(trained, source, at: 30 * 86400)[0].remainingAllowance == nil)
        var state = trained
        let exhausted = step(&state, [100, 100], 1200, at: 240)
        near(values(state, exhausted, at: 240)[0].remainingAllowance, 0)
        var fresh = PlanYieldState()
        let firstExhausted = step(&fresh, [100, 100], 0, at: 0)
        precondition(values(fresh, firstExhausted, at: 0)[0].fullAllowance == nil)
        near(values(fresh, firstExhausted, at: 0)[0].remainingAllowance, 0)
        var unsupported = source
        unsupported.planYieldScopes[ids[0]] = .unsupported("Synthetic family cannot be matched")
        precondition(values(trained, unsupported)[0].reason == "Synthetic family cannot be matched")
    }

    static func boundsAndInvalidInput() throws {
        for malformed in [reading(.nan, at: 60), reading(-1, at: 60), reading(400, at: 61),
                          reading(400, at: -31), reading(400, at: 60, basis: ""),
                          reading(400, at: 60, generation: "")] {
            var state = PlanYieldState()
            step(&state, [0, 0], 0, at: 0)
            let source = step(&state, [4, 5], 400, at: 60) { $0.planYieldReading = malformed }
            precondition(values(state, source, at: 60)[0].state == .unavailable)
            _ = try JSONEncoder().encode(state)
            let returning = step(&state, [8, 10], 800, at: 120)
            precondition(values(state, returning, at: 120)[0].observations == 0)
        }
        var state = PlanYieldState()
        step(&state, [0, 0], 0, at: 0)
        var source = step(&state, [4, 5], 400, at: 60)
        source.observedAt = date(60)
        state.observe(provider: .codex, report: source, reading: source.planYieldReading, at: date(120))
        source = step(&state, [8, 10], 800, at: 180)
        precondition(values(state, source)[0].observations == 1,
                     "Repeated quota timestamps cannot train")
        var capped = PlanYieldState()
        for index in 0..<40 {
            step(&capped, [0, 0], 0, at: Double(index * 60)) { $0.account = "synthetic-\(index)@example.test" }
        }
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(capped)) as! [String: Any]
        precondition((object["scopes"] as! [String: Any]).count <= 32)
        state = PlanYieldState()
        for index in 0...40 {
            source = step(&state, [Double(index), Double(index)], Double(index * 100), at: Double(index * 60))
        }
        precondition(values(state, source, at: 2400)[0].observations == 30,
                     "Only the latest thirty accepted intervals are retained")
        var variants = PlanYieldState()
        for index in 0..<150 {
            source = step(&variants, [0, 0], 0, at: Double(index * 60)) {
                $0.planYieldReading = reading(0, at: Double(index * 60), basis: "Synthetic basis \(index)")
            }
        }
        let limitsObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(variants)) as! [String: Any]
        let savedScopes = limitsObject["scopes"] as! [String: [String: Any]]
        precondition(savedScopes.values.allSatisfy { ($0["limits"] as! [String: Any]).count <= 128 })
    }
}
