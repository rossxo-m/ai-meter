import Foundation

/// Reset announcements for Claude and Codex from claude-resets.com, which curates posts by
/// @ClaudeDevs, Claude Code team members and @thsottiaux. Recent resets become news; banked
/// resets stay actionable for 30 days because they can be applied later from settings.
@MainActor
final class PromoFeed: ObservableObject {
    static let endpoint = URL(string: "https://claude-resets.com/api/resets")!
    @Published private(set) var items: [Promotion] = []
    @Published private(set) var unavailable = false
    /// Resets announced for everyone, newest first. Saved, so a relaunch without a connection keeps them.
    @Published private(set) var universalResets: [UniversalReset] = [] {
        didSet { if universalResets != oldValue { onUniversalResets?(universalResets) } }
    }
    var onUniversalResets: (([UniversalReset]) -> Void)?
    /// Often enough that a universal reset reaches the meters within minutes.
    static let interval: TimeInterval = 600
    private static let cacheKey = "universalResets"
    private var lastAttempt: Date?
    private let fetch: () async throws -> Data
    private let cache: UserDefaults?

    init(fetch: (() async throws -> Data)? = nil, cache: UserDefaults? = nil, now: Date = Date()) {
        self.fetch = fetch ?? {
            let (data, status) = try await ProviderHTTP.get(PromoFeed.endpoint, headers: ["Accept": "application/json"], service: "claude-resets.com")
            guard status == 200 else { throw ProviderError.requestFailed("claude-resets.com") }
            return data
        }
        self.cache = cache
        universalResets = ((cache?.array(forKey: Self.cacheKey) as? [[String: Any]]) ?? []).compactMap(UniversalReset.init(stored:))
            .filter { now.timeIntervalSince($0.date) <= UniversalReset.horizon }
    }

    #if METER_TESTS
    func replaceItemsForTests(_ items: [Promotion]) { self.items = items }
    #endif

    func refresh(force: Bool = false) {
        guard force || lastAttempt.map({ Date().timeIntervalSince($0) >= Self.interval }) ?? true else { return }
        lastAttempt = Date()
        Task { await load() }
    }

    func load(now: Date = Date()) async {
        do {
            let data = try await fetch()
            items = try Self.parse(data, now: now)
            universalResets = UniversalReset.parse(data, now: now)
            cache?.set(universalResets.map(\.stored), forKey: Self.cacheKey)
            unavailable = false
        } catch {
            // Offline, saved resets still count until they age out.
            universalResets = universalResets.filter { now.timeIntervalSince($0.date) <= UniversalReset.horizon }
            unavailable = true
        }
    }

    nonisolated static func parse(_ data: Data, now: Date) throws -> [Promotion] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let providers = root["providers"] as? [String: Any] else {
            throw ProviderError.invalidResponse("claude-resets.com")
        }
        var items: [Promotion] = []
        for (key, provider) in [("claude", Provider.claude), ("codex", Provider.codex)] {
            let feed = providers[key] as? [String: Any]
            let account = feed?["account"] as? String
            for event in feed?["events"] as? [[String: Any]] ?? [] {
                guard let id = event["id"] as? String, let time = parseTimestamp(event["date"]) else { continue }
                let age = now.timeIntervalSince1970 - time
                let banked = (event["resetType"] as? String) == "banked"
                guard age >= 0, age <= (banked ? 30 : 14) * 86_400 else { continue }
                let scope = (event["scope"] as? String).flatMap { $0 == "all" ? nil : $0 }
                let handle = (event["account"] as? String) ?? account
                var note = (event["note"] as? String ?? "").replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if note.count > 140 { note = String(note.prefix(137)) + "…" }
                items.append(Promotion(
                    id: "\(key)/feed/\(id)", provider: provider, kind: banked ? .reset : .announcement,
                    title: (banked ? "Banked reset" : "Limits reset") + (scope.map { " · \($0)" } ?? ""),
                    value: note.isEmpty ? (handle.map { "Posted by @\($0)" } ?? "Announced") : note,
                    date: Date(timeIntervalSince1970: time), url: UniversalReset.httpsURL(event["url"] as? String),
                    // A public post never establishes credit eligibility for this account.
                    actionable: false))
            }
        }
        return items.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }
}

/// Hypothetical runway if the elapsed-window average continues until reset.
/// Its state is descriptive arithmetic; routing and predictive alerts require other evidence.
struct Runway: Equatable {
    enum State: String { case ok, tight, exhausted }
    let remainingPercent: Double
    let hoursToReset: Double
    /// nil until enough of the window has passed to estimate a pace.
    let hoursToEmpty: Double?
    /// Consumption relative to an even pace so far; above 1 is ahead of pace.
    let paceRatio: Double?
    let state: State

    init?(window: RateLimitWindow, now: Date) {
        guard let budget = ComputeBudget(window: window, now: now) else { return nil }
        remainingPercent = budget.remainingPercent
        hoursToReset = budget.remainingSeconds / 3_600
        hoursToEmpty = budget.projectedExhaustion.map { max(0, $0.timeIntervalSince(now) / 3_600) }
        paceRatio = budget.elapsedFraction.flatMap { fraction in
            fraction > 0.02 ? (100 - budget.remainingPercent) / (fraction * 100) : nil
        }
        if budget.remainingPercent <= 0 { state = .exhausted }
        else if let empty = hoursToEmpty, empty < hoursToReset { state = .tight }
        else { state = .ok }
    }

    var summary: String {
        switch state {
        case .exhausted: return "Used up · resets in \(Runway.hours(hoursToReset))"
        case .tight: return "Avg pace: empties in \(Runway.hours(hoursToEmpty ?? 0)) · resets in \(Runway.hours(hoursToReset))"
        case .ok: return hoursToEmpty == nil ? "Resets in \(Runway.hours(hoursToReset))" : "Avg pace: lasts to reset"
        }
    }

    /// For a line that already shows the reset time.
    var shortSummary: String {
        switch state {
        case .exhausted: return "Used up"
        case .tight: return "Avg pace: empties in \(Runway.hours(hoursToEmpty ?? 0))"
        case .ok: return hoursToEmpty == nil ? "Average pace unavailable" : "Avg pace: lasts to reset"
        }
    }

    static func hours(_ value: Double) -> String {
        if value >= 48 { return "\(Int(value / 24)) d" }
        if value >= 1 { return "\(Int(value)) h" + (value < 10 && value.truncatingRemainder(dividingBy: 1) >= 0.25 ? " \(Int(value.truncatingRemainder(dividingBy: 1) * 60)) min" : "") }
        return "\(max(1, Int(value * 60))) min"
    }
}
