import Foundation
import SwiftUI
import Combine

/// Presentation of a provider's last reading. Advancing the clock never creates a
/// new reading, a refill, or another reset cycle.
struct RetainedResetPresentation {
    enum State: Equatable { case scheduled, unconfirmed, notStarted, unavailable }
    let state: State
    let status: String
    let reportedDate: String?
    let amount: String
    let evidence: String
    /// Validated metadata only; suitable for a finite 0...100 geometry input.
    let reportedUsed: Double?
    let currentUsageKnown: Bool

    init(window: RateLimitWindow, observedAt: Date?, sourceHealthy: Bool, now: Date, announcedResetAt: Date? = nil, quotaUnconfirmed: Bool = false) {
        self.init(usedPercent: window.usedPercent, resetsAt: window.resetsAt, windowDurationMins: window.windowDurationMins,
                  observedAt: observedAt, sourceHealthy: sourceHealthy, now: now, announcedResetAt: announcedResetAt, quotaUnconfirmed: quotaUnconfirmed)
    }

    /// Raw-value entry point keeps invalid distinct from absent before a caller's
    /// metadata normalization, and pins the rendering guard with synthetic tests.
    init(usedPercent: Double?, resetsAt: Double?, windowDurationMins: Int?, observedAt: Date?, sourceHealthy: Bool, now: Date, announcedResetAt: Date? = nil, quotaUnconfirmed: Bool = false) {
        let readValid = observedAt.map { $0.timeIntervalSince1970.isFinite && $0 <= now } == true
        let fresh = sourceHealthy && readValid && observedAt.map { now.timeIntervalSince($0) <= 600 } == true
        reportedDate = resetsAt.flatMap(Self.calendarLabel)
        let announced = announcedResetAt.map { reset in reset.timeIntervalSince1970.isFinite && reset <= now && (observedAt.map { $0 < reset } ?? true) } ?? false
        if quotaUnconfirmed {
            state = .unconfirmed
            status = "Quota unconfirmed · awaiting read"
        } else if announced {
            state = .unconfirmed
            status = "Reset announced · awaiting read"
        } else if let reset = resetsAt, reset.isFinite, reportedDate != nil {
            state = reset <= now.timeIntervalSince1970 ? .unconfirmed : .scheduled
            status = state == .unconfirmed ? "Reset unconfirmed · awaiting read" : "Resets in \(Self.countdown(reset, now: now))"
        } else {
            let timedWindow = windowDurationMins.map { $0 > 0 } == true
            state = resetsAt == nil && usedPercent == 0 && readValid && timedWindow ? .notStarted : .unavailable
            status = state == .notStarted ? "Not started at last read" : "Reset time unavailable"
        }
        reportedUsed = usedPercent.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil }
        let remaining = reportedUsed.map { 100 - $0 }
        currentUsageKnown = fresh && state != .unconfirmed && reportedUsed != nil
        if state == .unconfirmed {
            amount = remaining.map { "Unknown now · \(Int($0.rounded()))% left at last read" } ?? "Current usage unknown"
        } else {
            amount = remaining.map { "\(Int($0.rounded()))% \(fresh ? "left" : "left at last read")" } ?? "Usage unknown"
        }
        if !readValid {
            evidence = observedAt == nil ? "No successful read" : "Read time unverified"
        } else if !sourceHealthy {
            evidence = "Read unavailable · last successful reading retained"
        } else {
            evidence = fresh ? "Last successful reading" : "Out of date · last successful reading retained"
        }
    }

    static func countdown(_ reset: Double?, now: Date) -> String {
        guard let reset, reset.isFinite, now.timeIntervalSince1970.isFinite else { return "Reset time unavailable" }
        let seconds = reset - now.timeIntervalSince1970
        guard seconds > 0 else { return "Waiting for reset" }
        let rawMinutes = ceil(seconds / 60)
        // A malformed finite timestamp must never overflow integer conversion.
        guard rawMinutes.isFinite, rawMinutes < Double(Int.max) else { return "Reset time unavailable" }
        let minutes = Int(rawMinutes)
        if minutes >= 1440 { return "\(minutes / 1440) d \((minutes % 1440) / 60) h" }
        if minutes >= 60 { return "\(minutes / 60) h \(minutes % 60) min" }
        return "\(minutes) min"
    }

    // Reuse one formatter rather than constructing one for every clock redraw.
    private static let dateLabels: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 256
        return cache
    }()
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "d MMM yyyy, HH:mm z"
        return formatter
    }()

    static func calendarLabel(_ timestamp: Double) -> String? {
        #if METER_TESTS
        RetainedResetFormattingProbe.requests += 1
        #endif
        guard timestamp.isFinite else { return nil }
        let key = "\(timestamp)/\(TimeZone.current.identifier)" as NSString
        if let cached = dateLabels.object(forKey: key) { return cached as String }
        let text = dateFormatter.string(from: Date(timeIntervalSince1970: timestamp))
        if !text.isEmpty { dateLabels.setObject(text as NSString, forKey: key) }
        return text.isEmpty ? nil : text
    }
}

/// Fixed line heights keep a retained account's hover/pinned footprint stable
/// across ticking countdowns and the transition into an unconfirmed reset.
struct RetainedWindowReading: View {
    let entry: UsageEntry
    var label: String? = nil
    let observedAt: Date?
    let sourceHealthy: Bool
    let now: Date
    var announcedResetAt: Date? = nil
    var quotaUnconfirmed = false

    var body: some View {
        let reading = RetainedResetPresentation(window: entry.window, observedAt: observedAt, sourceHealthy: sourceHealthy, now: now, announcedResetAt: announcedResetAt, quotaUnconfirmed: quotaUnconfirmed)
        VStack(alignment: .leading, spacing: 1) {
            ConsumptionTrack(used: reading.state == .unconfirmed ? nil : reading.reportedUsed,
                             elapsed: nil, faded: !reading.currentUsageKnown)
            Text(label ?? entry.window.label).font(.system(size: 11, weight: .medium))
                .lineLimit(2).frame(height: 26, alignment: .topLeading)
            Text(reading.amount).font(.system(size: 10)).monospacedDigit()
                .lineLimit(2).frame(height: 22, alignment: .topLeading)
            Text(reading.status).font(.system(size: 10)).monospacedDigit()
                .lineLimit(2).frame(height: 22, alignment: .topLeading)
            Text(reading.reportedDate.map { "Reported: " + $0 } ?? "Reported date unavailable")
                .font(.system(size: 10)).monospacedDigit().lineLimit(2)
                .frame(height: 22, alignment: .topLeading)
        }.foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .help(reading.evidence)
    }
}

/// Reported deadlines stay visible while provider account details are collapsed.
/// This summarizes dates only; it never implies a pooled reset or a verified refill.
struct RetainedResetDeadlineSummary {
    let status: String
    let reportedDate: String?
    let unconfirmedCount: Int

    init(entries: [UsageEntry], modelOnly: Bool, now: Date) {
        self.init(deadlines: RetainedResetDeadlines(entries: entries), modelOnly: modelOnly, now: now)
    }

    init(deadlines: RetainedResetDeadlines, modelOnly: Bool, now: Date) {
        let passed = deadlines.passedCount(at: now)
        unconfirmedCount = passed
        let next = now.timeIntervalSince1970.isNaN ? nil : deadlines.dates.dropFirst(passed).first
        let selected = next ?? deadlines.dates.last
        reportedDate = selected.flatMap(RetainedResetPresentation.calendarLabel)
        let basis = modelOnly ? "model" : "main"
        if let next {
            status = "Next reported \(basis) reset in \(RetainedResetPresentation.countdown(next, now: now))"
        } else if selected != nil {
            status = "Reported \(basis) resets unconfirmed"
        } else {
            status = "Reset times unavailable"
        }
    }
}

/// Immutable validated metadata, prepared when provider inputs change. Clock ticks
/// only search timestamps and format the selected date in the current timezone.
struct RetainedResetDeadlines {
    let dates: [Double]
    init(entries: [UsageEntry]) {
        dates = entries.compactMap { entry in
            entry.window.resetsAt.flatMap { RetainedResetPresentation.calendarLabel($0) == nil ? nil : $0 }
        }.sorted()
    }
    func passedCount(at now: Date) -> Int {
        let time = now.timeIntervalSince1970
        var lower = 0, upper = dates.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if dates[middle] <= time { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }
}

#if METER_TESTS
enum RetainedResetFormattingProbe { static var requests = 0 }
#endif

struct RetainedProviderResetSummary: View {
    private let deadlines: RetainedResetDeadlines
    let modelOnly: Bool
    let clock: AnyPublisher<Date, Never>
    @State private var now: Date

    init(entries: [UsageEntry], modelOnly: Bool, now: Date, clock: AnyPublisher<Date, Never>) {
        deadlines = RetainedResetDeadlines(entries: entries)
        self.modelOnly = modelOnly; self.clock = clock
        _now = State(initialValue: now)
    }

    var body: some View {
        let summary = RetainedResetDeadlineSummary(deadlines: deadlines, modelOnly: modelOnly, now: now)
        VStack(alignment: .leading, spacing: 2) {
            Text(summary.status + (summary.unconfirmedCount > 0 ? " · \(summary.unconfirmedCount) unconfirmed" : ""))
                .monospacedDigit().lineLimit(2).frame(height: 26, alignment: .topLeading)
            Text(summary.reportedDate.map { "Reported: " + $0 } ?? "Reported date unavailable")
                .monospacedDigit().lineLimit(2).frame(height: 26, alignment: .topLeading)
        }.font(.system(size: 10)).foregroundStyle(.secondary)
            .onReceive(clock) { now = $0 }
            .accessibilityElement(children: .combine)
    }
}

/// Only this small quota subtree follows the display clock. Account planning and
/// retained caches do not recapture or persist on a countdown tick.
struct RetainedAccountWindows: View {
    let main: [UsageEntry]
    let models: [UsageEntry]
    let labels: [String: String]
    let observedAt: Date?
    let sourceHealthy: Bool
    let clock: AnyPublisher<Date, Never>
    let announcedResetAt: Date?
    let quotaUnconfirmed: Bool
    @State private var now: Date
    @State private var modelsExpanded = false

    init(main: [UsageEntry], models: [UsageEntry], labels: [String: String], observedAt: Date?, sourceHealthy: Bool, announcedResetAt: Date? = nil, quotaUnconfirmed: Bool = false,
         now: Date, clock: AnyPublisher<Date, Never>, modelsExpanded: Bool = false) {
        self.announcedResetAt = announcedResetAt
        self.quotaUnconfirmed = quotaUnconfirmed
        self.main = main; self.models = models; self.labels = labels
        self.observedAt = observedAt; self.sourceHealthy = sourceHealthy; self.clock = clock
        _now = State(initialValue: now)
        _modelsExpanded = State(initialValue: modelsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(main) { entry in reading(entry) }
            if !models.isEmpty {
                DisclosureGroup("Model limits · \(models.count)", isExpanded: $modelsExpanded) {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(models) { entry in reading(entry) }
                        }
                    }.frame(height: min(CGFloat(models.count) * 99, 220))
                }.font(.system(size: 10))
            }
        }.onReceive(clock) { now = $0 }
    }

    private func reading(_ entry: UsageEntry) -> some View {
        RetainedWindowReading(entry: entry, label: labels[entry.id], observedAt: observedAt,
                              sourceHealthy: sourceHealthy, now: now, announcedResetAt: announcedResetAt, quotaUnconfirmed: quotaUnconfirmed)
    }
}
