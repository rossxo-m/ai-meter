import Foundation

@main enum AntigravityCalibrationTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let modelID = AntigravityUsage.modelID("Synthetic Flash")
    static let reset = start.timeIntervalSince1970 + 86400

    static func date(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
    static func report(_ used: Double?, reset: Double? = reset, account: String = "reader@example.test",
                       plan: String = "Synthetic Plan") -> UsageReport {
        UsageReport(entries: [UsageEntry(id: modelID, bucketId: "antigravity", bucketName: "Antigravity",
            window: RateLimitWindow(usedPercent: used, windowDurationMins: nil, resetsAt: reset,
                                   periodName: "Synthetic Flash"))], plan: plan, account: account)
    }
    static func sample(_ index: Int, at: Double, tokens: Double = 400,
                       id: String = modelID) -> AntigravityCalibrationSample {
        AntigravityCalibrationSample(modelID: id, timestamp: date(at), tokens: tokens,
                                      messageID: String(repeating: "0", count: 56) + String(format: "%08x", index))
    }
    static func weight(_ state: AntigravityCalibrationState, _ used: Double = 12, at: Double = 180) -> Double? {
        state.profile(for: report(used), at: date(at))?.fullAllowances[modelID]
    }
    static func trained() -> AntigravityCalibrationState {
        var state = AntigravityCalibrationState()
        state.observe(report: report(0), samples: [], at: start, coverageComplete: true)
        for index in 1...3 {
            state.observe(report: report(Double(index * 4)), samples: [sample(index, at: Double(index * 60 - 1))],
                          at: date(Double(index * 60)), coverageComplete: true)
            precondition((weight(state, Double(index * 4), at: Double(index * 60)) != nil) == (index == 3))
        }
        return state
    }
    static func main() throws {
        let state = trained()
        precondition(abs(weight(state)! - 10000) < 0.000001)
        precondition(state.profile(for: report(12), at: date(180))?.unit == .tokens)
        precondition(state.progress(for: report(12), at: date(180)).contains("1 of 1"))
        precondition(state.samplingSince(for: report(12), at: date(180)) == date(180))
        let roundTrip = try JSONDecoder().decode(AntigravityCalibrationState.self, from: JSONEncoder().encode(state))
        precondition(weight(roundTrip) == weight(state))
        precondition(weight(state, at: 781) == 10000, "Learned estimates survive a pause; aggregate validates current quota freshness")
        var originalMapping = report(12)
        originalMapping.antigravityMappingFingerprint = "mapping-a"
        var remapped = originalMapping
        remapped.antigravityMappingFingerprint = "mapping-b"
        precondition(AntigravityAllowanceProfile.scope(for: originalMapping) != AntigravityAllowanceProfile.scope(for: remapped),
                     "Same-label model remapping cannot reuse learned full allowances")
        try invalidationAndIdentity(state)
        try thresholdsAndDeduplication()
        try coverageAndMalformedSamples(state)
        try accountSwitchBoundaries(state)
        print("Antigravity calibration: covered token/quota deltas, 3-interval/10% gate, exact identity, reset/increase, replay, gaps, partial coverage, persistence and expiry passed")
    }
    static func invalidationAndIdentity(_ trained: AntigravityCalibrationState) throws {
        var increased = trained
        increased.observe(report: report(8), samples: [], at: date(240), coverageComplete: false)
        precondition(weight(increased, 8, at: 240) == nil, "Unannounced same-reset quota increases invalidate learned yields")
        for source in [report(0, reset: reset + 86400), report(nil), report(12, reset: nil),
                       report(12, reset: date(180).timeIntervalSince1970)] {
            var state = trained
            state.observe(report: source, samples: [], at: date(240), coverageComplete: false)
            precondition(state.profile(for: source, at: date(240))?.fullAllowances[modelID] == 10000,
                         "Completed intervals survive normal resets or missing current quotas; aggregate gates current values")
        }
        for source in [report(12, account: "other@example.test"), report(12, plan: "Other Plan")] {
            precondition(trained.profile(for: source, at: date(180)) == nil)
            var state = trained
            state.observe(report: source, samples: [], at: date(240), coverageComplete: true)
            precondition(state.profile(for: source, at: date(240))?.fullAllowances.isEmpty == true)
        }
        var state = trained
        state.reset(for: report(12))
        precondition(weight(state) == nil)
        state = trained
        state.observe(report: report(20), samples: [sample(4, at: 800, tokens: 800)], at: date(801), coverageComplete: true)
        precondition(state.samplingSince(for: report(20), at: date(801)) == date(801), "A long gap resets the training baseline")
        precondition(state.profile(for: report(20), at: date(801))?.fullAllowances[modelID] == 10000,
                     "Prior calibrated intervals remain estimates, without training on the uncovered gap")
        state.observe(report: report(16), samples: [sample(5, at: 700)], at: date(700), coverageComplete: true)
        precondition(state.samplingSince(for: report(20), at: date(801)) == date(801), "Backwards callbacks discard baselines")
        precondition(weight(trained, at: 8 * 86400) == nil)
    }
    static func thresholdsAndDeduplication() throws {
        var state = AntigravityCalibrationState()
        state.observe(report: report(0), samples: [], at: start, coverageComplete: true)
        for index in 1...3 {
            let event = sample(index, at: Double(index * 60 - 1), tokens: 300)
            state.observe(report: report(Double(index * 3)), samples: [event, event],
                          at: date(Double(index * 60)), coverageComplete: true)
        }
        precondition(weight(state, 9) == nil, "Three intervals below 10% cannot calibrate")
        state.observe(report: report(10), samples: [sample(4, at: 239, tokens: 100), sample(3, at: 179, tokens: 300)],
                      at: date(240), coverageComplete: true)
        precondition(abs(weight(state, 10, at: 240)! - 10000) < 0.000001, "Identical duplicates and replays are not double counted")
        state = AntigravityCalibrationState()
        state.observe(report: report(0), samples: [], at: start, coverageComplete: true)
        for (index, used) in [0.4, 0.8, 1.0].enumerated() {
            state.observe(report: report(used), samples: [sample(index, at: Double(index * 60 + 59), tokens: index == 2 ? 20 : 40)],
                          at: date(Double((index + 1) * 60)), coverageComplete: true)
        }
        precondition(state.progress(for: report(1), at: date(180)).contains("1/3 intervals, 1/10%"), "Sub-percent reads accumulate into one interval")
        let alias = sample(8, at: 239, tokens: 300, id: AntigravityUsage.modelID("Synthetic Flash (High)"))
        state.observe(report: report(4), samples: [alias], at: date(240), coverageComplete: true)
        precondition(state.progress(for: report(4), at: date(240)).contains("1/3 intervals"), "Unmapped variants cannot train an exact model")
    }
    static func coverageAndMalformedSamples(_ trained: AntigravityCalibrationState) throws {
        var state = trained
        state.observe(report: report(16), samples: [sample(4, at: 239)], at: date(240), coverageComplete: false)
        precondition(weight(state, 16, at: 240) == 10000, "Historical weights remain usable during active/incomplete telemetry")
        precondition(state.progress(for: report(16), at: date(240)).contains("metadata coverage incomplete"))
        precondition(state.samplingSince(for: report(16), at: date(240)) == date(240))
        state.observe(report: report(20), samples: [sample(5, at: 299)], at: date(300), coverageComplete: true)
        precondition(state.progress(for: report(20), at: date(300)).contains("3/3 intervals, 12/10%"), "First complete read establishes a baseline only")
        let raw = AntigravityCalibrationSample(modelID: modelID, timestamp: date(239), tokens: 400, messageID: "raw-private-id")
        for event in [sample(4, at: 239, tokens: -1), sample(4, at: 239, tokens: .infinity), sample(4, at: 241), raw] {
            var fresh = AntigravityCalibrationState()
            fresh.observe(report: report(0), samples: [], at: start, coverageComplete: true)
            fresh.observe(report: report(4), samples: [event], at: date(240), coverageComplete: true)
            precondition(fresh.progress(for: report(4), at: date(240)).contains("coverage incomplete"))
            let data = try JSONEncoder().encode(fresh)
            precondition(!String(decoding: data, as: UTF8.self).contains("raw-private-id"))
        }
        var missingReset = AntigravityCalibrationState()
        for index in 0...3 {
            missingReset.observe(report: report(Double(index * 4), reset: nil), samples: [sample(index, at: Double(index * 60))],
                                 at: date(Double(index * 60)), coverageComplete: true)
        }
        precondition(missingReset.profile(for: report(12, reset: nil), at: date(180))?.fullAllowances.isEmpty == true)
    }

    static func accountSwitchBoundaries(_ trained: AntigravityCalibrationState) throws {
        var unknown = report(4)
        unknown.account = nil
        var unavailable = report(4)
        unavailable.sourceUnavailable = true
        var peer = report(4)
        peer.sourceDevice = "Synthetic peer"
        let other = report(0, account: "other@example.test")
        for interruption in [unknown, unavailable, peer, other] {
            var state = AntigravityCalibrationState()
            state.observe(report: report(0), samples: [], at: start, coverageComplete: true)
            state.observe(report: report(4), samples: [sample(1, at: 59)], at: date(60), coverageComplete: true)
            state.observe(report: interruption, samples: [sample(2, at: 89)], at: date(90), coverageComplete: true)
            state.observe(report: report(8), samples: [sample(3, at: 119)], at: date(120), coverageComplete: true)
            precondition(state.progress(for: report(8), at: date(120)).contains("1/3 intervals, 4/10%"),
                         "The first returning A read must only establish a baseline")
            precondition(state.samplingSince(for: report(8), at: date(120)) == date(120))
            state.observe(report: report(12), samples: [sample(4, at: 179)], at: date(180), coverageComplete: true)
            precondition(weight(state) == nil, "B or unidentified activity cannot become A's third interval")
        }
        var state = trained
        state.observe(report: other, samples: [], at: date(210), coverageComplete: true)
        state.observe(report: report(16), samples: [sample(4, at: 239)], at: date(240), coverageComplete: true)
        precondition(weight(state, 16, at: 240) == 10000, "A's completed estimates survive switching")
        precondition(state.progress(for: report(16), at: date(240)).contains("3/3 intervals, 12/10%"))
        state.invalidatePendingSamples()
        state.observe(report: report(20), samples: [sample(5, at: 299)], at: date(300), coverageComplete: true)
        precondition(state.progress(for: report(20), at: date(300)).contains("3/3 intervals, 12/10%"),
                     "A failure or pause must discard pending deltas")
        var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as! [String: Any]
        saved.removeValue(forKey: "activeKey")
        let old = try JSONDecoder().decode(AntigravityCalibrationState.self, from: JSONSerialization.data(withJSONObject: saved))
        precondition(weight(old, 20, at: 300) == 10000, "Missing optional active scope remains backward compatible")
    }
}
