import Foundation

/// A reset drawn on the overall token chart, so burn can be read against the limits it draws on.
/// Display-only evidence: nothing here changes quotas, forecasts, alerts or caches.
struct ChartResetEvent: Identifiable, Equatable {
    enum Kind: Equatable {
        /// The provider's reported deadline for a window. Passed deadlines are unconfirmed refills.
        case reported(upcoming: Bool)
        /// A lower reading between two polls: a reset or correction happened in between.
        case usageDrop
        /// A reset the provider announced for every account (claude-resets.com, scope "all").
        case universal
    }

    let provider: Provider
    /// The window's label ("Week", "5 hours", "Billing cycle"); empty for a universal reset.
    let label: String
    let time: Date
    let kind: Kind

    var id: String { "\(provider.rawValue)/\(label)/\(kindKey)/\(time.timeIntervalSince1970)" }
    var isUpcoming: Bool { if case .reported(upcoming: true) = kind { return true } else { return false } }
    var isUniversal: Bool { kind == .universal }

    private var kindKey: String {
        switch kind {
        case .reported(let upcoming): return upcoming ? "upcoming" : "passed"
        case .usageDrop: return "drop"
        case .universal: return "universal"
        }
    }

    /// One line for the chart readout and accessibility.
    func summary(now: Date) -> String {
        let clock = Self.clock(time, now: now)
        switch kind {
        case .reported(upcoming: true): return "\(provider.name) \(label) resets \(clock) · in \(Self.duration(time.timeIntervalSince(now)))"
        case .reported(upcoming: false): return "\(provider.name) \(label) reset \(clock) · reported deadline, refill unconfirmed"
        case .usageDrop: return "\(provider.name) \(label) usage dropped \(clock) · reset or correction between readings"
        case .universal: return "\(provider.name) reset for everyone \(clock)"
        }
    }

    /// "14:20" today, "Tue 14:20" within the week, else "17 Oct, 14:20". Same forms as the panel's reset dates.
    static func clock(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let days = abs(calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0)
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : days < 7 ? "EEE HH:mm" : "d MMM, HH:mm"
        return formatter.string(from: date)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 1_440 { return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min" }
        return "\(minutes / 1_440) d \(minutes % 1_440 / 60) h"
    }
}

/// Collects reset events for the overall token chart from evidence the panel already has: the
/// reported deadlines and usage drops in the retained quota history, the current reading's next
/// reset, and universal resets. Bounded so a long range never draws hundreds of rules.
enum ChartResets {
    /// Per provider and window, after which older marks are dropped. The newest stay visible.
    static let perWindowLimit = 12
    /// Beyond this range short windows (anything under a day) are left out: at daily buckets a
    /// 5-hour deadline every few hours is noise, while the Week and universal resets still read.
    static let shortWindowRange: TimeInterval = 8 * 86_400

    /// Marks for one window from its retained quota history. `markers` come from
    /// `QuotaResetTimeline.markers` for the same range, which already clips to it.
    static func events(provider: Provider, label: String, windowDurationMins: Int?,
                       markers: [QuotaResetTimeline.Marker], range: ClosedRange<Date>) -> [ChartResetEvent] {
        guard showsWindow(windowDurationMins, range: range) else { return [] }
        let events = markers.compactMap { marker -> ChartResetEvent? in
            guard range.contains(marker.time) else { return nil }
            switch marker.kind {
            case .reportedReset:
                return ChartResetEvent(provider: provider, label: label, time: marker.time,
                                       kind: .reported(upcoming: marker.scheduleState == .upcoming))
            case .usageDrop:
                return ChartResetEvent(provider: provider, label: label, time: marker.time, kind: .usageDrop)
            }
        }
        // Newest first, then keep the chart bounded; the result is sorted by time for drawing.
        return Array(events.sorted { $0.time > $1.time }.prefix(perWindowLimit)).sorted { $0.time < $1.time }
    }

    /// The current reading's next deadline. It lies past the chart's end, so it is listed, not drawn.
    static func upcoming(provider: Provider, label: String, resetsAt: Double?, now: Date) -> ChartResetEvent? {
        guard let resetsAt, resetsAt.isFinite, resetsAt > now.timeIntervalSince1970,
              resetsAt - now.timeIntervalSince1970 <= 35 * 86_400 else { return nil }
        return ChartResetEvent(provider: provider, label: label, time: Date(timeIntervalSince1970: resetsAt), kind: .reported(upcoming: true))
    }

    /// Universal resets inside the range, for visible providers only.
    static func universal(_ resets: [UniversalReset], enabled: Set<Provider>, range: ClosedRange<Date>) -> [ChartResetEvent] {
        resets.filter { enabled.contains($0.provider) && range.contains($0.date) }
            .map { ChartResetEvent(provider: $0.provider, label: "", time: $0.date, kind: .universal) }
            .sorted { $0.time < $1.time }
    }

    static func showsWindow(_ windowDurationMins: Int?, range: ClosedRange<Date>) -> Bool {
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        guard span > shortWindowRange else { return true }
        return (windowDurationMins ?? 0) >= 1_440
    }

    /// Events drawn as rules: everything at or before now, deduplicated at identical times per provider.
    static func drawn(_ events: [ChartResetEvent], now: Date) -> [ChartResetEvent] {
        var seen = Set<String>()
        return events.filter { event in
            guard event.time <= now else { return false }
            // A universal reset and a reported deadline at the same moment draw as one rule.
            let key = "\(event.provider.rawValue)/\(Int(event.time.timeIntervalSince1970))"
            return seen.insert(key).inserted
        }.sorted { $0.time < $1.time }
    }

    /// "Next resets: Codex Week Tue 14:20 (in 2 d 4 h) · Claude 5 hours 16:00 (in 42 min)". One per
    /// provider, the soonest first, so the chart says where the next headroom comes from.
    static func upcomingSummary(_ events: [ChartResetEvent], now: Date) -> String? {
        var soonest: [Provider: ChartResetEvent] = [:]
        for event in events where event.isUpcoming && event.time > now {
            if let current = soonest[event.provider], current.time <= event.time { continue }
            soonest[event.provider] = event
        }
        let ordered = soonest.values.sorted { $0.time < $1.time }
        guard !ordered.isEmpty else { return nil }
        let parts = ordered.map {
            "\($0.provider.name) \($0.label) \(ChartResetEvent.clock($0.time, now: now)) (in \(ChartResetEvent.duration($0.time.timeIntervalSince(now))))"
        }
        return "Next resets: " + parts.joined(separator: " · ")
    }

    /// The drawn event nearest to a hovered time, within half a bucket.
    static func nearest(_ events: [ChartResetEvent], to date: Date, bucketMinutes: Int) -> ChartResetEvent? {
        let tolerance = Double(max(1, bucketMinutes)) * 30
        return events.min { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }
            .flatMap { abs($0.time.timeIntervalSince(date)) <= tolerance ? $0 : nil }
    }
}
