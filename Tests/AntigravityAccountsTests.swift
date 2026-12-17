import Foundation

/// Synthetic same-response status, preferences and history only; never provider or private IO.
@main enum AntigravityAccountsTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func check(_ value: @autoclosure () -> Bool, _ message: String) { precondition(value(), message) }
    static func data(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    static func models(_ fraction: Double = 0.7) -> [[String: Any]] {
        [["label": "Claude Opus (Thinking)", "quotaInfo": ["remainingFraction": 0, "resetTime": "2027-01-15T12:00:00Z"]],
         ["label": "Gemini 3.8 Flash (High)", "quotaInfo": ["remainingFraction": fraction, "resetTime": "2027-01-15T12:00:00Z"]],
         ["label": "Gemini 3.8 Flash (Low)", "quotaInfo": ["remainingFraction": 0.9, "resetTime": "2027-01-15T12:00:00Z"]]]
    }
    static func report(_ email: Any? = "a@example.test", fraction: Double = 0.7, plan: String = "Synthetic Pro") throws -> UsageReport {
        var status: [String: Any] = ["name": "Same display name", "teamId": "work-team-decoy",
            "planStatus": ["planInfo": ["planName": plan]],
            "cascadeModelConfigData": ["clientModelConfigs": models(fraction)]]
        status["email"] = email
        return try AntigravityUsage.report(from: data(["userStatus": status]))
    }

    @MainActor static func main() async throws {
        try responseScope()
        try catalogVariantRouting()
        try identityAndRetention()
        try historySeparation()
        try await controllerProvenance()
        try await acceptedMeterCallbacks()
        print("Antigravity accounts passed: scoped response identity, exact model labels, retention/restarts, health, categories, deduplication, quarantined legacy history, accepted callbacks.")
    }

    static func responseScope() throws {
        let a = try report(" A@example.test \n")
        check(a.account == "A@example.test" && verifiedAccountIdentity(.antigravity, report: a) != nil,
              "Only a valid trimmed reported email identifies the reading")
        check(a.workspace == nil && a.accountType == nil, "Team IDs, name and email never infer workspace or Work")
        check(a.entries.count == 3 && a.entries.allSatisfy { $0.id == AntigravityUsage.modelID($0.window.label) && $0.window.windowDurationMins == nil },
              "Exact reported labels use a new evidence namespace and no invented duration")
        check(a.preferredEntry?.window.label == "Gemini 3.8 Flash (Low)" &&
              a.entries.first { $0.window.label.contains("Opus") }?.window.usedPercent == 100 &&
              abs(a.entries.first { $0.window.label.contains("High") }!.window.usedPercent! - 30) < 0.0001,
              "Exhausted Opus cannot falsely exhaust Flash or erase a variant allowance")
        for invalid: Any in ["", " \n\t", "not-email", "two@@example.test", "a@", "@example.test",
                             "a@example", "a@bad..test", "a@-bad.test", "a b@example.test", ".a@example.test", "a..b@example.test", 3, NSNull()] {
            let unowned = try report(invalid)
            check(unowned.account == nil && verifiedAccountIdentity(.antigravity, report: unowned) == nil,
                  "Malformed/blank/non-string email remains unidentified")
        }
        let missing = try report(nil)
        check(missing.account == nil && missing.entries.count == 3, "A missing email keeps quotas visible without identity")
        let scoped = try AntigravityUsage.report(from: data([
            "email": "root-decoy@example.test", "planName": "Wrong root plan", "models": [["label": "Root decoy", "quotaInfo": [:]]],
            "userStatus": ["email": "owned@example.test", "name": "display@example.test",
                "planStatus": ["planInfo": ["planName": "Scoped plan"]],
                "profile": ["email": "nested-decoy@example.test", "planName": "Wrong nested plan"],
                "cascadeModelConfigData": ["clientModelConfigs": models()]]
        ]))
        check(scoped.account == "owned@example.test" && scoped.plan == "Scoped plan" && scoped.entries.count == 3 &&
              !scoped.entries.contains { $0.window.label == "Root decoy" }, "Email, plan and quotas bind to the same userStatus subtree")
        let rootPlan = try AntigravityUsage.report(from: data(["planInfo": ["planName": "Root protocol plan"],
            "userStatus": ["email": "root-plan@example.test", "models": models(), "profile": ["planName": "Nested decoy"]]]))
        check(rootPlan.account == "root-plan@example.test" && rootPlan.plan == "Root protocol plan",
              "Documented root planInfo belongs to the same response; arbitrary nested planName is ignored")
        let nestedOnly = try AntigravityUsage.report(from: data([
            "nested": ["userStatus": ["email": "nested@example.test"]], "email": "root@example.test",
            "name": "name@example.test", "planName": "Unscoped plan", "models": models()
        ]))
        check(nestedOnly.account == nil && nestedOnly.plan == nil, "Recursive email/name/planName keys cannot establish an account or plan")
        do {
            _ = try AntigravityUsage.report(from: data(["userStatus": ["email": "empty@example.test"], "models": models()]))
            preconditionFailure("A root decoy quota cannot fill an empty identified userStatus")
        } catch ProviderError.invalidResponse {}
        let duplicate = try AntigravityUsage.report(from: data(["models": [
            ["label": "Gemini Flash (High)", "quotaInfo": ["remainingFraction": 0.8]],
            ["label": "Gemini Flash (High)", "quotaInfo": ["remainingFraction": 0.4]],
            ["label": "Gemini Flash (Low)", "quotaInfo": ["remainingFraction": 1.0]]
        ]]))
        check(duplicate.entries.count == 2 && duplicate.entries.first { $0.window.label.hasSuffix("(High)") }?.window.usedPercent == 60 &&
              duplicate.entries.first { $0.window.label.hasSuffix("(Low)") }?.window.usedPercent == 0,
              "Only exact duplicate labels conservatively choose greatest known use")
        let nonblank = try AntigravityUsage.report(from: data(["userStatus": ["email": "a@example.test", "models": [
            ["label": " \n\t", "quotaInfo": [:]], ["label": " Flash (High) ", "quotaInfo": ["remainingFraction": 1.0]]
        ]]]))
        let kept = RetainedAntigravityAccount(report: nonblank, at: now)!
        let decoded = try JSONDecoder().decode(RetainedAntigravityAccount.self, from: JSONEncoder().encode(kept))
        check(nonblank.entries.count == 1 && decoded.entries[0].window.label == " Flash (High) ",
              "Whitespace-only labels cannot poison cache restart; full nonblank reported labels remain exact")
    }

    @MainActor static func catalogVariantRouting() throws {
        // This is the repository's public catalog, not an installed/private override.
        let table = ModelCapabilities.validated(try Data(contentsOf: URL(fileURLWithPath: "docs/model-capabilities.json")))!
        let label = "Gemini 3.8 Flash (Low)", modelID = "gemini-3.8-flash"
        func variant(_ label: String, fraction: Any, reset: Date? = nil) -> [String: Any] {
            ["label": label, "quotaInfo": ["remainingFraction": fraction,
                "resetTime": ISO8601DateFormatter().string(from: reset ?? now.addingTimeInterval(3_600))]]
        }
        func routing(_ configs: [[String: Any]]) throws -> (UsageReport, [Recommendation], [String: Seat]) {
            let report = try AntigravityUsage.report(from: data(["userStatus": ["email": "route@example.test", "models": configs]]))
            let live = Router.liveSeat(.antigravity, report: report, now: now)!
            let compatibility = Router.modelLimits(table: table, reports: [.antigravity: report], now: now)
            let recommendations = Router.recommend(.coding, table: table, seats: [.antigravity: [live]], limit: 30)
            let adapted = Router.recommend(.coding, table: table,
                seats: [.antigravity: [Seat(provider: .antigravity, account: report.account, remaining: 100, state: .ok, live: true)]],
                modelLimits: compatibility, limit: 30)
            check(recommendations.map(\.display) == adapted.map(\.display), "Direct and compatibility routing select the same exact available variant")
            return (report, recommendations, compatibility)
        }
        let direct = try routing([variant("Gemini 3.8 Flash (High)", fraction: 0), variant(label, fraction: 0.9)])
        check(direct.1.first { $0.model == modelID }?.display == label && direct.1.first { $0.model == modelID }?.seat.remaining == 90,
              "Production catalog recognizes qualified Gemini labels and names the usable Low variant even when High is empty")
        check(direct.0.entries.count == 2 && direct.0.entries.map(\.id).allSatisfy { $0.hasPrefix("antigravity/model-v2/") } &&
              direct.2[modelID]?.modelCaps.first?.name == label && direct.2[modelID]?.remaining == 90,
              "Catalog ranking keeps exact variant identities and selects one allowance without min-pooling")
        check(direct.1.first { $0.model == modelID }?.seat.modelCaps.first?.id == AntigravityUsage.modelID(label),
              "Recommendation preserves the exact chosen quota identity")
        check(Router.liveSeat(.antigravity, report: direct.0, now: now, stale: true) == nil,
              "Retained email cannot make stale Antigravity usage routable")
        var unavailable = direct.0; unavailable.sourceUnavailable = true
        check(Router.liveSeat(.antigravity, report: unavailable, now: now) == nil,
              "Source-unavailable Antigravity reading remains excluded from routing")
        let suite = "AIMeter.AntigravityRouting.Synthetic.\(UUID().uuidString)", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let meter = ProviderMeter(provider: .antigravity, preferences: preferences, read: { preconditionFailure("Routing fixture never reads a provider") })
        meter.report = direct.0; meter.updatedAt = now; meter.error = "Synthetic read failure"
        check(meter.seat(now: now) == nil && meter.report?.account != nil && meter.updatedAt == now,
              "Read failure preserves last-known UI metadata while refusing live Antigravity routing")
        meter.error = nil; meter.updatedAt = now.addingTimeInterval(-601)
        check(meter.seat(now: now) == nil, "Old identified quota is not revived as a stale live route")
        var anonymous = direct.0; anonymous.account = nil
        check(Router.liveSeat(.antigravity, report: anonymous, now: now) != nil,
              "Fresh anonymous model quotas remain eligible as unidentified provider readings")
        for high in [variant("Gemini 3.8 Flash (High)", fraction: NSNull()),
                     variant("Gemini 3.8 Flash (High)", fraction: 1, reset: now)] {
            let result = try routing([high, variant(label, fraction: 0.9)])
            check(result.1.first { $0.model == modelID }?.display == label && result.2[modelID]?.remaining == 90,
                  "Unknown/reset High cannot suppress a known usable Low allowance")
        }
        let versions = try routing([variant("Gemini 3.7 Flash (High)", fraction: 0), variant(label, fraction: 0.9)])
        check(versions.1.contains { $0.model == modelID && $0.display == label } &&
              !versions.1.contains { $0.model == "gemini-3.7-flash" }, "Variant matching preserves exact version boundaries")
        let allUnknown = try routing([variant("Gemini 3.8 Flash (High)", fraction: NSNull()), variant(label, fraction: NSNull())])
        check(!allUnknown.1.contains { $0.model == modelID } && allUnknown.2[modelID] == nil, "An entirely unknown model remains excluded rather than full or exhausted")
        let unexpected = try routing([variant("Gemini 3.8 Flash (Thinking)", fraction: 1)])
        check(!unexpected.1.contains { $0.model == modelID }, "Unrecognized qualifiers do not inherit a catalog rank")
    }

    @MainActor static func identityAndRetention() throws {
        let suite = "AIMeter.AntigravityAccounts.Synthetic.\(UUID().uuidString)", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let cache = AntigravityAccountCache(preferences: preferences), categories = AccountClassificationStore(preferences: preferences)
        let a = try report(), b = try report("b@example.test", fraction: 0.4)
        check(categories.category(provider: .antigravity, report: a) == .uncategorized, "A team-like ID and email do not seed Work")
        categories.set(.work, provider: .antigravity, report: a)
        categories.set(.personal, provider: .antigravity, report: b)
        cache.record(a, at: now.addingTimeInterval(-60)); cache.record(b, at: now)
        check(cache.accounts.count == 2 && Set(cache.accounts.map(\.email)) == ["a@example.test", "b@example.test"],
              "Equal display names with different emails retain two accounts")
        let reloaded = AntigravityAccountCache(preferences: preferences)
        check(reloaded.accounts == cache.accounts && reloaded.accounts[0].entries.map(\.window.label) == a.entries.map(\.window.label),
              "Restart preserves every exact model label, quota, reset and read time")
        let savedData = preferences.data(forKey: AntigravityAccountCache.preferenceKey)!
        let fields = (try JSONSerialization.jsonObject(with: savedData) as! [[String: Any]])[0]
        check(Set(fields.keys) == ["email", "plan", "allowances", "updatedAt", "sourceUnavailable"], "The cache encodes only its declared local metadata")
        check(Set((fields["allowances"] as! [[String: Any]])[0].keys) == ["id", "label", "usedPercent", "resetsAt"],
              "Model allowance metadata has no credentials, durations, token counts or account pool")
        let saved = cache.accounts.map { CapacityOverviewModel.Input(provider: .antigravity, report: $0.report,
            observedAt: $0.updatedAt, source: .saved, healthy: true) }
        let current = CapacityOverviewModel.Input(provider: .antigravity, report: b, observedAt: now, source: .current, healthy: true)
        let model = CapacityOverviewModel.make(saved + [current], now: now)
        check(model.accountCount == 2 && model.rows.count == 2 && model.rows.first { $0.input.report.account == b.account }?.input.source == .current,
              "Exact current/saved identity dedup counts each login once")
        check(model.feasibleHours == nil && model.rows.allSatisfy { $0.remaining == nil && $0.mainLimits.isEmpty },
              "Identified model allowances do not become an account index, pooled quota or active-use hours")
        check(model.rows.allSatisfy { $0.traceLabel == "Gemini 3.8 Flash (Low)" },
              "Current and retained graph traces select available Flash rather than exhausted Opus")
        let before = cache.accounts
        cache.record(try report(nil), at: now.addingTimeInterval(10))
        check(cache.accounts.allSatisfy(\.sourceUnavailable) && cache.accounts.map(\.entries) == before.map(\.entries) &&
              cache.accounts.map(\.updatedAt) == before.map(\.updatedAt), "Anonymous response only invalidates health, preserving retained quotas and times")
        let restarted = AntigravityAccountCache(preferences: preferences)
        check(restarted.accounts.allSatisfy(\.sourceUnavailable), "Unavailable health survives restart")
        cache.record(a, at: now.addingTimeInterval(20))
        check(cache.accounts.first { $0.email == a.account }?.sourceUnavailable == false &&
              cache.accounts.first { $0.email == b.account }?.sourceUnavailable == true, "An accepted identified read revalidates only its own account")
        let accepted = cache.accounts
        cache.record(nil, at: now.addingTimeInterval(30))
        check(cache.accounts.allSatisfy(\.sourceUnavailable) && cache.accounts.map(\.updatedAt) == accepted.map(\.updatedAt),
              "Failed/logged-out reads never advance last successful read time")
        var peer = b; peer.sourceDevice = "Synthetic PC"
        let failed = cache.accounts
        cache.record(peer, at: now.addingTimeInterval(40))
        check(cache.accounts == failed, "Peer identities and retained Antigravity accounts are not imported")
        cache.record(a, at: now.addingTimeInterval(-300))
        check(cache.accounts == failed, "An older read cannot overwrite newer quota or restore health")
        let categoryRestart = AccountClassificationStore(preferences: preferences)
        let changedPlan = try report(" A@EXAMPLE.TEST ", plan: "Changed plan")
        check(categoryRestart.category(provider: .antigravity, report: changedPlan) == .work &&
              categoryRestart.category(provider: .antigravity, report: b) == .personal, "Category survives plan changes, switching, logout and restart by exact normalized email")
    }

    @MainActor static func historySeparation() throws {
        let burn = BurnHistory(url: nil, now: now)
        let anonymous = try report(nil), a = try report(), b = try report("b@example.test")
        burn.record(.antigravity, report: anonymous, at: now.addingTimeInterval(-1_800))
        burn.record(.antigravity, report: a, at: now.addingTimeInterval(-1_200))
        burn.record(.antigravity, report: try report(fraction: 0.6), at: now.addingTimeInterval(-600))
        burn.record(.antigravity, report: b, at: now)
        let high = a.entries.first { $0.window.label.hasSuffix("(High)") }!
        let low = a.entries.first { $0.window.label.hasSuffix("(Low)") }!
        let aHistory = burn.retainedHistory(.antigravity, window: high, report: a, observedAt: now, now: now)
        let bHistory = burn.retainedHistory(.antigravity, window: high, report: b, observedAt: now, now: now)
        check(aHistory.verified.count == 2 && bHistory.verified.count == 1 && aHistory.providerReference.count == 1,
              "Unidentified history stays a reference and account histories never mix")
        check(burn.cadenceHours(.antigravity, window: high, report: a).contains { $0.points > 0 } &&
              burn.cadenceHours(.antigravity, window: low, report: a).allSatisfy { $0.points == 0 } &&
              burn.cadenceHours(.antigravity, window: high, report: b).isEmpty,
              "Cadence binds exact email and model label without borrowing a sibling variant or login")
        let oldID = "antigravity/Gemini 3.8 Flash", oldSample = BurnHistory.Sample(time: now.addingTimeInterval(-2_400), used: 90, resetsAt: high.window.resetsAt)
        let legacy = BurnEvidence(samples: ["antigravity": [oldID: [oldSample]],
            "unattributed-v2/antigravity": ["\(oldID)/minutes:unknown": [oldSample]]], cadence: [:])
        let oldReference = legacy.retainedHistory(.antigravity, window: high, report: a, observedAt: now, now: now)
        check(oldReference.providerReference == [oldSample] && oldReference.verified.isEmpty && oldReference.legacyAccount.isEmpty &&
              legacy.cadenceHours(.antigravity, window: high, report: a).isEmpty,
              "Earlier suffix-merged IDs display as unowned references and never train exact-label forecasts")
        check(legacy.current(.antigravity, window: high, report: a).isEmpty && legacy.samples["antigravity"]?[oldID] == [oldSample],
              "Display reference lookup does not migrate or relabel earlier history")
    }

    @MainActor static func acceptedMeterCallbacks() async throws {
        let suite = "AIMeter.AntigravityMeter.Synthetic.\(UUID().uuidString)", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let box = ReadBox(try report())
        var readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { provider in
            (provider, { () async throws -> UsageReport in preconditionFailure("Unrelated synthetic providers must never be read") })
        })
        readers[.antigravity] = { try box.read() }
        let store = MeterStore(preferences: preferences, readers: readers,
            activity: ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil),
            burn: BurnHistory(url: nil, now: now), officialUpdates: OfficialUpdates(cacheURL: nil),
            sync: SyncClient(ownID: "synthetic-antigravity", cacheDirectory: nil, clock: { now }, overrides: UserOverrides()), overrides: UserOverrides())
        let meter = store.meter(.antigravity)
        await refresh(meter)
        check(store.antigravityAccounts.accounts.count == 1 && store.burn.samples.count == 1, "Accepted local response reaches retention and owned history")
        box.report = try report("b@example.test"); await refresh(meter)
        check(store.antigravityAccounts.accounts.count == 2 && store.burn.samples.count == 2, "Switch keeps separate accepted accounts and history")
        let successful = store.antigravityAccounts.accounts
        let successfulHistory = store.burn.samples
        let successfulRead = meter.updatedAt
        box.report = nil; await refresh(meter)
        check(store.antigravityAccounts.accounts.allSatisfy(\.sourceUnavailable) &&
              store.antigravityAccounts.accounts.map(\.updatedAt) == successful.map(\.updatedAt) &&
              store.antigravityAccounts.accounts.map(\.entries) == successful.map(\.entries) && store.burn.samples == successfulHistory,
              "Read failure invokes retained health invalidation without inserting history")
        let failedSeat = meter.seat(now: Date())
        let table = ModelCapabilities.validated(try Data(contentsOf: URL(fileURLWithPath: "docs/model-capabilities.json")))!
        check(failedSeat == nil && meter.report?.account == "b@example.test" && meter.updatedAt == successfulRead &&
              Router.recommend(.coding, table: table, seats: [.antigravity: failedSeat.map { [$0] } ?? []]).isEmpty,
              "Accepted callback failure preserves last-known metadata but cannot recommend a live Antigravity model")
        box.report = try report(nil); await refresh(meter)
        check(store.antigravityAccounts.accounts.allSatisfy(\.sourceUnavailable) && store.burn.samples.count == 3,
              "Anonymous success remains provider history and cannot renew account health")
    }

    @MainActor static func controllerProvenance() async throws {
        let report = try report()
        let burn = BurnHistory(url: nil, now: now)
        burn.record(.antigravity, report: report, at: now)
        let window = report.preferredEntry!
        let sample = BurnHistory.Sample(time: now.addingTimeInterval(-1_800), used: 50, resetsAt: window.window.resetsAt)
        var samples = burn.evidenceSnapshot().samples
        samples["antigravity"] = ["antigravity/Gemini 3.8 Flash": [sample]]
        let evidence = BurnEvidence(samples: samples, cadence: [:])
        let source = CapacityOverviewModel.Input(provider: .antigravity, report: report, observedAt: now, source: .current, healthy: true)
        let controller = AccountPlanningController()
        controller.submit(inputs: [.init(source: source, category: .work, cadence: [:])], now: now,
            evidence: evidence, scope: .all, grouping: .provider, scenario: .cadence, horizon: 6 * 3_600)
        for _ in 0..<5_000 where controller.computing { try? await Task.sleep(nanoseconds: 1_000_000) }
        let row = controller.result!.capacity.rows[0]
        check(row.input.history[window.id]?.contains { $0.provenance == .earlierProvider && $0.sample == sample } == true,
              "An identified Antigravity pane keeps old merged samples visibly marked earlierProvider")
        check(row.trace.first?.series.hasPrefix("earlierProvider") == true && row.trace.last?.series.hasPrefix("observed") == true &&
              row.input.forecasts[window.id]?.points.isEmpty == true &&
              controller.result!.planning.accounts[0].limits.allSatisfy { $0.historicRate == nil },
              "Reference samples remain a separate faint trace and cannot train the exact-label model forecast")
        check(evidence.samples["antigravity"]?["antigravity/Gemini 3.8 Flash"] == [sample], "Controller enrichment never migrates reference history")
    }

    @MainActor final class ReadBox {
        var report: UsageReport?
        init(_ report: UsageReport) { self.report = report }
        func read() throws -> UsageReport { guard let report else { throw AntigravityClientError.notRunning }; return report }
    }
    @MainActor static func refresh(_ meter: ProviderMeter) async {
        meter.refresh()
        for _ in 0..<500 where meter.refreshing { try? await Task.sleep(nanoseconds: 1_000_000) }
        check(!meter.refreshing, "Synthetic read settles within a bounded wait")
    }
}
