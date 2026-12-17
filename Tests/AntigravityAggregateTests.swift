import Foundation

@main enum AntigravityAggregateTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func model(_ label: String, remaining: Double?, reset: Double? = nil) -> UsageEntry {
        UsageEntry(id: AntigravityUsage.modelID(label), bucketId: "antigravity", bucketName: "Antigravity",
                   window: RateLimitWindow(usedPercent: remaining.map { 100 - $0 }, windowDurationMins: nil,
                                           resetsAt: reset, periodName: label))
    }

    static func report(_ entries: [UsageEntry]) -> UsageReport {
        UsageReport(entries: entries, plan: "Synthetic Plan", account: "reader@example.test")
    }

    static func aggregate(_ report: UsageReport?, _ profile: AntigravityAllowanceProfile?,
                          stale: Bool = false) -> AntigravityAggregate {
        AntigravityAggregate(report: report, profile: profile, now: now, stale: stale)
    }

    static func assertNear(_ actual: Double?, _ expected: Double) {
        precondition(actual.map { abs($0 - expected) < 0.000001 } == true, "Expected \(expected), got \(String(describing: actual))")
    }

    static func main() throws {
        let entries = [model("Flash", remaining: 100), model("Argon", remaining: 30), model("Claude", remaining: 0)]
        let source = report(entries)
        let profile = AntigravityAllowanceProfile(fullAllowances: Dictionary(uniqueKeysWithValues:
            zip(entries.map(\.id), [1000.0, 200.0, 100.0])))
        let combined = aggregate(source, profile)
        assertNear(combined.remainingPercent, 1060.0 / 1300 * 100)
        precondition(combined.context == "Weighted by estimated full token allowances · quotas are separate")
        precondition(combined.modelCount == 3 && combined.calibratedCount == 3)
        precondition(combined.entry?.id == "antigravity/aggregate-estimate")
        precondition(combined.entry?.window.label == "Combined estimate")
        precondition(combined.entry?.window.resetsAt == nil && combined.entry?.window.windowDurationMins == nil)
        assertNear(combined.entry?.window.usedPercent, 100 - 1060.0 / 1300 * 100)
        precondition(source.entries == entries && !source.entries.contains { $0.id == combined.entry?.id }, "No provider-report mutation")

        let noWeights = aggregate(source, nil)
        precondition(noWeights.remainingPercent == nil && noWeights.entry?.window.usedPercent == nil)
        precondition(noWeights.context == "Not calibrated · 0 of 3 model allowances calibrated")
        for invalid in [0.0, -1, Double.nan, Double.infinity, -Double.infinity] {
            var incomplete = profile
            incomplete.fullAllowances[entries[1].id] = invalid
            let result = aggregate(source, incomplete)
            precondition(result.remainingPercent == nil && result.calibratedCount == 2)
            precondition(result.context == "Not calibrated · 2 of 3 model allowances calibrated")
        }
        var incomplete = profile
        incomplete.fullAllowances.removeValue(forKey: entries[0].id)
        precondition(aggregate(source, incomplete).remainingPercent == nil)
        precondition(aggregate(source, profile, stale: true).remainingPercent == nil)
        var unavailable = source
        unavailable.sourceUnavailable = true
        precondition(aggregate(unavailable, profile).remainingPercent == nil)
        try quotaAndResetStates(profile)
        try scopeAndSerialization(source, profile)
        try independentModelsAndExtremes(source, profile)
        precondition(aggregate(nil, nil).entry == nil && aggregate(report([]), profile).entry == nil)
        print("Antigravity aggregate: weighted yield, calibration, identity/plan scope, quota/reset/stale unknowns, exact variants, overflow and nonmutation passed")
    }

    static func quotaAndResetStates(_ profile: AntigravityAllowanceProfile) throws {
        for unknown in [nil, Double.nan, Double.infinity] as [Double?] {
            let source = report([model("Flash", remaining: 100), model("Argon", remaining: unknown), model("Claude", remaining: 0)])
            let result = aggregate(source, profile)
            precondition(result.remainingPercent == nil && result.context.contains("quota unknown"))
        }
        for reset in [now.timeIntervalSince1970 - 1, now.timeIntervalSince1970] {
            let source = report([model("Flash", remaining: 100, reset: reset), model("Argon", remaining: 30), model("Claude", remaining: 0)])
            let result = aggregate(source, profile)
            precondition(result.remainingPercent == nil && result.context.contains("reset unconfirmed"))
        }
        let future = report([model("Flash", remaining: 100, reset: now.timeIntervalSince1970 + 1), model("Argon", remaining: 30), model("Claude", remaining: 0)])
        assertNear(aggregate(future, profile).remainingPercent, 1060.0 / 1300 * 100)
        let malformed = try AntigravityUsage.report(from: Data(#"""
        {"userStatus":{"email":"reader@example.test","planStatus":{"planInfo":{"planName":"Synthetic Plan"}},"models":[
          {"label":"Flash","quotaInfo":{"remainingFraction":-0.1}},
          {"label":"Argon","quotaInfo":{"remainingFraction":1.1}},
          {"label":"Claude","quotaInfo":{"remainingFraction":"1"}}
        ]}}
        """#.utf8))
        precondition(aggregate(malformed, profile).remainingPercent == nil)
    }

    static func scopeAndSerialization(_ source: UsageReport, _ profile: AntigravityAllowanceProfile) throws {
        let scope = AntigravityAllowanceProfile.scope(for: source)!
        var changed = source
        changed.account = "  READER@EXAMPLE.TEST\n"
        precondition(AntigravityAllowanceProfile.scope(for: changed) == scope)
        for account in [nil, "invalid", "other@example.test"] {
            changed.account = account
            precondition(AntigravityAllowanceProfile.scope(for: changed) != scope)
        }
        changed = source
        for plan in [nil, "", "  ", "synthetic plan", "Synthetic Plan ", "Other Plan"] {
            changed.plan = plan
            precondition(AntigravityAllowanceProfile.scope(for: changed) != scope)
        }
        changed = source
        changed.applyPlanCorrection { _, _ in "User correction" }
        precondition(AntigravityAllowanceProfile.scope(for: changed) == scope, "Scope uses exact provider plan, not correction")
        changed = source
        changed.plan = nil
        changed.applyPlanCorrection { _, _ in "User correction" }
        precondition(aggregate(changed, profile).remainingPercent == nil)
        let foreign = UsageEntry(id: "other", bucketId: "codex", bucketName: "Codex", window: source.entries[0].window)
        precondition(AntigravityAllowanceProfile.scope(for: report(source.entries + [foreign])) == nil)
        precondition(aggregate(report(source.entries + [foreign]), profile).remainingPercent == nil)
        let roundTrip = try JSONDecoder().decode(AntigravityAllowanceProfile.self, from: JSONEncoder().encode(profile))
        precondition(roundTrip == profile)
        let empty = try JSONDecoder().decode(AntigravityAllowanceProfile.self, from: Data("{}".utf8))
        precondition(empty.unit == .tokens && empty.fullAllowances.isEmpty)
        var tokens = profile
        tokens.unit = .tokens
        precondition(aggregate(source, tokens).context.contains("full token allowances"))
    }

    static func independentModelsAndExtremes(_ source: UsageReport, _ profile: AntigravityAllowanceProfile) throws {
        let duplicate = aggregate(report(source.entries + [source.entries[0]]), profile)
        precondition(duplicate.remainingPercent == nil && duplicate.context.contains("duplicate"))
        let variants = report([model("Flash (High)", remaining: 100), model("Flash (Low)", remaining: 0)])
        var weights = AntigravityAllowanceProfile(fullAllowances: [variants.entries[0].id: 9, variants.entries[1].id: 1])
        assertNear(aggregate(variants, weights).remainingPercent, 90)
        weights.fullAllowances = [AntigravityUsage.modelID("Flash"): 10]
        precondition(aggregate(variants, weights).calibratedCount == 0, "Variants require their exact own full yields")
        let extremes = report([model("A", remaining: 100), model("B", remaining: 0)])
        weights.fullAllowances = Dictionary(uniqueKeysWithValues: extremes.entries.map { ($0.id, Double.greatestFiniteMagnitude) })
        assertNear(aggregate(extremes, weights).remainingPercent, 50)
        weights.fullAllowances[extremes.entries[1].id] = .leastNonzeroMagnitude
        assertNear(aggregate(extremes, weights).remainingPercent, 100)
        for remaining in [0.0, 100.0] {
            let all = report([model("A", remaining: remaining), model("B", remaining: remaining)])
            assertNear(aggregate(all, weights).remainingPercent, remaining)
        }
    }
}
