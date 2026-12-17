import Foundation

struct AntigravityCalibrationSample: Codable, Equatable {
    let modelID: String
    let timestamp: Date
    /// Only input + output tokens; cached/reasoning totals are not counted again.
    let tokens: Double
    /// SHA-256 hex digest supplied by the metadata reader; never message text or a raw ID.
    let messageID: String
}

/// Local metadata-only training. A full allowance is inferred from covered token/quota deltas,
/// never from the relative percentages of different models.
struct AntigravityCalibrationState: Codable {
    private struct Interval: Codable {
        let at: Date
        let tokens: Double
        let drop: Double
    }
    private struct Baseline: Codable {
        var readAt: Date
        var startUsed: Double
        var lastUsed: Double
        let reset: Double
        var tokens = 0.0
    }
    private struct Model: Codable {
        var baseline: Baseline?
        var intervals: [Interval] = []
        var reset: Double?
        var used: Double?
    }
    private struct Scope: Codable {
        var models: [String: Model] = [:]
        var readAt: Date
        var covered = false
    }
    private var scopes: [String: Scope] = [:]
    private var seen: [String: Date] = [:]
    private var activeKey: String?
    private static let lifetime: TimeInterval = 7 * 86400
    private static let maximumGap: TimeInterval = 10 * 60

    init() {}

    func samplingSince(for report: UsageReport?, at: Date) -> Date {
        guard let key = AntigravityAllowanceProfile.scope(for: report), let scope = scopes[key] else { return at }
        return scope.models.values.compactMap { $0.baseline?.readAt }.min() ?? at
    }

    mutating func reset(for report: UsageReport?) {
        guard let key = AntigravityAllowanceProfile.scope(for: report) else { return }
        scopes.removeValue(forKey: key)
    }

    /// Lost coverage or an account switch cannot bridge token deltas between observations.
    /// Completed, scoped estimates remain available until their normal expiry.
    mutating func invalidatePendingSamples() {
        scopes = scopes.mapValues { scope in
            var copy = scope
            copy.models = scope.models.mapValues { model in
                var copy = model
                copy.baseline = nil
                return copy
            }
            return copy
        }
        activeKey = nil
    }

    mutating func observe(report: UsageReport, samples: [AntigravityCalibrationSample], at: Date,
                          coverageComplete: Bool) {
        guard at.timeIntervalSince1970.isFinite, !report.sourceUnavailable, report.sourceDevice == nil,
              let key = AntigravityAllowanceProfile.scope(for: report) else {
            invalidatePendingSamples()
            return
        }
        if activeKey != key {
            invalidatePendingSamples()
            activeKey = key
        }
        prune(at: at)
        var scope = scopes[key] ?? Scope(readAt: at)
        let advancing = at > scope.readAt || scopes[key] == nil
        let covered = coverageComplete && !report.sourceUnavailable && report.sourceDevice == nil && advancing
            && validSamples(samples, at: at) && report.entries.count <= 128
            && Set(report.entries.map(\.id)).count == report.entries.count
        scope.covered = covered
        // A late callback must not move the baseline backwards or become new training evidence.
        guard advancing else {
            scope.models = scope.models.mapValues { model in var copy = model; copy.baseline = nil; return copy }
            scopes[key] = scope
            return
        }
        scope.readAt = at
        let currentIDs = Set(report.entries.map(\.id))
        scope.models = scope.models.filter { currentIDs.contains($0.key) }
        for entry in report.entries.prefix(128) {
            var model = scope.models[entry.id] ?? Model()
            model.intervals.removeAll { at.timeIntervalSince($0.at) > Self.lifetime }
            update(&model, entry: entry, samples: samples, at: at, covered: covered)
            scope.models[entry.id] = model
        }
        if covered {
            for sample in samples { seen[sample.messageID] = sample.timestamp }
        }
        scopes[key] = scope
        prune(at: at)
    }

    func profile(for report: UsageReport?, at: Date) -> AntigravityAllowanceProfile? {
        guard let report, let key = AntigravityAllowanceProfile.scope(for: report),
              let scope = scopes[key], !report.sourceUnavailable,
              report.sourceDevice == nil, at >= scope.readAt else { return nil }
        var weights: [String: Double] = [:]
        for entry in report.entries {
            guard let model = scope.models[entry.id] else { continue }
            let intervals = model.intervals.filter {
                at >= $0.at && at.timeIntervalSince($0.at) <= Self.lifetime && $0.tokens.isFinite && $0.tokens > 0
                    && $0.drop.isFinite && (0.01 - 1e-9...1).contains($0.drop)
            }
            let drop = intervals.reduce(0) { $0 + $1.drop }
            let tokens = intervals.reduce(0) { $0 + $1.tokens }
            guard intervals.count >= 3, drop >= 0.1 - 1e-9, tokens.isFinite,
                  tokens > 0, (tokens / drop).isFinite else { continue }
            weights[entry.id] = tokens / drop
        }
        return AntigravityAllowanceProfile(unit: .tokens, fullAllowances: weights)
    }

    func evidence(for report: UsageReport?, at: Date) -> [String: (count: Int, points: Double, learnedAt: Date?)] {
        guard let key = AntigravityAllowanceProfile.scope(for: report), let scope = scopes[key] else { return [:] }
        return scope.models.mapValues { model in
            let intervals = model.intervals.filter { at >= $0.at && at.timeIntervalSince($0.at) <= Self.lifetime }
            return (intervals.count, intervals.reduce(0) { $0 + $1.drop * 100 }, intervals.last?.at)
        }
    }

    func progress(for report: UsageReport?, at: Date) -> String {
        guard let report, let key = AntigravityAllowanceProfile.scope(for: report) else {
            return "Automatic calibration needs an identified account and provider plan"
        }
        guard let scope = scopes[key] else { return "Automatic calibration · waiting for covered usage" }
        let ready = profile(for: report, at: at)?.fullAllowances.count ?? 0
        let total = Set(report.entries.map(\.id)).count
        let evidence = report.entries.map { entry -> String in
            let intervals = (scope.models[entry.id]?.intervals ?? []).filter { at.timeIntervalSince($0.at) <= Self.lifetime }
            let drop = intervals.reduce(0) { $0 + $1.drop } * 100
            return "\(entry.window.label): \(min(3, intervals.count))/3 intervals, \(Int(min(100, max(0, drop))))/10% observed"
        }.joined(separator: "; ")
        let status = "\(ready) of \(total) model allowances calibrated" + (scope.covered ? "" : " · metadata coverage incomplete; waiting for covered usage")
        return "Automatic calibration · \(status)" + (evidence.isEmpty ? "" : " · \(evidence)")
    }

    private func validSamples(_ samples: [AntigravityCalibrationSample], at: Date) -> Bool {
        guard samples.count <= 4096 else { return false }
        var unique: [String: AntigravityCalibrationSample] = [:]
        for sample in samples {
            guard sample.tokens.isFinite, sample.tokens > 0, sample.timestamp <= at,
                  sample.timestamp.timeIntervalSince1970.isFinite,
                  sample.messageID.utf8.count == 64,
                  sample.messageID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  sample.modelID.hasPrefix("antigravity/model-v2/") else { return false }
            if let prior = unique[sample.messageID], prior != sample { return false }
            unique[sample.messageID] = sample
        }
        return true
    }

    private func update(_ model: inout Model, entry: UsageEntry, samples: [AntigravityCalibrationSample],
                        at: Date, covered: Bool) {
        guard let used = entry.window.usedPercent, used.isFinite, (0...100).contains(used),
              let reset = entry.window.resetsAt, reset.isFinite, reset > at.timeIntervalSince1970,
              entry.id.hasPrefix("antigravity/model-v2/") else {
            model.baseline = nil; model.reset = nil; model.used = nil; return
        }
        if model.reset.map({ $0 != reset }) == true {
            model.baseline = nil
        } else if model.used.map({ used < $0 }) == true {
            model.intervals = []; model.baseline = nil
        }
        model.reset = reset; model.used = used
        guard covered else { model.baseline = nil; return }
        let fresh = Baseline(readAt: at, startUsed: used, lastUsed: used, reset: reset)
        guard var baseline = model.baseline else { model.baseline = fresh; return }
        guard reset == baseline.reset, used >= baseline.lastUsed else { model.baseline = fresh; return }
        guard at.timeIntervalSince(baseline.readAt) <= Self.maximumGap else { model.baseline = fresh; return }
        var currentIDs = Set<String>()
        for sample in samples where sample.modelID == entry.id && sample.timestamp > baseline.readAt {
            guard seen[sample.messageID] == nil, currentIDs.insert(sample.messageID).inserted else { continue }
            baseline.tokens += sample.tokens
        }
        baseline.readAt = at
        baseline.lastUsed = used
        let drop = (used - baseline.startUsed) / 100
        guard baseline.tokens.isFinite else { model.baseline = fresh; return }
        if drop >= 0.01 - 1e-9 {
            guard baseline.tokens > 0 else { model.baseline = fresh; return }
            model.intervals.append(Interval(at: at, tokens: baseline.tokens, drop: drop))
            model.intervals = Array(model.intervals.suffix(30))
            model.baseline = fresh
        } else { model.baseline = baseline }
    }

    private mutating func prune(at: Date) {
        scopes = scopes.filter { at.timeIntervalSince($0.value.readAt) <= Self.lifetime }
        if scopes.count > 8 {
            let keys = scopes.sorted { $0.value.readAt > $1.value.readAt }.prefix(8).map(\.key)
            scopes = scopes.filter { keys.contains($0.key) }
        }
        seen = seen.filter { at.timeIntervalSince($0.value) <= Self.lifetime }
        if seen.count > 4096 {
            let keys = Set(seen.sorted { $0.value > $1.value }.prefix(4096).map(\.key))
            seen = seen.filter { keys.contains($0.key) }
        }
    }
}
