import Foundation

/// A reset the provider announced for every account: a claude-resets.com event of kind "reset"
/// whose scope is everyone (absent or "all") and that is not a banked reset.
struct UniversalReset: Equatable, Identifiable {
    let id: String
    let provider: Provider
    let date: Date
    let note: String
    let url: URL?

    /// How long an announcement can still roll a meter whose last read predates it.
    static let horizon: TimeInterval = 14 * 86_400

    static func parse(_ data: Data, now: Date) -> [UniversalReset] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let providers = root["providers"] as? [String: Any] else { return [] }
        return [("claude", Provider.claude), ("codex", Provider.codex)].flatMap { key, provider in
            ((providers[key] as? [String: Any])?["events"] as? [[String: Any]] ?? []).compactMap {
                universal($0, provider: provider, now: now)
            }
        }.sorted { $0.date > $1.date }
    }

    private static func universal(_ event: [String: Any], provider: Provider, now: Date) -> UniversalReset? {
        let scope = event["scope"] as? String
        guard event["kind"] as? String == "reset", (event["resetType"] as? String) != "banked",
              scope == nil || scope == "all",
              let id = event["id"] as? String, let time = parseTimestamp(event["date"]) else { return nil }
        let age = now.timeIntervalSince1970 - time
        guard age >= 0, age <= horizon else { return nil }
        let note = (event["note"] as? String ?? "").replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return UniversalReset(id: id, provider: provider, date: Date(timeIntervalSince1970: time),
                              note: note.count > 140 ? String(note.prefix(137)) + "…" : note,
                              url: httpsURL(event["url"] as? String))
    }

    /// Feed links may open only web pages, including when restored from the local cache.
    static func httpsURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    // A small cache so a relaunch without a connection still knows about a recent reset.
    var stored: [String: Any] {
        ["id": id, "provider": provider.rawValue, "date": date.timeIntervalSince1970, "note": note, "url": url?.absoluteString ?? ""]
    }

    init(id: String, provider: Provider, date: Date, note: String, url: URL?) {
        self.id = id; self.provider = provider; self.date = date; self.note = note; self.url = url
    }

    init?(stored: [String: Any]) {
        guard let id = stored["id"] as? String, let raw = stored["provider"] as? String,
              let provider = Provider(rawValue: raw), let time = stored["date"] as? Double, time.isFinite else { return nil }
        self.init(id: id, provider: provider, date: Date(timeIntervalSince1970: time), note: stored["note"] as? String ?? "",
                  url: Self.httpsURL(stored["url"] as? String))
    }
}

/// Why a meter shows a window as reset before a read has confirmed it.
enum AssumedReset: Equatable {
    /// The window's own reported reset time passed.
    case scheduled(Date)
    /// The provider announced a reset for everyone after the last read.
    case announced(UniversalReset)

    var date: Date {
        switch self {
        case .scheduled(let date): return date
        case .announced(let reset): return reset.date
        }
    }

    /// One line that says the meter was reset locally and has not been read since.
    var summary: String {
        let time = Self.formatter.string(from: date)
        switch self {
        case .scheduled: return "Reset \(time) · not read since"
        case .announced(let reset): return "\(reset.provider.name) reset for everyone \(time) · not read since"
        }
    }

    // Same day-month-time form as the panel's reset dates.
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "d MMM, HH:mm"
        return formatter
    }()
}

/// Rolls windows over without a connection: a passed reset time, or a universal reset announced
/// after the last read, shows as an unused window that starts on next use. The provider's reading
/// itself is never changed, so routing, alerts, history and caches keep using observed data.
enum ResetProjection {
    static func apply(_ report: UsageReport, observedAt: Date?, announced: UniversalReset?,
                      now: Date) -> (report: UsageReport, assumed: [String: AssumedReset]) {
        let afterRead = announced.flatMap { reset -> UniversalReset? in
            guard let observedAt, reset.date > observedAt, reset.date <= now else { return nil }
            return reset
        }
        var assumed: [String: AssumedReset] = [:]
        var shown = report
        shown.entries = report.entries.map { entry in
            guard let reason = reason(for: entry.window, observedAt: observedAt, announced: afterRead, now: now) else { return entry }
            assumed[entry.id] = reason
            let window = RateLimitWindow(usedPercent: 0, windowDurationMins: entry.window.windowDurationMins,
                                         resetsAt: nil, periodName: entry.window.periodName)
            return UsageEntry(id: entry.id, bucketId: entry.bucketId, bucketName: entry.bucketName, window: window)
        }
        return (shown, assumed)
    }

    /// Only a known reading taken before the reset can be rolled over. One taken at or after its own
    /// reset time (the provider still sent the old window, or this clock runs ahead) stays as read,
    /// unconfirmed, and an unknown percentage stays unknown.
    private static func reason(for window: RateLimitWindow, observedAt: Date?, announced: UniversalReset?, now: Date) -> AssumedReset? {
        guard window.usedPercent != nil else { return nil }
        if let announced { return .announced(announced) }
        guard let reset = window.resetsAt, reset <= now.timeIntervalSince1970,
              let observedAt, observedAt.timeIntervalSince1970 < reset else { return nil }
        return .scheduled(Date(timeIntervalSince1970: reset))
    }
}
