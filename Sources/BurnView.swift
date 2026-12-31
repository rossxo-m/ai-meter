import Charts
import SwiftUI

extension Provider {
    /// Fixed categorical slot, so a provider keeps its colour in every chart.
    var colorSlot: Int {
        switch self {
        case .codex: return 0
        case .claude: return 1
        case .cursor: return 2
        case .antigravity: return 3
        }
    }
}


private let chartLocale = Locale(identifier: "en_GB")

/// What the quota and token charts draw for a provider whose live read failed: its newest saved
/// account reading, so a failed read never removes that provider's chart. Every provider has one.
enum ChartSource {
    static func saved(_ provider: Provider, codex: [CachedAccount], claude: [CachedAccount],
                      cursor: [RetainedCursorAccount], antigravity: [RetainedAntigravityAccount],
                      now: Date) -> (report: UsageReport, observedAt: Date?)? {
        func cached(_ accounts: [CachedAccount]) -> [(report: UsageReport, updatedAt: Date)] {
            CachedAccount.visibleAccounts(accounts).map {
                ($0.usageReport, $0.updatedAt)
            }
        }
        let candidates: [(report: UsageReport, updatedAt: Date)]
        switch provider {
        case .codex: candidates = cached(codex)
        case .claude: candidates = cached(claude)
        case .cursor: candidates = cursor.map { ($0.report, $0.updatedAt) }
        case .antigravity: candidates = antigravity.map { ($0.report, $0.updatedAt) }
        }
        guard let newest = candidates.filter({ !$0.report.entries.isEmpty && $0.updatedAt <= now })
            .max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
        return (newest.report, newest.updatedAt)
    }
}

/// Burn meters: a provider's limit windows over time, and token burn at 5-minute to hourly grain.
struct BurnSection: View {
    @ObservedObject var store: MeterStore
    @ObservedObject var history: BurnHistory
    @ObservedObject var activity: ActivityStore
    let width: CGFloat
    let standardCompact: Bool
    @State private var selected: Provider?
    @State private var showAllPlans = false
    @State private var windowID: String?
    @State private var showsHistory = true
    @State private var moreExpanded = false

    init(store: MeterStore, width: CGFloat, standardCompact: Bool = false) {
        self.store = store
        history = store.burn
        activity = store.activity
        self.width = width
        self.standardCompact = standardCompact
    }

    private func chartSource(_ meter: ProviderMeter) -> (report: UsageReport, observedAt: Date?)? {
        if let report = meter.report { return (report, meter.updatedAt) }
        return ChartSource.saved(meter.provider, codex: store.codexAccounts.accounts, claude: store.claudeAccounts.currentAccounts,
                                 cursor: store.cursorAccounts.accounts, antigravity: store.antigravityAccounts.accounts,
                                 now: store.now)
    }

    private var charted: [ProviderMeter] {
        store.activeMeters.filter { chartSource($0)?.report.entries.contains { $0.window.resetsAt != nil } == true }
    }

    /// Resets for the token chart's range: every charted provider's main-limit windows (the 5 hours
    /// and the Week; Antigravity's per-model quotas have no single reset), from the same retained
    /// history the quota chart draws, plus resets announced for everyone. Called once per chart render.
    private func resetEvents(_ range: ClosedRange<Date>) -> [ChartResetEvent] {
        var events: [ChartResetEvent] = []
        for meter in charted where meter.provider != .antigravity {
            guard let source = chartSource(meter) else { continue }
            let main = source.report.entries.first?.bucketId
            for entry in source.report.entries where entry.bucketId == main && entry.window.resetsAt != nil {
                let label = meter.label(for: entry)
                if ChartResets.showsWindow(entry.window.windowDurationMins, range: range) {
                    let display = history.retainedHistory(meter.provider, window: entry, report: source.report,
                                                          observedAt: source.observedAt, now: store.now)
                    let markers = QuotaResetTimeline.markers(history: display, window: entry.window, observedAt: source.observedAt,
                                                             range: range, now: store.now,
                                                             accountIdentified: source.report.account?.isEmpty == false)
                    events += ChartResets.events(provider: meter.provider, label: label,
                                                 windowDurationMins: entry.window.windowDurationMins, markers: markers, range: range)
                }
                if let next = ChartResets.upcoming(provider: meter.provider, label: label, resetsAt: entry.window.resetsAt, now: store.now) {
                    events.append(next)
                }
            }
        }
        events += ChartResets.universal(store.promoFeed.universalResets, enabled: store.enabled, range: range)
        return events
    }

    var body: some View {
        let meters = charted
        let activeProvider: Provider? = standardCompact
            ? (showAllPlans ? nil : (meters.first { $0.provider == selected }?.provider ?? meters.first?.provider))
            : selected
        let meter = meters.first { $0.provider == activeProvider }
        let source = meter.flatMap(chartSource)
        let windows = source?.report.entries.filter { $0.window.resetsAt != nil && $0.window.usedPercent != nil } ?? []
        let entry = windows.first { $0.id == windowID } ?? meter?.entry ?? source?.report.preferredEntry
        let compact = width < 600
        let chartWidth = compact ? width : max(300, width * 0.52)
        if standardCompact {
            return AnyView(standardCompactBody(meters: meters, activeProvider: activeProvider, meter: meter, windows: windows, entry: entry))
        }
        return AnyView(VStack(alignment: .leading, spacing: 8) {
            if !activity.availablePeers.isEmpty || activity.deviceScope != "all" {
                DeviceHistoryPicker(activity: activity)
                Text("Quota readings are account-wide. Device selection filters token activity below.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            // One labeled row: "Limits" picks whose quota is charted; "Limit" picks the window; the
            // token chart below has its own "Tokens from" source. Each control says what it changes.
            HStack(spacing: 8) {
                Text("Limits").font(.system(size: 12, weight: .semibold))
                    .help(selected == nil ? "All plans: usage remaining across accounts, then token burn with reset marks."
                                          : "One provider's quota over time, with its reset evidence.")
                if !compact, !meters.isEmpty {
                    Picker("Limits", selection: Binding(get: { selected }, set: { selected = $0; windowID = nil })) {
                        Text("All plans").tag(Optional<Provider>.none)
                        ForEach(meters) { Text($0.provider.name).tag(Optional($0.provider)) }
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                        .accessibilityLabel("Limits to chart")
                }
                if !compact, let meter, windows.count > 1 {
                    Picker("Limit", selection: Binding(get: { entry?.id }, set: { windowID = $0 })) {
                        ForEach(windows) { Text(meter.label(for: $0)).tag(Optional($0.id)) }
                    }.pickerStyle(.menu).controlSize(.small).fixedSize()
                        .help("Chart any of this provider's limits: session, week or a model cap.")
                }
                Spacer()
                if !compact, selected != nil {
                    Picker("Quota history view", selection: $showsHistory) {
                        Text("History").tag(true)
                        Text("Current cycle").tag(false)
                    }.pickerStyle(.segmented).controlSize(.small).labelsHidden().fixedSize()
                        .help("History: retained readings across reset cycles. Current cycle: this window with its forecast.")
                }
            }
            if compact {
                Picker("Limits", selection: Binding(get: { selected }, set: { selected = $0; windowID = nil })) {
                    Text("All plans").tag(Optional<Provider>.none)
                    ForEach(meters) { Text($0.provider.name).tag(Optional($0.provider)) }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
                    .accessibilityLabel("Limits to chart")
                if let meter {
                    HStack {
                        if windows.count > 1 {
                            Picker("Limit", selection: Binding(get: { entry?.id }, set: { windowID = $0 })) {
                                ForEach(windows) { Text(meter.label(for: $0)).tag(Optional($0.id)) }
                            }.controlSize(.mini).fixedSize()
                        }
                        Picker("Quota history view", selection: $showsHistory) {
                            Text("History").tag(true)
                            Text("Cycle").tag(false)
                        }.pickerStyle(.segmented).controlSize(.mini).labelsHidden()
                    }
                }
            }
            Group {
                if selected == nil {
                    VStack(alignment: .leading, spacing: 12) {
                        CapacityOverview(store: store, width: width)
                        TokenBurnChart(activity: activity, enabled: store.enabled, now: store.now, compact: compact, resetEvents: resetEvents)
                    }
                }
                else if compact { VStack(alignment: .leading, spacing: 14) { charts(meter: meter, entry: entry, chartWidth: chartWidth, compact: true) } }
                else { HStack(alignment: .top, spacing: 22) { charts(meter: meter, entry: entry, chartWidth: chartWidth, compact: false) } }
            }
            Divider()
            DisclosureGroup("Saved quota history") {
                QuotaArchiveBrowser(archive: store.quotaArchive, now: store.now, activity: activity)
                    .padding(.top, 6)
            }.font(.system(size: 11))
        }.frame(width: width, alignment: .leading))
    }

    @ViewBuilder private func standardCompactBody(meters: [ProviderMeter], activeProvider: Provider?,
                                                   meter: ProviderMeter?, windows: [UsageEntry],
                                                   entry: UsageEntry?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !meters.isEmpty {
                HStack(spacing: 6) {
                    Picker("Limits", selection: Binding(get: { activeProvider }, set: { next in
                        showAllPlans = next == nil
                        selected = next
                        windowID = nil
                    })) {
                        ForEach(meters) { Text($0.provider.name).tag(Optional($0.provider)) }
                        Text("All").tag(Optional<Provider>.none)
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                        .accessibilityLabel("Limits to chart")
                    Spacer(minLength: 4)
                    if let meter, windows.count > 1 {
                        Picker("Limit", selection: Binding(get: { entry?.id }, set: { windowID = $0 })) {
                            ForEach(windows) { Text(meter.label(for: $0)).tag(Optional($0.id)) }
                        }.pickerStyle(.menu).labelsHidden().controlSize(.mini).fixedSize()
                            .help("Chart any of this provider's limits: session, week or a model cap.")
                    }
                    if meter != nil {
                        Picker("Quota history view", selection: $showsHistory) {
                            Text("History").tag(true)
                            Text("Cycle").tag(false)
                        }.pickerStyle(.segmented).controlSize(.mini).labelsHidden().fixedSize()
                    }
                }
            }
            if activeProvider == nil {
                CapacityOverview(store: store, width: width, standardCompact: true)
            } else {
                quotaChartOnly(meter: meter, entry: entry, chartWidth: width, compactHeight: true)
            }
            DisclosureGroup("Token burn & saved quota history", isExpanded: $moreExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    if moreExpanded {
                        if !activity.availablePeers.isEmpty || activity.deviceScope != "all" {
                            DeviceHistoryPicker(activity: activity)
                        }
                        TokenBurnChart(activity: activity, enabled: store.enabled, now: store.now, compact: true, resetEvents: resetEvents)
                        Divider()
                        QuotaArchiveBrowser(archive: store.quotaArchive, now: store.now, activity: activity)
                    }
                }.padding(.top, 4)
            }.font(.system(size: 10)).foregroundStyle(.secondary)
        }.frame(width: width, alignment: .leading)
    }

    @ViewBuilder private func quotaChartOnly(meter: ProviderMeter?, entry: UsageEntry?, chartWidth: CGFloat,
                                              compactHeight: Bool = false) -> some View {
        if let notice = history.hydrationState.notice {
            VStack(alignment: .leading, spacing: 5) {
                Text(notice).font(.system(size: 10)).foregroundStyle(.secondary)
                if history.hydrationState == .failed {
                    Button("Retry history") { history.retryHydration() }.controlSize(.small)
                }
            }.frame(width: chartWidth, alignment: .leading)
        }
        if history.hydrationState == .loading {
            ProgressView().frame(width: chartWidth, height: compactHeight ? 110 : 170)
        } else if let meter, let entry, entry.window.usedPercent != nil {
            let source = chartSource(meter)
            if showsHistory {
                QuotaHistoryChart(provider: meter.provider, label: meter.label(for: entry),
                    display: history.retainedHistory(meter.provider, window: entry, report: source?.report,
                                                     observedAt: source?.observedAt, now: store.now),
                    now: store.now, observedAt: source?.observedAt, saved: meter.report == nil,
                    windowDurationMins: entry.window.windowDurationMins,
                    accountIdentified: source?.report.account?.isEmpty == false,
                    compact: compactHeight)
                    .frame(width: chartWidth)
            } else {
                let display = history.displayHistory(meter.provider, window: entry, report: source?.report, observedAt: source?.observedAt)
                QuotaBurnChart(provider: meter.provider, label: meter.label(for: entry), entry: entry,
                               samples: display.verified, legacyAccount: display.legacyAccount, providerReference: display.providerReference,
                               resetHistory: history.retainedHistory(meter.provider, window: entry, report: source?.report,
                                                                    observedAt: source?.observedAt, now: store.now),
                               accountIdentified: source?.report.account?.isEmpty == false, now: store.now, observedAt: source?.observedAt,
                               forecast: CadenceForecast.make(window: entry.window,
                                                              hours: history.cadenceHours(meter.provider, window: entry, report: meter.report),
                                                              now: store.now, fresh: !meter.stale),
                               compact: compactHeight)
                    .frame(width: chartWidth)
            }
        } else {
            Text("No limit window to chart yet.").font(.system(size: 10)).foregroundStyle(.secondary)
                .frame(width: chartWidth, alignment: .leading)
        }
    }

    @ViewBuilder private func charts(meter: ProviderMeter?, entry: UsageEntry?, chartWidth: CGFloat,
                                      compact: Bool) -> some View {
                if let notice = history.hydrationState.notice {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(notice).font(.system(size: 10)).foregroundStyle(.secondary)
                        if history.hydrationState == .failed {
                            Button("Retry history") { history.retryHydration() }.controlSize(.small)
                        }
                    }.frame(width: chartWidth, alignment: .leading)
                }
                if history.hydrationState == .loading {
                    ProgressView().frame(width: chartWidth, height: 170)
                } else if let meter, let entry, entry.window.usedPercent != nil {
                    let source = chartSource(meter)
                    if showsHistory {
                        QuotaHistoryChart(provider: meter.provider, label: meter.label(for: entry),
                            display: history.retainedHistory(meter.provider, window: entry, report: source?.report,
                                                             observedAt: source?.observedAt, now: store.now),
                            now: store.now, observedAt: source?.observedAt, saved: meter.report == nil,
                            windowDurationMins: entry.window.windowDurationMins,
                            accountIdentified: source?.report.account?.isEmpty == false)
                            .frame(width: chartWidth)
                    } else {
                    let display = history.displayHistory(meter.provider, window: entry, report: source?.report, observedAt: source?.observedAt)
                    QuotaBurnChart(provider: meter.provider, label: meter.label(for: entry), entry: entry,
                                   samples: display.verified, legacyAccount: display.legacyAccount, providerReference: display.providerReference,
                                   resetHistory: history.retainedHistory(meter.provider, window: entry, report: source?.report,
                                                                        observedAt: source?.observedAt, now: store.now),
                                   accountIdentified: source?.report.account?.isEmpty == false, now: store.now, observedAt: source?.observedAt,
                                   forecast: CadenceForecast.make(window: entry.window,
                                                                  hours: history.cadenceHours(meter.provider, window: entry, report: meter.report),
                                                                  now: store.now, fresh: !meter.stale),
                                   compact: compact)
                        .frame(width: chartWidth)
                    }
                } else {
                    Text("No limit window to chart yet.").font(.system(size: 10)).foregroundStyle(.secondary)
                        .frame(width: chartWidth, alignment: .leading)
                }
                TokenBurnChart(activity: activity, enabled: store.enabled, now: store.now, compact: compact, resetEvents: resetEvents)
                    .frame(width: compact ? chartWidth : nil)
    }
}

/// Plot observed points across reset cycles without inventing a bridge over a gap or refill.
struct QuotaHistoryPoint: Identifiable, Equatable {
    let id: Int
    let sample: BurnHistory.Sample
    let provenance: String
    let segment: String
}

func quotaHistoryPoints(_ display: BurnHistory.DisplayHistory, windowDurationMins: Int?, accountIdentified: Bool = true) -> [QuotaHistoryPoint] {
    var result: [QuotaHistoryPoint] = []
    for (name, samples) in [(accountIdentified ? "Account" : "Provider", display.verified), ("Earlier account", display.legacyAccount),
                            ("Earlier provider", display.providerReference)] {
        var segment = 0
        var previous: BurnHistory.Sample?
        for sample in samples.sorted(by: { $0.time < $1.time }) {
            if let previous {
                let sameReset = previous.resetsAt == sample.resetsAt ||
                    (previous.resetsAt.flatMap { old in sample.resetsAt.map { abs(old - $0) <= 1 } } ?? false)
                if ((windowDurationMins ?? 0) > 0 && !sameReset) || sample.used < previous.used || sample.time.timeIntervalSince(previous.time) > 3_600 {
                    segment += 1
                }
            }
            result.append(QuotaHistoryPoint(id: result.count, sample: sample, provenance: name,
                                            segment: "\(name)/\(segment)"))
            previous = sample
        }
    }
    return result
}

struct QuotaHistoryChart: View {
    let provider: Provider
    let label: String
    let display: BurnHistory.DisplayHistory
    let now: Date
    let observedAt: Date?
    let saved: Bool
    let windowDurationMins: Int?
    var accountIdentified = true
    var compact = false
    private enum HoverTarget: Equatable {
        case marker(QuotaResetTimeline.Marker)
        case point(QuotaHistoryPoint)

        var time: Date {
            switch self {
            case .marker(let marker): return marker.time
            case .point(let point): return point.sample.time
            }
        }
    }

    @Environment(\.colorScheme) private var scheme
    @State private var hovered: HoverTarget?

    private func snapHover(_ date: Date?, points: [QuotaHistoryPoint],
                           markers: [QuotaResetTimeline.Marker], start: Date) -> HoverTarget? {
        guard let date else { return nil }
        if let marker = markers.min(by: { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }),
           abs(marker.time.timeIntervalSince(date)) < now.timeIntervalSince(start) / 70 {
            return .marker(marker)
        }
        if let point = points.min(by: { abs($0.sample.time.timeIntervalSince(date)) < abs($1.sample.time.timeIntervalSince(date)) }) {
            return .point(point)
        }
        return nil
    }

    var body: some View {
        let points = quotaHistoryPoints(display, windowDurationMins: windowDurationMins, accountIdentified: accountIdentified)
        let first = points.map { $0.sample.time }.min() ?? now.addingTimeInterval(-3_600)
        let start = min(first, now.addingTimeInterval(-3_600))
        let markers = QuotaResetTimeline.markers(history: display,
            window: RateLimitWindow(usedPercent: nil, windowDurationMins: windowDurationMins, resetsAt: nil),
            observedAt: observedAt, range: start...now, now: now, accountIdentified: accountIdentified)
        let selectedMarker: QuotaResetTimeline.Marker? = {
            if case .marker(let marker) = hovered { return marker }
            return nil
        }()
        let selected: QuotaHistoryPoint? = {
            if case .point(let point) = hovered { return point }
            return nil
        }()
        let tint = ActivityPalette.series(provider.colorSlot, scheme)
        let names = [accountIdentified ? "Account" : "Provider", "Earlier account", "Earlier provider"].filter { name in points.contains { $0.provenance == name } }
        let colors = names.map { $0 == "Earlier provider" ? Color.secondary : $0 == "Earlier account" ? tint.opacity(0.55) : tint }
        let readout = selectedMarker?.inspectionText ?? selected.map {
            "\($0.sample.time.formatted(date: .abbreviated, time: .shortened)) · \(Int($0.sample.used.rounded()))% used · \($0.provenance.lowercased())"
        } ?? "\(points.count) retained readings · across reset cycles"
        VStack(alignment: .leading, spacing: 4) {
            if compact {
                HStack(spacing: 6) {
                    Text("\(provider.name) · \(label)").font(.system(size: 10, weight: .semibold)).lineLimit(1)
                    if saved { Text("Saved").font(.system(size: 9)).foregroundStyle(.secondary) }
                    Spacer(minLength: 6)
                    Text(readout).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
                        .help(selectedMarker?.detail ?? readout)
                    if !markers.isEmpty {
                        HoverDetails("Resets", width: 350, symbol: "arrow.counterclockwise") {
                            QuotaResetDetails(markers: markers)
                        }.font(.system(size: 9)).foregroundStyle(.secondary).environment(\.inlineHoverDetails, false)
                    }
                }
            } else {
                HStack {
                    Text("\(provider.name) · \(label)").font(.system(size: 10, weight: .semibold))
                    Spacer()
                    if saved { Text("Saved account").font(.system(size: 9)).foregroundStyle(.secondary) }
                    if !markers.isEmpty {
                        HoverDetails("Resets", width: 350, symbol: "arrow.counterclockwise") {
                            QuotaResetDetails(markers: markers)
                        }.font(.system(size: 9)).foregroundStyle(.secondary).environment(\.inlineHoverDetails, false)
                    }
                }
                Text(readout).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
                    .help(selectedMarker?.detail ?? readout)
            }
            if points.isEmpty {
                Text("No retained readings for this account and limit.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: compact ? 54 : 132)
            } else {
                Chart {
                    QuotaResetMarks(markers: markers, range: start...now)
                    ForEach(points) { point in
                        LineMark(x: .value("Time", point.sample.time), y: .value("Used", point.sample.used),
                                 series: .value("Run", point.segment))
                            .foregroundStyle(by: .value("Evidence", point.provenance))
                            .lineStyle(StrokeStyle(lineWidth: 1.5))
                        PointMark(x: .value("Time", point.sample.time), y: .value("Used", point.sample.used))
                            .foregroundStyle(by: .value("Evidence", point.provenance)).symbolSize(10)
                    }
                }
                .chartForegroundStyleScale(domain: names, range: colors)
                .chartXScale(domain: start...now).chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(values: [0, 50, 100]) { value in
                        AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                        AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%").font(.system(size: 9)) }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: now.timeIntervalSince(start) < 2 * 86_400
                        ? .automatic(desiredCount: 5)
                        : .stride(by: .day, count: max(1, Int(now.timeIntervalSince(start) / 86_400) / 6))) { _ in
                        AxisValueLabel(format: now.timeIntervalSince(start) < 2 * 86_400
                            ? .dateTime.hour().minute().locale(chartLocale)
                            : .dateTime.month(.abbreviated).day().locale(chartLocale))
                            .font(.system(size: 9))
                    }
                }
                .chartLegend(position: .bottom, alignment: .leading)
                .chartLegend(compact && names.count <= 1 ? .hidden : .visible)
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        Rectangle().fill(Color.clear).contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let location):
                                    let raw: Date? = proxy.value(atX: location.x - geometry[proxy.plotAreaFrame].origin.x)
                                    let snapped = snapHover(raw, points: points, markers: markers, start: start)
                                    if hovered != snapped { hovered = snapped }
                                case .ended:
                                    if hovered != nil { hovered = nil }
                                }
                            }
                    }
                }
                .focusable().onMoveCommand { direction in
                    let ordered = Array(Set(points.map { $0.sample.time } + markers.map(\.time))).sorted()
                    guard !ordered.isEmpty else { return }
                    let index = hovered.flatMap { ordered.firstIndex(of: $0.time) } ?? ordered.count - 1
                    let nextTime: Date?
                    switch direction {
                    case .left: nextTime = ordered[max(0, index - 1)]
                    case .right: nextTime = ordered[min(ordered.count - 1, index + 1)]
                    default: nextTime = nil
                    }
                    if let nextTime {
                        let snapped = snapHover(nextTime, points: points, markers: markers, start: start)
                        if hovered != snapped { hovered = snapped }
                    }
                }
                .accessibilityLabel("\(provider.name) retained quota history")
                .accessibilityValue(readout).frame(height: compact ? 74 : 150)
            }
        }
    }
}

func quotaPaceKnown(_ window: RateLimitWindow) -> Bool {
    guard let duration = window.windowDurationMins, duration > 0,
          let reset = window.resetsAt, reset.isFinite else { return false }
    return true
}

/// Used % across a window: observed readings, an even-pace reference and a separate cadence forecast.
struct QuotaBurnChart: View {
    let provider: Provider
    let label: String
    let entry: UsageEntry
    let samples: [BurnHistory.Sample]
    var legacyAccount: [BurnHistory.Sample] = []
    var providerReference: [BurnHistory.Sample] = []
    var resetHistory: BurnHistory.DisplayHistory? = nil
    var accountIdentified = true
    let now: Date
    var observedAt: Date? = nil
    let forecast: CadenceForecast
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: HoverTarget?

    private struct Point: Identifiable, Equatable {
        struct ID: Hashable {
            let series: String
            let index: Int
            let time: TimeInterval
        }
        let series: String
        let index: Int
        let time: Date
        let used: Double
        var id: ID { ID(series: series, index: index, time: time.timeIntervalSinceReferenceDate) }
    }

    private enum HoverTarget: Equatable {
        case marker(QuotaResetTimeline.Marker)
        case point(Point)

        var time: Date {
            switch self {
            case .marker(let marker): return marker.time
            case .point(let point): return point.time
            }
        }
    }

    private func snapHover(_ date: Date?, inspected: [Point], markers: [QuotaResetTimeline.Marker],
                           start: Date, end: Date) -> HoverTarget? {
        guard let date else { return nil }
        if let marker = markers.min(by: { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }),
           abs(marker.time.timeIntervalSince(date)) < end.timeIntervalSince(start) / 70 {
            return .marker(marker)
        }
        if let point = inspected.min(by: { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }) {
            return .point(point)
        }
        return nil
    }

    private var geometry: (start: Date, end: Date, used: Double) {
        let window = entry.window
        let used = window.usedPercent ?? 0
        let end = window.resetsAt.map { Date(timeIntervalSince1970: $0) } ?? now.addingTimeInterval(3_600)
        let start = window.windowDurationMins.map { end.addingTimeInterval(-Double($0) * 60) }
            ?? samples.first?.time ?? now.addingTimeInterval(-5 * 3_600)
        return (start, end, used)
    }

    /// Even-pace usage at `time`: the straight line from 0% at the start to 100% at reset.
    private func pace(at time: Date, start: Date, end: Date) -> Double {
        let span = end.timeIntervalSince(start)
        return span > 0 ? min(100, max(0, time.timeIntervalSince(start) / span * 100)) : 0
    }

    var resetEvidence: [QuotaResetTimeline.Marker] {
        let g = geometry
        return QuotaResetTimeline.markers(
            history: resetHistory ?? .init(verified: samples, legacyAccount: legacyAccount, providerReference: providerReference),
            window: entry.window, observedAt: observedAt, range: g.start...g.end, now: now, accountIdentified: accountIdentified)
    }

    var body: some View {
        let g = geometry
        let tint = ActivityPalette.series(provider.colorSlot, scheme)
        let markers = resetEvidence
        let outlook = ResetOutlook.make(window: entry.window, forecast: forecast, observedAt: observedAt,
                                        now: now, accountIdentified: accountIdentified)
        let readings = samples.filter { $0.time >= g.start && $0.time <= min(now, g.end) }
        var actual = readings.enumerated().map { Point(series: "used", index: $0.offset, time: $0.element.time, used: $0.element.used) }
        if let observedAt, observedAt >= g.start, observedAt <= min(now, g.end),
           actual.last.map({ $0.time < observedAt }) ?? true {
            actual.append(Point(series: "used", index: actual.count, time: observedAt, used: g.used))
        }
        let earlier = legacyAccount.filter { $0.time >= g.start && $0.time <= min(now, g.end) }
            .enumerated().map { Point(series: "earlier", index: $0.offset, time: $0.element.time, used: $0.element.used) }
        let reference = providerReference.filter { $0.time >= g.start && $0.time <= min(now, g.end) }
            .enumerated().map { Point(series: "reference", index: $0.offset, time: $0.element.time, used: $0.element.used) }
        let inspected = (reference + earlier + actual).sorted { $0.time < $1.time }
        let paceKnown = quotaPaceKnown(entry.window)
        let paceLine = paceKnown ? [Point(series: "pace", index: 0, time: g.start, used: 0),
                                    Point(series: "pace", index: 1, time: g.end, used: 100)] : []
        // The reading nearest the pointer (recorded readings plus "now").
        let hoverMarker: QuotaResetTimeline.Marker? = {
            if case .marker(let marker) = hovered { return marker }
            return nil
        }()
        let hoverPoint: Point? = {
            if case .point(let point) = hovered { return point }
            return nil
        }()
        let summary: String = {
            if let hoverMarker { return hoverMarker.inspectionText }
            if let point = hoverPoint {
                let delta = point.used - pace(at: point.time, start: g.start, end: g.end)
                let when = point.time.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(chartLocale))
                let provenance = point.series == "reference" ? " · account unverified" : point.series == "earlier" ? " · plan unrecorded" : ""
                return "\(when) · \(Int(point.used.rounded()))% used\(provenance)" + (paceKnown ? " · \(delta >= 0 ? "+" : "")\(Int(delta.rounded())) pts vs pace" : "")
            }
            return outlook.summary
        }()
        return VStack(alignment: .leading, spacing: 4) {
            if compact {
                HStack(spacing: 6) {
                    Image(nsImage: ProviderGlyph.image(provider, size: 11)).frame(width: 11, height: 11)
                    Text("\(provider.name) · \(label)").font(.system(size: 10, weight: .semibold))
                }
                Text(summary).font(.system(size: 10)).monospacedDigit().lineLimit(1)
                    .foregroundStyle(hoverPoint == nil && (forecast.exhausts != nil || g.used >= 100) ? Color.orange : .secondary)
            } else {
                HStack(spacing: 6) {
                    Image(nsImage: ProviderGlyph.image(provider, size: 11)).frame(width: 11, height: 11)
                    Text("\(provider.name) · \(label)").font(.system(size: 10, weight: .semibold))
                    Spacer()
                    Text(summary).font(.system(size: 10)).monospacedDigit().lineLimit(1)
                        .foregroundStyle(hoverPoint == nil && (forecast.exhausts != nil || g.used >= 100) ? Color.orange : .secondary)
                }
            }
            Chart {
                QuotaResetMarks(markers: markers, range: g.start...g.end)
                ForEach(reference) { point in
                    LineMark(x: .value("Time", point.time), y: .value("Used", point.used), series: .value("Series", "reference"))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [2, 4]))
                    PointMark(x: .value("Time", point.time), y: .value("Used", point.used))
                        .foregroundStyle(Color.secondary.opacity(0.6)).symbolSize(6)
                }
                ForEach(earlier + (earlier.isEmpty ? [] : Array(actual.prefix(1)))) { point in
                    LineMark(x: .value("Time", point.time), y: .value("Used", point.used), series: .value("Series", "earlier"))
                        .foregroundStyle(tint.opacity(0.65)).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [2, 3]))
                }
                ForEach(actual) { point in
                    AreaMark(x: .value("Time", point.time), y: .value("Used", point.used))
                        .foregroundStyle(tint.opacity(0.14)).interpolationMethod(.monotone)
                    LineMark(x: .value("Time", point.time), y: .value("Used", point.used), series: .value("Series", "used"))
                        .foregroundStyle(tint).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                }
                ForEach(readings.indices, id: \.self) { index in
                    PointMark(x: .value("Time", readings[index].time), y: .value("Used", readings[index].used))
                        .foregroundStyle(tint).symbolSize(12)
                }
                ForEach(paceLine) { point in
                    LineMark(x: .value("Time", point.time), y: .value("Used", point.used), series: .value("Series", "pace"))
                        .foregroundStyle(Color.secondary.opacity(0.6)).lineStyle(StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round, dash: [3, 3]))
                }
                ForEach(forecast.points) { point in
                    LineMark(x: .value("Time", point.time), y: .value("Used", point.used), series: .value("Series", "forecast"))
                        .foregroundStyle(tint.opacity(0.8)).lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [5, 3]))
                }
                RuleMark(x: .value("Now", now)).foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                if let last = actual.last {
                    PointMark(x: .value("Time", last.time), y: .value("Used", last.used)).foregroundStyle(tint).symbolSize(28)
                }
                if let exhausts = forecast.exhausts {
                    PointMark(x: .value("Time", exhausts), y: .value("Used", 100)).foregroundStyle(Color.orange).symbolSize(24)
                }
                if let point = hoverPoint {
                    RuleMark(x: .value("Hover", point.time)).foregroundStyle(Color.primary.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round, dash: [2, 2]))
                    PointMark(x: .value("Time", point.time), y: .value("Used", point.used))
                        .foregroundStyle(Color.primary).symbolSize(36)
                }
            }
            .chartXScale(domain: g.start...g.end)
            .chartYScale(domain: 0...100)
            .chartYAxis {
                AxisMarks(values: [0, 25, 50, 75, 100]) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.08))
                    AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%").font(.system(size: 9)) }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: compact ? 3 : 5)) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.05))
                    AxisValueLabel(format: g.end.timeIntervalSince(g.start) > 2 * 86_400
                                   ? .dateTime.weekday(.abbreviated).hour().locale(chartLocale)
                                   : .dateTime.hour().minute().locale(chartLocale))
                        .font(.system(size: 9))
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(Color.clear).contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let location):
                                    let origin = geometry[proxy.plotAreaFrame].origin
                                    let raw: Date? = proxy.value(atX: location.x - origin.x)
                                    let snapped = snapHover(raw, inspected: inspected, markers: markers, start: g.start, end: g.end)
                                    if hovered != snapped { hovered = snapped }
                                case .ended:
                                    if hovered != nil { hovered = nil }
                                }
                            }
                        if let reset = markers.first(where: { $0.scheduleState == .upcoming }),
                           let x = proxy.position(forX: reset.time) {
                            Text(reset.readingIsStale ? "Saved reset" : "Reset")
                                .font(.system(size: 8)).foregroundStyle(.secondary)
                                .padding(.horizontal, 2)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 2))
                                .frame(width: 70, alignment: .trailing)
                                .position(x: geometry[proxy.plotAreaFrame].origin.x + x - 38,
                                          y: geometry[proxy.plotAreaFrame].origin.y + 9)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                }
            }
            .focusable()
            .onMoveCommand { direction in
                let points = Array(Set(inspected.map(\.time) + markers.map(\.time))).sorted()
                guard !points.isEmpty else { return }
                let selected = hovered.flatMap { target in points.firstIndex { abs($0.timeIntervalSince(target.time)) < 1 } }
                    ?? points.count - 1
                let nextTime: Date?
                switch direction {
                case .left: nextTime = points[max(0, selected - 1)]
                case .right: nextTime = points[min(points.count - 1, selected + 1)]
                default: nextTime = nil
                }
                if let nextTime {
                    let snapped = snapHover(nextTime, inspected: inspected, markers: markers, start: g.start, end: g.end)
                    if hovered != snapped { hovered = snapped }
                }
            }
            .accessibilityLabel("\(provider.name) quota burn")
            .accessibilityValue(summary)
            .frame(height: compact ? 84 : 132)
            HStack(spacing: compact ? 6 : 12) {
                legend(tint, dashed: false, "Used")
                if !earlier.isEmpty || !reference.isEmpty { legend(Color.secondary, dashed: true, "Earlier") }
                if paceKnown { legend(Color.secondary, dashed: true, "Even pace") }
                if !forecast.points.isEmpty { legend(tint, dashed: true, "Forecast") }
                Spacer(minLength: 2)
                HoverDetails("Outlook", width: 350, symbol: "info.circle") {
                    VStack(alignment: .leading, spacing: 6) {
                        ResetOutlookDetails(outlook: outlook)
                        Divider()
                        Text("\(readings.count) \(accountIdentified ? "account" : "provider") readings · \(forecast.coveredHours) measured hours across \(forecast.observedDays) days.")
                        if !earlier.isEmpty { Text("\(earlier.count) earlier account readings; plan was not recorded. Display only.") }
                        if !reference.isEmpty { Text("\(reference.count) earlier provider readings; account is unverified. Display only.") }
                        if !accountIdentified { Text("Forecast unavailable until the provider supplies a verified account identity.") }
                        else if forecast.uncoveredFutureHours > 0 { Text("\(forecast.uncoveredFutureHours) future hours lack repeated coverage. The forecast stops at the first gap.") }
                        Text("Forecasts use observed quota changes. Even pace is a reference based on the window duration.")
                        if let observedAt { Text("Last reading: \(observedAt.formatted(date: .abbreviated, time: .shortened))") }
                        if !markers.isEmpty { Divider(); QuotaResetDetails(markers: markers) }
                        if provider == .codex { Divider(); GlobalResetPredictorLinks() }
                    }.font(.system(size: 11))
                }.font(.system(size: 9)).foregroundStyle(.secondary).environment(\.inlineHoverDetails, false)
            }
        }
    }

    private func legend(_ color: Color, dashed: Bool, _ text: String) -> some View {
        HStack(spacing: 4) {
            Path { path in path.move(to: CGPoint(x: 0, y: 4)); path.addLine(to: CGPoint(x: 14, y: 4)) }
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: dashed ? [3, 2] : []))
                .frame(width: 14, height: 8)
            Text(text).font(.system(size: 9)).foregroundStyle(.secondary)
        }
    }
}

/// Normalize aliases before ranking, so legend identities and stacked bars agree.
struct BurnModelSeries {
    let names: [String]
    let bars: [(start: Date, series: String, tokens: Int64)]
    let remaining: [ActivityBarData.Contributor]
    let details: [Date: [String: Int64]]

    init(_ raw: [ActivityStore.BurnBar]) {
        func displayName(_ name: String) -> String {
            if activitySeriesIsRemainder(name) { return name }
            if let provider = Provider.allCases.first(where: { name == "\($0.name) unattributed" }) {
                return ActivityRemainder(provider: provider, reason: provider == .codex ? .accountTotalOnly : .modelNotRecorded).key
            }
            return modelDisplayName(name)
        }
        var totals: [String: Int64] = [:]
        for bar in raw { totals[displayName(bar.series), default: 0] += bar.tokens }
        let ranked = totals.filter { !activitySeriesIsRemainder($0.key) }
        let top = ranked.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(6).map(\.key)
        remaining = ranked.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .dropFirst(top.count).map { .init(name: $0.key, tokens: $0.value) }
        var original: [Date: [String: Int64]] = [:]
        var merged: [Date: [String: Int64]] = [:]
        for bar in raw {
            let display = displayName(bar.series)
            original[bar.start, default: [:]][display, default: 0] += bar.tokens
            let name = activitySeriesIsRemainder(display) || top.contains(display) ? display : "Other"
            merged[bar.start, default: [:]][name, default: 0] += bar.tokens
        }
        details = original
        bars = merged.flatMap { date, series in
            series.map { (start: date, series: $0.key, tokens: $0.value) }
        }.sorted { ($0.start, $0.series) < ($1.start, $1.series) }
        names = top + (ranked.count > top.count ? ["Other"] : []) + totals.keys.filter(activitySeriesIsRemainder).sorted()
    }
}

/// Include idle intervals in the displayed range, instead of joining unrelated bursts.
func burnBucketTotals(_ observed: [Date: Int64], since: Date, now: Date, seconds: TimeInterval, calendar: Calendar = .current) -> [Date: Int64] {
    guard seconds > 0, since <= now else { return [:] }
    var totals: [Date: Int64] = [:]
    var date = burnBucketStart(since, minutes: Int(seconds / 60), calendar: calendar)
    while date <= now {
        totals[date] = observed[date] ?? 0
        date = seconds >= 86_400
            ? calendar.date(byAdding: .day, value: 1, to: date)!
            : date.addingTimeInterval(seconds)
    }
    return totals
}

func burnBucketStart(_ date: Date, minutes: Int, calendar: Calendar = .current) -> Date {
    if minutes >= 1440 { return calendar.startOfDay(for: date) }
    let seconds = Double(minutes * 60)
    return Date(timeIntervalSince1970: (date.timeIntervalSince1970 / seconds).rounded(.down) * seconds)
}

/// Group daily bars for long spans without losing tokens or creating an unbounded chart.
func groupedDailyBurnBars(_ bars: [ActivityStore.BurnBar], since: Date, through now: Date,
                          maximumBuckets: Int = 120, calendar: Calendar = .current) -> (bars: [ActivityStore.BurnBar], days: Int) {
    let dayCount = max(1, (calendar.dateComponents([.day], from: calendar.startOfDay(for: since),
                                                  to: calendar.startOfDay(for: now)).day ?? 0) + 1)
    let days = max(1, (dayCount + max(1, maximumBuckets) - 1) / max(1, maximumBuckets))
    guard days > 1 else { return (bars, 1) }
    var totals: [Date: [String: (Provider, Int64)]] = [:]
    for bar in bars {
        let offset = calendar.dateComponents([.day], from: calendar.startOfDay(for: since), to: bar.start).day ?? 0
        guard offset >= 0, let start = calendar.date(byAdding: .day, value: offset / days * days,
                                                    to: calendar.startOfDay(for: since)) else { continue }
        let previous = totals[start]?[bar.series]?.1 ?? 0
        totals[start, default: [:]][bar.series] = (bar.provider, previous + bar.tokens)
    }
    return (totals.flatMap { start, values in values.map {
        ActivityStore.BurnBar(start: start, series: $0.key, provider: $0.value.0, tokens: $0.value.1)
    } }.sorted { ($0.start, $0.series) < ($1.start, $1.series) }, days)
}

func localCoverageSummary(_ coverage: [Provider: String], providers: [Provider]) -> String? {
    let problems = providers.filter { $0 == .claude || $0 == .codex }.compactMap { provider in
        coverage[provider].map { "\(provider.name): \($0)" }
    }
    return problems.isEmpty ? nil : problems.joined(separator: "; ")
}

/// Only a recent, complete read of every selected source can establish idle zero buckets.
/// Existing nonzero observations remain visible when coverage is uncertain.

func burnKnownTotals(_ observed: [Date: Int64], since: Date, now: Date, seconds: TimeInterval,
                     knownThrough: Date?, calendar: Calendar = .current) -> [Date: Int64] {
    guard let knownThrough else { return observed }
    var totals = observed
    totals.merge(burnBucketTotals(observed, since: since, now: min(now, knownThrough), seconds: seconds,
                                  calendar: calendar)) { observed, _ in observed }
    return totals
}

/// Only complete buckets inside explicit scan intervals may become zeros or connected lines.
func burnCoveredRuns(since: Date, now: Date, minutes: Int, days: Int = 1,
                     coverage: ActivityCoverageAssessment, calendar: Calendar = .current) -> [Date: Int] {
    var result: [Date: Int] = [:]
    var cursor = burnBucketStart(since, minutes: minutes, calendar: calendar)
    var previousCovered = false
    var run = 0
    while cursor < now {
        let end = minutes >= 1440 ? calendar.date(byAdding: .day, value: days, to: cursor)!
            : cursor.addingTimeInterval(Double(minutes * 60))
        guard end > cursor else { break }
        let covered = coverage.contains(since: cursor, through: min(end, now))
        if covered {
            if !previousCovered { run += 1 }
            result[cursor] = run
        }
        previousCovered = covered
        cursor = end
    }
    return result
}

/// Token burn across hours to months, with independent retained granularity and bar/line styles.
/// The current bucket covers only elapsed time; a morning daily point must not sit at noon.
func burnPlotTime(_ start: Date, minutes: Int, days: Int = 1, now: Date,
                  fraction: Double = 0.5, calendar: Calendar = .current) -> Date {
    let end = minutes == 1440 ? calendar.date(byAdding: .day, value: days, to: start)!
        : start.addingTimeInterval(Double(minutes * 60))
    return start.addingTimeInterval(max(0, min(end, now).timeIntervalSince(start)) * fraction)
}

struct TokenBurnChart: View {
    enum Range: String, CaseIterable, Identifiable {
        case sixHours = "6H", day = "24H", week = "7D", month = "30D", quarter = "90D", all = "All"
        var id: String { rawValue }
        var span: TimeInterval {
            switch self {
            case .sixHours: return 6 * 3_600
            case .day: return 24 * 3_600
            case .week: return 7 * 86_400
            case .month: return 30 * 86_400
            case .quarter: return 90 * 86_400
            case .all: return 0
            }
        }
        var bucketMinutes: Int { self == .sixHours ? 5 : (self == .day ? 15 : (self == .week ? 60 : 1440)) }
        var resolutions: [Int] { self == .all ? [1440] : (span <= 48 * 3_600 ? [5, 15, 60] : (span <= 90 * 86_400 ? [60, 1440] : [1440])) }
        func resolution(_ requested: Int) -> Int { resolutions.contains(requested) ? requested : bucketMinutes }

    }

    @ObservedObject var activity: ActivityStore
    let enabled: Set<Provider>
    let now: Date
    let compact: Bool
    /// Resets to mark on the chart for its displayed range (`ChartResets`); the owner supplies them
    /// from retained quota history and announcements, so this view reads no provider itself.
    let resetEvents: ((ClosedRange<Date>) -> [ChartResetEvent])?
    init(activity: ActivityStore, enabled: Set<Provider>, now: Date, compact: Bool = false,
         resetEvents: ((ClosedRange<Date>) -> [ChartResetEvent])? = nil) {
        self.activity = activity
        self.enabled = enabled
        self.now = now
        self.compact = compact
        self.resetEvents = resetEvents
    }
    private struct HoverSelection: Equatable {
        let start: Date?
        let reset: ChartResetEvent?
    }

    @Environment(\.colorScheme) private var scheme
    @State private var hovered: HoverSelection?
    @AppStorage("burnRange") private var range: Range = .day
    @AppStorage("burnByModel") private var byModel = false
    @AppStorage("burnGranularityMinutes") private var requestedMinutes = 0
    @AppStorage("burnChartStyle") private var chartStyle: TokenChartStyle = .bars

    private var minutes: Int { range.resolution(requestedMinutes) }

    private func snapHover(_ date: Date?, starts: [Date], drawnResets: [ChartResetEvent],
                           bucketMinutes: Int, resetBucketMinutes: Int) -> HoverSelection? {
        guard let date else { return nil }
        let start = range == .all ? starts.last(where: { $0 <= date }) : burnBucketStart(date, minutes: bucketMinutes)
        let reset = ChartResets.nearest(drawnResets, to: date, bucketMinutes: resetBucketMinutes)
        guard start != nil || reset != nil else { return nil }
        return HoverSelection(start: start, reset: reset)
    }
    private var chartOptions: some View {
        HoverDetails("Chart options", width: 320, symbol: "slider.horizontal.3") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Split", selection: $byModel) {
                    Text("Provider").tag(false)
                    Text("Model").tag(true)
                }.pickerStyle(.segmented).disabled(minutes == 60)
                if minutes == 60 {
                    Text("Hourly history shows provider totals. Choose minute or daily detail for models.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Picker("Style", selection: $chartStyle) {
                    ForEach([TokenChartStyle.bars, .lines]) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                Picker("Bucket size", selection: Binding(get: { requestedMinutes == 0 || range.resolutions.contains(requestedMinutes) ? requestedMinutes : 0 }, set: { requestedMinutes = $0 })) {
                    Text("Auto").tag(0)
                    ForEach(range.resolutions, id: \.self) { value in
                        Text(value == 1440 ? "1 day" : value == 60 ? "1 hour" : "\(value) min").tag(value)
                    }
                }.pickerStyle(.segmented)
            }.controlSize(.small)
        }.font(.system(size: 10)).foregroundStyle(.secondary)
    }

    /// Labeled, so "Tokens from: Codex" never reads as the limits selector above it.
    private var scopePicker: some View {
        Picker("Tokens from", selection: $activity.scope) {
            Text("All sources").tag(Optional<Provider>.none)
            ForEach(activity.providers(enabled: enabled)) { Text($0.name).tag(Optional($0)) }
        }.pickerStyle(.menu).controlSize(.small).fixedSize()
            .help("Which provider logs the token chart reads. Separate from the limits chosen above.")
    }

    private func resetRule(_ event: ChartResetEvent, color: Color) -> some ChartContent {
        RuleMark(x: .value("Reset", event.time))
            .foregroundStyle(event.isUniversal ? color : color.opacity(0.7))
            .lineStyle(event.isUniversal ? StrokeStyle(lineWidth: 1.6) : StrokeStyle(lineWidth: 1, dash: event.kind == .usageDrop ? [2, 2] : [5, 3]))
            .accessibilityLabel(event.summary(now: now))
    }

    private struct Segment: Identifiable {
        let id: Int
        let start: Date
        let x0: Date
        let x1: Date
        let y0: Double
        let y1: Double
        let series: String
    }

    private struct Rate: Identifiable {
        var id: Date { start }
        let start: Date
        let tokens: Double
        let run: Int
    }

    private func segmentMark(_ bar: Segment, dimmed: Bool) -> some ChartContent {
        let start: PlottableValue<Date> = .value("Start", bar.x0)
        let end: PlottableValue<Date> = .value("End", bar.x1)
        let base: PlottableValue<Double> = .value("Base", bar.y0)
        let top: PlottableValue<Double> = .value("Top", bar.y1)
        return RectangleMark(xStart: start, xEnd: end, yStart: base, yEnd: top)
            .cornerRadius(3)
            .foregroundStyle(by: .value("Series", bar.series))
            .opacity(dimmed ? 0.4 : 1)
    }

    private func seriesLine(_ date: Date, series: String, tokens: Int64, days: Int, run: Int) -> some ChartContent {
        LineMark(x: .value("Time", burnPlotTime(date, minutes: minutes, days: days, now: now)), y: .value("Tokens", tokens),
                 series: .value("Run", "\(series)/\(run)"))
            .foregroundStyle(by: .value("Series", series))
            .interpolationMethod(.monotone)
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            .symbol(.circle).symbolSize(10)
    }

    private func rateMark(_ point: Rate, days: Int) -> some ChartContent {
        LineMark(x: .value("Time", burnPlotTime(point.start, minutes: minutes, days: days, now: now)), y: .value("Tokens", point.tokens),
                 series: .value("Line", "rate/\(point.run)"))
            .foregroundStyle(Color.primary.opacity(0.4))
            .lineStyle(StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
            .interpolationMethod(.monotone)
    }

    var body: some View {
        let grouped = byModel && minutes != 60
        let oldestDay = activity.daily(enabled: enabled).keys.min()
        let oldest = oldestDay.flatMap { hourDate($0 + "T00", calendar: .current) }
        let since = range == .all ? (oldest ?? Calendar.current.startOfDay(for: now)) : minutes == 1440
            ? Calendar.current.startOfDay(for: daysAgo(max(0, Int(range.span / 86_400) - 1), from: now))
            : now.addingTimeInterval(-range.span)
        let alignedSince = burnBucketStart(since, minutes: minutes)
        let raw = activity.burnBars(enabled: enabled, since: alignedSince, bucketMinutes: minutes, byModel: grouped)
            .filter { $0.start <= now }
        let providers = activity.selectedProviders(enabled: enabled)
        let coverage = activity.coverage(enabled: enabled, since: alignedSince, through: now,
                                         bucketMinutes: minutes, now: now)
        let display: (bars: [ActivityStore.BurnBar], days: Int) = range == .all
            ? groupedDailyBurnBars(raw, since: since, through: now) : (raw, 1)
        let models = BurnModelSeries(display.bars)
        let bars = grouped ? models.bars : display.bars.map { (start: $0.start, series: $0.series, tokens: $0.tokens) }
        let slots = activity.colorSlots(enabled: enabled, now: now)
        let displaySlots = Dictionary(slots.map { (modelDisplayName($0.key), $0.value) }, uniquingKeysWith: min)
        let seriesNames = grouped ? models.names
            : Provider.allCases.map(\.name).filter { name in bars.contains { $0.series == name } }
        let colors: [Color] = grouped
            ? seriesNames.enumerated().map { index, name in
                (name == "Other" || activitySeriesIsRemainder(name)) ? Color.secondary.opacity(0.5) : ActivityPalette.series(displaySlots[name] ?? index, scheme)
            }
            : seriesNames.compactMap { name in Provider.allCases.first { $0.name == name } }.map { ActivityPalette.series($0.colorSlot, scheme) }
        var totals: [Date: Int64] = [:]
        var seriesTotals: [Date: [String: Int64]] = [:]
        var stacked: [Segment] = []
        let order = Dictionary(uniqueKeysWithValues: seriesNames.enumerated().map { ($1, $0) })
        for bar in bars.sorted(by: { ($0.start, order[$0.series] ?? 99) < ($1.start, order[$1.series] ?? 99) }) {
            let base = Double(totals[bar.start] ?? 0)
            stacked.append(Segment(id: stacked.count, start: bar.start,
                                   x0: burnPlotTime(bar.start, minutes: minutes, days: display.days, now: now, fraction: 0.08),
                                   x1: burnPlotTime(bar.start, minutes: minutes, days: display.days, now: now, fraction: 0.92),
                                   y0: base, y1: base + Double(bar.tokens), series: bar.series))
            totals[bar.start, default: 0] += bar.tokens
            seriesTotals[bar.start, default: [:]][bar.series, default: 0] += bar.tokens
        }
        let runs = burnCoveredRuns(since: alignedSince, now: now, minutes: minutes, days: display.days, coverage: coverage)
        for start in runs.keys where totals[start] == nil { totals[start] = 0 }
        let starts = totals.keys.sorted()
        // Historical gaps do not erase later supported runs, and never become zero activity.
        let rate: [Rate] = starts.indices.compactMap { index in
            guard let run = runs[starts[index]] else { return nil }
            let window = starts[max(0, index - 1)...min(starts.count - 1, index + 1)].filter { runs[$0] == run }
            return Rate(start: starts[index], tokens: Double(window.reduce(0) { $0 + (totals[$1] ?? 0) }) / Double(window.count), run: run)
        }
        let hoveredStart = hovered?.start
        let perUnit = minutes == 1440 ? 1.0 : 60.0 / Double(minutes)
        let bucketLabel = display.days > 1 ? "\(display.days) days" : (minutes == 1440 ? "day" : (minutes == 60 ? "hour" : "\(minutes) min"))
        // Resets over the same range, so burn reads against the limits it draws on. Computed once per
        // render from history the panel already holds; past ones draw as rules, the next are listed.
        let resets = resetEvents?(alignedSince...now) ?? []
        let drawnResets = ChartResets.drawn(resets, now: now)
        let nextResets = ChartResets.upcomingSummary(resets, now: now)
        let resetBucketMinutes = display.days > 1 ? display.days * 1440 : minutes
        let hoveredReset = hovered?.reset
        let readout: String = {
            if let reset = hoveredReset { return reset.summary(now: now) }
            if let start = hoveredStart, let total = totals[start] {
                let split = bars.filter { $0.start == start }.sorted { $0.tokens > $1.tokens }.prefix(4)
                    .map { "\(activitySeriesLabel($0.series)) \(tokenAmount($0.tokens))" }.joined(separator: " · ")
                let when = minutes == 1440
                    ? start.formatted(.dateTime.month(.abbreviated).day().year().locale(chartLocale))
                    : start.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(chartLocale))
                let qualifier = coverage.knownThrough == nil ? " observed" : " as of last read"
                return "\(when) · \(tokenAmount(total))\(qualifier)" + (split.isEmpty ? "" : " — \(split)")
            }
            guard let latest = starts.last.flatMap({ totals[$0] }) else { return "Activity coverage unknown" }
            let peak = totals.values.max() ?? 0
            let prefix = coverage.knownThrough == nil ? "Observed \(bucketLabel)" : "Last read \(bucketLabel)"
            return "\(prefix) \(tokenAmount(latest)) · \(range.rawValue) \(tokenAmount(totals.values.reduce(0, +))) · peak \(tokenAmount(Int64(Double(peak) * perUnit)))/\(display.days > 1 ? bucketLabel : minutes == 1440 ? "day" : "h")"
        }()
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Tokens / \(bucketLabel)").font(.system(size: 10, weight: .semibold))
                Spacer(minLength: 4)
                scopePicker
                chartOptions
            }
            rangePicker
            Text(activity.deviceScopeLabel + (activity.isDeviceScoped ? " · device logs" : " · combined activity")
                 + (activity.deviceOverlapNotice.map { " · " + $0 } ?? ""))
                .font(.system(size: 9)).foregroundStyle(.secondary)
            if !activity.isDeviceScoped && activity.codexAccount != nil && providers.contains(.codex) {
                HStack(spacing: 5) {
                    Text(minutes < 1440 ? "Login detail unavailable" : "Selected login · daily totals")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                    Button("All accounts") { activity.codexAccount = nil }
                        .font(.system(size: 9)).buttonStyle(.borderless)
                }
            }
            if !coverage.problems.isEmpty {
                HoverDetails("History coverage", symbol: "info.circle") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(coverage.problems, id: \.self) { Text($0) }
                        Text("Source totals without matching detail stay separate. Daily totals are never spread into invented hourly activity.")
                    }.font(.system(size: 11))
                }.font(.system(size: 9)).foregroundStyle(.secondary)
            }
            if !providers.isEmpty && !bars.isEmpty {
                Text(readout).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                    .lineLimit(compact ? 2 : 1).fixedSize(horizontal: false, vertical: true)
            }
            if let nextResets {
                Label(nextResets, systemImage: "arrow.counterclockwise")
                    .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                    .lineLimit(compact ? 3 : 2).fixedSize(horizontal: false, vertical: true)
                    .help("Provider-reported reset deadlines for the headline limits. Use the headroom before a reset; nothing carries over.")
            }
            if grouped, !models.remaining.isEmpty {
                DisclosureGroup("Remaining \(models.remaining.count) models") {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(models.remaining) { contributor in
                                HStack {
                                    Text(contributor.name).fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 8)
                                    Text(tokenAmount(contributor.tokens)).monospacedDigit().help("\(contributor.tokens) tokens")
                                }
                            }
                        }
                    }.frame(maxHeight: 120)
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if grouped, let start = hoveredStart, let detail = models.details[start] {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(detail.sorted { $0.value > $1.value }, id: \.key) { name, tokens in
                            HStack(alignment: .top) {
                                Text(activitySeriesLabel(name)).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                Text(tokens.formatted()).monospacedDigit()
                            }
                        }
                    }
                }.font(.system(size: 11)).frame(maxHeight: 100)
            }
            if bars.isEmpty {
                Text(providers.isEmpty ? "Token activity is available for Codex, Claude and Cursor."
                     : coverage.knownThrough == nil
                       ? (activity.loading.isEmpty ? "Activity coverage unknown in this range." : "Reading token activity…")
                       : "No token activity in this range.").font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 132, alignment: .center)
            } else {
                Chart {
                    // Reset rules sit behind the bars in the provider's colour: dashed for a reported
                    // deadline, dotted for a usage drop, solid for a reset announced to everyone.
                    ForEach(drawnResets) { event in
                        resetRule(event, color: ActivityPalette.series(event.provider.colorSlot, scheme))
                    }
                    // Each segment spans its whole bucket (small gap between buckets), stacked in legend
                    // order so colours sit in the same place in every bar.
                    if chartStyle == .bars {
                        ForEach(stacked) { bar in
                            segmentMark(bar, dimmed: hoveredStart != nil && hoveredStart != bar.start)
                        }
                        ForEach(rate) { point in rateMark(point, days: display.days) }
                    } else {
                        ForEach(stacked.filter { runs[$0.start] == nil }) { bar in
                            PointMark(x: .value("Time", burnPlotTime(bar.start, minutes: minutes, days: display.days, now: now)),
                                      y: .value("Tokens", bar.y1 - bar.y0))
                                .foregroundStyle(by: .value("Series", bar.series))
                        }
                        ForEach(seriesNames, id: \.self) { name in
                            ForEach(starts.filter { runs[$0] != nil }, id: \.self) { start in
                                seriesLine(start, series: name, tokens: seriesTotals[start]?[name] ?? 0,
                                           days: display.days, run: runs[start]!)
                            }
                        }
                    }
                }
                .chartForegroundStyleScale(domain: seriesNames, range: colors)
                .chartXScale(domain: alignedSince...now)
                .chartYAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.08))
                        AxisValueLabel { Text(tokenAmount(Int64(value.as(Double.self) ?? 0))).font(.system(size: 9)) }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: range == .all || range.span >= 7 * 86_400 ? 7 : 6)) { _ in
                        AxisValueLabel(format: range == .all || range.span >= 7 * 86_400 ? .dateTime.month(.abbreviated).day().locale(chartLocale)
                                                              : .dateTime.hour().minute().locale(chartLocale))
                            .font(.system(size: 9))
                    }
                }
                .chartLegend(position: .bottom, alignment: .leading, spacing: 4) {
                    VStack(alignment: .leading, spacing: 3) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), alignment: .leading)], alignment: .leading, spacing: 3) {
                            ForEach(Array(seriesNames.enumerated()), id: \.element) { index, name in
                                HStack(spacing: 4) {
                                    Circle().fill(colors[index]).frame(width: 6, height: 6)
                                    Text(activitySeriesLabel(name)).lineLimit(1)
                                }.font(.system(size: 9)).foregroundStyle(.secondary)
                                    .help(ActivityRemainder(key: name)?.explanation ?? "")
                            }
                        }
                        if !drawnResets.isEmpty {
                            Text("Rules mark resets in the provider's color: dashed reported deadline, dotted usage drop, solid reset for everyone. Hover one for details.")
                                .font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        Rectangle().fill(Color.clear).contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let location):
                                    let origin = geometry[proxy.plotAreaFrame].origin
                                    let raw: Date? = proxy.value(atX: location.x - origin.x)
                                    let snapped = snapHover(raw, starts: starts, drawnResets: drawnResets,
                                                            bucketMinutes: minutes, resetBucketMinutes: resetBucketMinutes)
                                    if hovered != snapped { hovered = snapped }
                                case .ended:
                                    if hovered != nil { hovered = nil }
                                }
                            }
                    }
                }
                .focusable()
                .onMoveCommand { direction in
                    guard !starts.isEmpty else { return }
                    let selected = starts.firstIndex(of: hoveredStart ?? starts.last!) ?? starts.count - 1
                    let nextStart: Date?
                    switch direction {
                    case .left: nextStart = starts[max(0, selected - 1)]
                    case .right: nextStart = starts[min(starts.count - 1, selected + 1)]
                    default: nextStart = nil
                    }
                    if let nextStart {
                        let snapped = snapHover(nextStart, starts: starts, drawnResets: drawnResets,
                                                bucketMinutes: minutes, resetBucketMinutes: resetBucketMinutes)
                        if hovered != snapped { hovered = snapped }
                    }
                }
                .accessibilityLabel("Token burn")
                .accessibilityValue(readout)
                .frame(height: 132)
            }
        }
    }

    private var rangePicker: some View {
                Picker("Range", selection: $range) {
                    ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.mini)
                    .accessibilityLabel("Token burn range")
    }
}
