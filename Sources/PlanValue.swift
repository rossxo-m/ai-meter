import Foundation

/// Published API list prices, USD per million tokens.
struct ModelPrice: Equatable {
    var input: Double?
    var output: Double?
    var cacheRead: Double? = nil
    var cacheWrite: Double? = nil
    var cacheWriteMin: Double? = nil
    var cacheWriteMax: Double? = nil
    /// Published ranges for categories whose rate depends on request details that logs do not retain.
    var inputMin: Double? = nil
    var inputMax: Double? = nil
    var outputMin: Double? = nil
    var outputMax: Double? = nil
    var cacheReadMin: Double? = nil
    var cacheReadMax: Double? = nil

    /// Lower end of the estimate; callers displaying value must retain range and coverage.
    func cost(_ counts: TokenCounts) -> Double { estimate(counts).minimum }

    func estimate(_ counts: TokenCounts) -> TokenValueEstimate {
        var result = TokenValueEstimate()
        // A fixed rate wins; otherwise the published minimum and maximum bound the estimate.
        func category(_ count: Int64, _ fixed: Double?, _ low: Double?, _ high: Double?) -> (Int64, Double?, Double?) {
            if let fixed { return (count, fixed, fixed) }
            return (count, low, high)
        }
        let categories: [(Int64, Double?, Double?)] = [
            category(counts.input, input, inputMin, inputMax),
            category(counts.output, output, outputMin, outputMax),
            category(counts.cacheRead, cacheRead, cacheReadMin, cacheReadMax),
            category(counts.cacheWrite, cacheWrite, cacheWriteMin, cacheWriteMax)
        ]
        for (count, low, high) in categories where count > 0 {
            guard let low, let high, low.isFinite, high.isFinite, low >= 0, high >= low,
                  (Double(count) / 1_000_000 * high).isFinite else {
                result.unpricedTokens += count
                continue
            }
            result.minimum += Double(count) / 1_000_000 * low
            result.maximum += Double(count) / 1_000_000 * high
            result.pricedTokens += count
            if high > low { result.rangeTokens += count }
        }
        return result
    }
}

struct TokenValueEstimate: Equatable {
    var minimum = 0.0
    var maximum = 0.0
    var pricedTokens: Int64 = 0
    var unpricedTokens: Int64 = 0
    var rangeTokens: Int64 = 0
}

enum ModelPriceBasis: String, Codable {
    case currentPublished = "current_published_equivalent"
    case historicalPublished = "historical_published_equivalent"

    var label: String {
        self == .currentPublished ? "Current published equivalent" : "Historical published equivalent"
    }
}

/// A source observation is separate from the dates on which a provider says a rate applies.
struct ModelPriceQuote {
    let price: ModelPrice
    let modelID: String
    let basis: ModelPriceBasis
    let equivalentBasis: String?
    let verifiedAt: String?
    let source: String?
    let context: String?
    let effectiveFrom: String?
    let effectiveTo: String?
    let guaranteedThrough: String?
    let rateEvidence: [String: ModelCapabilities.Benchmark]

    var explanation: String {
        var parts = [basis.label + " · not your bill"]
        if let verifiedAt { parts.append("Prices verified " + verifiedAt) }
        else { parts.append("Price verification date unavailable") }
        if basis == .currentPublished { parts.append("Selected tokens repriced; historical charges are unknown") }
        if let context { parts.append(context) }
        parts.append(contentsOf: Set(rateEvidence.values.compactMap(\.recheck)).sorted())
        return parts.joined(separator: ". ")
    }
}

extension ModelCapabilities {
    /// Compatibility API: reprice tokens using current published equivalents, never a historical bill.
    func price(for model: String) -> ModelPrice? { priceQuote(for: model)?.price }

    /// Historical lookup requires an explicitly sourced effective start. Verification is never one.
    /// `on` is an ISO civil date; provider documentation does not establish a time-of-day boundary.
    func priceQuote(for model: String, basis: ModelPriceBasis = .currentPublished,
                    on requestedDay: String? = nil) -> ModelPriceQuote? {
        guard let entry = pricingModel(for: model), entry.pricing?.unavailable_reason == nil else { return nil }
        let day = requestedDay ?? Self.priceDay(Date())
        guard Self.validPriceDay(day), basis != .historicalPublished || requestedDay != nil,
              Self.validPricing(entry.pricing) else { return nil }
        let metadata = entry.pricing
        let currentApplies = Self.pricePeriodApplies(from: metadata?.effective_from, to: metadata?.effective_to,
                                                    on: day, basis: basis)
        let future = (metadata?.periods ?? []).filter {
            Self.pricePeriodApplies(from: $0.effective_from, to: $0.effective_to, on: day, basis: basis)
        }
        // Overlapping source periods are ambiguous, including overlaps with the base period.
        guard future.count + (currentApplies ? 1 : 0) == 1 else { return nil }
        let period = future.first
        var evidence = Dictionary(uniqueKeysWithValues: (entry.benchmarks ?? [:]).compactMap { key, value in
            key.hasPrefix("price_usd_per_mtok_") ? (String(key.dropFirst("price_usd_per_mtok_".count)), value) : nil
        })
        if let period {
            evidence = period.rates.mapValues {
                Benchmark(value: $0, source: period.source, verified_at: period.verified_at, context: period.context)
            }
        }
        guard let price = Self.modelPrice(evidence) else { return nil }
        let verificationDates = Set(evidence.values.compactMap(\.verified_at))
        let allVerified = !evidence.isEmpty && evidence.values.allSatisfy { $0.verified_at.map(Self.validPriceDay) ?? false }
        let verified = period?.verified_at ?? metadata?.verified_at
            ?? (allVerified && verificationDates.count == 1 ? verificationDates.first : nil)
        let source = period?.source ?? metadata?.source
        guard basis != .historicalPublished || source?.hasPrefix("https://") == true else { return nil }
        return ModelPriceQuote(price: price, modelID: entry.id, basis: basis, equivalentBasis: metadata?.basis,
            verifiedAt: verified, source: source,
            context: period?.context ?? metadata?.context,
            effectiveFrom: period?.effective_from ?? metadata?.effective_from,
            effectiveTo: period == nil ? metadata?.effective_to : period?.effective_to,
            guaranteedThrough: period == nil ? metadata?.guaranteed_through : nil, rateEvidence: evidence)
    }

    /// Exact canonical IDs win over aliases, even when unpriced. Ambiguous aliases fail closed.
    private func pricingModel(for model: String) -> Model? {
        func exact(_ name: String) -> Model? {
            let ids = models.filter { $0.id.lowercased() == name }
            if !ids.isEmpty { return ids.count == 1 ? ids[0] : nil }
            let aliases = models.filter { ($0.aliases ?? []).contains { $0.lowercased() == name } }
            return aliases.count == 1 ? aliases[0] : nil
        }
        let name = model.lowercased()
        // A present exact identity must not fall back to a different model when it is unpriced.
        if models.contains(where: { $0.id.lowercased() == name || ($0.aliases ?? []).contains { $0.lowercased() == name } }) {
            return exact(name)
        }
        guard let suffix = name.range(of: "-([0-9]{8}|[0-9]{4}-[0-9]{2}-[0-9]{2})$", options: .regularExpression) else { return nil }
        var date = String(name[suffix].dropFirst())
        if date.count == 8 {
            let chars = Array(date)
            date = String(chars[0..<4]) + "-" + String(chars[4..<6]) + "-" + String(chars[6..<8])
        }
        guard Self.validPriceDay(date) else { return nil }
        return exact(String(name[..<suffix.lowerBound]))
    }

    static func validPriceDay(_ day: String) -> Bool {
        guard day.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else { return false }
        let formatter = priceDayFormatter()
        guard let date = formatter.date(from: day) else { return false }
        return formatter.string(from: date) == day
    }

    private static func priceDayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }

    private static func priceDay(_ date: Date) -> String { priceDayFormatter().string(from: date) }

    private static func validPricing(_ pricing: Pricing?) -> Bool {
        guard let pricing else { return true }
        let dates = [pricing.effective_from, pricing.effective_to, pricing.guaranteed_through, pricing.verified_at].compactMap { $0 }
        guard dates.allSatisfy(validPriceDay),
              pricing.effective_from == nil || pricing.effective_to == nil || pricing.effective_from! < pricing.effective_to! else { return false }
        return (pricing.periods ?? []).allSatisfy { period in
            validPriceDay(period.effective_from)
                && (period.effective_to.map { validPriceDay($0) && period.effective_from < $0 } ?? true)
                && (period.verified_at.map(validPriceDay) ?? true)
        }
    }

    private static func pricePeriodApplies(from: String?, to: String?, on day: String, basis: ModelPriceBasis) -> Bool {
        if basis == .historicalPublished && from == nil { return false }
        return (from.map { day >= $0 } ?? true) && (to.map { day < $0 } ?? true)
    }

    private static func modelPrice(_ evidence: [String: Benchmark]) -> ModelPrice? {
        func rate(_ category: String) -> Double? {
            guard let value = evidence[category]?.value, value.isFinite, value >= 0 else { return nil }
            return value
        }
        guard evidence.values.contains(where: { $0.value.map { $0.isFinite && $0 >= 0 } ?? false }) else { return nil }
        return ModelPrice(input: rate("input"), output: rate("output"), cacheRead: rate("cache_read"),
            cacheWrite: rate("cache_write"), cacheWriteMin: rate("cache_write_min"), cacheWriteMax: rate("cache_write_max"),
            inputMin: rate("input_min"), inputMax: rate("input_max"), outputMin: rate("output_min"),
            outputMax: rate("output_max"), cacheReadMin: rate("cache_read_min"), cacheReadMax: rate("cache_read_max"))
    }
}

enum PlanPricing {
    static let verifiedAt = "2026-10-09"
    static let basis = "US monthly list price estimate"

    struct Price: Equatable {
        let monthlyUSD: Double?
        let annualUSD: Double?
        let perSeat: Bool
        let source: String
        var verifiedAt = "2026-10-09"
        var generation: String? = nil
        var annualAmbiguity: String? = nil
        var annualMonthlyUSD: Double? { annualUSD.map { $0 / 12 } }
    }

    private static let claudeSource = "https://claude.com/pricing"
    private static let codexSource = "https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers"
    private static let businessSource = "https://openai.com/business/pricing/"
    private static let cursorSource = "https://cursor.com/help/account-and-billing/pricing"
    private static let googleSource = "https://one.google.com/intl/en_us/about/google-ai-plans/"

    private static func price(_ monthly: Double?, annual: Double? = nil, seat: Bool = false, source: String,
                              verified: String = "2026-10-09", generation: String? = nil, annualAmbiguity: String? = nil) -> Price {
        Price(monthlyUSD: monthly, annualUSD: annual, perSeat: seat, source: source,
              verifiedAt: verified, generation: generation, annualAmbiguity: annualAmbiguity)
    }

    // Exact tier aliases only. Generic Max, Team and Ultra (Google)
    // cannot identify one price. Annual rates, promotions and metered fees are separate.
    private static let prices: [Provider: [String: Price]] = [
        .claude: [
            "free": price(0, source: claudeSource),
            "pro": price(20, annual: 200, source: claudeSource, verified: "2026-10-24"),
            "max5x": price(100, source: claudeSource),
            "max20x": price(200, source: claudeSource),
            "teamstandard": price(25, annual: 240, seat: true, source: claudeSource, verified: "2026-10-24"),
            "teampremium": price(125, annual: 1_200, seat: true, source: claudeSource, verified: "2026-10-24")
        ],
        .codex: [
            "free": price(0, source: "https://openai.com/chatgpt/pricing/"),
            "go": price(8, source: "https://openai.com/index/introducing-chatgpt-go/"),
            "plus": price(20, source: "https://openai.com/codex/"),
            "pro": price(200, source: codexSource, verified: "2026-10-24"),
            "promax": price(500, source: codexSource, verified: "2026-10-24"),
            "prolite": price(100, source: codexSource, verified: "2026-10-24"),
            "pro100": price(100, source: codexSource, verified: "2026-10-24"),
            "pro200": price(200, source: codexSource, verified: "2026-10-24"),
            "pro500": price(500, source: codexSource, verified: "2026-10-24"),
            "businessstandard": price(25, annual: 240, seat: true, source: businessSource),
            "businesspremium": price(125, annual: 1_200, seat: true, source: businessSource)
        ],
        .cursor: [
            "hobby": price(0, source: cursorSource),
            "free": price(0, source: cursorSource),
            "pro": price(20, annual: 192, source: cursorSource),
            "pro+": price(60, annual: 576, source: cursorSource),
            "proplus": price(60, annual: 576, source: cursorSource),
            "ultra": price(200, source: cursorSource, verified: "2026-10-24",
                           annualAmbiguity: "Annual list price depends on legacy Cursor versus The X Subscription; generation is not reported."),
            "legacyultra": price(200, annual: 1_920, source: cursorSource, generation: "Legacy Cursor"),
            "xultra": price(200, annual: 2_000, source: cursorSource, verified: "2026-10-24", generation: "The X Subscription"),
            "plus": price(8, annual: 80, source: cursorSource, verified: "2026-10-24", generation: "The X Subscription"),
            "premium": price(30, annual: 300, source: cursorSource, verified: "2026-10-24", generation: "The X Subscription"),
            "super": price(100, annual: 1_000, source: cursorSource, verified: "2026-10-24", generation: "The X Subscription"),
            "teamsstandard": price(40, annual: 384, seat: true, source: cursorSource),
            "teamspremium": price(120, annual: 1_152, seat: true, source: cursorSource)
        ],
        .antigravity: [
            "free": price(0, source: "https://www.antigravity.google/pricing"),
            "individual": price(0, source: "https://www.antigravity.google/pricing"),
            "plus": price(4.99, source: googleSource),
            "pro": price(19.99, annual: 199.99, source: googleSource),
            "ultra5x": price(99.99, source: googleSource),
            "ultra20x": price(199.99, source: googleSource)
        ]
    ]

    static func listedPrice(_ provider: Provider, plan: String?) -> Price? {
        guard let raw = basePlan(plan)?.lowercased() else { return nil }
        let key = raw.replacingOccurrences(of: "google ai ", with: "")
            .filter { !$0.isWhitespace && $0 != "_" && $0 != "-" && $0 != "$" }
        return prices[provider]?[key]
    }

    private static func subscriptionDollars(_ value: Double) -> String {
        value.rounded() == value ? String(format: "$%.0f", value) : String(format: "$%.2f", value)
    }

    static func help(_ provider: Provider?, plan: String?) -> String {
        guard let provider, let listed = listedPrice(provider, plan: plan), let monthly = listed.monthlyUSD else {
            return "List price unavailable for this reported tier. Multiple tiers or a custom contract may use this name."
        }
        let unit = listed.perSeat ? " per seat" : ""
        var lines = ["\(subscriptionDollars(monthly))/month\(unit) with monthly billing."]
        if let annual = listed.annualUSD {
            lines.append("\(subscriptionDollars(annual))/year\(unit) with annual billing (\(subscriptionDollars(annual / 12))/month equivalent).")
        }
        if let ambiguity = listed.annualAmbiguity { lines.append(ambiguity) }
        if let generation = listed.generation { lines.append(generation + " plan generation.") }
        lines.append("US USD list price · verified \(listed.verifiedAt). Billing frequency, tax and promotions are not reported.")
        lines.append(listed.source)
        return lines.joined(separator: "\n")
    }

    /// Monthly billing only; an annual-only, negotiated or unidentified tier stays unknown.
    static func monthlyUSD(_ provider: Provider, plan: String?) -> Double? {
        listedPrice(provider, plan: plan)?.monthlyUSD
    }
}

/// API-equivalent value of the usage in a range, per provider, versus plan prices.
struct PlanValue: Equatable {
    var pricingBasis: ModelPriceBasis = .currentPublished
    var equivalentBases: Set<String> = []
    var pricingVerificationDates: Set<String> = []
    var pricingContexts: Set<String> = []
    var includesCursorProduct: Bool { equivalentBases.contains("cursor_additional_usage_equivalent") }
    var pricingBasisText: String { pricingBasis.label + " at Standard/global rates · not your bill or historical charges" }
    var byProvider: [Provider: Double] = [:]
    var byProviderMax: [Provider: Double] = [:]
    var pricedTokens: Int64 = 0
    var rangeTokens: Int64 = 0
    var unpricedTokens: Int64 = 0
    var unpricedModels: [String] = []
    /// Plan list price prorated to the range, for providers with a known plan.
    var planCost: [Provider: Double] = [:]

    var total: Double { byProvider.values.reduce(0, +) }
    var totalMax: Double { byProviderMax.values.reduce(0, +) }
    var label: String {
        let name = includesCursorProduct ? "Published value" : "API value"
        return name + (unpricedTokens > 0 ? " (partial)" : " (est.)")
    }
    var valueText: String { "≈" + dollarsRangeText(total, totalMax) }
    private var comparableProviders: [Provider] {
        planCost.keys.filter { (planCost[$0] ?? 0) > 0 && (byProvider[$0] ?? 0) > 0 }
    }
    var comparablePlanCost: Double { comparableProviders.reduce(0) { $0 + (planCost[$1] ?? 0) } }
    /// API value per dollar of plan, over providers where both are known.
    var multiple: Double? {
        let value = comparableProviders.reduce(0) { $0 + (byProvider[$1] ?? 0) }
        return comparablePlanCost > 0 && value > 0 ? value / comparablePlanCost : nil
    }
    var multipleMax: Double? {
        let value = comparableProviders.reduce(0) { $0 + (byProviderMax[$1] ?? 0) }
        return comparablePlanCost > 0 && value > 0 ? value / comparablePlanCost : nil
    }
    var multipleText: String? {
        guard let low = multiple, let high = multipleMax else { return nil }
        return high > low ? String(format: "≈%.1f–%.1f× list price", low, high)
            : String(format: "≈%.1f× list price", low)
    }
}

func dollarsRangeText(_ minimum: Double, _ maximum: Double) -> String {
    maximum - minimum >= 0.005 ? "\(dollarsText(minimum))–\(dollarsText(maximum))" : dollarsText(minimum)
}

func dollarsText(_ value: Double) -> String {
    value >= 10_000 ? String(format: "$%.1fK", value / 1_000) : (value >= 100 ? String(format: "$%.0f", value) : String(format: "$%.2f", value))
}
