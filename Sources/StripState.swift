import Foundation

/// One login's glance, shared by the menu bar strip, the top dock pill and its hover card so they
/// never disagree. Derived as the iPhone's LoginBoard and the Windows tray derive it:
/// - The Week leads: the number and the arc show its percent left, and it decides OK, Low or Nearly out.
/// - Any current main window that is used up (anything that rounds to "0% left") stops the login,
///   an exhausted 5 hours under a healthy Week included. The login is back at the latest reset among
///   those windows, promised only when every other window that could stop it is known and current.
/// - The provider's own bucket is its main limit; other buckets are separate caps. Cursor's included
///   plan running out never stops the login, and Antigravity's per-model quotas stop it only when
///   every model is used up. The display follows the selected or calibrated combined headline.
/// - An older or relayed value is never current: it is drawn gray and marked.
struct StripState {
    enum Level: Equatable { case ok, low, nearlyOut }
    /// Why a value is not current, for the mark beside or on its meter.
    enum Mark: Equatable { case none, lastKnown, relayed }

    let provider: Provider
    /// The window drawn: the Week unless another headline limit was chosen.
    let headline: UsageEntry?
    /// The headline window's label relative to the login's main limit ("Week", "Billing cycle", a model).
    let label: String?
    /// Percent left of the headline window; nil when its usage is unknown.
    let left: Double?
    /// A usable read (not failed or out of date), made here or relayed from another device.
    let fresh: Bool
    /// The other device a relayed reading came from.
    let via: String?
    /// When the reading was taken (on its own device for a relayed reading).
    let readAt: Date?
    /// The headline window's reset has passed since it was read, so its value may have refilled.
    let resetPassed: Bool
    /// The shorter window beside the headline in its bucket (the 5 hours under the Week).
    let short: UsageEntry?
    /// Current main windows that are used up and stop the login.
    let blocking: [UsageEntry]
    /// Current windows at their limit that leave the login usable: model caps, single Antigravity
    /// models and Cursor's included plan.
    let caps: [UsageEntry]
    /// When the login is back (Unix seconds), only when it can be promised.
    let backAt: Double?
    /// Antigravity models in the reading, for "1 of 3 models at limit".
    let modelCount: Int
    let refreshing: Bool
    let error: String?
    let now: Date
    let assumedResets: [String: AssumedReset]
    var assumedReset: AssumedReset? { headline.flatMap { assumedResets[$0.id] } }
    private let mainBucket: String?
    private let labels: [String: String]

    init(provider: Provider, entries: [UsageEntry], selectedID: String? = nil, readAt: Date?, stale: Bool,
         via: String? = nil, error: String? = nil, refreshing: Bool = false, now: Date, headlineOverride: UsageEntry? = nil, assumedResets: [String: AssumedReset] = [:]) {
        self.provider = provider
        self.assumedResets = assumedResets
        self.readAt = readAt
        self.via = via
        self.error = error
        self.refreshing = refreshing
        self.now = now
        let fresh = !stale
        self.fresh = fresh
        let time = now.timeIntervalSince1970
        let headline = headlineOverride ?? Self.headline(provider: provider, entries: entries, selectedID: selectedID, now: now)
        self.headline = headline
        let mainBucket = entries.first?.bucketId
        self.mainBucket = mainBucket
        let labels = Dictionary(entries.map { ($0.id, Self.label(for: $0, mainBucket: mainBucket, headline: headline)) },
                                uniquingKeysWith: { first, _ in first })
        self.labels = labels
        label = headline.map { labels[$0.id] ?? $0.window.label }
        left = headline?.window.usedPercent.map { 100 - $0 }
        resetPassed = headline?.window.resetsAt.map { $0 <= time } ?? false
        short = headline.flatMap { Self.shortWindow(entries, beside: $0) }

        func current(_ entry: UsageEntry) -> Bool {
            fresh && assumedResets[entry.id] == nil && entry.window.usedPercent != nil && (entry.window.resetsAt.map { $0 > time } ?? true)
        }
        func usedUp(_ entry: UsageEntry) -> Bool { current(entry) && Self.usedUp(entry.window) }
        func blocks(_ entry: UsageEntry) -> Bool {
            provider != .antigravity && provider != .cursor && entry.bucketId == mainBucket
        }
        let resets = { (windows: [UsageEntry]) -> [Double]? in
            let known = windows.compactMap(\.window.resetsAt)
            return known.count == windows.count && !known.isEmpty ? known : nil
        }
        let capped = entries.filter(usedUp)
        if provider == .antigravity {
            modelCount = entries.count
            if !capped.isEmpty && capped.count == entries.count {
                // Every model is used up: the login is back as soon as the first one resets.
                blocking = capped
                caps = []
                backAt = resets(capped)?.min()
            } else {
                blocking = []
                caps = capped
                backAt = nil
            }
        } else {
            modelCount = 0
            blocking = capped.filter(blocks)
            caps = capped.filter { !blocks($0) }
            let othersCurrent = entries.filter { blocks($0) && !usedUp($0) }.allSatisfy(current)
            backAt = othersCurrent ? resets(blocking)?.max() : nil
        }
    }

    @MainActor init(_ meter: ProviderMeter) {
        self.init(provider: meter.provider, entries: meter.shownReport?.entries ?? [], selectedID: meter.selectedID,
                  readAt: meter.displayUpdatedAt, stale: meter.stale, via: meter.displayReport?.sourceDevice, error: meter.error,
                  refreshing: meter.refreshing, now: meter.now, headlineOverride: meter.headlineEntry, assumedResets: meter.assumedResets)
    }

    var atLimit: Bool { !blocking.isEmpty }
    /// The headline window is one of those stopping the login.
    var headlineBlocks: Bool { blocking.contains { $0.id == headline?.id } }
    /// The value is older than its window allows: the read failed or aged out, or a reset passed since.
    var lastKnown: Bool { headline != nil && assumedReset == nil && (!fresh || resetPassed) }
    /// A usable reading made here: only these get health colors.
    var current: Bool { left != nil && fresh && via == nil && !resetPassed && assumedReset == nil }
    /// The headline window itself is used up: an empty track with a stop mark, never a closed ring.
    var exhausted: Bool { fresh && !resetPassed && (headline.map { Self.usedUp($0.window) } ?? false) }
    /// A red stop mark at 12 o'clock: the window drawn is used up, or the login is at its limit.
    var stop: Bool { atLimit || exhausted }
    var mark: Mark { assumedReset != nil ? .lastKnown : lastKnown ? .lastKnown : via != nil && headline != nil ? .relayed : .none }
    /// The arc's share of the ring: what is left, and nothing once it rounds to 0% left.
    var arcFraction: Double {
        guard let left, left >= 0.5 else { return 0 }
        return min(1, left / 100)
    }

    /// The Week's health; nil when unknown. Shared thresholds: 5% left or less is nearly out, 20% low.
    var level: Level? { Self.level(left: left) }

    static func level(left: Double?) -> Level? {
        guard let left else { return nil }
        return left <= 5 ? .nearlyOut : left <= 20 ? .low : .ok
    }

    /// The short window's health while it is current and not already stopping the login, so a nearly
    /// empty 5 hours is named even though the Week decides the login's level.
    var shortLevel: Level? {
        guard let short, fresh, assumedResets[short.id] == nil, !blocking.contains(where: { $0.id == short.id }),
              short.window.resetsAt.map({ $0 > now.timeIntervalSince1970 }) ?? true else { return nil }
        return Self.level(left: short.window.usedPercent.map { 100 - $0 })
    }

    /// The 5-hour window's pace against an even burn, while that window is current: the headline
    /// when the 5 hours was chosen, otherwise the short window beside the Week.
    var fiveHourPace: SessionPace? {
        guard fresh, provider != .antigravity,
              let entry = [headline, short].compactMap({ $0 }).first(where: { $0.window.windowDurationMins == SessionPace.minutes }),
              assumedResets[entry.id] == nil else { return nil }
        return SessionPace(window: entry.window, now: now)
    }

    /// "low" or "nearly out", for text that cannot rely on a meter's color.
    static func word(_ level: Level?) -> String? {
        switch level {
        case .low: return "low"
        case .nearlyOut: return "nearly out"
        default: return nil
        }
    }

    /// The glance number: whole percent left, nil when unknown.
    var leftText: String? { left.map { String(Int(min(100, max(0, $0)).rounded())) } }

    func label(for entry: UsageEntry) -> String { labels[entry.id] ?? entry.window.label }

    /// "5 hours: at limit · back 14:20 (in 1 h 20 min)", as the iPhone and Windows word it.
    var blockedText: String? {
        guard atLimit else { return nil }
        let names = provider == .antigravity ? "Every model" : blocking.map(label(for:)).joined(separator: " and ")
        let known = blocking.compactMap(\.window.resetsAt)
        if let backAt { return "\(names): at limit · back \(Self.clock(backAt, now: now)) (in \(remainingTime(backAt, now: now)))" }
        // A reset is named only when every blocking window has one, so a window never borrows another's.
        if known.count == blocking.count, let reset = known.max() {
            return "\(names): at limit · resets \(Self.clock(reset, now: now))"
        }
        return "\(names): at limit · back time unknown"
    }

    /// The short form for the detailed dock: "at limit · back 14:20", or "at limit" without a promise.
    var blockedShort: String? {
        guard atLimit else { return nil }
        return "at limit" + (backAt.map { " · back " + Self.clock($0, now: now) } ?? "")
    }

    /// One line per limit that is used up without stopping the login.
    var capNotes: [String] {
        if provider == .antigravity {
            return caps.isEmpty ? [] : ["\(caps.count) of \(modelCount) models at limit"]
        }
        return caps.map { entry in
            let when = entry.window.resetsAt.map { " · resets " + Self.clock($0, now: now) } ?? ""
            return provider == .cursor && entry.bucketId == mainBucket
                ? "\(label(for: entry)): included usage used\(when) · bonus or on-demand usage may continue"
                : "\(label(for: entry)): at limit\(when) · other limits still apply"
        }
    }

    /// "Last known · read 2 h ago", for a value that is not current.
    var lastKnownText: String? {
        guard lastKnown else { return nil }
        return "Last known · " + (readAt.map { "read " + ageText($0, now: now) } ?? "read time unknown")
    }

    /// "Via Studio · read 1 min ago", for a reading relayed from another device.
    var viaText: String? {
        guard let via, headline != nil else { return nil }
        return "Via \(via)" + (readAt.map { " · read " + ageText($0, now: now) } ?? "")
    }

    /// One spoken line for the status item and the pill: the Week and its level, then the 5 hours, then
    /// what stops the login and when it is back, then whether the value is last known or relayed.
    var accessibilityText: String {
        var parts = [provider.name]
        if let label {
            parts.append(label)
            // The level is said in words: the menu bar is monochrome and color is never the only cue.
            let state = lastKnown ? ", last known" : stop ? "" : Self.word(level).map { ", " + $0 } ?? ""
            parts.append(left.map { "\(percentage($0)) left" + state } ?? "usage unknown")
        } else {
            parts.append(refreshing ? "reading usage" : error != nil ? "usage unavailable" : "usage unknown")
        }
        // The 5 hours follows the Week, unless it is what stops the login (said just after).
        if let short, !blocking.contains(where: { $0.id == short.id }) {
            let value = short.window.usedPercent.map { "\(percentage(100 - $0)) left" } ?? "usage unknown"
            parts.append("\(label(for: short)) \(value)" + (Self.word(shortLevel).map { ", " + $0 } ?? "")
                         + (assumedResets[short.id].map { " · " + $0.summary } ?? ""))
        }
        if let blockedText { parts.append(blockedText) }
        parts += capNotes
        if lastKnown { parts.append(readAt.map { "read " + ageText($0, now: now) } ?? "read time unknown") }
        if let via, headline != nil { parts.append("via \(via)") }
        // A used-up headline already names its reset above.
        if let assumedReset { parts.append(assumedReset.summary) }
        if !stop, !resetPassed, let reset = headline?.window.resetsAt.flatMap(resetDate) { parts.append("resets \(reset)") }
        return parts.joined(separator: " · ")
    }

    /// Anything that rounds to "0% left" is used up, so the number and the state never disagree.
    static func usedUp(_ window: RateLimitWindow) -> Bool {
        window.usedPercent.map { 100 - $0 < 0.5 } ?? false
    }

    /// The window a login leads with. A chosen headline wins. Antigravity leads with the model that has
    /// the most room (one past its reset or without a value may have room too); a used-up model leads
    /// only when every model is a current cap. Otherwise the main limit, the Week even while unknown.
    static func headline(provider: Provider, entries: [UsageEntry], selectedID: String?, now: Date) -> UsageEntry? {
        if let selectedID, let selected = entries.first(where: { $0.id == selectedID }) { return selected }
        let main = mainLimitEntry(entries)
        if provider == .antigravity {
            let time = now.timeIntervalSince1970
            let current = { (entry: UsageEntry) in
                entry.window.usedPercent != nil && (entry.window.resetsAt.map { $0 > time } ?? true)
            }
            return entries.filter { current($0) && !usedUp($0.window) }
                .min { ($0.window.usedPercent ?? 0) < ($1.window.usedPercent ?? 0) }
                ?? entries.first { !current($0) } ?? main
        }
        guard let main, main.window.usedPercent == nil else { return main }
        // Nothing known in the main bucket: still lead with its longest window.
        return entries.filter { $0.bucketId == main.bucketId && $0.window.windowDurationMins != nil }
            .reduce(nil as UsageEntry?) { best, next in
                (next.window.windowDurationMins ?? 0) > (best?.window.windowDurationMins ?? 0) ? next : best
            } ?? main
    }

    /// The most used shorter window beside the headline in its bucket (the five-hour session); one
    /// whose usage is unknown still shows, as unknown, when nothing shorter is known.
    static func shortWindow(_ entries: [UsageEntry], beside headline: UsageEntry) -> UsageEntry? {
        guard let limit = headline.window.windowDurationMins else { return nil }
        return entries.filter {
            $0.id != headline.id && $0.bucketId == headline.bucketId
                && ($0.window.windowDurationMins.map { $0 < limit } ?? false)
        }.reduce(nil as UsageEntry?) { best, next in
            guard let best else { return next }
            return (next.window.usedPercent ?? -1) > (best.window.usedPercent ?? -1) ? next : best
        }
    }

    /// A window's label relative to the login's main limit and its headline.
    static func label(for entry: UsageEntry, mainBucket: String?, headline: UsageEntry?) -> String {
        if entry.bucketId == mainBucket { return entry.window.label }
        if entry.window.periodName != nil || entry.window.label == headline?.window.label { return entry.bucketName }
        return "\(entry.bucketName) · \(entry.window.label)"
    }

    /// A reset time that stays unambiguous: "14:20" today, "Tue 14:20" within six days, else "17 Oct, 14:20".
    static func clock(_ timestamp: Double, now: Date, calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: timestamp)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let days = abs(calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                               to: calendar.startOfDay(for: date)).day ?? 0)
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : days < 7 ? "EEE HH:mm" : "d MMM, HH:mm"
        return formatter.string(from: date)
    }
}
