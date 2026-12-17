import Foundation

enum AntigravityAllowanceUnit: String, Codable, CaseIterable {
    case turns, tokens
}

/// Estimated yield of each exact model at 100% of its separate allowance.
/// Automatic calibration learns these from covered metadata, never percentage averages.
struct AntigravityAllowanceProfile: Codable, Equatable {
    var unit: AntigravityAllowanceUnit = .tokens
    var fullAllowances: [String: Double] = [:]

    init(unit: AntigravityAllowanceUnit = .tokens, fullAllowances: [String: Double] = [:]) {
        self.unit = unit
        self.fullAllowances = fullAllowances
    }

    private enum CodingKeys: String, CodingKey { case unit, fullAllowances }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        unit = try fields.decodeIfPresent(AntigravityAllowanceUnit.self, forKey: .unit) ?? .tokens
        fullAllowances = try fields.decodeIfPresent([String: Double].self, forKey: .fullAllowances) ?? [:]
    }

    /// Stable, unambiguous local preference key; exact provider plan changes require recalibration.
    static func scope(for report: UsageReport?) -> String? {
        guard let report, !report.entries.isEmpty,
              report.entries.allSatisfy({ $0.bucketId == Provider.antigravity.rawValue }),
              let email = AntigravityUsage.accountEmail(report.account),
              let plan = report.providerPlan, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let encoded = try? JSONEncoder().encode([email.lowercased(), plan, report.antigravityMappingFingerprint ?? "unmapped"]) else { return nil }
        return "antigravity/allowance-profile/" + encoded.base64EncodedString()
    }
}

/// Display-only estimate: never insert this entry into provider reports, history or routing.
struct AntigravityAggregate {
    static let entryID = "antigravity/aggregate-estimate"
    let remainingPercent: Double?
    let context: String
    let modelCount: Int
    let calibratedCount: Int

    var entry: UsageEntry? {
        guard modelCount > 0 else { return nil }
        return UsageEntry(id: Self.entryID, bucketId: Provider.antigravity.rawValue,
                          bucketName: "Antigravity", window: RateLimitWindow(
                            usedPercent: remainingPercent.map { 100 - $0 },
                            windowDurationMins: nil, resetsAt: nil, periodName: "Combined estimate"))
    }

    init(report: UsageReport?, profile: AntigravityAllowanceProfile?, now: Date, stale: Bool) {
        let entries = report?.entries ?? []
        let identifiers = Set(entries.map(\.id))
        modelCount = identifiers.count
        calibratedCount = identifiers.filter { Self.allowance($0, in: profile) != nil }.count
        let result = Self.result(report: report, profile: profile, entries: entries,
                                 modelCount: modelCount, calibratedCount: calibratedCount,
                                 now: now, stale: stale)
        remainingPercent = result.percent
        context = result.context
    }

    private static func allowance(_ id: String, in profile: AntigravityAllowanceProfile?) -> Double? {
        guard let value = profile?.fullAllowances[id], value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func result(report: UsageReport?, profile: AntigravityAllowanceProfile?,
                               entries: [UsageEntry], modelCount: Int, calibratedCount: Int,
                               now: Date, stale: Bool) -> (percent: Double?, context: String) {
        guard !entries.isEmpty else { return (nil, "Model allowances unavailable") }
        guard AntigravityAllowanceProfile.scope(for: report) != nil else {
            return (nil, "Account or provider plan unknown · calibration unavailable")
        }
        guard !stale, report?.sourceUnavailable == false else {
            return (nil, "Model allowances stale or source unavailable · refresh required")
        }
        guard entries.count == modelCount, !entries.contains(where: { $0.id.isEmpty || $0.id == entryID }) else {
            return (nil, "Model allowances ambiguous · duplicate or invalid model identities")
        }
        guard calibratedCount == modelCount, let profile else {
            return (nil, "Not calibrated · \(calibratedCount) of \(modelCount) model allowances calibrated")
        }
        return weightedResult(entries, profile: profile, now: now)
    }

    private static func weightedResult(_ entries: [UsageEntry], profile: AntigravityAllowanceProfile,
                                       now: Date) -> (percent: Double?, context: String) {
        guard entries.allSatisfy({ entry in
            guard let used = entry.window.usedPercent else { return false }
            return used.isFinite && (0...100).contains(used)
        }) else { return (nil, "Model quota unknown · refresh required") }
        guard now.timeIntervalSince1970.isFinite, entries.allSatisfy({ entry in
            entry.window.resetsAt.map { $0.isFinite && $0 > now.timeIntervalSince1970 } ?? true
        }) else { return (nil, "Model reset unconfirmed · refresh required") }
        // Normalize first: even greatestFiniteMagnitude full yields cannot overflow the sums.
        let maximum = entries.compactMap { allowance($0.id, in: profile) }.max()!
        var total = 0.0, remaining = 0.0
        for entry in entries {
            let weight = profile.fullAllowances[entry.id]! / maximum
            total += weight
            remaining += weight * (1 - entry.window.usedPercent! / 100)
        }
        let percent = min(100, max(0, remaining / total * 100))
        return (percent, "Weighted by estimated full \(profile.unit == .tokens ? "token" : "turn") allowances · quotas are separate")
    }
}
