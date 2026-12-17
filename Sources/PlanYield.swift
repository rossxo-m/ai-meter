import Foundation
import CryptoKit

enum PlanYieldUnit: String, Codable { case tokens, requests }

/// The source adapter must explicitly name the usage covered by each exact allowance.
enum PlanYieldScope: Codable, Equatable {
    case all
    case model(String)
    case family(String)
    case unsupported(String)
}

struct PlanYieldCounter: Codable, Equatable {
    let total: Double
    let observedAt: Date
    let generation: String
    let unit: PlanYieldUnit
    let basis: String
}

struct PlanYieldReading: Codable, Equatable {
    var counters: [String: PlanYieldCounter] = [:]
    var unavailable: [String: String] = [:]
}

struct LimitYieldEstimate: Codable, Equatable, Identifiable {
    enum State: String, Codable { case unavailable, learning, estimated, paused }
    let id: String
    let label: String
    let state: State
    let unit: PlanYieldUnit
    let basis: String
    let fullAllowance: Double?
    let remainingAllowance: Double?
    let observations: Int
    let observedQuotaPoints: Double
    let reason: String
    let learnedAt: Date?
    let sourceUpdatedAt: Date?
}

/// Workload estimates from account-matched cumulative metadata. Every overlapping allowance
/// trains independently. This state neither adds allowances nor influences provider routing.
struct PlanYieldState: Codable {
    private struct Interval: Codable {
        let at: Date
        let amount: Double
        let points: Double
    }
    private struct Baseline: Codable {
        let total: Double
        let used: Double
        let reset: Double
        let generation: String
        var readAt: Date
    }
    private struct Limit: Codable {
        let unit: PlanYieldUnit
        let basis: String
        var intervals: [Interval] = []
        var baseline: Baseline?
        var lastCounter: PlanYieldCounter?
        var used: Double?
        var reset: Double?
        var readAt: Date
        var unavailable: String?
    }
    private struct Scope: Codable {
        let provider: Provider
        var limits: [String: Limit] = [:]
        // Exact entry/window/scope -> last accepted counter schema, for unavailable receipts.
        var selected: [String: String] = [:]
        var readAt: Date
        var quotaAt: Date? = nil
    }
    private var scopes: [String: Scope] = [:]
    private var active: [String: String] = [:]
    private static let lifetime: TimeInterval = 7 * 86400
    private static let maximumGap: TimeInterval = 600
    private static let sourceAge: TimeInterval = 90

    init() {}

    mutating func invalidatePendingSamples() {
        for key in Array(scopes.keys) { clearBaselines(key) }
        active = [:]
    }

    mutating func reset(provider: Provider, report: UsageReport?) {
        if let report, let key = Self.scopeKey(provider, report) {
            scopes.removeValue(forKey: key)
        } else {
            scopes = scopes.filter { $0.value.provider != provider }
        }
        invalidate(provider)
    }

    mutating func observe(provider: Provider, report: UsageReport, reading: PlanYieldReading?, at: Date) {
        guard Self.finite(at), report.permitsQuotaSampling,
              let key = Self.scopeKey(provider, report), Self.validQuotaTime(report, at: at),
              report.entries.count <= 128, Set(report.entries.map(\.id)).count == report.entries.count else {
            invalidate(provider)
            return
        }
        if active[provider.rawValue] != key {
            invalidate(provider)
            active[provider.rawValue] = key
        }
        prune(at: at)
        var scope = scopes[key] ?? Scope(provider: provider, readAt: at)
        let quotaAt = report.observedAt ?? at
        guard scopes[key] == nil || (at > scope.readAt && quotaAt > (scope.quotaAt ?? scope.readAt)) else {
            clearBaselines(key)
            return
        }
        scope.readAt = at
        scope.quotaAt = quotaAt
        let current = Set(report.entries.map { Self.limitSignature($0, report: report) })
        for (signature, selected) in scope.selected where !current.contains(signature) {
            scope.limits[selected]?.baseline = nil
        }
        for entry in report.entries {
            observeLimit(entry, report: report, reading: reading, quotaAt: quotaAt, at: at, scope: &scope)
        }
        scopes[key] = scope
        prune(at: at)
    }

    func estimates(provider: Provider, report: UsageReport?, at: Date, stale: Bool,
                   paused: Bool = false) -> [LimitYieldEstimate] {
        guard let report else { return [] }
        let key = Self.scopeKey(provider, report)
        let scope = key.flatMap { scopes[$0] }
        return report.entries.prefix(128).map { entry in
            let signature = Self.limitSignature(entry, report: report)
            let counter = report.planYieldReading?.counters[entry.id]
            let limitKey = counter.map { Self.counterKey(signature, $0) } ?? scope?.selected[signature]
            let limit = limitKey.flatMap { scope?.limits[$0] }
            return estimate(entry, report: report, limit: limit, counter: counter,
                            identified: key != nil, at: at, stale: stale, paused: paused)
        }
    }

    private func estimate(_ entry: UsageEntry, report: UsageReport, limit: Limit?,
                          counter: PlanYieldCounter?, identified: Bool, at: Date,
                          stale: Bool, paused: Bool) -> LimitYieldEstimate {
        let intervals = (limit?.intervals ?? []).filter { Self.validInterval($0, at: at) }
        let points = intervals.reduce(0) { $0 + $1.points }
        let amount = intervals.reduce(0) { $0 + $1.amount }
        let candidate = amount * 100 / points
        let full = intervals.count >= 3 && points >= 10 - 1e-8 && candidate.isFinite && candidate > 0
            ? candidate : nil
        let issue = estimateIssue(entry, report: report, limit: limit, identified: identified,
                                  at: at, stale: stale)
        let currentQuota = issue == nil && Self.validWindow(entry, at: at)
        let remaining: Double?
        if currentQuota, let used = entry.window.usedPercent, used == 100 {
            remaining = 0
        } else if currentQuota, let full, let used = entry.window.usedPercent {
            remaining = full * (1 - used / 100)
        } else { remaining = nil }
        let state: LimitYieldEstimate.State = paused ? .paused
            : issue != nil ? .unavailable : full != nil ? .estimated : .learning
        let reason = paused ? "Learning paused" + (issue.map { "; " + $0 } ?? "")
            : issue ?? (full != nil ? "Estimated from account-matched usage; workload can change the yield"
                : "Learning: \(intervals.count)/3 intervals, \(Self.pointLabel(points))/10 quota points")
        return LimitYieldEstimate(id: entry.id, label: entry.window.label, state: state,
            unit: counter?.unit ?? limit?.unit ?? .tokens,
            basis: counter?.basis ?? limit?.basis ?? "Account-matched usage",
            fullAllowance: full, remainingAllowance: remaining, observations: intervals.count,
            observedQuotaPoints: points, reason: reason, learnedAt: full == nil ? nil : intervals.last?.at,
            sourceUpdatedAt: limit?.lastCounter?.observedAt)
    }

    private func estimateIssue(_ entry: UsageEntry, report: UsageReport, limit: Limit?,
                               identified: Bool, at: Date, stale: Bool) -> String? {
        guard identified else { return "An identified local account and reported provider plan are required" }
        guard report.permitsQuotaSampling else { return "Current account usage unavailable" }
        guard !stale, Self.finite(at), Self.validQuotaTime(report, at: at, maximumAge: 600) else {
            return "Current quota reading is stale; remaining yield is unknown"
        }
        guard Self.validWindow(entry, at: at) else { return "Quota or reset unavailable; remaining yield is unknown" }
        if case .unsupported(let reason) = report.planYieldScopes[entry.id] { return reason }
        guard report.planYieldScopes[entry.id] != nil else { return "Account-matched usage unavailable for this limit" }
        if let reason = report.planYieldReading?.unavailable[entry.id] { return reason }
        if let reason = limit?.unavailable { return reason }
        guard let limit, at >= limit.readAt, at.timeIntervalSince(limit.readAt) <= 600 else {
            return "Account-matched usage unavailable for this limit"
        }
        guard limit.used == entry.window.usedPercent, limit.reset == entry.window.resetsAt else {
            return "Current quota receipt was not accepted; remaining yield is unknown"
        }
        return nil
    }

    private func observeLimit(_ entry: UsageEntry, report: UsageReport, reading: PlanYieldReading?,
                              quotaAt: Date, at: Date, scope: inout Scope) {
        let signature = Self.limitSignature(entry, report: report)
        let counter = reading?.counters[entry.id]
        let counterKey = counter.map { Self.counterKey(signature, $0) }
        guard let selected = counterKey ?? scope.selected[signature] else { return }
        var limit = scope.limits[selected] ?? Limit(unit: counter?.unit ?? .tokens,
            basis: counter?.basis ?? "Account-matched usage", readAt: at)
        limit.intervals.removeAll { !Self.validInterval($0, at: at) }
        // Changing the schema cannot leave another schema's pending delta alive.
        if let previous = scope.selected[signature], previous != selected {
            scope.limits[previous]?.baseline = nil
        }
        scope.selected[signature] = selected
        updateQuota(&limit, entry: entry, at: at)
        let problem = Self.sourceIssue(entry, report: report, reading: reading,
                                       counter: counter, quotaAt: quotaAt)
        limit.unavailable = problem
        limit.readAt = at
        if problem == nil, let counter, Self.validWindow(entry, at: at) {
            updateCounter(&limit, entry: entry, counter: counter, at: at)
        } else { limit.baseline = nil }
        scope.limits[selected] = limit
    }

    private func updateQuota(_ limit: inout Limit, entry: UsageEntry, at: Date) {
        if limit.reset != entry.window.resetsAt {
            limit.baseline = nil
        } else if let previous = limit.used, let current = entry.window.usedPercent, current < previous {
            // A same-reset quota increase may be a credit, correction, or changed allowance.
            limit.intervals = []
            limit.baseline = nil
        }
        limit.reset = entry.window.resetsAt
        limit.used = entry.window.usedPercent
    }

    private func updateCounter(_ limit: inout Limit, entry: UsageEntry,
                               counter: PlanYieldCounter, at: Date) {
        guard let used = entry.window.usedPercent, let reset = entry.window.resetsAt else { return }
        let fresh = Baseline(total: counter.total, used: used, reset: reset,
                             generation: counter.generation, readAt: at)
        let previous = limit.lastCounter
        if let previous, counter.observedAt < previous.observedAt
            || (counter.observedAt == previous.observedAt && counter.total != previous.total) {
            limit.baseline = nil
            limit.unavailable = "Usage metadata timestamp did not advance monotonically"
            return
        }
        limit.lastCounter = counter
        guard let previous, counter.generation == previous.generation, counter.total >= previous.total,
              counter.observedAt >= previous.observedAt,
              counter.observedAt != previous.observedAt || counter.total == previous.total,
              var baseline = limit.baseline, baseline.reset == reset,
              baseline.generation == counter.generation,
              at.timeIntervalSince(baseline.readAt) <= Self.maximumGap else {
            limit.baseline = fresh
            return
        }
        baseline.readAt = at
        let points = used - baseline.used
        let amount = counter.total - baseline.total
        guard points >= 1 - 1e-8, amount > 0, amount.isFinite else {
            // Keep a quota decrease while waiting for lagging completion metadata, and
            // accumulate sub-point drops without repeatedly counting the same counter.
            limit.baseline = baseline
            return
        }
        limit.intervals.append(Interval(at: at, amount: amount, points: points))
        limit.intervals = Array(limit.intervals.suffix(30))
        limit.baseline = fresh
    }

    private static func sourceIssue(_ entry: UsageEntry, report: UsageReport, reading: PlanYieldReading?,
                                    counter: PlanYieldCounter?, quotaAt: Date) -> String? {
        if case .unsupported(let reason) = report.planYieldScopes[entry.id] { return reason }
        guard report.planYieldScopes[entry.id] != nil else { return "Account-matched usage unavailable for this limit" }
        if let reason = reading?.unavailable[entry.id] { return reason }
        guard let counter else { return "Account-matched usage unavailable for this limit" }
        guard counter.total.isFinite, counter.total >= 0, !counter.generation.isEmpty,
              !counter.basis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              finite(counter.observedAt), counter.observedAt <= quotaAt,
              quotaAt.timeIntervalSince(counter.observedAt) <= sourceAge else {
            return "Usage metadata is stale, incomplete, or invalid"
        }
        return nil
    }

    private mutating func invalidate(_ provider: Provider) {
        for key in scopes.keys where scopes[key]?.provider == provider { clearBaselines(key) }
        active.removeValue(forKey: provider.rawValue)
    }

    private mutating func clearBaselines(_ key: String) {
        guard var scope = scopes[key] else { return }
        for id in scope.limits.keys { scope.limits[id]?.baseline = nil }
        scopes[key] = scope
    }

    private mutating func prune(at: Date) {
        scopes = scopes.filter { at.timeIntervalSince($0.value.readAt) <= Self.lifetime }
        if scopes.count > 32 {
            let keep = Set(scopes.sorted { $0.value.readAt > $1.value.readAt }.prefix(32).map(\.key))
            scopes = scopes.filter { keep.contains($0.key) }
        }
        for key in Array(scopes.keys) {
            guard var scope = scopes[key] else { continue }
            let keep = Set(scope.limits.sorted { $0.value.readAt > $1.value.readAt }.prefix(128).map(\.key))
            scope.limits = scope.limits.filter { keep.contains($0.key) }
            scope.selected = scope.selected.filter { keep.contains($0.value) }
            scopes[key] = scope
        }
    }

    private static func scopeKey(_ provider: Provider, _ report: UsageReport) -> String? {
        guard let identity = verifiedAccountIdentity(provider, report: report),
              let plan = report.providerPlan, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return digest([provider.rawValue, identity, plan, report.accountType ?? "", report.workspace ?? "",
                       report.calibrationOrganizationID ?? "", report.calibrationAccountID ?? "",
                       report.antigravityMappingFingerprint ?? ""])
    }

    private static func limitSignature(_ entry: UsageEntry, report: UsageReport) -> String {
        let scope = report.planYieldScopes[entry.id].flatMap { try? JSONEncoder().encode($0) }
        return digest([entry.id, entry.bucketId, entry.window.windowDurationMins.map(String.init) ?? "unknown",
                       scope.map { String(decoding: $0, as: UTF8.self) } ?? "unsupported"])
    }

    private static func counterKey(_ signature: String, _ counter: PlanYieldCounter) -> String {
        digest([signature, counter.unit.rawValue, counter.basis])
    }
    private static func digest(_ values: [String]) -> String {
        let data = Data(values.map { "\($0.utf8.count):\($0)" }.joined().utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func validInterval(_ interval: Interval, at: Date) -> Bool {
        finite(interval.at) && interval.at <= at && at.timeIntervalSince(interval.at) <= lifetime
            && interval.amount.isFinite && interval.amount > 0
            && interval.points.isFinite && (1 - 1e-8...100).contains(interval.points)
    }
    private static func validWindow(_ entry: UsageEntry, at: Date) -> Bool {
        guard let used = entry.window.usedPercent, let reset = entry.window.resetsAt else { return false }
        return finite(at) && used.isFinite && (0...100).contains(used)
            && reset.isFinite && reset > at.timeIntervalSince1970
    }
    private static func validQuotaTime(_ report: UsageReport, at: Date, maximumAge: TimeInterval = sourceAge) -> Bool {
        let quotaAt = report.observedAt ?? at
        return finite(quotaAt) && quotaAt <= at && at.timeIntervalSince(quotaAt) <= maximumAge
    }
    private static func finite(_ date: Date) -> Bool { date.timeIntervalSince1970.isFinite }
    private static func pointLabel(_ points: Double) -> String { String(format: "%.1f", points) }
}
