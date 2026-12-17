import Foundation

@main enum DataAttributionTests {
    @MainActor static func main() throws {
        projectLabels()
        let catalog = try JSONDecoder().decode(ModelCapabilities.self,
            from: Data(contentsOf: URL(fileURLWithPath: "docs/model-capabilities.json")))
        explicitCatalogRates(catalog)
        missingAndInvalidRates()
        valueDisplay(catalog)
        planPrices()
        guidanceEvidence()
        print("Data attribution tests passed: managed worktrees, explicit cache rates, unknown TTL ranges, partial pricing and stale guidance")
    }

    static func projectLabels() {
        let cases = [
            "/Users/person/.codex/worktrees/ab12/meter": "meter",
            "/Users/person/.codex/worktrees/cd34/other/src": "other",
            "C:\\Users\\Person\\.codex\\worktrees\\ab12\\meter": "meter",
            "/home/person/.codex/worktrees/ab12/meter/": "meter",
            "~/.codex/worktrees/ab12/meter": "meter",
            "/root/.codex/worktrees/ab12/meter": "meter",
            "/Users/person/Developer/meter/.claude/worktrees/agent-a/src": "meter",
            "C:\\Users\\Person\\Developer\\meter\\.claude\\worktrees\\agent-a": "meter",
            "/Users/person/Developer/meter/.codex/worktrees/ab12": "meter",
            "/Users/person/Developer/meter/worktrees/agent-a": "meter",
            "/Users/person/.codex/worktrees/ab12": "Unknown project",
            "/Users/person/.codex/worktrees/": "Unknown project",
            "/Users/person/.codex/worktrees": "Unknown project",
            "/Users/person/.codex/worktrees/ab12/..": "Unknown project",
            "/Users/person": "Home folder",
            "C:\\Users\\Person": "Home folder",
            "/tmp/scratch-example": "Scratch sessions"
        ]
        for (cwd, expected) in cases { precondition(projectName(cwd: cwd) == expected, cwd) }
        precondition(projectName(cwd: nil) == nil && projectName(cwd: "  ") == nil)
    }

    static func explicitCatalogRates(_ catalog: ModelCapabilities) {
        let opus = catalog.price(for: "claude-opus-5-5")!
        precondition(opus == catalog.price(for: "claude-opus-5-5-20261008"))
        precondition(opus.cost(TokenCounts(cacheRead: 1_000_000)) == 0.2,
                     "Opus reads use the explicit $0.20 rate rather than 10% of input")
        precondition(catalog.price(for: "gpt-6.1-sol")!.cost(TokenCounts(cacheRead: 1_000_000)) == 0.1)
        let writes = opus.estimate(TokenCounts(cacheWrite: 1_000_000))
        precondition(writes.minimum == 5 && writes.maximum == 8 && writes.rangeTokens == 1_000_000)
        precondition(writes.pricedTokens == 1_000_000 && writes.unpricedTokens == 0)
        let fixed = catalog.price(for: "gpt-6.1-sol")!.estimate(TokenCounts(cacheWrite: 1_000_000))
        precondition(fixed.minimum == 2.5 && fixed.maximum == 10 && fixed.rangeTokens == 1_000_000)
        let haiku = catalog.price(for: "claude-haiku-5-5")!.estimate(TokenCounts(input: 1_000_000, output: 1_000_000,
                                                                                   cacheRead: 1_000_000, cacheWrite: 1_000_000))
        precondition(abs(haiku.minimum - 0.735) < 1e-9 && abs(haiku.maximum - 4.05) < 1e-9,
                     "Haiku 5.5 spans its prompt-length tiers because logs do not keep prompt length")
        precondition(haiku.pricedTokens == 4_000_000 && haiku.rangeTokens == 4_000_000 && haiku.unpricedTokens == 0)
        precondition(catalog.price(for: "claude-sonnet-5-5")!.cost(TokenCounts(cacheRead: 1_000_000)) == 0.1)
    }

    static func missingAndInvalidRates() {
        let counts = TokenCounts(input: 1_000_000, output: 1_000_000, cacheRead: 10_000_000, cacheWrite: 1_000_000)
        let partial = ModelPrice(input: 4, output: 20).estimate(counts)
        precondition(partial.minimum == 24 && partial.maximum == 24 && partial.unpricedTokens == 11_000_000)
        precondition(partial.pricedTokens == 2_000_000 && partial.rangeTokens == 0)
        for price in [ModelPrice(input: nil, output: nil, cacheWriteMin: 8, cacheWriteMax: 5),
                      ModelPrice(input: nil, output: nil, cacheWriteMin: 5),
                      ModelPrice(input: nil, output: nil, cacheWrite: -.infinity)] {
            let value = price.estimate(TokenCounts(cacheWrite: 10))
            precondition(value.pricedTokens == 0 && value.unpricedTokens == 10)
        }
        let inverted = ModelPrice(input: nil, output: nil, inputMin: 2, inputMax: 1).estimate(TokenCounts(input: 10))
        precondition(inverted.pricedTokens == 0 && inverted.unpricedTokens == 10)
        let free = ModelPrice(input: 0, output: nil).estimate(TokenCounts(input: 5, output: 7))
        precondition(free.minimum == 0 && free.pricedTokens == 5 && free.unpricedTokens == 7)
    }

    @MainActor static func valueDisplay(_ catalog: ModelCapabilities) {
        let suite = "DataAttributionTests-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        store.scope = .claude
        store.deviceScope = "all"
        var ledger = ActivityLedger()
        ledger.add(day: "2026-10-08", model: "claude-opus-5-5", TokenCounts(cacheRead: 1_000_000, cacheWrite: 1_000_000))
        ledger.add(day: "2026-10-08", model: "unknown-model", TokenCounts(output: 7))
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger())
        let value = store.value(enabled: [.claude], since: "2026-10-08", days: 30,
                                capabilities: catalog, plans: [.claude: "Pro"])
        precondition(abs(value.total - 5.2) < 1e-9 && abs(value.totalMax - 8.2) < 1e-9)
        precondition(value.pricedTokens == 2_000_000 && value.rangeTokens == 1_000_000 && value.unpricedTokens == 7)
        precondition(value.unpricedModels == ["unknown-model"] && value.label == "API value (partial)")
        precondition(value.valueText == "≈$5.20–$8.20")
        precondition(value.planCost.isEmpty && value.multiple == nil && value.multipleMax == nil,
                     "Unowned Claude device logs never claim a single subscription denominator")
        let removed = store.value(enabled: [.claude], since: "2026-10-08", days: 30,
                                  capabilities: nil, plans: [.claude: "Pro"])
        precondition(removed.byProvider.isEmpty && removed.unpricedTokens == 2_000_007,
                     "A changed catalog cannot reuse a stale cached valuation")
    }

    static func planPrices() {
        precondition(PlanPricing.help(.codex, plan: "Pro 100").contains("$100/month"))
        precondition(PlanPricing.help(.claude, plan: "Max").contains("unavailable"))
        precondition(PlanPricing.monthlyUSD(.codex, plan: "Pro") == 200
                     && PlanPricing.monthlyUSD(.codex, plan: "Pro Lite") == 100
                     && PlanPricing.monthlyUSD(.codex, plan: "Pro Max") == 500)
        precondition(PlanPricing.help(.antigravity, plan: "Ultra 20x").contains("$199.99/month"))
        precondition(PlanPricing.help(.antigravity, plan: "Pro").contains("$199.99/year"))
        precondition(PlanPricing.monthlyUSD(.codex, plan: "Pro $500") == 500)
        precondition(PlanPricing.monthlyUSD(.codex, plan: "Business Standard") == 25)
        precondition(PlanPricing.monthlyUSD(.claude, plan: "Team Premium") == 125)
        precondition(PlanPricing.monthlyUSD(.antigravity, plan: "Google AI Ultra 20x") == 199.99)
        precondition(PlanPricing.monthlyUSD(.antigravity, plan: "Pro") == 19.99)
        precondition(PlanPricing.listedPrice(.claude, plan: "Pro")!.annualMonthlyUSD == 200.0 / 12)
        precondition(PlanPricing.monthlyUSD(.cursor, plan: "Pro+") == 60
                     && PlanPricing.listedPrice(.cursor, plan: "Pro+")!.annualMonthlyUSD == 48)
        for (provider, plan) in [(Provider.codex, "Business"), (.claude, "Max"),
                                 (.claude, "Team"), (.cursor, "Teams"), (.antigravity, "Ultra"), (.claude, "Enterprise")] {
            precondition(PlanPricing.monthlyUSD(provider, plan: plan) == nil, "Ambiguous or metered tiers remain unpriced")
        }
        precondition(PlanPricing.monthlyUSD(.claude, plan: "Max 20x (set manually)") == 200)
        let value = PlanValue(byProvider: [.claude: 20], byProviderMax: [.claude: 20],
                              planCost: [.claude: 100, .codex: 500])
        precondition(value.comparablePlanCost == 100 && value.multiple == 0.2,
                     "An unpriced provider cannot depress another provider's comparison")
    }

    static func guidanceEvidence() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let entry = UsageEntry(id: "claude/week", bucketId: "claude", bucketName: "Claude",
            window: RateLimitWindow(usedPercent: 20, windowDurationMins: 10080,
                                    resetsAt: now.addingTimeInterval(3600).timeIntervalSince1970))
        var report = UsageReport(entries: [entry], plan: "Test", account: "synthetic@example.test")
        for stale in [false, true] {
            report.sourceUnavailable = stale
            let seat = Router.liveSeat(.claude, report: report, now: now)!
            let pick = Recommendation(model: "test", display: "Test", seat: seat, score: 80, fit: 1, reason: "Test")
            let tip = GuidanceEngine.suggest(work: .coding, pick: pick, counts: nil, historyLabel: "Synthetic")!
            precondition(tip.evidence.contains("80% limit headroom"))
            precondition(tip.evidence.contains("latest fresh reading") == !stale)
            if stale {
                precondition(tip.evidence.contains("last successful reading, which is stale"))
                precondition(tip.evidence.contains("Refresh before relying on this headroom"))
            }
        }
    }
}
