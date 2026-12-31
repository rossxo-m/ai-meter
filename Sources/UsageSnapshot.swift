import Foundation

/// Marks a plan label the user set in overrides.json rather than one the provider reported.
let manualPlanSuffix = " (set manually)"

/// The plan as the provider names it, without the manual-correction marker, for pricing and identity keys.
func basePlan(_ plan: String?) -> String? {
    guard let plan, plan.hasSuffix(manualPlanSuffix) else { return plan }
    return String(plan.dropLast(manualPlanSuffix.count))
}

struct RateLimitWindow: Codable, Equatable {
    let usedPercent: Double?
    let windowDurationMins: Int?
    let resetsAt: Double?
    /// A provider's own name for the period, such as a billing cycle. Never decoded.
    var periodName: String? = nil

    init(usedPercent: Double?, windowDurationMins: Int?, resetsAt: Double?, periodName: String? = nil) {
        // A negative percentage is malformed, so it is unknown rather than 0% used.
        self.usedPercent = usedPercent.flatMap { $0.isFinite && $0 >= 0 ? min(100, $0) : nil }
        self.windowDurationMins = windowDurationMins
        self.resetsAt = resetsAt.flatMap { $0.isFinite ? $0 : nil }
        self.periodName = periodName
    }

    private enum CodingKeys: String, CodingKey { case usedPercent, windowDurationMins, resetsAt }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(usedPercent: try values.decodeIfPresent(Double.self, forKey: .usedPercent),
                  windowDurationMins: try values.decodeIfPresent(Int.self, forKey: .windowDurationMins),
                  resetsAt: try values.decodeIfPresent(Double.self, forKey: .resetsAt))
    }

    var label: String {
        if let periodName { return periodName }
        guard let minutes = windowDurationMins, minutes > 0 else { return "Unspecified period" }
        if minutes == 300 { return "5 hours" }
        if minutes == 10080 { return "Week" }
        if minutes % 1440 == 0 { return "\(minutes / 1440) \(minutes == 1440 ? "day" : "days")" }
        if minutes % 60 == 0 { return "\(minutes / 60) \(minutes == 60 ? "hour" : "hours")" }
        return "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
    }
}

/// Codex usage-credit units from the provider, distinct from redeemable limit resets.
/// No currency or quota conversion is implied by the balance string.
struct CodexCredits: Codable, Equatable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String?
    /// Last-good metadata can become stale before its observation timestamp ages out.
    var stale = false

    func markingStale(_ value: Bool) -> CodexCredits {
        var copy = self
        copy.stale = stale || value
        return copy
    }

    var positiveBalance: Bool {
        balance.flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }.map { $0 > 0 } ?? false
    }
    var actionable: Bool { !stale && (unlimited || (hasCredits && positiveBalance)) }
    var label: String {
        if unlimited { return "Unlimited" }
        if let balance, let amount = Decimal(string: balance, locale: Locale(identifier: "en_US_POSIX")) {
            if amount > 0 && amount < Decimal(string: "0.01")! { return "<0.01 credits" }
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "en_US")
            formatter.numberStyle = .decimal
            formatter.maximumFractionDigits = 2
            return "\(formatter.string(from: NSDecimalNumber(decimal: amount)) ?? balance) credits"
        }
        return hasCredits ? "Available · balance unknown" : "No credits"
    }
    static func text(_ credits: CodexCredits?, stale: Bool) -> String {
        guard let credits else { return "Unavailable" }
        return credits.label + (stale || credits.stale ? " · Out of date" : "")
    }
    var snapshot: [String: Any] {
        ["hasCredits": hasCredits, "unlimited": unlimited, "balance": balance as Any, "stale": stale]
    }
    static func parse(_ value: Any?) -> CodexCredits? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(CodexCredits.self, from: data)
    }
    private enum CodingKeys: String, CodingKey { case hasCredits, unlimited, balance, stale }
}

extension CodexCredits {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hasCredits = try values.decode(Bool.self, forKey: .hasCredits)
        unlimited = try values.decode(Bool.self, forKey: .unlimited)
        let raw = try values.decodeIfPresent(String.self, forKey: .balance)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw {
            guard raw.count <= 40, raw.range(of: #"^[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil,
                  let number = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")), !number.isNaN,
                  unlimited || hasCredits || number == 0 else {
                throw DecodingError.dataCorruptedError(forKey: .balance, in: values, debugDescription: "Invalid credit balance")
            }
        }
        balance = raw
        // Legacy provider/cache metadata has no flag. An invalid supplied flag fails closed.
        stale = values.contains(.stale) ? ((try? values.decode(Bool.self, forKey: .stale)) ?? true) : false
    }
}

struct RateLimitBucket: Codable {
    let limitId: String?
    let limitName: String?
    let planType: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    var credits: CodexCredits? = nil

    fileprivate func identified(by id: String) -> RateLimitBucket {
        RateLimitBucket(limitId: id, limitName: limitName, planType: planType,
                        primary: primary, secondary: secondary, credits: credits)
    }
    private enum CodingKeys: String, CodingKey { case limitId, limitName, planType, primary, secondary, credits }
}

extension RateLimitBucket {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        limitId = try values.decodeIfPresent(String.self, forKey: .limitId)
        limitName = try values.decodeIfPresent(String.self, forKey: .limitName)
        planType = try values.decodeIfPresent(String.self, forKey: .planType)
        primary = try values.decodeIfPresent(RateLimitWindow.self, forKey: .primary)
        secondary = try values.decodeIfPresent(RateLimitWindow.self, forKey: .secondary)
        // Optional malformed credit metadata must not invalidate quota windows.
        credits = (try? values.decodeIfPresent(CodexCredits.self, forKey: .credits)) ?? nil
    }
}

struct UsageEntry: Identifiable, Codable, Equatable {
    let id: String
    let bucketId: String
    let bucketName: String
    let window: RateLimitWindow
}

/// The provider's own bucket always leads a reading. When the provider left that limit out, an unknown
/// one takes its place, so a model or surface cap never stands in for the main limit.
func leadingWithMainLimit(_ entries: [UsageEntry], bucket: String, name: String) -> [UsageEntry] {
    guard !entries.isEmpty, !entries.contains(where: { $0.bucketId == bucket }) else { return entries }
    return [UsageEntry(id: "\(bucket)/main", bucketId: bucket, bucketName: name,
                       window: RateLimitWindow(usedPercent: nil, windowDurationMins: nil, resetsAt: nil, periodName: "Main limit"))] + entries
}

/// The highest known consumption in the first entry's bucket.
func mostConstrainedEntry(_ entries: [UsageEntry]) -> UsageEntry? {
    guard let bucketId = entries.first?.bucketId else { return nil }
    let candidates = entries.filter { $0.bucketId == bucketId }
    // Preserve primary/secondary order on ties; missing usage stays unknown.
    return candidates.reduce(nil as UsageEntry?) { best, next in
        guard let best else { return next }
        guard let nextUsage = next.window.usedPercent else { return best }
        guard let bestUsage = best.window.usedPercent else { return next }
        return nextUsage > bestUsage ? next : best
    }
}

/// The main limit: the longest known window in the first entry's bucket (the week rather than the
/// five-hour session; ties keep the earlier entry). Without durations, the most constrained.
func mainLimitEntry(_ entries: [UsageEntry]) -> UsageEntry? {
    guard let bucketId = entries.first?.bucketId else { return nil }
    let timed = entries.filter { $0.bucketId == bucketId && $0.window.usedPercent != nil && $0.window.windowDurationMins != nil }
    let longest = timed.reduce(nil as UsageEntry?) { best, next in
        guard let best else { return next }
        return (next.window.windowDurationMins ?? 0) > (best.window.windowDurationMins ?? 0) ? next : best
    }
    return longest ?? mostConstrainedEntry(entries)
}

/// Separate model allowances: report the largest known allowance, never add their percentages.
/// Prefer Flash on equal headroom, then the newest reported Gemini Flash version.
/// Other ties retain provider order. Every selection keeps its own reported identity and quota.
func mostAvailableModelEntry(_ entries: [UsageEntry]) -> UsageEntry? {
    guard let bucket = entries.first?.bucketId else { return nil }
    return entries.filter { $0.bucketId == bucket }.reduce(nil as UsageEntry?) { best, next in
        guard let best else { return next }
        guard let nextUsed = next.window.usedPercent, nextUsed.isFinite, (0...100).contains(nextUsed) else { return best }
        guard let bestUsed = best.window.usedPercent, bestUsed.isFinite, (0...100).contains(bestUsed) else { return next }
        if nextUsed != bestUsed { return nextUsed < bestUsed ? next : best }
        let nextFlash = next.window.label.localizedCaseInsensitiveContains("flash")
        let bestFlash = best.window.label.localizedCaseInsensitiveContains("flash")
        if nextFlash && bestFlash && newerGeminiFlash(next.window.label, than: best.window.label) { return next }
        return nextFlash && !bestFlash ? next : best
    }
}

private func newerGeminiFlash(_ candidate: String, than current: String) -> Bool {
    func version(_ label: String) -> String? {
        // Ignore a trailing qualifier only for version ranking. Full labels remain separate
        // identities for quotas, caches and cadence, without assuming a shared allowance.
        let rankedLabel = label.hasSuffix(")") ? label.range(of: " (", options: .backwards).map {
            String(label[..<$0.lowerBound])
        } ?? label : label
        let words = rankedLabel.split(whereSeparator: { $0.isWhitespace })
        guard words.count == 3, words[0].lowercased() == "gemini", words[2].lowercased() == "flash" else { return nil }
        let parts = words[1].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        return String(words[1])
    }
    guard let next = version(candidate), let best = version(current) else { return false }
    return next.compare(best, options: .numeric) == .orderedDescending
}

/// The signed-in ChatGPT account that Codex CLI reports alongside the limits.
struct CodexAccount: Decodable, Equatable {
    let email: String?
    let planType: String?
}

struct UsageSnapshot {
    let buckets: [RateLimitBucket]
    /// Backend workspace identity, distinct from the email attached by account/read.
    let accountID: String?
    let availableResetCount: Int?
    let account: CodexAccount?
    let codexCredits: CodexCredits?

    init(data: Data) throws {
        let response = try JSONDecoder().decode(Response.self, from: data)
        accountID = response.payload.accountID
        availableResetCount = response.payload.availableResetCount
        account = response.payload.account
        // The map is authoritative; never borrow another limit bucket's credits.
        codexCredits = response.payload.map.map { $0["codex"]?.credits } ?? response.payload.legacy?.credits
        if let map = response.payload.map {
            buckets = map.keys.sorted {
                if $0 == "codex" { return $1 != "codex" }
                if $1 == "codex" { return false }
                return $0 < $1
            }.map { map[$0]!.identified(by: $0) }
        } else if let legacy = response.payload.legacy {
            buckets = [legacy.identified(by: legacy.limitId ?? "codex")]
        } else {
            buckets = []
        }
    }

    var windows: [UsageEntry] {
        let reported = buckets.flatMap { bucket -> [UsageEntry] in
            let id = bucket.limitId ?? "codex"
            let name = bucket.limitName?.isEmpty == false ? bucket.limitName! : (id == "codex" ? "Codex" : id)
            return [("primary", bucket.primary), ("secondary", bucket.secondary)].compactMap { slot, window in
                window.map { UsageEntry(id: "\(id)/\(slot)", bucketId: id, bucketName: name, window: $0) }
            }
        }
        return leadingWithMainLimit(reported, bucket: "codex", name: "Codex")
    }

    var preferredEntry: UsageEntry? { mainLimitEntry(windows) }

    private struct Response: Decodable {
        let payload: Payload
        private enum CodingKeys: String, CodingKey { case result }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            payload = container.contains(.result)
                ? try container.decode(Payload.self, forKey: .result)
                : try Payload(from: decoder)
        }
    }

    private struct Payload: Decodable {
        let accountID: String?
        let map: [String: RateLimitBucket]?
        let legacy: RateLimitBucket?
        let availableResetCount: Int?
        let account: CodexAccount?
        private struct ResetCredits: Decodable { let availableCount: Int }
        private enum CodingKeys: String, CodingKey { case accountId, rateLimitsByLimitId, rateLimits, rateLimitResetCredits, meterAccount }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            accountID = (try? container.decodeIfPresent(String.self, forKey: .accountId))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard container.contains(.rateLimitsByLimitId) || container.contains(.rateLimits) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                    debugDescription: "The response does not contain usage limits."))
            }
            map = try container.decodeIfPresent([String: RateLimitBucket].self, forKey: .rateLimitsByLimitId)
            // The map, including an empty map, is authoritative when supplied.
            legacy = map == nil ? try container.decodeIfPresent(RateLimitBucket.self, forKey: .rateLimits) : nil
            // Optional reset metadata must never invalidate otherwise usable quota data.
            // Detail rows can be capped; only the server's count is authoritative.
            let resets = try? container.decode(ResetCredits.self, forKey: .rateLimitResetCredits)
            availableResetCount = resets.flatMap { $0.availableCount >= 0 ? $0.availableCount : nil }
            account = (try? container.decodeIfPresent(CodexAccount.self, forKey: .meterAccount)) ?? nil
        }
    }
}
