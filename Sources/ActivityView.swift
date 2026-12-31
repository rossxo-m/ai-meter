import AppKit
import SwiftUI

private func hex(_ value: UInt32) -> Color {
    Color(.sRGB, red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255,
          blue: Double(value & 0xFF) / 255, opacity: 1)
}

/// Validated categorical slots (fixed order, never cycled) and a one-hue blue ramp for magnitude.
enum ActivityPalette {
    static let lightSeries: [UInt32] = [0x2a78d6, 0xeb6834, 0x1baf7a, 0xeda100, 0xe87ba4, 0x008300, 0x4a3aa7]
    static let darkSeries: [UInt32] = [0x3987e5, 0xd95926, 0x199e70, 0xc98500, 0xd55181, 0x008300, 0x9085e9]
    /// Near zero recedes toward the surface in both modes.
    static let lightRamp: [UInt32] = [0xcde2fb, 0x86b6ef, 0x3987e5, 0x1c5cab]
    static let darkRamp: [UInt32] = [0x104281, 0x256abf, 0x3987e5, 0x86b6ef]

    static func series(_ slot: Int?, _ scheme: ColorScheme) -> Color {
        guard let slot, slot < lightSeries.count else { return Color.secondary.opacity(0.5) }
        return hex(scheme == .dark ? darkSeries[slot] : lightSeries[slot])
    }

    static func level(_ level: Int, _ scheme: ColorScheme) -> Color {
        guard level > 0 else { return Color.primary.opacity(scheme == .dark ? 0.09 : 0.06) }
        let ramp = scheme == .dark ? darkRamp : lightRamp
        return hex(ramp[min(level, ramp.count) - 1])
    }
}

/// Coalesces requests to one active worker plus the latest requested revision.
@MainActor
private final class RetainedEvidencePreparation: ObservableObject {
    @Published var rows: [ActivityStore.RetainedDayRow] = []
    @Published var loading = false
    private var generation = 0
    private var running = false
    private var pending: (Int, [ActivityStore.RetainedDayInput])?
    private let queue = DispatchQueue(label: "activity.retained-evidence", qos: .utility)

    func request(_ inputs: [ActivityStore.RetainedDayInput]?) {
        generation += 1
        rows = []
        loading = inputs != nil
        pending = inputs.map { (generation, $0) }
        start()
    }
    private func start() {
        guard !running, let (revision, inputs) = pending else { return }
        pending = nil
        running = true
        queue.async { [weak self] in
            let rows = ActivityStore.prepareRetainedDayRows(inputs)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.running = false
                if self.generation == revision { self.rows = rows; self.loading = false }
                self.start()
            }
        }
    }
}

private struct RetainedEvidenceRow: View {
    let row: ActivityStore.RetainedDayRow
    @Environment(\.hideAccountEmails) private var hideEmails
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(AccountPrivacy.redact("\(row.label) · \(row.totalKnown ? row.total.formatted() + " tokens" : "token total unknown") · \(row.source)", hide: hideEmails), isExpanded: $expanded) {
            if expanded {
                Text(row.basis).textSelection(.enabled)
                ForEach(row.models.keys.sorted(), id: \.self) { model in
                    if let c = row.models[model] {
                        Text("\(model): input \(c.input), output \(c.output), cache read \(c.cacheRead), cache write \(c.cacheWrite), requests \(c.requests), cents \(c.cents.formatted())")
                    }
                }
                ForEach(row.accountingDetails.keys.sorted(), id: \.self) { name in
                    Text("\(name): \(row.accountingDetails[name, default: 0].formatted()) original count")
                }
                ForEach(row.projects.keys.sorted(), id: \.self) { project in
                    Text("\(project): \(row.projects[project, default: 0].formatted()) tokens")
                }
            }
        }.font(.caption)
    }
}

/// Full-width tracker under the provider columns: totals, calendar and model spread.
struct ActivitySection: View {
    @Environment(\.hideAccountEmails) private var hideEmails
    @ObservedObject var activity: ActivityStore
    @ObservedObject var accounts: AccountCache
    let enabled: Set<Provider>
    let width: CGFloat
    let now: Date
    var compact = false
    var expanded = false
    var standardCompact = false
    var capabilities: ModelCapabilities? = nil
    var plans: [Provider: String] = [:]
    @State private var dataSourcesExpanded = false
    @State private var retainedExpanded = false
    @State private var retainedLimit = 200
    @StateObject private var retainedPreparation = RetainedEvidencePreparation()
    @StateObject private var rowPreparation = ActivityTimelineCache()
    @AppStorage("activitySplit") private var barSplit: ActivitySplit = .models
    @AppStorage("activityBucketMinutes") private var requestedMinutes = 0
    #if METER_TESTS
    private(set) var retainedTestState = false
    mutating func useRetainedEvidenceForTests(expanded: Bool, preparedRows: [ActivityStore.RetainedDayRow]? = nil,
                                              loading: Bool = false, limit: Int = 200) {
        _dataSourcesExpanded = State(initialValue: expanded)
        _retainedExpanded = State(initialValue: expanded)
        _retainedLimit = State(initialValue: limit)
        if let preparedRows {
            let preparation = RetainedEvidencePreparation()
            preparation.rows = preparedRows
            preparation.loading = loading
            _retainedPreparation = StateObject(wrappedValue: preparation)
            retainedTestState = true
        }
    }
    mutating func usePreferencesForTests(_ preferences: UserDefaults) {
        _requestedMinutes = AppStorage(wrappedValue: 0, "activityBucketMinutes", store: preferences)
        _barSplit = AppStorage(wrappedValue: ActivitySplit.models, "activitySplit", store: preferences)
    }
    #endif

    private var chartProviders: Set<Provider> {
        activity.scope == nil ? activity.chartEnabled(enabled) : enabled
    }
    private var accountDailyOnly: Bool { !activity.isDeviceScoped && activity.codexAccount != nil && activity.selectedProviders(enabled: chartProviders).contains(.codex) }
    private var chartMinutes: Int {
        accountDailyOnly ? 1440 : activityResolution(range: activity.rangeDays, requested: requestedMinutes)
    }
    private var chartSince: Date {
        if activity.rangeDays < 0 && !accountDailyOnly {
            return now.addingTimeInterval(Double(activity.rangeDays) * 3_600)
        }
        let span = ActivityStore.span(range: activity.rangeDays, daily: activity.daily(enabled: chartProviders), now: now)
        return ActivityDayContext.current.calendar.startOfDay(for: daysAgo(span.days - 1, from: now))
    }
    var displayedCoverage: ActivityCoverageAssessment {
        activity.coverage(enabled: chartProviders, since: chartSince, through: now,
                          bucketMinutes: chartMinutes < 1440 && activity.rangeDays < 0 ? 5 : chartMinutes, now: now)
    }
    var visibleCursorPersistenceWarning: String? {
        guard !activity.isDeviceScoped, activity.selectedProviders(enabled: chartProviders).contains(.cursor) else { return nil }
        return activity.cursorPersistenceWarning
    }
    private var timedRows: [ActivityBarData.Day]? {
        guard chartMinutes < 1440 else { return nil }
        return rowPreparation.rows(activity: activity, enabled: chartProviders, since: chartSince, now: now,
                                   minutes: chartMinutes, split: barSplit, fineDetail: activity.rangeDays < 0)
    }

    private var providers: [Provider] { activity.providers(enabled: enabled) }

    private var retainedPreparationKey: String {
        "\(retainedExpanded)|\(activity.preparationRevision)|\(activity.deviceScope)|\(activity.scope?.rawValue ?? "all")|\(activity.codexAccount ?? "all")|\(chartProviders.map(\.rawValue).sorted())"
    }
    private var retainedEvidence: some View {
        DisclosureGroup("Retained observations and day basis", isExpanded: $retainedExpanded) {
            if retainedExpanded {
                Text("Charts use Gregorian days in \(ActivityDayContext.current.timeZone). Other contexts and unresolved labels remain below. Provider dates have unspecified boundaries; overlapping sources are not a unique usage total.")
                    .font(.caption).foregroundStyle(.secondary)
                if retainedPreparation.loading { ProgressView("Preparing retained observations…") }
                else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(retainedPreparation.rows.prefix(retainedLimit)) { row in RetainedEvidenceRow(row: row) }
                            if retainedLimit < retainedPreparation.rows.count {
                                Button("Show next 200 observations") { retainedLimit += 200 }
                            }
                        }
                    }.frame(maxHeight: 260)
                }
            }
        }.font(.caption)
        .task(id: retainedPreparationKey) {
            #if METER_TESTS
            if retainedTestState { return }
            #endif
            retainedLimit = 200
            retainedPreparation.request(retainedExpanded ? activity.retainedDayInputs(enabled: chartProviders) : nil)
        }
        .onDisappear { retainedPreparation.request(nil) }
    }

    private var calendarKnownDays: Set<DayKey> {
        activity.knownDays(enabled: chartProviders, now: now, days: 371)
    }

    var body: some View {
        let selectedProviders = activity.selectedProviders(enabled: chartProviders)
        let daily = activity.daily(enabled: chartProviders)
        let span = ActivityStore.span(range: activity.rangeDays, daily: daily, now: now)
        let rangeStart = span.start
        let counts = activity.counts(enabled: chartProviders, since: rangeStart)
        let unread = selectedProviders.filter { !activity.hasRead($0) }
        let coverage = displayedCoverage
        VStack(alignment: .leading, spacing: standardCompact ? 6 : 10) {
            if !standardCompact { header }
            if selectedProviders.isEmpty {
                HStack(spacing: 8) {
                    Text(activity.scope == nil && !activity.excludedProviders.isEmpty
                         ? "All Activity providers are currently hidden."
                         : "Enable Codex, Claude, Cursor or Antigravity to see activity.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    if activity.scope == nil && !activity.excludedProviders.isEmpty {
                        Button("Show all") { activity.excludedProviders.removeAll() }
                            .buttonStyle(.link).font(.system(size: 10))
                    }
                }
            } else if unread.count == selectedProviders.count {
                Label((activity.loading.isEmpty && !(selectedProviders.contains(.cursor) && activity.cursorHistoryLoading) && !(activity.peerHistoryLoading && activity.deviceScope != "local")) ? "Activity unavailable until a source is read." : "Reading token activity…",
                      systemImage: activity.loading.isEmpty ? "exclamationmark.circle" : "clock")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            } else if standardCompact {
                compactSummaryBar(daily: daily, counts: counts)
                dailyChart
            } else {
                if expanded {
                    // Expanded: the plot sits right under its controls; the figures follow it.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 12) { splitPicker; resolutionPicker }
                        VStack(alignment: .leading, spacing: 6) { splitPicker; resolutionPicker }
                    }
                    dailyChart
                    summary(daily: daily, counts: counts)
                } else {
                    summary(daily: daily, counts: counts)
                    splitPicker
                    resolutionPicker
                    dailyChart
                }
                if !compact && barSplit != .models && activity.rangeDays >= 0 {
                    ProjectSections(projects: activity.projects(enabled: chartProviders, since: rangeStart),
                                    byWorkType: barSplit == .workType)
                }
                if !compact {
                    if expanded {
                        Text("Year calendar").font(.system(size: 10)).foregroundStyle(.secondary)
                        CalendarHeatmap(daily: daily, now: now, width: width,
                                        knownDays: calendarKnownDays,
                                        detail: { activity.detail(for: $0, enabled: chartProviders) })
                    } else {
                        HoverDetails("Year calendar", width: width) {
                            CalendarHeatmap(daily: daily, now: now, width: max(300, width - 28),
                                            knownDays: calendarKnownDays,
                                            detail: { activity.detail(for: $0, enabled: chartProviders) })
                                .padding(.top, 8).zIndex(1)
                        }.font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                if !compact && activity.rangeDays >= 0 && (counts.total > 0 || counts.requests > 0) { tokenMix(counts) }
            }
            if let warning = visibleCursorPersistenceWarning {
                HoverDetails("Cursor history not saved", width: 330, symbol: "exclamationmark.triangle") {
                    Text(warning).fixedSize(horizontal: false, vertical: true)
                }.font(.system(size: 10)).foregroundStyle(.orange)
            }
            if !coverage.problems.isEmpty || (!activity.isDeviceScoped && activity.codexHistoryError != nil) {
                let coverageMinutes = chartMinutes < 1440 && activity.rangeDays < 0 ? 5 : chartMinutes
                let sourceStatuses = activity.sourceVerificationSummaries(enabled: chartProviders, since: chartSince, through: now, bucketMinutes: coverageMinutes, now: now)
                let hidingInAll = activity.scope == nil ? activity.excludedProviders.filter { enabled.contains($0) }.sorted { $0.name < $1.name } : []
                HStack(spacing: 8) {
                    HoverDetails("Partial activity", width: 410, symbol: "info.circle") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(sourceStatuses) { item in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: item.verified ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(item.verified ? .green : .orange)
                                    Text(item.label + (item.verified ? ": verified" : ": \(item.issue ?? "unverified")"))
                                }
                            }
                            if !coverage.problems.isEmpty && sourceStatuses.isEmpty {
                                Text(coverage.problems.joined(separator: "\n"))
                            }
                            if activity.scope == nil && sourceStatuses.contains(where: \.verified) {
                                let failingLocalProviders = Array(Set(sourceStatuses.filter { !$0.verified && !$0.id.hasPrefix("peer-") }.map(\.provider))).sorted { $0.name < $1.name }
                                if !failingLocalProviders.isEmpty {
                                    HStack(spacing: 8) {
                                        ForEach(failingLocalProviders, id: \.self) { provider in
                                            Button("Hide \(provider.name) from Activity") { activity.setProviderExcluded(provider, true) }
                                                .buttonStyle(.link)
                                        }
                                    }
                                }
                            }
                            if !activity.isDeviceScoped && sourceStatuses.contains(where: { $0.id.hasPrefix("peer-") && !$0.verified }) {
                                Button("Show This Mac only") { activity.deviceScope = "local" }
                                    .buttonStyle(.link)
                            }
                            if !activity.isDeviceScoped && selectedProviders.contains(.codex) {
                                if let error = activity.codexHistoryError { Text(error) }
                                ForEach(accounts.accounts.filter { $0.tokenUsage != nil }) { account in
                                    Text("\(hideEmails ? AccountPrivacy.mask(account.email) : account.email): history \(account.tokenUsage?.lastLocalReadAt.map { "read " + ageText($0, now: now) } ?? "read time unknown")")
                                }
                            }
                        }.fixedSize(horizontal: false, vertical: true)
                    }.font(.system(size: 10)).foregroundStyle(.orange)
                    if !hidingInAll.isEmpty {
                        Button("Restore \(hidingInAll.map(\.name).joined(separator: ", "))") {
                            for provider in hidingInAll { activity.setProviderExcluded(provider, false) }
                        }.buttonStyle(.link).font(.system(size: 10))
                    }
                }
            } else if activity.scope == nil && !activity.excludedProviders.isEmpty {
                let hiddenNames = activity.excludedProviders.filter { enabled.contains($0) }.map(\.name).sorted()
                if !hiddenNames.isEmpty {
                    HStack(spacing: 6) {
                        Text("Hidden in All: \(hiddenNames.joined(separator: ", "))")
                        Button("Show all") { activity.excludedProviders.removeAll() }.buttonStyle(.link)
                    }.font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            DisclosureGroup(standardCompact ? "Filters, calendar & sources" : "Data sources & raw logs", isExpanded: $dataSourcesExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if standardCompact {
                        header
                        splitPicker
                        resolutionPicker
                        if barSplit != .models && activity.rangeDays >= 0 {
                            ProjectSections(projects: activity.projects(enabled: chartProviders, since: rangeStart),
                                            byWorkType: barSplit == .workType)
                        }
                        HoverDetails("Year calendar", width: width) {
                            CalendarHeatmap(daily: daily, now: now, width: max(300, width - 28),
                                            knownDays: calendarKnownDays,
                                            detail: { activity.detail(for: $0, enabled: chartProviders) })
                                .padding(.top, 8).zIndex(1)
                        }.font(.system(size: 10)).foregroundStyle(.secondary)
                        if activity.rangeDays >= 0 && (counts.total > 0 || counts.requests > 0) { tokenMix(counts) }
                        Divider()
                    }
                    Text(activity.isDeviceScoped
                         ? "Device logs only · account-wide usage is excluded"
                         : "Timestamp-derived days · account-reported labels are in retained evidence")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    if !activity.isDeviceScoped && selectedProviders.contains(.cursor) {
                        Text(activity.cursorActivityOwner == nil
                             ? "Cursor: account ownership unverified · earlier events are retained separately"
                             : "Cursor: last verified event account · historical paying plan unknown")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .help("A sign-out or failed read keeps the last verified account's history. Other owned accounts and unowned legacy observations remain separately inspectable in retained evidence; they are never merged into the selected account.")
                    }
                    UsageTrackingView(activity: activity, imports: activity.usageSourceImports, capabilities: capabilities)
                    Text("Recorded observations").font(.caption).foregroundStyle(.secondary)
                    retainedEvidence
                }.padding(.top, 4)
            }.font(.system(size: 10)).foregroundStyle(.secondary)
        }.frame(width: width, alignment: .leading)
    }

    /// Four segments do not fit a narrow panel, so below the header's 600-point threshold the split is a
    /// menu with its caption underneath.
    private var splitPicker: some View {
        let picker = Picker("Split", selection: $barSplit) {
            ForEach(ActivitySplit.allCases) { Text($0.title).tag($0) }
        }.controlSize(.small).accessibilityLabel("Daily bar split")
        let caption = Text(barSplit.caption).font(.system(size: 10)).foregroundStyle(.secondary)
        return Group {
            if width < 600 {
                VStack(alignment: .leading, spacing: 2) {
                    picker.pickerStyle(.menu).fixedSize()
                    caption
                }
            } else {
                HStack {
                    picker.pickerStyle(.segmented).fixedSize()
                    caption
                    Spacer()
                }
            }
        }
    }

    /// Chart completeness follows its displayed range; the year calendar has its own bounds.
    var dailyChart: ActivityDailyChart {
        let span = ActivityStore.span(range: activity.rangeDays, daily: activity.daily(enabled: chartProviders), now: now)
        let rows = timedRows
        return ActivityDailyChart(breakdown: activity.dailyBreakdown(enabled: chartProviders, split: barSplit),
                                  now: now, days: span.days,
                                  compact: compact || standardCompact, narrow: width < 600, split: barSplit,
                                  timelineRows: rows, bucketMinutes: chartMinutes,
                                  dailyKnown: rows == nil ? activity.knownDailyIndices(enabled: chartProviders, axis: ActivityDailyAxis(now: now, days: span.days), now: now) : nil)
    }

    private var header: some View {
        let narrow = width < 600
        let stacked = VStack(alignment: .leading, spacing: 6) {
            Text("Activity").font(.system(size: 12, weight: .semibold))
            scopePicker
            accountPicker
            devicePicker
            HStack {
                rangePicker
                if !activity.loading.isEmpty { ProgressView().controlSize(.mini) }
            }
        }
        return Group {
            if narrow && expanded {
                // Expanded's half-width column: one row when it fits, else title and range over the filters.
                ViewThatFits(in: .horizontal) {
                    wideHeader
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("Activity").font(.system(size: 12, weight: .semibold))
                            Spacer(minLength: 4)
                            if !activity.loading.isEmpty { ProgressView().controlSize(.mini).help("Reading activity…") }
                            rangePicker
                        }
                        HStack(spacing: 8) {
                            scopePicker
                            accountPicker
                            devicePicker
                            Spacer(minLength: 0)
                        }
                    }
                    stacked
                }
            } else if narrow {
                stacked
            } else {
                wideHeader
            }
        }
    }

    private var wideHeader: some View {
        HStack(spacing: 8) {
            Text("Activity").font(.system(size: 12, weight: .semibold))
            scopePicker
            accountPicker
            devicePicker
            Spacer(minLength: 4)
            if !activity.loading.isEmpty {
                ProgressView().controlSize(.mini).help("Reading activity…")
            }
            rangePicker
        }
    }

    @ViewBuilder private var accountPicker: some View {
        if !activity.isDeviceScoped, activity.scope == .codex, accounts.accounts.contains(where: { $0.tokenUsage != nil }) {
                Menu {
                    Button { activity.codexAccount = nil } label: {
                        if activity.codexAccount == nil { Label("All Accounts", systemImage: "checkmark") } else { Text("All Accounts") }
                    }
                    Divider()
                    ForEach(accounts.accounts.filter { $0.tokenUsage != nil }) { account in
                        Button { activity.codexAccount = account.email } label: {
                            let shown = hideEmails ? AccountPrivacy.mask(account.email) : account.email
                            if activity.codexAccount?.lowercased() == account.email.lowercased() { Label(shown, systemImage: "checkmark") }
                            else { Text(shown) }
                        }
                    }
                } label: {
                    Text(activity.codexAccount.map { hideEmails ? AccountPrivacy.mask($0) : $0 } ?? "All accounts").font(.system(size: 10)).lineLimit(1).truncationMode(.middle)
                }.menuStyle(.borderlessButton).fixedSize().help("Selecting an account shows its account-reported totals. Local model and project detail is not verified for a selected account.")
        }
    }

    @ViewBuilder private var devicePicker: some View {
        if !activity.availablePeers.isEmpty || activity.deviceScope != "all" {
            DeviceHistoryPicker(activity: activity)
        }
    }

    private var scopePicker: some View {
        Picker("Scope", selection: $activity.scope) {
            Text("All").tag(Provider?.none)
            ForEach(providers) { provider in Text(provider.name).tag(Optional(provider)) }
        }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
    }

    private var rangePicker: some View {
        let picker = Picker("Range", selection: $activity.rangeDays) {
            ForEach(ActivityStore.ranges, id: \.self) { Text(ActivityStore.rangeTitle($0)).tag($0) }
        }.labelsHidden().controlSize(.small)
        return Group {
            if width < 600 { picker.pickerStyle(.menu) }
            else { picker.pickerStyle(.segmented) }
        }.fixedSize().help("Activity period. Intraday detail comes from timestamped device logs; provider-reported labels remain in retained evidence.")
    }

    var resolutionSelection: Binding<Int> {
        Binding(get: {
            let options = accountDailyOnly ? [1440] : activityResolutions(range: activity.rangeDays)
            return requestedMinutes == 0 || options.contains(requestedMinutes) ? requestedMinutes : 0
        }, set: { requestedMinutes = $0 })
    }

    private var resolutionPicker: some View {
        HStack(spacing: 6) {
            // The label stays visible: a lone "Auto" beside the chart says nothing about what it sets.
            Picker("Detail", selection: resolutionSelection) {
                Text("Auto").tag(0)
                ForEach(accountDailyOnly ? [1440] : activityResolutions(range: activity.rangeDays), id: \.self) { minutes in
                    Text(activityResolutionLabel(minutes)).tag(minutes)
                }
            }.pickerStyle(.menu).controlSize(.mini).fixedSize()
                .accessibilityLabel("Time detail")
            Text(accountDailyOnly ? "Provider date labels are in retained evidence" : "\(activityResolutionLabel(chartMinutes)) buckets")
                .font(.system(size: 9)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }.help("5/15-minute detail is retained for 48 hours; hourly detail for 90 days. Older or unavailable detail is never interpolated from daily totals.")
    }

    private var intradayTotal: String {
        let rows = timedRows ?? []
        let total = rows.reduce(Int64(0)) { $0 + $1.total }
        return total > 0 ? "\(tokenAmount(total))\(rows.allSatisfy(\.known) ? "" : " observed")" : rows.allSatisfy(\.known) && !rows.isEmpty ? "0" : "—"
    }

    private func compactSummaryBar(daily: [DayKey: Int64], counts: TokenCounts) -> some View {
        let today = dayKey(now)
        let week = dayKey(daysAgo(6, from: now))
        let span = ActivityStore.span(range: activity.rangeDays, daily: daily, now: now)
        let range = span.start
        let axis = ActivityDailyAxis(now: now, days: max(7, span.days))
        let known = activity.knownDailyIndices(enabled: chartProviders, axis: axis, now: now)
        func total(_ start: DayKey, days: Int) -> String {
            let amount = daily.filter { $0.key >= start }.values.reduce(0, +)
            let complete = known.count(in: max(0, axis.count - days)..<axis.count) == days
            return complete ? tokenAmount(amount) : amount > 0 ? "\(tokenAmount(amount)) obs." : "—"
        }
        let busiest = daily.filter { $0.key >= range }.max { $0.value < $1.value }
        let value = activity.value(enabled: chartProviders, since: range, days: span.days, capabilities: capabilities, plans: plans)
        return HStack(spacing: 12) {
            inlineFigure("Today", total(today, days: 1))
            inlineFigure("7d", total(week, days: 7))
            if activity.rangeDays != 7 {
                inlineFigure(span.label, activity.rangeDays < 0 && !accountDailyOnly ? intradayTotal : total(range, days: span.days))
            }
            if let busiest, busiest.value > 0 {
                inlineFigure("Peak", tokenAmount(busiest.value)).help("Busiest day: \(shortDay(busiest.key))")
            }
            Spacer(minLength: 4)
            if activity.rangeDays >= 0 && !value.byProvider.isEmpty {
                inlineFigure("Est.", value.valueText).help(valueHelp(value, label: span.label))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }

    private func inlineFigure(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
        }.lineLimit(1)
    }

    private func summary(daily: [DayKey: Int64], counts: TokenCounts) -> some View {
        Group {
            if width < 600 {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                    summaryFigures(daily: daily, counts: counts)
                }
            } else {
                HStack(alignment: .top, spacing: 22) { summaryFigures(daily: daily, counts: counts) }
            }
        }
    }

    private func summaryFigures(daily: [DayKey: Int64], counts: TokenCounts) -> some View {
        let today = dayKey(now)
        let week = dayKey(daysAgo(6, from: now))
        let span = ActivityStore.span(range: activity.rangeDays, daily: daily, now: now)
        let range = span.start
        let axis = ActivityDailyAxis(now: now, days: max(7, span.days))
        let known = activity.knownDailyIndices(enabled: chartProviders, axis: axis, now: now)
        func total(_ start: DayKey, days: Int) -> String {
            let amount = daily.filter { $0.key >= start }.values.reduce(0, +)
            let complete = known.count(in: max(0, axis.count - days)..<axis.count) == days
            return complete ? tokenAmount(amount) : amount > 0 ? "\(tokenAmount(amount)) observed" : "—"
        }
        let busiest = daily.filter { $0.key >= range }.max { $0.value < $1.value }
        let streak = activity.observedStreak(enabled: chartProviders, now: now)
        let streakKnown = known.count(in: max(0, axis.count - 2)..<axis.count) == 2
        return Group {
            figure("Today", total(today, days: 1))
            figure("7 days", total(week, days: 7))
            figure(accountDailyOnly && activity.rangeDays < 0 ? "Daily account history" : span.label, activity.rangeDays < 0 && !accountDailyOnly
                   ? intradayTotal : total(range, days: span.days))
            figure("Observed streak", streak > 0 || streakKnown ? "\(streak) \(streak == 1 ? "day" : "days")" : "—")
            if let busiest, busiest.value > 0 {
                figure("Busiest day", tokenAmount(busiest.value), detail: shortDay(busiest.key))
            }
            let value = activity.value(enabled: chartProviders, since: range, days: span.days, capabilities: capabilities, plans: plans)
            if activity.rangeDays >= 0 && !value.byProvider.isEmpty {
                figure(value.label, value.valueText,
                       detail: value.includesCursorProduct ? "Includes Cursor product equivalents · not your bill" : value.pricingBasisText)
                    .help(valueHelp(value, label: span.label))
            } else if activity.rangeDays >= 0 && value.unpricedTokens > 0 {
                figure("API value", "Not priced", detail: "\(tokenAmount(value.unpricedTokens)) tokens unpriced")
            }
            if activity.rangeDays >= 0, !activity.isDeviceScoped, activity.selectedProviders(enabled: chartProviders).contains(.cursor) {
                let cost = activity.cursorReportedCost(since: range)
                figure("Cursor reported charges", cost.cents.map(CursorUsage.dollars) ?? "Not reported",
                       detail: cost.cents == nil ? "Cost coverage unknown" : cost.missing > 0 ? "Partial · \(cost.reported) reported, \(cost.missing) missing" : "\(cost.reported) events · separate from API value")
                    .help("Provider-reported chargedCents for the last verified event account. Explicit zero charges remain zero; absent amounts remain unknown. Historical paying plan and billing reconciliation are unavailable.")
            }
            if activity.scope == .codex, let summary = activity.codexSummary {
                if let lifetime = summary.lifetimeTokens { figure("Lifetime", tokenAmount(lifetime), detail: "Codex account") }
                if let seconds = summary.longestTurnSeconds, seconds > 0 {
                    figure("Longest turn", seconds >= 3_600 ? "\(seconds / 3_600) h \((seconds % 3_600) / 60) min" : "\(seconds / 60) min")
                }
            }
        }
    }

    private func valueHelp(_ value: PlanValue, label: String) -> String {
        var lines = ["Current published model equivalents over \(label == "All time" ? "all recorded days" : label); not your bill:"]
        for (provider, amount) in value.byProvider.sorted(by: { $0.value > $1.value }) {
            let plan = value.planCost[provider].map { " vs \(dollarsText($0)) of \(plans[provider] ?? "plan")" } ?? ""
            lines.append("\(provider.name): \(dollarsRangeText(amount, value.byProviderMax[provider] ?? amount))\(plan)")
        }
        if !value.pricingVerificationDates.isEmpty { lines.append("Prices verified: " + value.pricingVerificationDates.sorted().joined(separator: ", ")) }
        lines.append(contentsOf: value.pricingContexts.sorted())
        if value.unpricedTokens > 0 {
            lines.append("Unpriced: \(tokenAmount(value.unpricedTokens)) tokens (\(value.unpricedModels.prefix(4).map(modelDisplayName).joined(separator: ", ")))")
        }
        if value.rangeTokens > 0 { lines.append("Request context or cache-write retention is unknown; the estimate spans the catalog's published minimum and maximum rates.") }
        lines.append("Each token category uses its explicit catalog rate; categories without a rate remain unpriced. Cursor reported charges are separate from API equivalents. Token history does not establish the historical paying plan or billing period, so subscription multiples are unavailable.")
        return lines.joined(separator: "\n")
    }

    private func figure(_ label: String, _ value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
            if let detail { Text(detail).font(.system(size: 9)).foregroundStyle(.secondary) }
        }
    }

    private func tokenMix(_ counts: TokenCounts) -> some View {
        let parts = [("Input", counts.input), ("Output", counts.output), ("Cache read", counts.cacheRead), ("Cache write", counts.cacheWrite)]
        return Group {
            if width < 600 {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Observed · " + parts.prefix(2).map { "\($0.0) \(tokenAmount($0.1))" }.joined(separator: " · "))
                    Text(parts.suffix(2).map { "\($0.0) \(tokenAmount($0.1))" }.joined(separator: " · "))
                    Text("\(tokenAmount(Int64(counts.requests))) requests")
                }
            } else {
                Text("Observed · " + parts.map { "\($0.0) \(tokenAmount($0.1))" }.joined(separator: " · ")
                    + " · \(tokenAmount(Int64(counts.requests))) requests")
            }
        }
        .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
        .help("\(activity.rangeDays == 0 ? "All recorded days" : "Last \(activity.rangeDays) days"). Output includes reasoning. Codex and Cursor figures come from this Mac's logs and Cursor's dashboard; Claude figures from Claude Code transcripts.")
    }
}

func shortDay(_ key: DayKey) -> String {
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.dateFormat = "yyyy-MM-dd"
    guard let date = parser.date(from: key) else { return key }
    return date.formatted(.dateTime.locale(Locale(identifier: "en_GB")).day().month(.abbreviated))
}

/// A year of days as week columns, like Codex's usage calendar. Intensity uses quartiles of the
/// visible active days; hover shows the exact total.
struct CalendarHeatmap: View {
    static let cell: CGFloat = 11
    static let gap: CGFloat = 3
    static let gutter: CGFloat = 24
    let daily: [DayKey: Int64]
    let now: Date
    let width: CGFloat
    var knownDays: Set<DayKey> = []
    var detail: ((DayKey) -> DayDetail)? = nil
    /// Days back from today to show as hovered initially (previews and tests).
    var previewHoverDaysAgo: Int? = nil
    @Environment(\.colorScheme) private var scheme
    /// The hovered cell: day, column and row.
    @State private var hovered: (key: DayKey, date: Date, column: Int, row: Int)?

    private var calendar: Calendar { .current }
    private var weeks: Int { max(4, min(53, Int((width - Self.gutter + Self.gap) / (Self.cell + Self.gap)))) }

    /// Grow the square cells to use the panel width once the full year fits.
    private var cellSize: CGFloat { (width - Self.gutter - CGFloat(weeks - 1) * Self.gap) / CGFloat(weeks) }

    /// Column-major days; nil for days after today.
    private func makeColumns(calendar: Calendar) -> [[Date?]] {
        let today = calendar.startOfDay(for: now)
        let weekday = calendar.component(.weekday, from: today)
        let offset = (weekday - calendar.firstWeekday + 7) % 7
        let lastWeekStart = calendar.date(byAdding: .day, value: -offset, to: today)!
        let firstWeekStart = calendar.date(byAdding: .day, value: -7 * (weeks - 1), to: lastWeekStart)!
        return (0..<weeks).map { week in
            (0..<7).map { day in
                let date = calendar.date(byAdding: .day, value: week * 7 + day, to: firstWeekStart)!
                return date > today ? nil : date
            }
        }
    }

    var body: some View {
        let cal = calendar
        let dayCalendar = ActivityDayContext.current.calendar
        let columns = makeColumns(calendar: cal)
        let visible = Set(columns.flatMap { $0 }.compactMap { $0 }.map { dayKey($0, calendar: dayCalendar) })
        let active = daily.filter { visible.contains($0.key) && $0.value > 0 }.values.sorted()
        func threshold(_ fraction: Double) -> Int64 { active.isEmpty ? 0 : active[min(active.count - 1, Int(Double(active.count) * fraction))] }
        let cuts = [threshold(0.25), threshold(0.5), threshold(0.75)]
        func level(_ value: Int64) -> Int {
            guard value > 0 else { return 0 }
            return 1 + cuts.filter { value > $0 }.count
        }
        let cell = cellSize
        let pitch = cell + Self.gap
        let monthStarts = columns.indices.filter { index in
            guard let first = columns[index].first ?? nil else { return false }
            return index == 0 || cal.component(.day, from: first) <= 7
        }
        // A partial first month may have only one week; give the next month's label room.
        let labelColumns = monthStarts.count > 1 && CGFloat(monthStarts[1]) * pitch < 28
            ? Array(monthStarts.dropFirst()) : monthStarts
        let todayKey = dayKey(now, calendar: dayCalendar)
        let focus: (key: DayKey, date: Date, column: Int, row: Int)? = hovered ?? previewHoverDaysAgo.flatMap { back in
            let target = cal.startOfDay(for: daysAgo(back, from: now, calendar: dayCalendar))
            guard let column = columns.firstIndex(where: { $0.contains { $0 == target } }),
                  let row = columns[column].firstIndex(where: { $0 == target }) else { return nil }
            return (dayKey(target, calendar: dayCalendar), target, column, row)
        }
        return VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .topLeading) {
                ForEach(labelColumns, id: \.self) { index in
                    if let first = columns[index].first ?? nil {
                        Text(first.formatted(.dateTime.locale(Locale(identifier: "en_GB")).month(.abbreviated)))
                            .font(.system(size: 9)).foregroundStyle(.secondary).fixedSize()
                            .offset(x: Self.gutter + CGFloat(index) * pitch)
                    }
                }
            }.frame(width: width, height: 11, alignment: .topLeading)
            // The hover card grows upward from above the grid (the calendar sits near the panel's
            // bottom edge), centred on the hovered column and kept within the calendar's width.
            .overlay(alignment: .bottomLeading) {
                if let hovered = focus, let detail {
                    let x = Self.gutter + CGFloat(hovered.column) * pitch
                    let left = min(max(0, x - DayCard.width / 2), max(0, width - DayCard.width))
                    DayCard(date: hovered.date, detail: detail(hovered.key), known: knownDays.contains(hovered.key))
                        .offset(x: left, y: -14)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.08), value: hovered?.key)
            .zIndex(1)
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: Self.gap) {
                    ForEach(0..<7, id: \.self) { row in
                        let symbol = cal.shortWeekdaySymbols[(cal.firstWeekday - 1 + row) % 7]
                        Text(row % 2 == 1 ? String(symbol.prefix(3)) : "").font(.system(size: 8)).foregroundStyle(.secondary)
                            .frame(width: Self.gutter, height: cell, alignment: .leading)
                    }
                }
                HStack(alignment: .top, spacing: Self.gap) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { column, days in
                        VStack(spacing: Self.gap) {
                            ForEach(0..<7, id: \.self) { row in
                                if let date = days[row] {
                                    let key = dayKey(date, calendar: dayCalendar)
                                    let value = daily[key] ?? 0
                                    RoundedRectangle(cornerRadius: 2.5)
                                        .fill(value > 0 || knownDays.contains(key) ? ActivityPalette.level(level(value), scheme) : Color.clear)
                                        .overlay(RoundedRectangle(cornerRadius: 2.5)
                                            .strokeBorder(Color.primary.opacity(key == todayKey || focus?.key == key ? 0.75 :
                                                value == 0 && !knownDays.contains(key) ? 0.12 : 0), lineWidth: 1))
                                        .frame(width: cell, height: cell)
                                        .contentShape(Rectangle().size(width: pitch, height: pitch))
                                        .onHover { inside in
                                            if inside { hovered = (key, date, column, row) }
                                            else if hovered?.key == key { hovered = nil }
                                        }
                                        .accessibilityLabel(value == 0 && !knownDays.contains(key) ? "\(key): No report" : "\(key): \(tokenAmount(value)) tokens\(knownDays.contains(key) ? "" : " observed")")
                                } else {
                                    Color.clear.frame(width: cell, height: cell)
                                }
                            }
                        }
                    }
                }
            }
            HStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 2).strokeBorder(Color.primary.opacity(0.25), lineWidth: 1)
                    .frame(width: 9, height: 9)
                Text("No report").font(.system(size: 9)).foregroundStyle(.secondary)
                Spacer()
                Text("Less").font(.system(size: 9)).foregroundStyle(.secondary)
                ForEach(0..<5, id: \.self) { step in
                    RoundedRectangle(cornerRadius: 2).fill(ActivityPalette.level(step, scheme)).frame(width: 9, height: 9)
                }
                Text("More").font(.system(size: 9)).foregroundStyle(.secondary)
            }.frame(width: width).help("Shading is relative to the active days shown: each step is a quarter of them.")
        }
    }
}

/// The calendar's hover card: a day's total with its split by provider, device and model.
struct DayCard: View {
    static let width: CGFloat = 230
    let date: Date
    let detail: DayDetail
    var known = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(date.formatted(.dateTime.locale(Locale(identifier: "en_GB")).weekday(.wide).day().month(.wide)))
                    .font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 4)
                Text(detail.total > 0 ? tokenAmount(detail.total) + (known ? "" : " observed") : known ? "No activity" : "No report")
                    .font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit()
            }
            if !detail.providers.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(detail.providers, id: \.0) { provider, tokens in
                        row(Image(nsImage: ProviderGlyph.image(provider, size: 10)), provider.name, tokens)
                    }
                }
            }
            if detail.devices.count > 1 {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(detail.devices.sorted { $0.value > $1.value }, id: \.key) { name, tokens in
                        row(Image(systemName: name == "This Mac" ? "laptopcomputer" : "desktopcomputer"), name, tokens)
                    }
                }
            }
            if !detail.models.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(detail.models, id: \.0) { model, tokens in
                        row(Image(systemName: "cpu"), modelDisplayName(model), tokens)
                    }
                }
            }
            if detail.requests > 0 || detail.cents > 0 {
                Text([detail.requests > 0 ? "\(tokenAmount(Int64(detail.requests))) requests" : nil,
                      detail.cents > 0 ? CursorUsage.dollars(detail.cents) + " reported Cursor charges (coverage may be partial)" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(width: Self.width, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    }

    private func row(_ icon: Image, _ label: String, _ tokens: Int64) -> some View {
        HStack(spacing: 5) {
            icon.font(.system(size: 9)).foregroundStyle(.secondary).frame(width: 11)
            Text(label).lineLimit(1)
            Spacer(minLength: 4)
            Text(tokenAmount(tokens)).monospacedDigit()
            Text(detail.total > 0 ? "\(Int((Double(tokens) / Double(detail.total) * 100).rounded()))%" : "")
                .foregroundStyle(.secondary).monospacedDigit().frame(width: 30, alignment: .trailing)
        }.font(.system(size: 10))
    }
}

/// Each overview category (or work type) gets its own section, with its projects listed underneath.
/// Unmatched folders are last so the named projects read first.
struct ProjectSections: View {
    let projects: [(name: String, tokens: Int64)]
    var byWorkType = false
    #if METER_TESTS
    static var initialExpansionForTests: Set<String> = []
    static var rulesForTests: [ProjectRule]?
    static var rowAppearedForTests: ((String) -> Void)?
    @State private var expandedSections = Self.initialExpansionForTests
    #else
    @State private var expandedSections: Set<String> = []
    #endif

    private func share(_ tokens: Int64, _ total: Int64) -> String {
        let value = Double(tokens) / Double(total) * 100
        return value < 1 && value > 0 ? "<1%" : "\(Int(value.rounded()))%"
    }

    private func expansion(for section: ProjectCategories.Section) -> Binding<Bool> {
        let key = "\(byWorkType ? "type" : "category")/\(section.id)"
        return Binding(get: { expandedSections.contains(key) }, set: { expanded in
            if expanded { expandedSections.insert(key) } else { expandedSections.remove(key) }
        })
    }

    var body: some View {
        #if METER_TESTS
        let sections = ProjectCategories.sections(projects, byWorkType: byWorkType,
                                                  rules: Self.rulesForTests ?? ProjectCategories.active)
        #else
        let sections = ProjectCategories.sections(projects, byWorkType: byWorkType)
        #endif
        let total = max(1, sections.reduce(0) { $0 + $1.tokens })
        VStack(alignment: .leading, spacing: 8) {
            Text(byWorkType ? "By type of work" : "By overview category")
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(sections) { section in
                DisclosureGroup(isExpanded: expansion(for: section)) {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(section.rows) { row in
                            #if METER_TESTS
                            projectRow(row, total: total).id(row.id)
                                .onAppear { Self.rowAppearedForTests?(row.id) }
                            #else
                            projectRow(row, total: total)
                            #endif
                        }
                    }.padding(.top, 6)
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(section.title).font(.system(size: 11, weight: .semibold))
                            Text("\(section.rows.count) \(section.rows.count == 1 ? "project" : "projects")")
                                .font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text("\(tokenAmount(section.tokens)) · \(share(section.tokens, total))")
                            .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("project-section-\(section.id)")
            }
            if sections.isEmpty {
                Text("No project detail in this range.").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Text("Folders from Claude and Codex logs in this range. Cursor and account-only Codex totals have no project detail.")
                .font(.system(size: 9)).foregroundStyle(.secondary)
            if let problem = UserOverrides.shared.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 9)).foregroundStyle(.orange)
            }
        }
    }

    private func projectRow(_ row: ProjectCategories.SectionRow, total: Int64) -> some View {
        HStack(spacing: 6) {
            Text(row.name).font(.system(size: 10)).lineLimit(1).truncationMode(.middle).help(row.name)
            if !byWorkType {
                Text(row.workType).font(.system(size: 9)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(tokenAmount(row.tokens)).font(.system(size: 10)).monospacedDigit()
            Text(share(row.tokens, total)).font(.system(size: 10)).foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }
}

/// One persisted device choice controls activity totals, detail and token-burn graphs.
struct DeviceHistoryPicker: View {
    @ObservedObject var activity: ActivityStore

    var body: some View {
        Picker("History device", selection: $activity.deviceScope) {
            Text("Combined").tag("all")
            Text("This Mac").tag("local")
            ForEach(activity.availablePeers, id: \.id) { peer in
                Text("\(peer.platform == "windows" ? "PC" : "Mac") · \(peer.name)").tag("peer:\(peer.id)")
            }
            if !activity.includesLocalDevice && activity.selectedPeers.isEmpty {
                Text("Unavailable device").tag(activity.deviceScope)
            }
        }.pickerStyle(.menu).controlSize(.small)
            .frame(maxWidth: 300)
            .help("Choose Combined, This Mac or a synced device. Device views show only that device's logs. Account-wide quotas are shared across devices.")
            .accessibilityIdentifier("history-device-picker")
    }
}

struct DeviceSyncStatus: View {
    @ObservedObject var sync: SyncClient
    let now: Date

    private var configurationIssue: String? {
        if SyncConfig.peers.isEmpty { return "Device sync not configured" }
        if SyncConfig.token == nil { return "Device sync needs a shared token" }
        return nil
    }

    private func connected(_ peer: PeerDevice) -> Bool {
        sync.peerIDByHost.contains { host, id in
            id == peer.id && sync.lastErrors[host] == nil &&
                now.timeIntervalSince(min(peer.fetchedAt, peer.generatedAt)) <= 900
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label(sync.isPolling ? "Syncing device history…" : "Device history sync", systemImage: "desktopcomputer")
                    .font(.system(size: 10, weight: .semibold))
                Spacer(minLength: 0)
                Button("Sync now") { sync.poll(force: true) }
                    .buttonStyle(.borderless).font(.system(size: 10)).disabled(sync.isPolling || configurationIssue != nil)
            }
            if let issue = configurationIssue {
                Text(issue + " · configure peers.json on both devices")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            } else if sync.peers.isEmpty && sync.lastErrors.isEmpty {
                Text("Waiting for the first peer snapshot")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            ForEach(sync.peers.keys.sorted(), id: \.self) { host in
                if let peer = sync.peers[host] {
                    Text("\(peer.name) · \(connected(peer) ? "connected" : "saved history") · read \(ageText(peer.fetchedAt, now: now))")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            if let issue = sync.archiveError {
                Text(issue).font(.system(size: 10)).foregroundStyle(.orange)
            }
            ForEach(sync.lastErrors.keys.sorted(), id: \.self) { host in
                Text("\(sync.peerIDByHost[host].flatMap { sync.peers[$0]?.name } ?? host): \(sync.lastErrors[host] ?? "Sync failed") · saved history remains available")
                    .font(.system(size: 10)).foregroundStyle(.orange)
            }
        }
    }
}
