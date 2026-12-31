import Foundation

/// Per-model capability scores (0–100) by kind of work, with benchmark sources.
/// Bundled ratings with optional local overrides; effective metadata is shared in the snapshot.
struct ModelCapabilities: Codable {
    struct Model: Codable {
        let id: String
        let provider: String
        let display: String
        var aliases: [String]?
        let scores: [String: Double]
        var notes: String?
        var confidence: String?
        /// false for accounting-only ids (e.g. Codex's internal auto-reviewer).
        var routable: Bool?
        var benchmarks: [String: Benchmark]?
        var pricing: Pricing? = nil
        var displayWithProvider: String {
            let suffix = "(\(Provider(rawValue: provider)?.name ?? provider))"
            return display.localizedCaseInsensitiveContains(suffix) ? display : "\(display) \(suffix)"
        }
    }
    struct Benchmark: Codable, Equatable {
        let value: Double?
        let source: String?
        var verified_at: String? = nil
        var recheck: String? = nil
        var context: String? = nil
    }
    struct Pricing: Codable {
        var basis: String? = nil
        var source: String? = nil
        var verified_at: String? = nil
        var context: String? = nil
        var effective_from: String? = nil
        /// Exclusive civil-day boundary, only when the provider explicitly publishes it.
        var effective_to: String? = nil
        /// A minimum promotional guarantee, not an expiry.
        var guaranteed_through: String? = nil
        var unavailable_reason: String? = nil
        var periods: [PricePeriod]? = nil
    }
    struct PricePeriod: Codable {
        let effective_from: String
        var effective_to: String? = nil
        let rates: [String: Double]
        var source: String? = nil
        var verified_at: String? = nil
        var context: String? = nil
    }
    struct PricingVerification: Codable {
        var verified_at: String? = nil
        var sources: [String]? = nil
        var context: String? = nil
    }
    let version: Int
    let as_of: String
    let work_types: [String]
    let models: [Model]
    var pricing_verification: PricingVerification? = nil
    var source = "bundled"
    var bundledAsOf = ""
    var warning: String? = nil

    // Runtime provenance is not supplied by, or written back into, a custom catalog.
    private enum CodingKeys: String, CodingKey { case version, as_of, work_types, models, pricing_verification }

    var unrankedModels: [Model] { models.filter { $0.confidence == "unranked" } }
    var catalogMetadata: [String: Any] {
        ["source": source, "as_of": as_of, "bundled_as_of": bundledAsOf,
         "warning": warning.map { $0 as Any } ?? NSNull(),
         "pricing_verified_at": pricing_verification?.verified_at.map { $0 as Any } ?? NSNull(),
         "pricing_context": pricing_verification?.context.map { $0 as Any } ?? NSNull(),
         "pricing_sources": pricing_verification?.sources ?? [],
         "unranked_models": unrankedModels.map { ["id": $0.id, "provider": $0.provider, "display": $0.display] }]
    }

    static var installedURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ai-meter/model-capabilities.json")
    }

    static func load(previous: ModelCapabilities? = nil) -> ModelCapabilities? {
        guard let url = Bundle.main.url(forResource: "model-capabilities", withExtension: "json"),
              let bundled = try? Data(contentsOf: url) else { return previous }
        let seeds = ["2026-09-26", "2026-09-28", "2026-10-04", "2026-10-18", "2026-10-24", "2026-11-04"].compactMap { date -> Data? in
            guard let url = Bundle.main.url(forResource: "catalog-seed-\(date)", withExtension: "json") else { return nil }
            return try? Data(contentsOf: url)
        }
        return load(directory: installedURL.deletingLastPathComponent(), bundled: bundled, seeds: seeds, previous: previous)
    }

    static func validated(_ data: Data) -> ModelCapabilities? {
        guard let table = try? JSONDecoder().decode(ModelCapabilities.self, from: data), table.version == 1 else { return nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyy-MM-dd"
        format.isLenient = false
        guard let date = format.date(from: table.as_of), format.string(from: date) == table.as_of else { return nil }
        var ids = Set<String>()
        for model in table.models {
            guard !model.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ids.insert(model.id).inserted, !model.display.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  Provider(rawValue: model.provider) != nil,
                  model.scores.values.allSatisfy({ $0.isFinite && (0...100).contains($0) }),
                  model.confidence != "unranked" || model.scores.isEmpty else { return nil }
        }
        return table
    }

    /// Read-only selection. Whole-document comparison preserves even unknown custom fields.
    static func load(directory: URL, bundled data: Data, seeds: [Data], previous: ModelCapabilities? = nil) -> ModelCapabilities? {
        guard var bundled = validated(data) else { return previous }
        bundled.bundledAsOf = bundled.as_of
        func canonical(_ data: Data) -> Data? {
            guard let raw = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
        }
        let known = (seeds + [data]).compactMap(canonical)
        func invalid() -> ModelCapabilities {
            var table = previous ?? bundled
            table.bundledAsOf = bundled.as_of
            table.warning = previous == nil
                ? "Custom ratings could not be loaded. Using included ratings."
                : "Custom ratings could not be loaded. Keeping the last valid ratings."
            return table
        }
        for (filename, source) in [("model-capabilities.override.json", "override"), ("model-capabilities.json", "legacy_override")] {
            let bytes: Data
            do { bytes = try Data(contentsOf: directory.appendingPathComponent(filename)) }
            catch let error as NSError {
                if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { continue }
                return invalid()
            }
            guard var table = validated(bytes) else { return invalid() }
            if source == "legacy_override", let document = canonical(bytes), known.contains(document) { return bundled }
            table.source = source
            table.bundledAsOf = bundled.as_of
            if table.as_of < bundled.as_of {
                table.warning = "Custom ratings are dated \(table.as_of); included ratings are dated \(bundled.as_of)."
            }
            return table
        }
        return bundled
    }
}

enum WorkType: String, CaseIterable, Identifiable {
    case coding, agentic, reasoning, frontend_ui, writing, research
    var id: String { rawValue }
    var title: String {
        switch self {
        case .coding: return "Coding"
        case .agentic: return "Agentic"
        case .reasoning: return "Reasoning"
        case .frontend_ui: return "Frontend"
        case .writing: return "Writing"
        case .research: return "Research"
        }
    }
}

/// Where a model can run now: a provider account and how much of its limit is left.
struct Seat: Equatable {
    let provider: Provider
    /// Email when the provider identifies the login.
    let account: String?
    /// Remaining share of the tightest limit that applies to this model (0–100).
    private(set) var remaining: Double
    private(set) var state: Runway.State
    /// The account is the one signed in now; switching accounts costs a login.
    let live: Bool
    /// Past its plan but still served (Cursor bonus).
    var bonus = false
    /// Distinguishes Claude workspaces that use the same email address.
    var workspace: String? = nil
    /// Unknown binding caps are excluded from routing rather than treated as full.
    var quotaKnown = true
    struct ModelCap: Equatable {
        let name: String
        let remaining: Double?
        /// Exact reported quota identity, when the cap came from a usage entry.
        var id: String? = nil
    }
    /// Caps from this account's own report, also retained for cached accounts.
    var modelCaps: [ModelCap] = []
    /// Built from the last successful read because the latest read failed or is old.
    var stale = false
    var claudeAccountUuid: String? = nil
    var claudeOrganizationUuid: String? = nil
    var ownerLabel: String? = nil

    var claudeOwnerKey: String? { ClaudeQuotaOwner.ownerKey(account: claudeAccountUuid, organization: claudeOrganizationUuid) }
}

struct Recommendation: Equatable {
    let model: String
    let display: String
    let seat: Seat
    let score: Double
    let fit: Double
    let reason: String
    var confidence = "unknown"

    /// A stale seat's headroom is what the last good read showed, not what is left now.
    var headroomText: String { "\(Int(seat.remaining.rounded()))% \(seat.stale ? "last known" : "left")" }
    /// The first pick is highlighted only while its reading is current.
    func highlighted(at index: Int) -> Bool { index == 0 && !seat.stale }

    var snapshot: [String: Any] {
        var result: [String: Any] = ["provider": seat.provider.rawValue, "account": seat.account as Any, "model": model,
            "display": display, "score": Int(score.rounded()), "fit": Int(fit.rounded()),
            "headroom_pct": Int(seat.remaining.rounded()), "live": seat.live, "stale": seat.stale,
            "reason": reason, "confidence": confidence]
        if seat.claudeOwnerKey != nil {
            result["account_uuid"] = seat.claudeAccountUuid
            result["organization_uuid"] = seat.claudeOrganizationUuid
        }
        return result
    }
}

enum Router {
    /// How usable a seat is (0–1): none when exhausted; a seat that lasts to its reset keeps most of
    /// its weight; one that will run out first is penalised; switching logins costs a little;
    /// last-known (stale) windows cost a little more; bonus usage counts as half.
    static func availability(_ seat: Seat) -> Double {
        guard seat.quotaKnown, seat.remaining.isFinite else { return 0 }
        let left = min(1, max(0, seat.remaining / 100))
        var value: Double
        switch seat.state {
        case .exhausted: value = seat.bonus ? 0.5 : 0
        case .tight: value = 0.45 + 0.3 * left
        case .ok: value = 0.6 + 0.4 * left
        }
        if !seat.live { value *= 0.9 }
        if seat.stale { value *= 0.85 }
        return value
    }

    static func worse(_ a: Runway.State, _ b: Runway.State) -> Runway.State {
        let order: [Runway.State] = [.ok, .tight, .exhausted]
        return order[max(order.firstIndex(of: a)!, order.firstIndex(of: b)!)]
    }

    /// Quality counts quadratically so a clearly stronger model is not displaced by a weaker one
    /// merely because the weaker one's account is fuller.
    static func fit(score: Double, availability: Double) -> Double {
        100 * pow(max(0, score) / 100, 2) * availability
    }

    /// Ranks every (seat, model) pair for a kind of work, best first.
    static func recommend(_ work: WorkType, table: ModelCapabilities, seats: [Provider: [Seat]],
                          modelLimits: [String: Seat] = [:], limit: Int = 3) -> [Recommendation] {
        var results: [Recommendation] = []
        let ownerLabels = ClaudeQuotaOwner.displayLabels((seats[.claude] ?? []).map {
            UsageReport(entries: [], calibrationOrganizationID: $0.claudeOrganizationUuid, workspace: $0.workspace,
                        account: $0.account, accountUuid: $0.claudeAccountUuid)
        })
        for model in table.models {
            guard model.routable != false, model.confidence != "unranked", let provider = Provider(rawValue: model.provider),
                  let score = model.scores[work.rawValue] else { continue }
            // A model-specific cap (e.g. Claude's weekly cap for one model) applies on top of the
            // account's own limits; Antigravity has only per-model quotas, so there it replaces them.
            let candidates = (seats[provider] ?? []).compactMap { seat -> Seat? in
                if provider == .antigravity { return antigravitySeat(model, seat: seat, scoped: modelLimits[model.id]) }
                var candidate = seat
                candidate.ownerLabel = seat.claudeOwnerKey.flatMap { ownerLabels[$0] }
                let caps = seat.modelCaps.filter { matches(model, name: $0.name) }
                for cap in caps {
                    guard let remaining = cap.remaining, remaining.isFinite, (0...100).contains(remaining) else { return nil }
                    candidate.remainingForModel(remaining, replace: false)
                }
                if let scoped = modelLimits[model.id], seat.live {
                    guard scoped.quotaKnown else { return nil }
                    candidate.remainingForModel(scoped.remaining, replace: false)
                    candidate.stateForModel(scoped.state)
                }
                return candidate
            }
            for seat in candidates {
                let fit = Self.fit(score: score, availability: availability(seat))
                guard fit > 0 else { continue }
                let where_ = seat.account.map { " on \($0)" } ?? ""
                let workspace = seat.workspace.map { " (\($0))" } ?? ""
                let left = seat.bonus && seat.state == .exhausted ? "bonus usage" : "\(Int(seat.remaining.rounded()))% left"
                let organization = seat.ownerLabel.map { " · " + $0 } ?? ""
                let reason = "\(Int(score.rounded())) \(work.title.lowercased())\(where_)\(workspace)\(organization) · \(left)"
                    + (seat.state == .tight ? " · runs out before reset" : "") + (seat.live ? "" : " · switch login")
                    + (seat.stale ? " · stale" : "")
                let confidence = ["high", "medium", "low"].contains(model.confidence ?? "") ? model.confidence! : "unknown"
                let display = provider == .antigravity ? seat.modelCaps.first?.name ?? model.display : model.display
                results.append(Recommendation(model: model.id, display: display, seat: seat, score: score, fit: fit, reason: reason, confidence: confidence))
            }
        }
        return Array(results.sorted { $0.fit > $1.fit }.prefix(limit))
    }

    /// A catalog rank can cover High/Low variants, but their allowances remain separate.
    /// Choose one known reported variant rather than treating all variants as binding caps.
    private static func antigravitySeat(_ model: ModelCapabilities.Model, seat: Seat, scoped: Seat?) -> Seat? {
        guard seat.live else { return nil }
        let reported = seat.modelCaps.filter { matches(model, name: $0.name) }
        let candidates = reported.isEmpty && scoped?.quotaKnown == true
            ? scoped?.modelCaps.filter { matches(model, name: $0.name) } ?? [] : reported
        let fallback = reported.isEmpty && candidates.isEmpty && scoped?.quotaKnown == true
            ? scoped.map { Seat.ModelCap(name: model.display, remaining: $0.remaining) } : nil
        guard let chosen = bestAntigravityCap(candidates + (fallback.map { [$0] } ?? [])), let left = chosen.remaining else { return nil }
        return Seat(provider: .antigravity, account: seat.account, remaining: left,
                    state: left <= 0 ? .exhausted : .ok, live: true, workspace: seat.workspace,
                    quotaKnown: true, modelCaps: [chosen], stale: seat.stale)
    }

    private static func bestAntigravityCap(_ caps: [Seat.ModelCap]) -> Seat.ModelCap? {
        caps.filter { $0.remaining.map { $0.isFinite && (0...100).contains($0) } == true }
            .max { ($0.remaining!, $0.name) < ($1.remaining!, $1.name) }
    }

    /// Pure seat construction: display-pinned windows never enter this calculation.
    /// Elapsed-window pace cannot establish a future shortage, so only actual exhaustion
    /// changes availability here. A missing main cap makes the account unmeasured.
    /// A `stale` report (latest read failed or is old) still yields a seat, marked stale, only when it
    /// names its account and each window it uses has a reset time still ahead; a passed or unknown
    /// reset means the quota may have refilled, so that window is unknown.
    static func liveSeat(_ provider: Provider, report: UsageReport, now: Date,
                         fresh: Bool = true, live: Bool = true, stale: Bool = false) -> Seat? {
        guard fresh, !report.quotaUnconfirmed, !report.awaitsAnnouncedReset, !report.entries.isEmpty,
              (report.quotaSource == nil || report.observedAt.map({ (0...600).contains(now.timeIntervalSince($0)) }) == true) else { return nil }
        let stale = stale || report.sourceUnavailable
        // Retention adds an email but cannot establish usable local quota after a failed/old read.
        guard provider != .antigravity || !stale else { return nil }
        guard !stale || report.account?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return nil }
        let usable = { (window: RateLimitWindow) -> Double? in stale && window.resetsAt == nil ? nil : remaining(window, now: now) }
        let main = report.entries.filter { $0.bucketId == report.entries.first?.bucketId }
        let known = main.compactMap { usable($0.window) }
        guard provider == .antigravity || known.count == main.count else { return nil }
        let left = provider == .antigravity ? 100 : known.min() ?? 0
        let caps = report.entries.filter { provider == .antigravity || $0.bucketId != main.first?.bucketId }
            .map { Seat.ModelCap(name: provider == .antigravity ? $0.window.label : $0.bucketName,
                                 remaining: usable($0.window), id: provider == .antigravity ? $0.id : nil) }
        return Seat(provider: provider, account: report.account, remaining: left,
                    state: left <= 0 ? .exhausted : .ok, live: live,
                    bonus: report.promotions.contains { $0.kind == .bonus }, workspace: report.workspace,
                    modelCaps: caps, stale: stale,
                    claudeAccountUuid: provider == .claude && report.claudeOwnerKey != nil ? report.accountUuid : nil,
                    claudeOrganizationUuid: provider == .claude && report.claudeOwnerKey != nil ? report.calibrationOrganizationID : nil)
    }

    private static func remaining(_ window: RateLimitWindow, now: Date) -> Double? {
        guard let used = window.usedPercent, used.isFinite, (0...100).contains(used),
              window.resetsAt.map({ $0.isFinite && $0 > now.timeIntervalSince1970 }) ?? true else { return nil }
        return 100 - used
    }

    private static func matches(_ model: ModelCapabilities.Model, name: String) -> Bool {
        let name = name.lowercased()
        if model.provider == Provider.antigravity.rawValue {
            let suffix = [" (high)", " (low)"].first { name.hasSuffix($0) }
            let rankedName = suffix.map { String(name.dropLast($0.count)) } ?? name
            let names = [name, rankedName]
            return names.contains(model.id.lowercased()) || names.contains(model.display.lowercased()) ||
                (model.aliases ?? []).contains { names.contains($0.lowercased()) }
        }
        return model.display.lowercased().hasPrefix(name) ||
            (model.aliases ?? []).contains { $0.lowercased().hasPrefix(name) }
    }

    /// Compatibility adapter for callers that have not yet attached caps to each seat.
    /// Every matching cap is binding, including unknown and reset-pending caps.
    static func modelLimits(table: ModelCapabilities, reports: [Provider: UsageReport], now: Date) -> [String: Seat] {
        var limits: [String: Seat] = [:]
        for (provider, report) in reports {
            if provider == .antigravity {
                for model in table.models where model.provider == provider.rawValue {
                    let caps = report.entries.filter { matches(model, name: $0.window.label) }.map {
                        Seat.ModelCap(name: $0.window.label, remaining: remaining($0.window, now: now), id: $0.id)
                    }
                    guard let chosen = bestAntigravityCap(caps), let left = chosen.remaining else { continue }
                    limits[model.id] = Seat(provider: provider, account: report.account, remaining: left,
                        state: left <= 0 ? .exhausted : .ok, live: true, workspace: report.workspace, modelCaps: [chosen])
                }
                continue
            }
            let main = report.entries.first?.bucketId
            for entry in report.entries where entry.bucketId != main {
                let name = entry.bucketName
                for model in table.models where model.provider == provider.rawValue && matches(model, name: name) {
                    let left = remaining(entry.window, now: now)
                    let existing = limits[model.id]
                    let combined = min(existing?.remaining ?? 100, left ?? 0)
                    limits[model.id] = Seat(provider: provider, account: report.account, remaining: combined,
                        state: combined <= 0 ? .exhausted : .ok, live: true, workspace: report.workspace,
                        quotaKnown: left != nil && (existing?.quotaKnown ?? true))
                }
            }
        }
        return limits
    }
}

private extension Seat {
    mutating func remainingForModel(_ value: Double, replace: Bool) {
        remaining = replace ? value : min(remaining, value)
        if value <= 0 {
            state = .exhausted
            bonus = false
        }
    }
    mutating func stateForModel(_ value: Runway.State) {
        state = Router.worse(state, value)
    }
}
