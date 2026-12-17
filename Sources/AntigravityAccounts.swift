import Foundation
import Combine

/// Local metadata allowlist: reported email, plan, model allowances, read time, source health.
/// No response bodies, display-name identities, credentials, team IDs, or inferred workspaces.
struct RetainedAntigravityAccount: Codable, Identifiable, Equatable {
    struct Allowance: Codable, Equatable {
        let id: String
        let label: String
        let usedPercent: Double?
        let resetsAt: Double?

        var entry: UsageEntry {
            .init(id: id, bucketId: "antigravity", bucketName: "Antigravity",
                  window: .init(usedPercent: usedPercent, windowDurationMins: nil,
                                resetsAt: resetsAt, periodName: label))
        }
    }

    let email: String
    let plan: String?
    private let allowances: [Allowance]
    let updatedAt: Date
    var sourceUnavailable = false
    var id: String { verifiedAccountIdentity(.antigravity, report: report)! }
    var entries: [UsageEntry] { allowances.map(\.entry) }
    var report: UsageReport {
        var report = UsageReport(entries: entries, plan: plan, account: email)
        report.sourceUnavailable = sourceUnavailable
        return report
    }

    init?(report: UsageReport, at date: Date) {
        guard report.sourceDevice == nil, !report.sourceUnavailable,
              let email = AntigravityUsage.accountEmail(report.account),
              date.timeIntervalSince1970.isFinite, !report.entries.isEmpty,
              report.entries.allSatisfy({ $0.bucketId == "antigravity" && $0.window.windowDurationMins == nil &&
                  !$0.window.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  $0.id == AntigravityUsage.modelID($0.window.label) }) else { return nil }
        self.email = email
        plan = report.providerPlan
        allowances = report.entries.map {
            Allowance(id: $0.id, label: $0.window.label, usedPercent: $0.window.usedPercent, resetsAt: $0.window.resetsAt)
        }
        updatedAt = date
    }

    private enum CodingKeys: String, CodingKey { case email, plan, allowances, updatedAt, sourceUnavailable }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let email = AntigravityUsage.accountEmail(try fields.decode(String.self, forKey: .email)) else {
            throw DecodingError.dataCorruptedError(forKey: .email, in: fields, debugDescription: "Invalid reported account email")
        }
        self.email = email
        plan = try fields.decodeIfPresent(String.self, forKey: .plan)
        allowances = try fields.decode([Allowance].self, forKey: .allowances)
        updatedAt = try fields.decode(Date.self, forKey: .updatedAt)
        sourceUnavailable = try fields.decode(Bool.self, forKey: .sourceUnavailable)
        guard updatedAt.timeIntervalSince1970.isFinite, !allowances.isEmpty,
              Set(allowances.map(\.id)).count == allowances.count,
              allowances.allSatisfy({
                  $0.id == AntigravityUsage.modelID($0.label) && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  ($0.usedPercent.map { $0.isFinite && (0...100).contains($0) } ?? true) &&
                  ($0.resetsAt.map(\.isFinite) ?? true)
              }) else {
            throw DecodingError.dataCorruptedError(forKey: .allowances, in: fields, debugDescription: "Invalid retained model allowance")
        }
    }
}

@MainActor
final class AntigravityAccountCache: ObservableObject {
    static let preferenceKey = "antigravityAccountCache.v1"
    private static let unidentifiedKey = "antigravityUnidentifiedQuota.v1"
    private struct UnidentifiedQuota: Codable {
        let entries: [UsageEntry]
        let updatedAt: Date

        var modelEntries: [UsageEntry] {
            let prefix = AntigravityUsage.modelID("")
            return entries.compactMap { entry in
                guard entry.bucketId == Provider.antigravity.rawValue, entry.id.hasPrefix(prefix) else { return nil }
                let label = String(entry.id.dropFirst(prefix.count))
                guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                // Generic windows omit periodName on disk. The exact model ID carries the label.
                var window = entry.window
                window.periodName = label
                return UsageEntry(id: entry.id, bucketId: entry.bucketId, bucketName: entry.bucketName, window: window)
            }
        }
    }
    @Published private(set) var accounts: [RetainedAntigravityAccount]
    private var unidentified: UnidentifiedQuota?
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let saved = preferences.data(forKey: Self.preferenceKey)
            .flatMap { try? JSONDecoder().decode([RetainedAntigravityAccount].self, from: $0) } ?? []
        var newest: [String: RetainedAntigravityAccount] = [:]
        for account in saved {
            if newest[account.id].map({ $0.updatedAt >= account.updatedAt }) ?? false { continue }
            newest[account.id] = account
        }
        accounts = newest.values.sorted { $0.id < $1.id }
        unidentified = preferences.data(forKey: Self.unidentifiedKey)
            .flatMap { try? JSONDecoder().decode(UnidentifiedQuota.self, from: $0) }
    }

    var lastQuota: (report: UsageReport, updatedAt: Date)? {
        let saved = accounts.filter { $0.entries.contains { $0.window.usedPercent != nil } }
            .max(by: { $0.updatedAt < $1.updatedAt })
        if let unidentified, saved.map({ $0.updatedAt < unidentified.updatedAt }) ?? true {
            let models = unidentified.modelEntries
            if models.contains(where: { $0.window.usedPercent != nil }) {
                return (UsageReport(entries: models, sourceUnavailable: true), unidentified.updatedAt)
            }
        }
        guard let saved else { return nil }
        var report = saved.report
        report.sourceUnavailable = true
        return (report, saved.updatedAt)
    }

    /// Failure or an unidentified response cannot advance a retained quota or read time.
    /// Without a same-response identity, affected account ownership is unknown.
    func markUnavailable() {
        guard accounts.contains(where: { !$0.sourceUnavailable }) else { return }
        accounts = accounts.map { account in
            var copy = account
            copy.sourceUnavailable = true
            return copy
        }
        save()
    }

    /// Called by the accepted local read callback. A peer response is never imported.
    func record(_ report: UsageReport?, at date: Date) {
        guard report?.sourceDevice == nil else { return }
        guard let report, let account = RetainedAntigravityAccount(report: report, at: date) else {
            if let report, report.account == nil, report.permitsQuotaSampling,
               report.entries.contains(where: { $0.window.usedPercent != nil }),
               report.entries.allSatisfy({ $0.bucketId == Provider.antigravity.rawValue }),
               unidentified.map({ $0.updatedAt <= date }) ?? true {
                let reading = UnidentifiedQuota(entries: report.entries, updatedAt: date)
                if let data = try? JSONEncoder().encode(reading) {
                    unidentified = reading
                    preferences.set(data, forKey: Self.unidentifiedKey)
                }
            }
            markUnavailable()
            return
        }
        if accounts.first(where: { $0.id == account.id }).map({ $0.updatedAt > date }) ?? false { return }
        accounts = (accounts.filter { $0.id != account.id } + [account]).sorted { $0.id < $1.id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(accounts) { preferences.set(data, forKey: Self.preferenceKey) }
    }
}
