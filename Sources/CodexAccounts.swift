import Foundation
import Combine

/// Account-wide token history from Codex's `account/usage/read`, the data behind its usage calendar.
struct CodexTokenUsage: Codable, Equatable {
    var daily: [DayKey: Int64] = [:]
    /// Actual local account/usage/read observations, independent of quota read timestamps.
    /// Peer snapshots without token-history provenance cannot supersede these days.
    var localDailyReadAt: [DayKey: Date]?
    /// The latest successful token-history response, independent of quota reads.
    /// This does not make omitted days recent or establish that any bucket is final.
    var localReadAt: Date?
    /// Retain the provider's boundary representation without interpreting its timezone.
    /// A date-only start is not evidence for either a UTC or device-calendar boundary.
    var dailyBucketStarts: [DayKey: [String]]?
    var lifetimeTokens: Int64?
    var peakDailyTokens: Int64?
    var currentStreakDays: Int?
    var longestStreakDays: Int?
    var longestTurnSeconds: Int?

    init() {}

    /// Older caches can establish read age only from explicit token-day observations.
    /// CachedAccount.updatedAt is a quota timestamp and is never a substitute.
    var lastLocalReadAt: Date? {
        [localReadAt, localDailyReadAt?.values.max()].compactMap { $0 }.max()
    }

    /// Parses the app-server result; returns the usage, the account email attached by the client and
    /// that login's plan class (`codexAccountKind`), so history attaches to the same login as its limits.
    static func parse(_ data: Data) throws -> (usage: CodexTokenUsage, account: String?, accountType: String?) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawBuckets = root["dailyUsageBuckets"],
              rawBuckets is NSNull || rawBuckets is [[String: Any]] else {
            throw ProviderError.invalidResponse("Codex")
        }
        func int64(_ value: Any?) -> Int64? {
            (value as? String).flatMap { Int64($0) } ?? jsonNumber(value).flatMap { Int64(exactly: $0) }
        }
        var usage = CodexTokenUsage()
        for bucket in rawBuckets as? [[String: Any]] ?? [] {
            guard let start = bucket["startDate"] as? String, start.count >= 10,
                  let tokens = int64(bucket["tokens"]) else { throw ProviderError.invalidResponse("Codex") }
            let day = String(start.prefix(10))
            usage.daily[day, default: 0] += max(0, tokens)
            if usage.dailyBucketStarts == nil { usage.dailyBucketStarts = [:] }
            usage.dailyBucketStarts?[day, default: []].append(start)
        }
        let summary = root["summary"] as? [String: Any] ?? [:]
        usage.lifetimeTokens = int64(summary["lifetimeTokens"])
        usage.peakDailyTokens = int64(summary["peakDailyTokens"])
        usage.currentStreakDays = int64(summary["currentStreakDays"]).map(Int.init)
        usage.longestStreakDays = int64(summary["longestStreakDays"]).map(Int.init)
        usage.longestTurnSeconds = int64(summary["longestRunningTurnSec"]).map(Int.init)
        let account = root["meterAccount"] as? [String: Any]
        let email = (account?["email"] as? String)?.trimmingCharacters(in: .whitespaces)
        return (usage, email?.isEmpty == false ? email : nil, codexAccountKind(account?["planType"] as? String))
    }
}

/// The last successful Codex read for one ChatGPT account.
struct CachedAccount: Codable, Identifiable, Equatable {
    let email: String
    var plan: String?
    var accountType: String? = nil
    var workspace: String? = nil
    var entries: [UsageEntry]
    var availableResetCount: Int?
    var updatedAt: Date
    var tokenUsage: CodexTokenUsage?
    /// The device name when this reading came from a synced peer; nil for this Mac.
    var device: String?
    var codexCredits: CodexCredits? = nil
    /// Claude's account UUID, when known (Claude accounts only).
    var accountUuid: String? = nil
    /// Organization verified by the reading device. Older rows may lack it.
    var claudeOrganizationUuid: String? = nil
    /// Codex account ID (`account_id` from usage/auth), when known (Codex accounts only).
    var codexAccountId: String? = nil
    /// The origin's latest quota read failed or was stale; windows remain last-known observations.
    var sourceUnavailable = false
    var quotaSource: String? = nil
    var quotaUnconfirmed = false
    var quotaUnconfirmedAt: Date? = nil
    var announcedResetAt: Date? = nil
    var awaitsAnnouncedReset: Bool { announcedResetAt.map { updatedAt < $0 } ?? false }

    /// Token-history reads do not establish a quota read. Older caches also use distantPast
    /// as an explicit unknown sentinel; never promote that into observation provenance.
    var quotaObservedAt: Date? {
        guard !entries.isEmpty || codexCredits != nil || availableResetCount != nil,
              updatedAt != .distantPast, updatedAt.timeIntervalSince1970.isFinite else { return nil }
        return updatedAt
    }

    /// Reconstruct every consumer's report with the same observation and invalidation metadata.
    var usageReport: UsageReport {
        var report = UsageReport(entries: entries, plan: plan, accountType: accountType,
                                 workspace: workspace, availableResetCount: availableResetCount,
                                 account: email, codexCredits: codexCredits)
        report.accountUuid = accountUuid
        report.calibrationOrganizationID = claudeOrganizationUuid
        report.observedAt = quotaObservedAt
        report.sourceDevice = device
        report.sourceUnavailable = sourceUnavailable
        report.quotaSource = quotaSource
        report.quotaUnconfirmed = quotaUnconfirmed
        report.quotaUnconfirmedAt = quotaUnconfirmedAt
        report.announcedResetAt = announcedResetAt
        report.planCorrected = planCorrected
        report.reportedPlan = reportedPlan
        return report
    }
    /// As on UsageReport: `plan` is the user's correction and `reportedPlan` the provider's own plan.
    var planCorrected = false
    var reportedPlan: String? = nil

    private enum CodingKeys: String, CodingKey {
        case email, plan, accountType, workspace, entries, availableResetCount, updatedAt, tokenUsage, device, codexCredits, accountUuid, sourceUnavailable
        case planCorrected, reportedPlan, quotaSource, announcedResetAt, quotaUnconfirmed, quotaUnconfirmedAt, claudeOrganizationUuid, codexAccountId
    }

    /// The provider's own plan. A marked plan saved before corrections were tracked has no known provider plan.
    var providerPlan: String? {
        if planCorrected { return reportedPlan }
        return plan?.hasSuffix(manualPlanSuffix) == true ? nil : plan
    }

    /// Shows the current correction of the provider's plan, so a correction removed since it was saved is dropped.
    mutating func applyPlanCorrection(_ correct: (_ plan: String?, _ email: String) -> String?) {
        let original = providerPlan
        let shown = correct(original, email)
        planCorrected = shown != original
        reportedPlan = planCorrected ? original : nil
        plan = shown
    }

    var id: String { claudeOwnerKey.map(ClaudeQuotaOwner.scopedIdentity) ?? displayIdentity }
    var displayIdentity: String { Self.identity(email: email, accountType: accountType, workspace: workspace) }

    var claudeOwnerKey: String? { ClaudeQuotaOwner.ownerKey(account: accountUuid, organization: claudeOrganizationUuid) }

    func matches(_ report: UsageReport?) -> Bool {
        guard let report else { return false }
        if let accountUuid, let reported = report.accountUuid,
           accountUuid.caseInsensitiveCompare(reported) != .orderedSame { return false }
        return id == Self.quotaIdentity(report)
    }

    static func quotaIdentity(_ report: UsageReport) -> String? {
        report.claudeOwnerKey.map(ClaudeQuotaOwner.scopedIdentity) ?? identity(report)
    }

    static func identity(email: String, accountType: String?, workspace: String?) -> String {
        func normalized(_ value: String?) -> String {
            value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        }
        // Length prefixes keep missing metadata distinct without allowing delimiters in a
        // workspace name to make two identities collide. Codex has no organization metadata.
        let parts = [normalized(email), normalized(accountType), normalized(workspace)]
        return parts.map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func identity(_ report: UsageReport) -> String? {
        report.account.map { identity(email: $0, accountType: report.accountType, workspace: report.workspace) }
    }

    /// A superseded reading with no workspace/type is retained as history, not
    /// counted as evidence of a second account. Known workspaces stay separate.
    static func visibleAccounts(_ accounts: [CachedAccount]) -> [CachedAccount] {
        guard accounts.count > 1 else { return accounts }
        func login(_ account: CachedAccount) -> String {
            account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        func unidentified(_ account: CachedAccount) -> Bool {
            [account.accountType, account.workspace].allSatisfy {
                ($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        var newestIdentifiedByLogin: [String: Date] = [:]
        for account in accounts where account.claudeOwnerKey == nil && !unidentified(account) {
            let key = login(account)
            if let existing = newestIdentifiedByLogin[key] {
                if account.updatedAt > existing { newestIdentifiedByLogin[key] = account.updatedAt }
            } else {
                newestIdentifiedByLogin[key] = account.updatedAt
            }
        }
        guard !newestIdentifiedByLogin.isEmpty else { return accounts }
        return accounts.filter { candidate in
            if candidate.claudeOwnerKey != nil || !unidentified(candidate) { return true }
            guard let newest = newestIdentifiedByLogin[login(candidate)] else { return true }
            return !(newest > candidate.updatedAt)
        }
    }

    /// A passed reset invalidates the last reading; usage since then is unknown until refreshed.
    func windows(now: Date) -> [(entry: UsageEntry, used: Double?, refilled: Bool)] {
        let main = entries.first?.bucketId
        return entries.filter { $0.bucketId == main }.map { entry in
            let refilled = awaitsAnnouncedReset || (entry.window.resetsAt.map { $0 <= now.timeIntervalSince1970 } ?? false)
            let age = now.timeIntervalSince(updatedAt)
            let unknown = quotaUnconfirmed || !age.isFinite || age < 0 || (entry.window.resetsAt == nil && (age > 600 || sourceUnavailable))
            return (entry, refilled || unknown ? nil : entry.window.usedPercent, refilled)
        }
    }

    /// Store invalidation separately; provider percentages, reset deadlines and observation time
    /// remain exactly as read, including through persistence and peer export.
    func rolled(by reset: UniversalReset, now: Date) -> CachedAccount {
        guard reset.date <= now, updatedAt < reset.date else { return self }
        var result = self
        result.announcedResetAt = max(announcedResetAt ?? reset.date, reset.date)
        return result
    }

    /// Remaining quota in the most constrained main window, for ranking accounts to switch to.
    func remaining(now: Date) -> Double? {
        let windows = windows(now: now)
        guard !windows.isEmpty, windows.allSatisfy({ $0.used != nil }) else { return nil }
        return 100 - (windows.compactMap(\.used).max() ?? 0)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.displayIdentity == rhs.displayIdentity && lhs.updatedAt == rhs.updatedAt && lhs.plan == rhs.plan
            && lhs.accountType == rhs.accountType && lhs.workspace == rhs.workspace
            && lhs.availableResetCount == rhs.availableResetCount && lhs.tokenUsage == rhs.tokenUsage
            && lhs.codexCredits == rhs.codexCredits && lhs.sourceUnavailable == rhs.sourceUnavailable
            && lhs.claudeOrganizationUuid == rhs.claudeOrganizationUuid && lhs.codexAccountId == rhs.codexAccountId
            && lhs.quotaUnconfirmedAt == rhs.quotaUnconfirmedAt && lhs.quotaUnconfirmed == rhs.quotaUnconfirmed && lhs.quotaSource == rhs.quotaSource && lhs.announcedResetAt == rhs.announcedResetAt
    }
}

extension CachedAccount {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        email = try values.decode(String.self, forKey: .email)
        plan = try values.decodeIfPresent(String.self, forKey: .plan)
        accountType = try values.decodeIfPresent(String.self, forKey: .accountType)
        workspace = try values.decodeIfPresent(String.self, forKey: .workspace)
        entries = try values.decode([UsageEntry].self, forKey: .entries)
        availableResetCount = try values.decodeIfPresent(Int.self, forKey: .availableResetCount)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        tokenUsage = try values.decodeIfPresent(CodexTokenUsage.self, forKey: .tokenUsage)
        device = try values.decodeIfPresent(String.self, forKey: .device)
        codexCredits = (try? values.decodeIfPresent(CodexCredits.self, forKey: .codexCredits)) ?? nil
        accountUuid = try values.decodeIfPresent(String.self, forKey: .accountUuid)
        claudeOrganizationUuid = try values.decodeIfPresent(String.self, forKey: .claudeOrganizationUuid)
        codexAccountId = try values.decodeIfPresent(String.self, forKey: .codexAccountId)
        sourceUnavailable = try values.decodeIfPresent(Bool.self, forKey: .sourceUnavailable) ?? false
        quotaUnconfirmed = try values.decodeIfPresent(Bool.self, forKey: .quotaUnconfirmed) ?? false
        quotaUnconfirmedAt = try values.decodeIfPresent(Date.self, forKey: .quotaUnconfirmedAt)
        if quotaUnconfirmedAt.map({ !$0.timeIntervalSince1970.isFinite || $0 < updatedAt }) == true { quotaUnconfirmedAt = nil }
        quotaSource = try values.decodeIfPresent(String.self, forKey: .quotaSource)
        announcedResetAt = try values.decodeIfPresent(Date.self, forKey: .announcedResetAt)
        if announcedResetAt.map({ !$0.timeIntervalSince1970.isFinite || $0 <= updatedAt }) == true { announcedResetAt = nil }
        planCorrected = try values.decodeIfPresent(Bool.self, forKey: .planCorrected) ?? false
        reportedPlan = try values.decodeIfPresent(String.self, forKey: .reportedPlan)
    }

    /// The same fields synthesized encoding wrote, plus correction provenance only for a corrected plan. Codex
    /// plans are never corrected, so saved Codex accounts keep exactly their permitted fields.
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(email, forKey: .email)
        try values.encodeIfPresent(plan, forKey: .plan)
        try values.encodeIfPresent(accountType, forKey: .accountType)
        try values.encodeIfPresent(workspace, forKey: .workspace)
        try values.encode(entries, forKey: .entries)
        try values.encodeIfPresent(availableResetCount, forKey: .availableResetCount)
        try values.encode(updatedAt, forKey: .updatedAt)
        try values.encodeIfPresent(tokenUsage, forKey: .tokenUsage)
        try values.encodeIfPresent(device, forKey: .device)
        try values.encodeIfPresent(codexCredits, forKey: .codexCredits)
        try values.encodeIfPresent(accountUuid, forKey: .accountUuid)
        try values.encodeIfPresent(claudeOrganizationUuid, forKey: .claudeOrganizationUuid)
        try values.encodeIfPresent(codexAccountId, forKey: .codexAccountId)
        try values.encode(sourceUnavailable, forKey: .sourceUnavailable)
        if quotaUnconfirmed {
            try values.encode(true, forKey: .quotaUnconfirmed)
            try values.encodeIfPresent(quotaUnconfirmedAt, forKey: .quotaUnconfirmedAt)
        }
        try values.encodeIfPresent(quotaSource, forKey: .quotaSource)
        try values.encodeIfPresent(announcedResetAt, forKey: .announcedResetAt)
        if planCorrected {
            try values.encode(true, forKey: .planCorrected)
            try values.encodeIfPresent(reportedPlan, forKey: .reportedPlan)
        }
    }
}

/// Coverage of known readings for one provider window. Plans can have different capacities,
/// so the summary counts logins instead of combining their remaining percentages.
struct AccountWindowSummary {
    let total: Int
    let known: Int
    let recent: Int
    var unknown: Int { total - known }
    var lastKnown: Int { known - recent }
}

/// One observed login per account identity, with 5-hour and weekly limits kept separate. Cached readings
/// remain visible until their own reset; a missing reset is trusted only for ten minutes.
struct AccountPoolSummary {
    let total: Int
    let fiveHours: AccountWindowSummary
    let week: AccountWindowSummary

    private struct Observation {
        let entries: [UsageEntry]
        let updatedAt: Date
        let sourceUnavailable: Bool
        var invalidated = false
    }

    init(accounts: [CachedAccount], current: UsageReport?, currentFresh: Bool, now: Date) {
        var observed: [String: Observation] = [:]
        for account in CachedAccount.visibleAccounts(accounts) where observed[account.id] == nil || observed[account.id]!.updatedAt < account.updatedAt {
            observed[account.id] = Observation(entries: account.entries, updatedAt: account.updatedAt, sourceUnavailable: account.sourceUnavailable, invalidated: account.awaitsAnnouncedReset || account.quotaUnconfirmed)
        }
        if let id = current.flatMap(CachedAccount.quotaIdentity) {
            if currentFresh, let current {
                observed[id] = Observation(entries: current.entries, updatedAt: current.observedAt ?? now, sourceUnavailable: current.sourceUnavailable, invalidated: current.awaitsAnnouncedReset || current.quotaUnconfirmed)
            } else if observed[id] == nil {
                observed[id] = Observation(entries: [], updatedAt: .distantPast, sourceUnavailable: true)
            }
        }
        total = observed.count
        fiveHours = Self.summarize(Array(observed.values), duration: 300, now: now)
        week = Self.summarize(Array(observed.values), duration: 10080, now: now)
    }

    private static func summarize(_ accounts: [Observation], duration: Int, now: Date) -> AccountWindowSummary {
        var known = 0
        var recent = 0
        for account in accounts {
            let age = now.timeIntervalSince(account.updatedAt)
            guard age >= 0, !account.invalidated, let main = account.entries.first?.bucketId else { continue }
            let windows = account.entries.filter { $0.bucketId == main && $0.window.windowDurationMins == duration }
            guard !windows.isEmpty, windows.allSatisfy({ window in
                window.window.usedPercent != nil &&
                (window.window.resetsAt.map { $0 > now.timeIntervalSince1970 } ?? (age <= 600 && !account.sourceUnavailable))
            }) else { continue }
            known += 1
            if age <= 600 && !account.sourceUnavailable { recent += 1 }
        }
        return AccountWindowSummary(total: accounts.count, known: known, recent: recent)
    }
}

/// Value-only ownership evidence used by the retained-quota cache.
struct ClaudeQuotaOwner: Equatable {
    let email: String
    let accountId: String
    let accountUuid: String?
    let organizationUuid: String?

    var selectionKey: String {
        [accountId, accountUuid?.lowercased() ?? "", organizationUuid?.lowercased() ?? ""].joined(separator: "\u{1f}")
    }

    var ownerKey: String? { Self.ownerKey(account: accountUuid, organization: organizationUuid) }

    static func scopedIdentity(_ ownerKey: String) -> String { "claude-owner-v1/" + ownerKey }

    static func ownerKey(account: String?, organization: String?) -> String? {
        guard let account, !account.isEmpty, let organization, !organization.isEmpty else { return nil }
        return [account.lowercased(), organization.lowercased()].map { "\($0.utf8.count):\($0)" }.joined()
    }

    /// Distinguish owners with the same visible workspace or email without
    /// changing the row identity or the underlying provider labels.
    static func displayLabels(_ reports: [UsageReport]) -> [String: String] {
        let owners = reports.compactMap { report in
            report.claudeOwnerKey.map { (key: $0, report: report) }
        }
        let groups = Dictionary(grouping: owners) {
            ($0.report.workspace ?? $0.report.account ?? "").lowercased()
        }
        var labels: [String: String] = [:]
        for rows in groups.values where Set(rows.map(\.key)).count > 1 {
            let accountsByOrganization = Dictionary(grouping: rows) { $0.report.calibrationOrganizationID?.lowercased() }
            for row in rows {
                guard let organization = row.report.calibrationOrganizationID else { continue }
                let sameOrganization = accountsByOrganization[organization.lowercased()] ?? []
                let organizationLabel = shortIdentifier(organization, among: rows.compactMap { $0.report.calibrationOrganizationID })
                let account = Set(sameOrganization.map(\.key)).count > 1
                    ? row.report.accountUuid.map { " · Account " + shortIdentifier($0, among: sameOrganization.compactMap { $0.report.accountUuid }) } : nil
                labels[row.key] = "Org " + organizationLabel + (account ?? "")
            }
        }
        return labels
    }

    /// Keep the distinguishing suffix visible; expand shared abbreviations until unique.
    private static func shortIdentifier(_ value: String, among identifiers: [String]) -> String {
        let value = value.lowercased()
        let others = Set(identifiers.map { $0.lowercased() }).subtracting([value])
        func abbreviated(_ text: String, prefix: Int) -> String {
            text.count > prefix + 5 ? String(text.prefix(prefix)) + "…" + String(text.suffix(4)) : text
        }
        var prefix = 4
        while prefix + 5 < value.count {
            let label = abbreviated(value, prefix: prefix)
            if !others.contains(where: { abbreviated($0, prefix: prefix) == label }) { return label }
            prefix += 4
        }
        return value
    }
}

struct ClaudeQuotaOwnershipUpdate {
    enum Outcome {
        case verified(accountUuid: String, ownerKey: String)
        case unverified
    }

    let folder: String
    let declared: ClaudeQuotaOwner
    let outcome: Outcome
}

struct ClaudeOwnerIdentity: Equatable, Sendable {
    let email: String
    var workspace: String? = nil
    var accountUuid: String? = nil
    var organizationUuid: String? = nil

    var ownerKey: String? {
        ClaudeQuotaOwner.ownerKey(account: accountUuid, organization: organizationUuid)
    }
}

/// Keeps each account's latest limits so switching logins (`codex login`, Claude Code `/login`)
/// or using another device does not lose them. Stored in this app's preferences: email, plan,
/// quota windows, reset-credit count, token history, read time and where it was read.
@MainActor
final class AccountCache: ObservableObject {
    nonisolated static let preferenceKey = "codexAccountCache"
    @Published private(set) var accounts: [CachedAccount]
    private enum UnverifiedClaudeKey: Hashable {
        case owner(String)
        case incomplete(folder: String, identity: String)
    }
    @Published private var unverifiedClaudeOwners: [UnverifiedClaudeKey: ClaudeQuotaOwner] = [:]
    /// This provider's newest reset announced for everyone that has already happened (`applyAnnouncedReset`).
    private(set) var announcedReset: UniversalReset?
    private let preferences: UserDefaults
    private let key: String
    /// Maps a saved or reported plan to the one to show for an email (the user's correction, for Claude).
    private let correctPlan: (_ plan: String?, _ email: String) -> String?
    /// Codex only: classifies a saved email-only entry by its plan (`codexAccountKind`). Claude's missing
    /// organization metadata stays unknown and is never inferred, so its cache passes nil.
    private let legacyAccountType: ((_ plan: String?) -> String?)?

    init(preferences: UserDefaults = .standard, key: String = AccountCache.preferenceKey,
         correctPlan: @escaping (_ plan: String?, _ email: String) -> String? = { plan, _ in plan },
         legacyAccountType: ((_ plan: String?) -> String?)? = nil) {
        self.preferences = preferences
        self.key = key
        self.correctPlan = correctPlan
        self.legacyAccountType = legacyAccountType
        // Saved accounts get the current correction of the provider's own plan, so neither a stale tier nor a
        // correction removed since saving lingers until the next good read.
        let restored = (preferences.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([CachedAccount].self, from: $0) } ?? [])
            .map { saved in
                var account = saved
                account.applyPlanCorrection(correctPlan)
                return account
            }
        accounts = legacyAccountType.map { Self.classifyLegacy(restored, by: $0) } ?? restored
    }

    /// Entries saved before Codex logins carried a plan class were keyed by email alone, so a personal login and a
    /// workspace login on that email shared one entry. Each such entry joins the class of its saved plan; if that
    /// identity already has an entry, the newer reading wins and keeps the other's token history when it has none.
    private static func classifyLegacy(_ saved: [CachedAccount], by kind: (_ plan: String?) -> String?) -> [CachedAccount] {
        var result: [CachedAccount] = []
        for var account in saved {
            if account.accountType == nil, account.workspace == nil, let type = kind(account.providerPlan) {
                account.accountType = type
            }
            guard let index = result.firstIndex(where: { $0.id == account.id }) else {
                result.append(account)
                continue
            }
            var kept = result[index].updatedAt >= account.updatedAt ? result[index] : account
            let other = result[index].updatedAt >= account.updatedAt ? account : result[index]
            if kept.tokenUsage == nil { kept.tokenUsage = other.tokenUsage }
            result[index] = kept
        }
        return result
    }

    /// Codex only: an email-only entry whose plan gives no class (token history read before any plan, or a
    /// planless reading) is taken over by the first classified reading of that email instead of being kept
    /// beside it, where its account-wide history would be counted twice.
    private func unclassifiedEntry(email: String, accountType: String?) -> CachedAccount? {
        guard let kind = legacyAccountType, accountType != nil else { return nil }
        let legacy = CachedAccount.identity(email: email, accountType: nil, workspace: nil)
        return accounts.first { $0.id == legacy && $0.workspace == nil && kind($0.providerPlan) == nil }
    }

    /// Qualification happens before live publication and sampling. A delayed clean API response
    /// may update raw evidence without clearing a conflict discovered after that observation.
    func qualify(_ report: UsageReport, receivedAt: Date) -> UsageReport {
        record(report, at: report.observedAt ?? receivedAt, device: report.sourceDevice, receivedAt: receivedAt)
        return applyingInvalidation(to: report, observedAt: report.observedAt ?? receivedAt)
    }

    /// Reapply ordered metadata to a published reading without recording another observation.
    func applyingInvalidation(to report: UsageReport, observedAt: Date?) -> UsageReport {
        let matching = accounts.filter { $0.matches(report) }
        let invalidation = Self.invalidation(in: matching, for: report.sourceDevice,
                                             observedAt: report.observedAt ?? observedAt)
        var result = report
        if invalidation.unconfirmed {
            result.quotaUnconfirmed = true
            result.quotaUnconfirmedAt = [report.quotaUnconfirmedAt, invalidation.cutoff].compactMap { $0 }.max()
            result.sourceUnavailable = true
        }
        if let reset = invalidation.reset { result.announcedResetAt = max(report.announcedResetAt ?? reset, reset) }
        return result
    }

    /// A dated conflict or reset applies to the same verified owner across origins.
    /// An undated conflict only qualifies the observation made by its own source.
    private static func invalidation(in accounts: [CachedAccount], for device: String?, observedAt: Date?)
        -> (unconfirmed: Bool, cutoff: Date?, reset: Date?) {
        var unconfirmed = false
        var cutoff: Date?
        var reset: Date?
        for account in accounts {
            let sameOrigin = account.claudeOwnerKey == nil || account.device == device
            let datedConflict = account.quotaUnconfirmedAt.flatMap {
                $0.timeIntervalSince1970.isFinite && $0 >= account.updatedAt ? $0 : nil
            }
            if account.quotaUnconfirmed, let boundary = datedConflict ?? (sameOrigin ? account.updatedAt : nil),
               observedAt.map({ $0 <= boundary }) ?? true {
                unconfirmed = true
                if let datedConflict { cutoff = max(cutoff ?? datedConflict, datedConflict) }
            }
            if let date = account.announcedResetAt, date.timeIntervalSince1970.isFinite, date > account.updatedAt,
               observedAt.map({ $0 < date }) ?? true {
                reset = max(reset ?? date, date)
            }
        }
        return (unconfirmed, cutoff, reset)
    }

    private static func applyingRetainedInvalidation(to account: CachedAccount, matching: [CachedAccount]) -> CachedAccount {
        let invalidation = invalidation(in: matching, for: account.device, observedAt: account.updatedAt)
        var projected = account
        if invalidation.unconfirmed {
            projected.quotaUnconfirmed = true
            projected.quotaUnconfirmedAt = [account.quotaUnconfirmedAt, invalidation.cutoff].compactMap { $0 }.max()
            projected.sourceUnavailable = true
        }
        if let reset = invalidation.reset { projected.announcedResetAt = max(account.announcedResetAt ?? reset, reset) }
        return projected
    }

    /// Keep a cutoff attached to every affected retained origin. A later clean read
    /// on one device must not revive another device's pre-cutoff observation.
    private func saveObservation(_ updated: [CachedAccount], observed: CachedAccount, previous: CachedAccount? = nil) {
        if observed.claudeOwnerKey != nil {
            let matching = updated.filter { $0.id == observed.id } + [previous].compactMap { $0 }
            accounts = updated.map {
                $0.id == observed.id ? Self.applyingRetainedInvalidation(to: $0, matching: matching) : $0
            }
        } else {
            accounts = updated
        }
        save()
    }

    private static func conflictsWithDesktop(_ report: UsageReport, previous: CachedAccount) -> Bool {
        previous.quotaUnconfirmed || (previous.quotaSource == nil && report.entries.contains { incoming in
            guard incoming.window.resetsAt == nil, let used = incoming.window.usedPercent,
                  let prior = previous.entries.first(where: { $0.id == incoming.id }),
                  let priorUsed = prior.window.usedPercent else { return false }
            return priorUsed > used + 1
        })
    }

    /// `device` names another machine when the reading came from a synced peer.
    func record(_ report: UsageReport, at date: Date, device: String? = nil, receivedAt: Date? = nil) {
        let receivedAt = receivedAt ?? date
        let date = report.observedAt ?? date
        guard date.timeIntervalSince1970.isFinite, let email = report.account,
              !report.entries.isEmpty || report.codexCredits != nil || report.availableResetCount != nil else { return }
        let identity = CachedAccount.quotaIdentity(report)
        let verifiedClaude = report.claudeOwnerKey != nil
        // Keep each origin's observation available, including the last peer read for Desktop fallback.
        let previousIndex = accounts.indices.filter {
            accounts[$0].id == identity && (!verifiedClaude || accounts[$0].device == device)
        }.max { accounts[$0].updatedAt < accounts[$1].updatedAt }
        let previous = previousIndex.map { accounts[$0] }
        let reportedCutoff = report.quotaUnconfirmedAt.flatMap {
            report.quotaUnconfirmed && $0.timeIntervalSince1970.isFinite && $0 >= date && $0 <= receivedAt ? $0 : nil
        }
        if device != nil, let previousUUID = previous?.accountUuid, let incomingUUID = report.accountUuid,
           previousUUID.caseInsensitiveCompare(incomingUUID) != .orderedSame { return }
        // An older reading never replaces the newest saved state in its partition.
        let localDesktop = device == nil && report.sourceDevice == nil && report.quotaSource == "claude_desktop"
        // A local Desktop reset can also invalidate a newer API reading from a peer
        // for the exact same verified owner, even before the first local cache entry.
        let peerConflict = localDesktop && verifiedClaude && receivedAt.timeIntervalSince1970.isFinite
            && accounts.contains { prior in
                prior.id == identity && prior.device != nil && !prior.quotaUnconfirmed && prior.quotaSource == nil
                    && max(date, previous?.updatedAt ?? date) < prior.updatedAt && prior.updatedAt < receivedAt
                    && Self.conflictsWithDesktop(report, previous: prior)
            }
        let incomingCutoff = [reportedCutoff, peerConflict ? receivedAt : nil].compactMap { $0 }.max()
        if let previous, previous.updatedAt > date || (previous.quotaUnconfirmed && report.quotaSource != nil) {
            var retained = previous
            // An older genuine Desktop reset observation can prove a newer API response
            // is still from the old cycle. Retain its raw API evidence, but disable capacity.
            let desktopConflict = localDesktop && Self.conflictsWithDesktop(report, previous: previous)
            let conflictAt = desktopConflict ? receivedAt : incomingCutoff
            if let conflictAt, conflictAt > previous.updatedAt {
                retained.quotaUnconfirmed = true
                retained.quotaUnconfirmedAt = max(previous.quotaUnconfirmedAt ?? conflictAt, conflictAt)
                retained.sourceUnavailable = true
            }
            if let reset = report.announcedResetAt, reset > previous.updatedAt {
                retained.announcedResetAt = max(previous.announcedResetAt ?? reset, reset)
            }
            if retained != previous, let index = previousIndex {
                var updated = accounts
                updated[index] = retained
                saveObservation(updated, observed: retained)
            }
            return
        }
        let adopted = previous == nil ? unclassifiedEntry(email: email, accountType: report.accountType) : nil
        let carried = previous ?? adopted
        // Store the provider's own plan (keeping the previous one when this reading has none), then show its correction.
        let providerPlan = report.providerPlan ?? carried?.providerPlan
        var account = CachedAccount(email: email, plan: providerPlan,
                                    accountType: report.accountType,
                                    workspace: report.workspace, entries: report.entries,
                                    availableResetCount: report.availableResetCount, updatedAt: date,
                                    tokenUsage: carried?.tokenUsage, codexCredits: report.codexCredits)
        account.sourceUnavailable = report.sourceUnavailable
        account.quotaSource = report.quotaSource
        let retainedConflict = carried.map { $0.quotaUnconfirmed && (report.quotaSource != nil || date <= ($0.quotaUnconfirmedAt ?? $0.updatedAt)) } ?? false
        account.quotaUnconfirmed = report.quotaUnconfirmed || retainedConflict || peerConflict
        account.quotaUnconfirmedAt = [incomingCutoff, retainedConflict ? carried?.quotaUnconfirmedAt : nil].compactMap { $0 }.max()
        let invalidation = [report.announcedResetAt, carried?.announcedResetAt].compactMap { $0 }.max()
        account.announcedResetAt = invalidation.flatMap { $0 > date ? $0 : nil }
        account.device = device
        account.accountUuid = report.accountUuid ?? carried?.accountUuid
        account.claudeOrganizationUuid = report.calibrationOrganizationID
        account.codexAccountId = report.claudeOwnerKey == nil ? (report.calibrationAccountID ?? carried?.codexAccountId) : nil
        account.applyPlanCorrection(correctPlan)
        if let announcedReset { account = account.rolled(by: announcedReset, now: .distantFuture) }
        if let previous, account == previous, account.entries == previous.entries,
           account.device == previous.device, account.accountUuid == previous.accountUuid,
           account.codexAccountId == previous.codexAccountId,
           account.providerPlan == previous.providerPlan { return }
        var updated = accounts
        if let previousIndex { updated.remove(at: previousIndex) }
        if let adopted { updated.removeAll { $0.id == adopted.id } }
        updated.append(account)
        updated.sort { $0.updatedAt > $1.updatedAt }
        saveObservation(updated, observed: account, previous: previous)
    }

    /// Invalidates every saved login read before the provider's newest announcement,
    /// retaining its raw windows. Later arriving older observations inherit the invalidation.
    func applyAnnouncedReset(_ reset: UniversalReset?, now: Date = Date()) {
        announcedReset = reset.flatMap { $0.date <= now ? $0 : nil }
        guard let reset = announcedReset else { return }
        let rolled = accounts.map { $0.rolled(by: reset, now: now) }
        guard rolled != accounts else { return }
        accounts = rolled
        save()
    }

    /// Ownership failures make retained quota unusable while the sign-in remains unverified.
    /// Keep the original provider windows and read times for history.
    func applyClaudeOwnershipUpdates(_ updates: [ClaudeQuotaOwnershipUpdate]) {
        var owners = unverifiedClaudeOwners
        for update in updates {
            guard case .verified(let uuid, let verified) = update.outcome else { continue }
            owners.removeValue(forKey: .owner(verified))
            owners = owners.filter { key, previous in
                guard case .incomplete(let folder, _) = key, folder == update.folder else { return true }
                if let partial = previous.accountUuid {
                    return partial.caseInsensitiveCompare(uuid) != .orderedSame
                }
                return previous.email.caseInsensitiveCompare(update.declared.email) != .orderedSame
            }
        }
        // Record active failures separately. A working folder does not resolve another folder's
        // incomplete identity, even when they declare the same account UUID.
        for update in updates {
            guard case .unverified = update.outcome else { continue }
            let key = update.declared.ownerKey.map(UnverifiedClaudeKey.owner)
                ?? .incomplete(folder: update.folder, identity: update.declared.selectionKey)
            owners[key] = update.declared
        }
        if owners != unverifiedClaudeOwners { unverifiedClaudeOwners = owners }
    }

    private func hasUnverifiedClaudeOwner(_ account: CachedAccount) -> Bool {
        unverifiedClaudeOwners.values.contains { owner in
            if let expectedOrg = owner.organizationUuid, let actualOrg = account.claudeOrganizationUuid,
               expectedOrg.caseInsensitiveCompare(actualOrg) != .orderedSame { return false }
            if let expected = owner.accountUuid, let actual = account.accountUuid {
                return expected.caseInsensitiveCompare(actual) == .orderedSame
            }
            return owner.accountId == account.displayIdentity
        }
    }

    var currentAccounts: [CachedAccount] { projectCurrentQuota(accounts) }

    /// A direct observation must remain exportable when a newer relay wins local display.
    /// Desktop receivers ignore peer-only rows to avoid importing their own observations back.
    var accountsForPeerExport: [CachedAccount] { projectCurrentQuota(accounts, preferLocal: true) }

    private func projectCurrentQuota(_ candidates: [CachedAccount], preferLocal: Bool = false) -> [CachedAccount] {
        guard !candidates.isEmpty else { return [] }
        let verified = accounts.filter { $0.claudeOwnerKey != nil }
        let verifiedUUIDs = Set(verified.compactMap { $0.accountUuid?.lowercased() })
        let verifiedLabels = Set(verified.map(\.displayIdentity))
        let related = Dictionary(grouping: verified, by: \.id)
        var latest: [CachedAccount] = []
        var verifiedIndexes: [String: Int] = [:]
        func rank(_ account: CachedAccount) -> (Int, Date, Int) {
            let local = account.device == nil ? 1 : 0
            return (preferLocal ? local : 0, account.updatedAt, local)
        }
        for account in candidates {
            if let owner = account.claudeOwnerKey {
                if let index = verifiedIndexes[owner] {
                    if rank(latest[index]) < rank(account) { latest[index] = account }
                    continue
                }
                verifiedIndexes[owner] = latest.count
            }
            latest.append(account)
        }
        return latest.map { account in
            // Older rows cannot establish distinct capacity when a verified row could be their owner.
            // Retain the original observations in the cache.
            let ambiguousLegacy = account.claudeOwnerKey == nil
                && (account.accountUuid.map { verifiedUUIDs.contains($0.lowercased()) } ?? verifiedLabels.contains(account.displayIdentity))
            var projected = related[account.id].map {
                Self.applyingRetainedInvalidation(to: account, matching: $0)
            } ?? account
            if ambiguousLegacy || hasUnverifiedClaudeOwner(account) {
                projected.sourceUnavailable = true
                projected.quotaUnconfirmed = true
            }
            return projected
        }
    }

    /// Desktop supplies only an account UUID. A peer can supply quota only when the
    /// retained evidence identifies one organization for that UUID.
    func peerReading(accountUuid: String) -> UsageReport? {
        let owned = accounts.filter { $0.claudeOwnerKey != nil && $0.accountUuid?.caseInsensitiveCompare(accountUuid) == .orderedSame }
        guard Set(owned.compactMap(\.claudeOwnerKey)).count == 1 else { return nil }
        let peers = owned.filter { $0.device != nil && !$0.entries.isEmpty && $0.quotaObservedAt != nil }
        return projectCurrentQuota(peers).first { !$0.quotaUnconfirmed }?.usageReport
    }

    /// Attaches token history to an account, creating its entry if limits were not read yet. `accountType` is the
    /// login's plan class from the same read, so a personal and a workspace login on one email keep separate history.
    func recordTokenUsage(_ usage: CodexTokenUsage, account email: String, accountType: String? = nil, at date: Date) {
        let identity = CachedAccount.identity(email: email, accountType: accountType, workspace: nil)
        let previous = (accounts.first { $0.id == identity } ?? unclassifiedEntry(email: email, accountType: accountType))?.tokenUsage
        let newerResponse = previous?.lastLocalReadAt.map { $0 <= date } ?? true
        var retained = newerResponse ? usage : (previous ?? usage)
        retained.localReadAt = newerResponse ? date : previous?.lastLocalReadAt
        retained.daily = previous?.daily ?? [:]
        retained.dailyBucketStarts = previous?.dailyBucketStarts
        var observations = previous?.localDailyReadAt ?? [:]
        // Explicitly returned days replace prior values, including downward corrections.
        // Omitted days remain historical; a delayed local response cannot undo a newer one.
        for (day, tokens) in usage.daily where observations[day].map({ $0 <= date }) ?? true {
            retained.daily[day] = tokens
            observations[day] = date
            if retained.dailyBucketStarts == nil, usage.dailyBucketStarts?[day] != nil { retained.dailyBucketStarts = [:] }
            retained.dailyBucketStarts?[day] = usage.dailyBucketStarts?[day]
        }
        retained.localDailyReadAt = observations
        storeTokenUsage(retained, account: email, accountType: accountType, at: date)
    }

    /// Peer history fills days without a local authoritative observation. Peer account dates
    /// describe quota reads, not token-history reads, so they cannot undo local corrections.
    func mergePeerTokenUsage(_ usage: CodexTokenUsage, account email: String, accountType: String? = nil, at date: Date) {
        let identity = CachedAccount.identity(email: email, accountType: accountType, workspace: nil)
        var merged = (accounts.first { $0.id == identity }
            ?? unclassifiedEntry(email: email, accountType: accountType))?.tokenUsage ?? CodexTokenUsage()
        for (day, tokens) in usage.daily where merged.localDailyReadAt?[day] == nil {
            merged.daily[day] = max(merged.daily[day] ?? 0, tokens)
        }
        if let lifetime = usage.lifetimeTokens, merged.localDailyReadAt?.isEmpty != false {
            merged.lifetimeTokens = max(merged.lifetimeTokens ?? 0, lifetime)
        }
        // Storing a peer merge must not turn those values into a local observation.
        storeTokenUsage(merged, account: email, accountType: accountType, at: date)
    }

    private func storeTokenUsage(_ usage: CodexTokenUsage, account email: String, accountType: String?, at date: Date) {
        var updated = accounts
        let identity = CachedAccount.identity(email: email, accountType: accountType, workspace: nil)
        let adopted = unclassifiedEntry(email: email, accountType: accountType)?.id
        if let index = updated.firstIndex(where: { $0.id == identity }) {
            guard updated[index].tokenUsage != usage else { return }
            updated[index].tokenUsage = usage
        } else if let adopted, let index = updated.firstIndex(where: { $0.id == adopted }) {
            updated[index].accountType = accountType
            updated[index].tokenUsage = usage
        } else {
            updated.append(CachedAccount(email: email, plan: nil, accountType: accountType, entries: [],
                                         availableResetCount: nil, updatedAt: date, tokenUsage: usage))
        }
        accounts = updated
        save()
    }

    #if METER_TESTS
    /// Already-decoded metadata, without plan correction, provider reads or persistence.
    func replaceAccountsForTests(_ accounts: [CachedAccount]) { self.accounts = accounts }
    #endif

    /// Cached accounts other than the live one, with the most remaining quota first.
    func others(than current: UsageReport?, now: Date) -> [CachedAccount] {
        CachedAccount.visibleAccounts(currentAccounts).filter { !$0.matches(current) && (!$0.entries.isEmpty || $0.codexCredits != nil || $0.availableResetCount != nil) }.sorted {
            ($0.remaining(now: now) ?? -1, $0.updatedAt) > ($1.remaining(now: now) ?? -1, $1.updatedAt)
        }
    }

    /// Locally reconciles incomplete legacy Claude rows (`claudeOrganizationUuid == nil`) when all known
    /// verified owners in `accounts` and `localIdentities` prove one unambiguous `(accountUuid, organizationUuid)`.
    /// Older duplicate incomplete rows in the same origin partition are pruned cleanly when superseded by a newer
    /// verified owner; otherwise missing UUIDs are backfilled without inventing or merging ambiguous organizations.
    @discardableResult
    func reconcileLegacyClaudeAccounts(localIdentities: [ClaudeOwnerIdentity] = []) -> Bool {
        func normalized(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        struct ProvenOwner {
            let accountUuid: String
            let organizationUuid: String
            let ownerKey: String
            let emailKey: String?
            let workspaceKey: String?
        }

        var owners: [ProvenOwner] = []
        for account in accounts where account.claudeOwnerKey != nil && !hasUnverifiedClaudeOwner(account) {
            guard let acct = account.accountUuid, let org = account.claudeOrganizationUuid,
                  let key = account.claudeOwnerKey else { continue }
            owners.append(ProvenOwner(accountUuid: acct, organizationUuid: org, ownerKey: key,
                                      emailKey: normalized(account.email), workspaceKey: normalized(account.workspace)))
        }
        for identity in localIdentities {
            guard let acct = identity.accountUuid, let org = identity.organizationUuid,
                  let key = identity.ownerKey else { continue }
            owners.append(ProvenOwner(accountUuid: acct, organizationUuid: org, ownerKey: key,
                                      emailKey: normalized(identity.email), workspaceKey: normalized(identity.workspace)))
        }
        guard !owners.isEmpty else { return false }

        func uniqueOwner(for row: CachedAccount) -> ProvenOwner? {
            let rowWorkspace = normalized(row.workspace)
            let byID: [ProvenOwner]
            if let rowAccount = normalized(row.accountUuid) {
                let matching = owners.filter { normalized($0.accountUuid) == rowAccount }
                guard !matching.isEmpty else { return nil }
                if let rowWorkspace,
                   matching.contains(where: { $0.workspaceKey != nil && $0.workspaceKey != rowWorkspace }) {
                    return nil
                }
                byID = matching
            } else {
                guard let rowEmail = normalized(row.email) else { return nil }
                let byEmail = owners.filter { $0.emailKey == rowEmail }
                guard !byEmail.isEmpty else { return nil }
                if Set(byEmail.map(\.ownerKey)).count == 1 {
                    if let rowWorkspace,
                       byEmail.contains(where: { $0.workspaceKey != nil && $0.workspaceKey != rowWorkspace }) {
                        return nil
                    }
                    byID = byEmail
                } else if let rowWorkspace, !byEmail.contains(where: { $0.workspaceKey == nil }) {
                    let byWorkspace = byEmail.filter { $0.workspaceKey == rowWorkspace }
                    guard Set(byWorkspace.map(\.ownerKey)).count == 1 else { return nil }
                    byID = byWorkspace
                } else {
                    return nil
                }
            }
            guard Set(byID.map(\.ownerKey)).count == 1 else { return nil }
            return byID.first
        }

        var updated: [CachedAccount] = []
        var changed = false
        for row in accounts {
            guard row.claudeOwnerKey == nil, !hasUnverifiedClaudeOwner(row),
                  let resolved = uniqueOwner(for: row) else {
                updated.append(row)
                continue
            }
            // If a strictly newer or same-time verified row already exists in this origin partition,
            // drop the superseded legacy duplicate. Local and peer legacy duplicates are dropped too
            // when the same verified owner on the same device (or local) is newer or equally new.
            let supersededOnPartition = accounts.contains { existing in
                existing.claudeOwnerKey == resolved.ownerKey
                    && existing.device == row.device
                    && existing.updatedAt >= row.updatedAt
            }
            if supersededOnPartition {
                changed = true
                continue
            }
            var upgraded = row
            upgraded.accountUuid = resolved.accountUuid
            upgraded.claudeOrganizationUuid = resolved.organizationUuid
            updated.append(upgraded)
            changed = true
        }
        guard changed else { return false }

        // Deduplicate by (id, device) keeping newest observation per partition.
        var deduplicated: [CachedAccount] = []
        for candidate in updated {
            if let index = deduplicated.firstIndex(where: { existing in
                existing.id == candidate.id && (candidate.claudeOwnerKey == nil || existing.device == candidate.device)
            }) {
                if candidate.updatedAt > deduplicated[index].updatedAt {
                    deduplicated[index] = candidate
                }
            } else {
                deduplicated.append(candidate)
            }
        }
        deduplicated.sort { $0.updatedAt > $1.updatedAt }
        guard deduplicated != accounts else { return false }
        accounts = deduplicated
        save()
        return true
    }

    func forget(_ account: CachedAccount) {
        accounts.removeAll { $0.id == account.id }
        save()
    }

    func forgetAll(except current: UsageReport?) {
        let identity = current.flatMap(CachedAccount.quotaIdentity)
        accounts.removeAll { $0.id != identity }
        save()
    }

    private func save() {
        if accounts.isEmpty { preferences.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(accounts) { preferences.set(data, forKey: key) }
    }
}
