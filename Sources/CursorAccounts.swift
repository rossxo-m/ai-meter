import Foundation
import Combine

/// Explicit local metadata allowlist. No credentials, JWT payload, request, fingerprint,
/// response body, or inferred email can be encoded here.
struct RetainedCursorAccount: Codable, Identifiable, Equatable {
    let identity: ProviderAccountIdentity
    let plan: String?
    let entries: [UsageEntry]
    let updatedAt: Date
    var sourceUnavailable = false
    var id: String { identity.key }
    var report: UsageReport {
        var report = UsageReport(entries: entries, plan: plan, accountIdentity: identity)
        report.sourceUnavailable = sourceUnavailable
        return report
    }
    private enum CodingKeys: String, CodingKey { case identity, plan, entries, updatedAt, sourceUnavailable }
}

@MainActor
final class CursorAccountCache: ObservableObject {
    static let preferenceKey = "cursorAccountCache.v1"
    @Published private(set) var accounts: [RetainedCursorAccount]
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let saved = preferences.data(forKey: Self.preferenceKey)
            .flatMap { try? JSONDecoder().decode([RetainedCursorAccount].self, from: $0) } ?? []
        var newest: [String: RetainedCursorAccount] = [:]
        for account in saved where account.updatedAt.timeIntervalSince1970.isFinite && !account.entries.isEmpty {
            if newest[account.id].map({ $0.updatedAt >= account.updatedAt }) ?? false { continue }
            newest[account.id] = account
        }
        accounts = newest.values.sorted { $0.id < $1.id }
    }

    func lastQuota(matching identity: ProviderAccountIdentity?) -> (report: UsageReport, updatedAt: Date)? {
        guard let saved = accounts.filter({ account in
            (identity == nil || identity == account.identity) && account.entries.contains { $0.window.usedPercent != nil }
        }).max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
        var report = saved.report
        report.sourceUnavailable = true
        return (report, saved.updatedAt)
    }

    /// Marks existing metadata only. A rejected read cannot insert quotas or advance read time.
    func markUnavailable(_ identities: [ProviderAccountIdentity]) {
        // No current session on cold start leaves ownership unknown: fail closed for all
        // locally retained observations. A captured identity narrows this to affected accounts.
        let keys = Set(identities.isEmpty ? accounts.map(\.id) : identities.map(\.key))
        guard accounts.contains(where: { keys.contains($0.id) && !$0.sourceUnavailable }) else { return }
        accounts = accounts.map { account in
            var copy = account
            if keys.contains(account.id) { copy.sourceUnavailable = true }
            return copy
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(accounts) { preferences.set(data, forKey: Self.preferenceKey) }
    }

    /// Called only by the accepted local read callback. Saved observations survive logout.
    func record(_ report: UsageReport, at date: Date) {
        guard report.sourceDevice == nil, !report.sourceUnavailable, !report.entries.isEmpty,
              date.timeIntervalSince1970.isFinite,
              verifiedAccountIdentity(.cursor, report: report) != nil,
              let identity = report.accountIdentity else { return }
        let account = RetainedCursorAccount(identity: identity, plan: report.providerPlan,
                                            entries: report.entries, updatedAt: date)
        if accounts.first(where: { $0.id == account.id }).map({ $0.updatedAt > date }) ?? false { return }
        accounts = (accounts.filter { $0.id != account.id } + [account]).sorted { $0.id < $1.id }
        save()
    }
}
