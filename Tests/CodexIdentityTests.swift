import Foundation

/// Synthetic accounts and responses only. A personal ChatGPT login and a workspace login on the same email
/// must stay separate in limits, token history, pool counts, peer snapshots and labels.
@main enum CodexIdentityTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let email = "Same@Example.test"
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
    static func preferences() -> UserDefaults { UserDefaults(suiteName: "AIMeter.CodexIdentity.\(UUID().uuidString)")! }
    static func entries(_ used: Double) -> [UsageEntry] {
        [UsageEntry(id: "codex/primary", bucketId: "codex", bucketName: "Codex",
                    window: RateLimitWindow(usedPercent: used, windowDurationMins: 300,
                                            resetsAt: now.addingTimeInterval(3_600).timeIntervalSince1970))]
    }
    static func report(_ rawPlan: String, used: Double) throws -> UsageReport {
        try UsageSnapshot(data: Data("""
        {"rateLimits":{"primary":{"usedPercent":\(used),"windowDurationMins":300,"resetsAt":\(now.timeIntervalSince1970 + 3_600)}},
         "meterAccount":{"email":"\(email)","planType":"\(rawPlan)"}}
        """.utf8)).report
    }
    static func history(_ tokens: Int64) -> CodexTokenUsage {
        var usage = CodexTokenUsage()
        usage.daily["2027-01-14"] = tokens
        return usage
    }

    @MainActor static func main() throws {
        classification()
        try reports()
        try separateLogins()
        try legacyMigration()
        try peers()
        categories()
        print("Codex identity tests passed: personal and workspace logins on one email stay separate.")
    }

    @MainActor static func classification() {
        for plan in ["free", "go", "plus", "pro", "prolite", "promax", "Plus", "Pro Lite", "Pro+"] {
            check(codexAccountKind(plan) == "personal", "\(plan) is a personal login")
        }
        for plan in ["team", "business", "self_serve_business_usage_based", "enterprise", "enterprise_cbp_usage_based",
                     "ent26", "edu", "edu_plus", "Team", "Business", "Enterprise", "Edu Pro"] {
            check(codexAccountKind(plan) == "workspace", "\(plan) is a workspace login")
        }
        for plan in [nil, "", "unknown", "free_trial", "Trial"] as [String?] {
            check(codexAccountKind(plan) == nil, "\(plan ?? "nil") stays unclassified")
        }
    }

    @MainActor static func reports() throws {
        let personal = try report("plus", used: 10)
        let workspace = try report("team", used: 60)
        check(personal.accountType == "personal" && personal.plan == "Plus" && personal.workspace == nil,
              "A personal read carries its plan class")
        check(workspace.accountType == "workspace" && workspace.plan == "Team", "A workspace read carries its plan class")
        check(CachedAccount.identity(personal) != CachedAccount.identity(workspace), "The same email gives two identities")
        let parsed = try CodexTokenUsage.parse(Data(#"{"dailyUsageBuckets":[],"meterAccount":{"email":"same@example.test","planType":"business"}}"#.utf8))
        check(parsed.account == "same@example.test" && parsed.accountType == "workspace",
              "Account history names the same login as its limits")
    }

    @MainActor static func separateLogins() throws {
        let cache = AccountCache(preferences: preferences(), legacyAccountType: codexAccountKind)
        let personal = try report("plus", used: 10)
        let workspace = try report("team", used: 60)
        cache.record(personal, at: now)
        cache.record(workspace, at: now.addingTimeInterval(60))
        check(cache.accounts.count == 2, "A newer workspace reading never replaces the personal login")
        check(CachedAccount.visibleAccounts(cache.accounts).count == 2, "Neither login hides the other")
        check(cache.others(than: workspace, now: now).map(\.accountType) == ["personal"],
              "The other login on the same email stays listed")
        check(AccountPoolSummary(accounts: cache.accounts, current: workspace, currentFresh: true, now: now).total == 2,
              "The pool counts both logins")
        cache.record(try report("pro", used: 15), at: now.addingTimeInterval(120))
        let personalRow = cache.accounts.first { $0.accountType == "personal" }
        check(cache.accounts.count == 2 && personalRow?.plan == "Pro" && personalRow?.entries.first?.window.usedPercent == 15,
              "A personal plan change stays on the personal login")
        cache.recordTokenUsage(history(5), account: email, accountType: "personal", at: now)
        cache.recordTokenUsage(history(9), account: email, accountType: "workspace", at: now)
        check(cache.accounts.count == 2, "History attaches to existing logins")
        check(cache.accounts.first { $0.accountType == "personal" }?.tokenUsage?.daily["2027-01-14"] == 5
              && cache.accounts.first { $0.accountType == "workspace" }?.tokenUsage?.daily["2027-01-14"] == 9,
              "Each login keeps its own account-wide history")
        cache.mergePeerTokenUsage(history(9), account: email, accountType: "workspace", at: now)
        check(cache.accounts.first { $0.accountType == "workspace" }?.tokenUsage?.daily["2027-01-14"] == 9,
              "A peer copy of one login's history is not added twice")
        cache.forget(cache.accounts.first { $0.accountType == "workspace" }!)
        check(cache.accounts.map(\.accountType) == ["personal"], "Forgetting one login keeps the other")
    }

    @MainActor static func legacyMigration() throws {
        let defaults = preferences()
        var saved = CachedAccount(email: email, plan: "Team", entries: entries(40), availableResetCount: nil,
                                  updatedAt: now, tokenUsage: history(3))
        let unknown = CachedAccount(email: "odd@example.test", plan: "Trial", entries: entries(1), availableResetCount: nil,
                                    updatedAt: now)
        defaults.set(try JSONEncoder().encode([saved, unknown]), forKey: AccountCache.preferenceKey)
        let migrated = AccountCache(preferences: defaults, legacyAccountType: codexAccountKind)
        check(migrated.accounts.first { $0.email == email }?.accountType == "workspace",
              "A saved email-only entry joins the class of its saved plan")
        check(migrated.accounts.first { $0.email == email }?.tokenUsage?.daily["2027-01-14"] == 3, "Its history moves with it")
        check(migrated.accounts.first { $0.email == "odd@example.test" }?.accountType == nil,
              "An unrecognized plan keeps the email-only identity")
        let claude = AccountCache(preferences: defaults)
        check(claude.accounts.first { $0.email == email }?.accountType == nil, "Without a classifier nothing is inferred")
        migrated.record(try report("plus", used: 10), at: now.addingTimeInterval(60))
        check(migrated.accounts.filter { $0.email.lowercased() == email.lowercased() }.count == 2,
              "A personal login next to the migrated workspace is a second login")

        // History read before any plan is taken over by the first classified reading, not counted beside it.
        let adopting = AccountCache(preferences: preferences(), legacyAccountType: codexAccountKind)
        adopting.recordTokenUsage(history(7), account: email, at: now)
        adopting.record(try report("plus", used: 10), at: now.addingTimeInterval(60))
        check(adopting.accounts.count == 1 && adopting.accounts[0].accountType == "personal"
              && adopting.accounts[0].tokenUsage?.daily["2027-01-14"] == 7, "Planless history joins the first classified login")
        adopting.recordTokenUsage(history(8), account: email, accountType: "workspace", at: now.addingTimeInterval(120))
        check(adopting.accounts.count == 2 && adopting.accounts.first { $0.accountType == "personal" }?.tokenUsage?.daily["2027-01-14"] == 7,
              "Another login's history never takes over a classified entry")
        saved.accountType = "workspace"
        check(saved.id == CachedAccount.identity(email: email, accountType: "workspace", workspace: nil), "Identity includes the class")
    }

    @MainActor static func peers() throws {
        // An older peer sends no account type; its plan classifies the login as a local read would.
        let document = Data(#"""
        {"schema":"ai-meter.snapshot/1","generated_at":"2027-01-15T08:00:00Z","device":{"id":"OLD","name":"old mac"},
         "providers":[{"provider":"codex","account":"same@example.test","plan":"Plus","updated_at":"2027-01-15T07:59:00Z",
                       "windows":[{"id":"codex/primary","bucket":"codex","used_pct":10,"duration_min":300,"resets_at":null}]}],
         "codex_accounts":[{"email":"same@example.test","plan":"Team","updated_at":"2027-01-15T07:00:00Z","device":null,
                            "history":{"lifetime_tokens":9,"daily":{"2027-01-14":9}},
                            "windows":[{"id":"codex/primary","bucket":"codex","used_pct":60,"duration_min":300,"resets_at":null}]},
                           {"email":"new@example.test","plan":"Team","account_type":"personal","updated_at":"2027-01-15T07:00:00Z",
                            "device":null,"windows":[{"id":"codex/primary","bucket":"codex","used_pct":5,"duration_min":300}]}]}
        """#.utf8)
        let peer = PeerDevice.parse(document, fetchedAt: now)!
        check(peer.accounts.map { $0.1.accountType } == ["personal", "workspace", "personal"],
              "Older peers' Codex logins are classified by plan; a peer's own class wins")
        check(peer.codexHistories.count == 1 && peer.codexHistories[0].1 == "workspace" && peer.codexHistories[0].2.daily["2027-01-14"] == 9,
              "Peer history keeps its login's class")
    }

    @MainActor static func categories() {
        let store = AccountClassificationStore(preferences: preferences())
        let legacy = UsageReport(entries: entries(1), plan: "Plus", account: email)
        store.set(.work, provider: .codex, report: legacy)
        var personal = legacy
        personal.accountType = "personal"
        check(store.category(provider: .codex, report: personal) == .work, "A category saved under the email carries over")
        store.set(.personal, provider: .codex, report: personal)
        check(store.category(provider: .codex, report: personal) == .personal, "A category set on the login wins")
        var claude = personal
        claude.accountType = "claude_pro"
        check(store.category(provider: .claude, report: claude) == .uncategorized, "Claude labels never borrow an email-only key")
    }
}
