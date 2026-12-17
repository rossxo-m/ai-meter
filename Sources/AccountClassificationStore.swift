import Foundation
import Combine

/// User labels are separate from provider/cache data and never affect quota or routing.
enum AccountCategory: String, CaseIterable, Codable, Identifiable {
    case personal, work, uncategorized
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

@MainActor
final class AccountClassificationStore: ObservableObject {
    static let preferenceKey = "accountPlanningCategories.v1"
    @Published private(set) var categories: [String: AccountCategory]
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        categories = (preferences.dictionary(forKey: Self.preferenceKey) as? [String: String] ?? [:])
            .compactMapValues(AccountCategory.init(rawValue:))
    }

    static func key(provider: Provider, identity: String) -> String { provider.rawValue + "/" + identity }

    func category(provider: Provider, report: UsageReport) -> AccountCategory {
        guard let identity = verifiedAccountIdentity(provider, report: report) else { return .uncategorized }
        let key = Self.key(provider: provider, identity: identity)
        return categories[key] ?? legacyCodexCategory(provider: provider, report: report)
            ?? .uncategorized
    }

    /// Codex categories were saved under the email alone before logins carried a plan class; both classes on that
    /// email start from it until one is set again.
    private func legacyCodexCategory(provider: Provider, report: UsageReport) -> AccountCategory? {
        guard provider == .codex, report.accountType != nil, report.workspace == nil, let email = report.account else { return nil }
        return categories[Self.key(provider: provider, identity: CachedAccount.identity(email: email, accountType: nil, workspace: nil))]
    }

    func set(_ category: AccountCategory, provider: Provider, report: UsageReport) {
        guard let identity = verifiedAccountIdentity(provider, report: report) else { return }
        categories[Self.key(provider: provider, identity: identity)] = category
        preferences.set(categories.mapValues(\.rawValue), forKey: Self.preferenceKey)
    }
}
