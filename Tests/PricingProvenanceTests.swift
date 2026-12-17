import Foundation

@main enum PricingProvenanceTests {
    static let reference = "2026-10-24"
    static func check(_ condition: @autoclosure () -> Bool, _ reason: String) {
        precondition(condition(), reason)
    }
    static func near(_ a: Double, _ b: Double) { check(abs(a - b) < 0.00000001, "Expected \(b), received \(a)") }
    static func decode(_ object: [String: Any]) throws -> ModelCapabilities {
        try JSONDecoder().decode(ModelCapabilities.self, from: JSONSerialization.data(withJSONObject: object))
    }
    static func model(_ id: String, aliases: [String] = [], input: Double? = nil) -> [String: Any] {
        var value: [String: Any] = ["id": id, "provider": "codex", "display": id, "scores": [:], "aliases": aliases]
        if let input { value["benchmarks"] = ["price_usd_per_mtok_input": ["value": input, "source": "https://example.test/prices", "verified_at": reference, "recheck": "Synthetic recheck", "context": "Synthetic context"]] }
        return value
    }
    static func fixture(_ models: [[String: Any]]) throws -> ModelCapabilities {
        try decode(["version": 1, "as_of": reference, "work_types": [], "models": models])
    }
    static func main() throws {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: "docs/model-capabilities.json"))
        let catalog = try JSONDecoder().decode(ModelCapabilities.self, from: bytes)
        try identity()
        rates(catalog)
        try periods(catalog)
        try provenance(catalog)
        try seeds(bytes)
        plans()
        print("Pricing provenance: identity precedence, context/retention ranges, dated source periods, explicit bases, seeded migration and plan generations passed")
    }
    static func identity() throws {
        let catalog = try fixture([
            model("base", aliases: ["shared", "dated-20261024"], input: 2),
            model("dated-20261024", input: 9), model("base-20261023"),
            model("other", aliases: ["shared"], input: 7)])
        check(catalog.price(for: "DATED-20261024")?.input == 9, "Exact dated ID wins over aliases")
        check(catalog.price(for: "base-20261023") == nil, "Exact unpriced ID blocks dated fallback")
        for suffix in ["20261024", "2026-10-24", "2028-02-29"] {
            check(catalog.price(for: "base-" + suffix)?.input == 2, "Valid dated fallback")
        }
        for suffix in ["20260230", "2026-02-29", "2026-13-01", "2026102", "2026-10-24-extra"] {
            check(catalog.price(for: "base-" + suffix) == nil, "Invalid or partial suffix cannot normalize")
        }
        check(catalog.price(for: "shared") == nil, "Conflicting aliases fail closed")
    }
    static func rates(_ catalog: ModelCapabilities) {
        let counts = TokenCounts(input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheWrite: 1_000_000)
        let sol = catalog.priceQuote(for: "gpt-6.1-sol", on: reference)!
        let estimate = sol.price.estimate(counts)
        near(estimate.minimum, 14.6); near(estimate.maximum, 29.2)
        check(estimate.pricedTokens == 4_000_000 && estimate.rangeTokens == 4_000_000, "All request-dependent categories retain ranges")
        let oldSol = catalog.priceQuote(for: "gpt-5.6-sol", on: reference)!
        near(oldSol.price.estimate(counts).minimum, 29.4)
        check(oldSol.guaranteedThrough == "2026-11-21" && oldSol.effectiveTo == nil, "A promotional guarantee is not an expiry")
        let grok = catalog.priceQuote(for: "grok-4.7", on: reference)!.price.estimate(counts)
        near(grok.minimum, 8.5); near(grok.maximum, 17)
        check(grok.unpricedTokens == 1_000_000, "Unpublished writes remain unpriced")
        for name in ["codex-auto-review", "grok-bot-default", "grok-bot-automation"] {
            check(catalog.priceQuote(for: name, on: reference) == nil, "Internal identifier has no invented API price")
        }
        check(catalog.priceQuote(for: "composer-2.5", on: reference)!.equivalentBasis == "cursor_additional_usage_equivalent", "Product list rate has an explicit different basis")
    }
    static func periods(_ catalog: ModelCapabilities) throws {
        for name in ["gemini-3.6-flash", "gemini-3.7-flash", "gemini-3.8-flash"] {
            near(catalog.priceQuote(for: name, on: "2026-12-31")!.price.input!, 0.75)
            near(catalog.priceQuote(for: name, on: "2027-01-01")!.price.input!, 1.5)
            check(catalog.priceQuote(for: name, basis: .historicalPublished, on: "2026-12-31") == nil,
                  "Unknown effective start cannot establish historical coverage")
            let published = catalog.priceQuote(for: name, basis: .historicalPublished, on: "2027-01-01")!
            check(published.effectiveFrom == "2027-01-01" && published.effectiveTo == nil, "Boundary selects following period without inheriting old expiry")
            check(published.verifiedAt == reference, "Verification predates a separately published future effective date")
        }
        check(catalog.priceQuote(for: "claude-opus-5-5", basis: .historicalPublished, on: reference) == nil,
              "Same verification day does not establish effective start")
        check(catalog.priceQuote(for: "gpt-6.1-sol", on: "2026-02-30") == nil, "Invalid reference day rejected")
        var item = model("overlap", input: 1)
        item["pricing"] = ["periods": [["effective_from": reference, "rates": ["input": 2]]]]
        let overlap = try fixture([item])
        check(overlap.priceQuote(for: "overlap", on: reference) == nil, "Overlapping periods fail closed")
        item["pricing"] = ["effective_to": "2026-02-30"]
        let malformed = try fixture([item])
        check(malformed.priceQuote(for: "overlap", on: reference) == nil, "Malformed bounds fail closed")
    }
    static func provenance(_ catalog: ModelCapabilities) throws {
        check(catalog.pricing_verification?.verified_at == "2026-10-29", "Pricing freshness is recorded by the latest audit")
        check(catalog.as_of == "2026-10-29", "Capabilities were re-audited 2026-10-29")
        let argon = catalog.priceQuote(for: "gemini-4-argon", on: "2026-11-30")!
        near(argon.price.input!, 2)
        check(argon.verifiedAt == "2026-10-29" && argon.effectiveTo == "2026-12-01", "New rows carry their own verification date")
        near(catalog.priceQuote(for: "gemini-4-argon", on: "2026-12-01")!.price.input!, 4)
        let quote = catalog.priceQuote(for: "gpt-6.1-sol", on: reference)!
        check(quote.effectiveFrom == nil && quote.basis == .currentPublished, "Current repricing is explicit")
        check(quote.explanation.contains("historical charges are unknown"), "Explanation prevents a historical spend claim")
        check(quote.rateEvidence["cache_write_max"]?.verified_at == reference, "Per-rate verification retained")
        let custom = try fixture([model("synthetic", input: 1)])
        let encoded = try JSONEncoder().encode(custom)
        let restored = try JSONDecoder().decode(ModelCapabilities.self, from: encoded)
        let rate = restored.priceQuote(for: "synthetic", on: reference)!.rateEvidence["input"]!
        check(rate.recheck == "Synthetic recheck" && rate.context == "Synthetic context", "Per-rate recheck/context survive decoding and encoding")
    }
    static func seeds(_ bundled: Data) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pricing-seed-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let prior = try Data(contentsOf: URL(fileURLWithPath: "docs/catalog-baselines/2026-10-24.json"))
        let legacy = directory.appendingPathComponent("model-capabilities.json")
        try prior.write(to: legacy)
        check(ModelCapabilities.load(directory: directory, bundled: bundled, seeds: [prior])?.source == "bundled", "Unchanged prior pricing bundle follows refresh")
        var object = try JSONSerialization.jsonObject(with: prior) as! [String: Any]
        object["custom_note"] = "Preserve user ownership"
        let custom = try JSONSerialization.data(withJSONObject: object)
        try custom.write(to: legacy)
        check(ModelCapabilities.load(directory: directory, bundled: bundled, seeds: [prior])?.source == "legacy_override", "Unknown custom fields prevent seed recognition")
        let persisted = try Data(contentsOf: legacy)
        check(persisted == custom, "Selection never rewrites custom file")
        try prior.write(to: directory.appendingPathComponent("model-capabilities.override.json"))
        check(ModelCapabilities.load(directory: directory, bundled: bundled, seeds: [prior])?.source == "override", "Explicit override remains pinned even when equal to a seed")
    }
    static func plans() {
        check(PlanPricing.monthlyUSD(.cursor, plan: "Ultra") == 200, "Both plan generations share monthly list rate")
        check(PlanPricing.listedPrice(.cursor, plan: "Ultra")?.annualUSD == nil, "Ambiguous annual generation is unknown")
        check(PlanPricing.help(.cursor, plan: "Ultra").contains("generation is not reported"), "Annual ambiguity disclosed")
        check(PlanPricing.listedPrice(.cursor, plan: "Legacy Ultra")?.annualUSD == 1_920, "Explicit legacy generation")
        check(PlanPricing.listedPrice(.cursor, plan: "X Ultra")?.annualUSD == 2_000, "Explicit current generation")
        check(PlanPricing.monthlyUSD(.cursor, plan: "Plus") == 8 && PlanPricing.monthlyUSD(.cursor, plan: "Pro") == 20, "Current and legacy tiers stay distinct")
        check(PlanPricing.monthlyUSD(.cursor, plan: "Premium") == 30 && PlanPricing.monthlyUSD(.cursor, plan: "Super") == 100, "Exact new tiers")
        check(PlanPricing.monthlyUSD(.cursor, plan: "Teams") == nil, "Unknown team seat remains unpriced")
    }
}
