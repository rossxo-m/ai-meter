import Foundation
import SwiftUI
import Charts
import Combine

/// Account percentages remain separate. Only qualified active-use hours enter the
/// sequential plan, with each account consumed before its earliest reset.
struct CapacityOverviewModel {
    enum Source: Equatable {
        case current, saved, peer(String)
        var local: Bool { if case .peer = self { return false }; return true }
        var label: String {
            switch self { case .current: return "Current"; case .saved: return "Saved"; case .peer(let name): return name }
        }
    }
    enum Provenance: String { case observed, legacy, providerReading, earlierProvider }
    struct Reading {
        let sample: BurnHistory.Sample
        var provenance: Provenance = .observed
    }
    struct Input {
        let provider: Provider
        let report: UsageReport
        let observedAt: Date?
        let source: Source
        let healthy: Bool
        var history: [String: [Reading]] = [:]
        var forecasts: [String: CadenceForecast] = [:]
        var capacity: BurnHistory.WorkCapacity? = nil

        init(provider: Provider, report: UsageReport, observedAt: Date?, source: Source, healthy: Bool,
             history: [String: [Reading]] = [:], forecasts: [String: CadenceForecast] = [:],
             capacity: BurnHistory.WorkCapacity? = nil) {
            self.provider = provider
            self.report = report
            self.observedAt = report.observedAt ?? observedAt
            self.source = report.sourceDevice.map(Source.peer) ?? source
            self.healthy = healthy
            self.history = history
            self.forecasts = forecasts
            self.capacity = capacity
        }

        var sourceHealthy: Bool { healthy && !report.sourceUnavailable && !report.quotaUnconfirmed && !report.awaitsAnnouncedReset }
        var identified: Bool { verifiedAccountIdentity(provider, report: report) != nil }
        var id: String { provider.rawValue + "/" + (verifiedAccountIdentity(provider, report: report) ?? "provider-reading") }
    }
    struct Limit: Identifiable {
        let entry: UsageEntry
        let main: Bool
        let remaining: Double?
        let reportedRemaining: Double?
        let label: String
        var id: String { entry.id }
    }
    struct TracePoint: Identifiable {
        let time: Date
        let remaining: Double
        let series: String
        let projected: Bool
        var id: String { "\(series)/\(time.timeIntervalSince1970)" }
    }
    struct Row: Identifiable {
        let input: Input
        let fresh: Bool
        let limits: [Limit]
        let remaining: Double?
        let traceLabel: String
        let trace: [TracePoint]
        let resetMarkers: [QuotaResetTimeline.Marker]
        let capacity: BurnHistory.WorkCapacity?
        let reason: String
        var allocatedHours: Double? = nil
        var id: String { input.id }
        var identified: Bool { input.identified }
        var mainLimits: [Limit] { limits.filter(\.main) }
        var modelLimits: [Limit] { limits.filter { !$0.main } }
        var nextReset: Date? {
            mainLimits.compactMap { $0.entry.window.resetsAt }.filter(\.isFinite).min().map(Date.init(timeIntervalSince1970:))
        }
    }

    let rows: [Row]
    let feasibleHours: Double?
    let measuredCount: Int
    let accountCount: Int
    let unverifiedCount: Int
    let traceRange: ClosedRange<Date>
    var freshCount: Int { rows.filter { $0.fresh }.count }
    var early: Bool { rows.contains { $0.capacity?.quality == "early" } }

    static func make(_ inputs: [Input], now: Date) -> CapacityOverviewModel {
        let range = now.addingTimeInterval(-86_400)...now.addingTimeInterval(6 * 3_600)
        var rows = deduplicated(inputs).map { row($0, now: now, range: range) }
        let measured = rows.filter { $0.capacity != nil }.count
        let ordering = rows.indices.sorted {
            (rows[$0].capacity?.through ?? .distantFuture, rows[$0].id) <
            (rows[$1].capacity?.through ?? .distantFuture, rows[$1].id)
        }
        var elapsed = 0.0
        for index in ordering {
            guard let capacity = rows[index].capacity else { continue }
            let available = max(0, capacity.through.timeIntervalSince(now) / 3_600 - elapsed)
            let hours = min(capacity.hours, available)
            rows[index].allocatedHours = hours
            elapsed += hours
        }
        return CapacityOverviewModel(rows: ordering.map { rows[$0] }, feasibleHours: measured > 0 ? elapsed : nil,
            measuredCount: measured, accountCount: rows.filter(\.identified).count,
            unverifiedCount: rows.filter { !$0.identified }.count, traceRange: range)
    }

    static func deduplicated(_ inputs: [Input]) -> [Input] {
        struct LoginKey: Hashable { let provider: Provider; let account: String? }
        let prepared = inputs.map { input in
            (input: input, id: input.id, identified: input.identified, scoped: hasWorkspace(input.report),
             login: LoginKey(provider: input.provider,
                 account: input.report.account?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
             readTime: input.observedAt ?? .distantPast)
        }
        let ownedClaude = inputs.filter { $0.provider == .claude && $0.report.claudeOwnerKey != nil }
        let ownedClaudeUUIDs = Set(ownedClaude.compactMap { $0.report.accountUuid?.lowercased() })
        let ownedClaudeLabels = Set(ownedClaude.compactMap { CachedAccount.identity($0.report) })
        let providersWithReadings = Set(inputs.filter { !$0.report.entries.isEmpty }.map(\.provider))
        var newestScoped: [LoginKey: Date] = [:]
        for candidate in prepared where candidate.identified && candidate.scoped &&
            candidate.input.report.accountIdentity == nil && candidate.input.report.claudeOwnerKey == nil {
            // NaN cannot outrank any observation and must not mask another finite scoped read.
            guard !candidate.readTime.timeIntervalSince1970.isNaN else { continue }
            if let previous = newestScoped[candidate.login], previous >= candidate.readTime { continue }
            newestScoped[candidate.login] = candidate.readTime
        }
        var newest: [String: Input] = [:]
        for candidate in prepared {
            if !candidate.identified, candidate.input.report.entries.isEmpty,
               providersWithReadings.contains(candidate.input.provider) { continue }
            let report = candidate.input.report
            if candidate.input.provider == .claude, report.claudeOwnerKey == nil,
               report.accountUuid.map({ ownedClaudeUUIDs.contains($0.lowercased()) })
                   ?? (CachedAccount.identity(report).map { ownedClaudeLabels.contains($0) } ?? false) { continue }
            if candidate.identified, !candidate.scoped, report.accountIdentity == nil, report.claudeOwnerKey == nil,
               let scopedRead = newestScoped[candidate.login], scopedRead > candidate.readTime {
                continue
            }
            if let previous = newest[candidate.id], rank(previous) >= rank(candidate.input) { continue }
            newest[candidate.id] = candidate.input
        }
        return newest.keys.sorted().compactMap { newest[$0] }
    }

    private static func rank(_ input: Input) -> (Date, Int, Int) {
        (input.observedAt ?? .distantPast, input.source.local ? 1 : 0, input.source == .current ? 1 : 0)
    }

    private static func hasWorkspace(_ report: UsageReport) -> Bool {
        [report.accountType, report.workspace].contains { $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
    }

    private static func row(_ input: Input, now: Date, range: ClosedRange<Date>) -> Row {
        let fresh = input.sourceHealthy && input.observedAt.map { (0...600).contains(now.timeIntervalSince($0)) } == true
        let mainBucket = input.report.entries.first?.bucketId
        let limits = input.report.entries.map { entry -> Limit in
            let reported = entry.window.usedPercent.flatMap { $0.isFinite && (0...100).contains($0) ? 100 - $0 : nil }
            let resetValid = entry.window.resetsAt.map { $0.isFinite && $0 > now.timeIntervalSince1970 } ?? true
            let main = input.provider != .antigravity && entry.bucketId == mainBucket
            return Limit(entry: entry, main: main, remaining: fresh && resetValid ? reported : nil,
                         reportedRemaining: reported,
                         label: main || input.provider == .antigravity ? entry.window.label : "\(entry.bucketName) \(entry.window.label)")
        }
        let main = limits.filter(\.main)
        let remaining = !main.isEmpty && main.allSatisfy({ $0.remaining != nil }) ? main.compactMap(\.remaining).min() : nil
        let candidates = main.isEmpty ? limits : main
        let selected = input.provider == .antigravity
            ? limits.first { $0.id == input.report.preferredEntry?.id }
            : candidates.min { ($0.reportedRemaining ?? 101, $0.id) < ($1.reportedRemaining ?? 101, $1.id) }
        let reason = capacityReason(input, fresh: fresh, limits: limits, now: now)
        let capacity = reason == nil ? input.capacity : nil
        return Row(input: input, fresh: fresh, limits: limits, remaining: remaining,
                   traceLabel: selected?.label ?? "Quota", trace: selected.map { trace(input, limit: $0, fresh: fresh, now: now, range: range) } ?? [],
                   resetMarkers: selected.map { resetMarkers(input, limit: $0, range: range, now: now) } ?? [],
                   capacity: capacity, reason: reason ?? "At observed use · main plan limits")
    }

    private static func resetMarkers(_ input: Input, limit: Limit, range: ClosedRange<Date>, now: Date) -> [QuotaResetTimeline.Marker] {
        let readings = input.history[limit.id] ?? []
        let display = BurnHistory.DisplayHistory(
            verified: readings.filter { $0.provenance == (input.identified ? .observed : .providerReading) }.map(\.sample),
            legacyAccount: readings.filter { $0.provenance == .legacy }.map(\.sample),
            providerReference: readings.filter { $0.provenance == .earlierProvider }.map(\.sample))
        return QuotaResetTimeline.markers(history: display, window: limit.entry.window,
            observedAt: input.observedAt, range: range, now: now, accountIdentified: input.identified)
    }

    private static func capacityReason(_ input: Input, fresh: Bool, limits: [Limit], now: Date) -> String? {
        guard !limits.isEmpty else { return "Waiting for quota readings" }
        guard input.identified else { return "Account unverified · provider readings" }
        guard fresh else { return input.sourceHealthy ? "Saved reading · current capacity unknown" : "Source unavailable · saved readings" }
        guard input.source.local else { return "Peer reading · work time unmeasured" }
        let main = limits.filter(\.main)
        guard !main.isEmpty, main.allSatisfy({ $0.remaining != nil }) else { return "Main limit unknown or reset unconfirmed" }
        guard main.allSatisfy({ ($0.entry.window.windowDurationMins ?? 0) > 0 && $0.entry.window.resetsAt != nil }) else {
            return "Limit duration or reset unknown"
        }
        guard limits.filter({ !$0.main }).allSatisfy({ ($0.remaining ?? 0) > 0 }) else { return "Model cap unknown or exhausted" }
        guard let capacity = input.capacity, capacity.hours.isFinite, capacity.hours >= 0,
              capacity.observedHours.isFinite, capacity.observedHours >= 3, capacity.observedDays >= 2,
              ["early", "ready"].contains(capacity.quality), capacity.through > now,
              capacity.through.timeIntervalSince1970.isFinite else { return "Work time unmeasured" }
        guard let firstReset = main.compactMap({ $0.entry.window.resetsAt }).min(),
              capacity.through.timeIntervalSince1970 <= firstReset else { return "Work time exceeds verified reset" }
        return nil
    }

    private static func trace(_ input: Input, limit: Limit, fresh: Bool, now: Date, range: ClosedRange<Date>) -> [TracePoint] {
        var readings = (input.history[limit.id] ?? []).filter { reading in
            range.contains(reading.sample.time) && reading.sample.time <= now && reading.sample.used.isFinite &&
            (0...100).contains(reading.sample.used) && input.observedAt.map { reading.sample.time <= $0 } == true
        }
        if let observedAt = input.observedAt, range.contains(observedAt), observedAt <= now,
           let used = limit.entry.window.usedPercent, !readings.contains(where: { $0.sample.time == observedAt }) {
            readings.append(Reading(sample: .init(time: observedAt, used: used, resetsAt: limit.entry.window.resetsAt),
                                    provenance: input.identified ? .observed : .providerReading))
        }
        readings.sort { $0.sample.time < $1.sample.time }
        var points: [TracePoint] = [], segment = 0
        var previous: Reading?
        for reading in readings {
            if let previous, breaksTrace(previous, reading, minutes: limit.entry.window.windowDurationMins) {
                segment += 1
            }
            points.append(.init(time: reading.sample.time, remaining: 100 - reading.sample.used,
                                series: "\(reading.provenance.rawValue)/\(segment)", projected: false))
            previous = reading
        }
        if fresh, input.identified, input.source.local, let forecast = input.forecasts[limit.id] {
            points += forecast.points.filter { $0.time >= now && range.contains($0.time) }.map {
                TracePoint(time: $0.time, remaining: 100 - $0.used, series: "forecast", projected: true)
            }
        }
        return points
    }

    private static func breaksTrace(_ previous: Reading, _ next: Reading, minutes: Int?) -> Bool {
        if previous.provenance != next.provenance || next.sample.time.timeIntervalSince(previous.sample.time) > 3_600 ||
            next.sample.used < previous.sample.used { return true }
        // A reset change identifies a new allowance even when its duration is unreported.
        guard (minutes ?? 0) > 0 else { return previous.sample.resetsAt != next.sample.resetsAt }
        guard let before = previous.sample.resetsAt, let after = next.sample.resetsAt else { return previous.sample.resetsAt != next.sample.resetsAt }
        return abs(after - before) > 1
    }
}

/// Provider cards preserve each account; charts share a 0–100% remaining scale.
struct CapacityOverview: View {
    @Environment(\.hideAccountEmails) private var hideEmails
    let store: MeterStore
    private let history: BurnHistory
    @State private var hydrationState: BurnHistory.HydrationState
    private let codex: AccountCache
    private let claude: AccountCache
    private let cursor: CursorAccountCache
    private let antigravity: AntigravityAccountCache
    @StateObject private var planning: AccountPlanningController
    @StateObject private var classifications: AccountClassificationStore
    @State private var scope: AccountPlanningModel.Scope = .all
    @State private var grouping: AccountPlanningModel.Grouping = .provider
    @State private var scenario: AccountPlanningModel.Scenario = .idle
    @State private var horizon: Double = 6
    @State private var expandedProviders: Set<Provider> = []
    @State private var planningDetailsExpanded = false
    private let scopeOverride: Binding<AccountPlanningModel.Scope>?
    @Environment(\.colorScheme) private var scheme
    let width: CGFloat
    let standardCompact: Bool

    init(store: MeterStore, width: CGFloat, classifications: AccountClassificationStore? = nil,
         planning: AccountPlanningController? = nil, scope: Binding<AccountPlanningModel.Scope>? = nil,
         expandedDetails: Bool = false, standardCompact: Bool = false) {
        self.store = store
        history = store.burn
        _hydrationState = State(initialValue: store.burn.hydrationState)
        self.codex = store.codexAccounts
        self.claude = store.claudeAccounts
        self.cursor = store.cursorAccounts
        self.antigravity = store.antigravityAccounts
        self.width = width
        self.standardCompact = standardCompact
        self.scopeOverride = scope
        _expandedProviders = State(initialValue: expandedDetails ? Set(Provider.allCases) : [])
        _planning = StateObject(wrappedValue: planning ?? AccountPlanningController())
        _classifications = StateObject(wrappedValue: classifications ?? AccountClassificationStore())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: standardCompact ? 5 : 7) {
            if !standardCompact { planningControls }
            if let notice = hydrationState.notice ?? (planning.computing ? "Updating planning…" : (standardCompact ? nil : " ")) {
                Text(notice)
                    .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if hydrationState == .failed {
                Button("Retry history") { history.retryHydration() }.controlSize(.small)
            }
            if hydrationState == .loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: standardCompact ? 110 : 300)
            } else if let result = planning.result {
                if standardCompact {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Combined active use").font(.system(size: 10, weight: .medium))
                        Spacer(minLength: 8)
                        Text(hydrationState == .failed ? "History unavailable"
                             : result.capacity.feasibleHours.map { "≈\(hours($0)) h · main limits" } ?? "Unmeasured")
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .help("Estimated sequential use at each account's observed rate, in reset order. Main plan limits only; model caps are listed separately. No assumed refills or switching delay. This is not a productivity estimate.")
                    }
                    Text(coverage(result.capacity)).font(.system(size: 9)).foregroundStyle(.secondary)
                    DisclosureGroup("Planning chart, controls & account breakdown", isExpanded: $planningDetailsExpanded) {
                        VStack(alignment: .leading, spacing: 7) {
                            if planningDetailsExpanded {
                                planningControls
                                AccountPlanningView(model: result.planning, width: width)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: min(250, width)), spacing: 8, alignment: .top)], alignment: .leading, spacing: 8) {
                                    ForEach(Provider.allCases.filter { provider in result.capacity.rows.contains { $0.input.provider == provider } }) { provider in
                                        providerCard(provider, rows: result.capacity.rows.filter { $0.input.provider == provider }.sorted { $0.id < $1.id }, range: result.capacity.traceRange)
                                    }
                                }
                            }
                        }.padding(.top, 4)
                    }.font(.system(size: 10)).foregroundStyle(.secondary)
                } else {
                    AccountPlanningView(model: result.planning, width: width)
                    HStack(alignment: .firstTextBaseline) {
                        Text("Combined active use").font(.system(size: 10, weight: .medium))
                        Spacer(minLength: 8)
                        Text(hydrationState == .failed ? "History unavailable"
                             : result.capacity.feasibleHours.map { "≈\(hours($0)) h · main limits" } ?? "Unmeasured")
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .help("Estimated sequential use at each account's observed rate, in reset order. Main plan limits only; model caps are listed separately. No assumed refills or switching delay. This is not a productivity estimate.")
                    }
                    Text(coverage(result.capacity)).font(.system(size: 9)).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: min(250, width)), spacing: 8, alignment: .top)], alignment: .leading, spacing: 8) {
                        ForEach(Provider.allCases.filter { provider in result.capacity.rows.contains { $0.input.provider == provider } }) { provider in
                            providerCard(provider, rows: result.capacity.rows.filter { $0.input.provider == provider }.sorted { $0.id < $1.id }, range: result.capacity.traceRange)
                        }
                    }
                }
            } else {
                Text("Preparing account planning…").font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: standardCompact ? 90 : 300)
            }
        }.frame(width: width, alignment: .leading)
            .onAppear { refreshPlanning() }
            .onReceive(planning.sourceChangesForView(store.meters)) { _ in schedulePlanning() }
            .onReceive(codex.objectWillChange) { _ in schedulePlanning() }
            .onReceive(claude.objectWillChange) { _ in schedulePlanning() }
            .onReceive(cursor.objectWillChange) { _ in schedulePlanning() }
            .onReceive(antigravity.objectWillChange) { _ in schedulePlanning() }
            .onReceive(history.objectWillChange) { _ in schedulePlanning() }
            .onReceive(history.$hydrationState.removeDuplicates()) { hydrationState = $0 }
            .onReceive(classifications.objectWillChange) { _ in schedulePlanning() }
            .onReceive(store.$enabled) { _ in schedulePlanning() }
            .onReceive(store.$now) { now in if planning.clockNeedsUpdate(now) { schedulePlanning() } }
            .onChange(of: selectedScope.wrappedValue) { _ in refreshPlanning() }
            .onChange(of: grouping) { _ in refreshPlanning() }
            .onChange(of: scenario) { _ in refreshPlanning() }
            .onChange(of: horizon) { _ in refreshPlanning() }
    }

    private var planningControls: some View {
        let groupAndHorizon = HStack(spacing: 6) {
            Picker("Group by", selection: $grouping) {
                ForEach(AccountPlanningModel.Grouping.allCases) { Text($0.label).tag($0) }
            }.accessibilityLabel("Group account planning layers")
            Picker("Future", selection: $horizon) { Text("6H").tag(6.0); Text("24H").tag(24.0) }
                .pickerStyle(.segmented).labelsHidden().accessibilityLabel("Planning horizon")
        }
        let scenarioPicker = Picker("Scenario", selection: $scenario) {
            ForEach(AccountPlanningModel.Scenario.allCases) { Text($0.label).tag($0) }
        }.accessibilityLabel("Conditional planning scenario")
        return VStack(alignment: .leading, spacing: 5) {
            if width < 400 { accountScopePicker.pickerStyle(.menu) }
            else { accountScopePicker.pickerStyle(.segmented) }
            if standardCompact {
                groupAndHorizon
                scenarioPicker
            } else {
                // Expanded keeps the plot high: grouping, horizon and scenario share a row when they fit.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { groupAndHorizon.fixedSize(); scenarioPicker.fixedSize() }
                    VStack(alignment: .leading, spacing: 5) { groupAndHorizon; scenarioPicker }
                }
            }
        }.font(.system(size: 10)).controlSize(.small)
    }

    private var accountScopePicker: some View {
        Picker("Accounts", selection: selectedScope) {
            ForEach(AccountPlanningModel.Scope.allCases) { item in
                Text(item.label).tag(item)
            }
        }.labelsHidden().accessibilityLabel("Account planning scope").frame(maxWidth: .infinity)
    }

    private func schedulePlanning() { planning.captureAfterChange { refreshPlanning() } }
    private var selectedScope: Binding<AccountPlanningModel.Scope> { scopeOverride ?? $scope }
    private func refreshPlanning() {
        let captured = inputs().map { input in
            AccountPlanningModel.Input(source: input, category: classifications.category(provider: input.provider, report: input.report), cadence: [:])
        }
        planning.submit(inputs: captured, now: store.now, evidence: history.evidenceSnapshot(),
                        scope: selectedScope.wrappedValue, grouping: grouping, scenario: scenario, horizon: horizon * 3_600)
    }

    private func coverage(_ model: CapacityOverviewModel) -> String {
        let unverified = model.unverifiedCount > 0 ? " · \(model.unverifiedCount) unverified provider\(model.unverifiedCount == 1 ? "" : "s")" : ""
        let partial = model.measuredCount < model.accountCount || model.unverifiedCount > 0 ? " · partial" : ""
        let early = model.early ? " · early estimate" : ""
        let measured = model.accountCount > 0 ? "\(model.measuredCount)/\(model.accountCount) accounts measured" : "No verified accounts"
        return "\(model.freshCount)/\(model.rows.count) fresh · \(measured)\(unverified)\(partial)\(early)"
    }

    private func providerCard(_ provider: Provider, rows: [CapacityOverviewModel.Row], range: ClosedRange<Date>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Circle().fill(ActivityPalette.series(provider.colorSlot, scheme)).frame(width: 6, height: 6)
                Text(provider.name).font(.system(size: 11, weight: .semibold))
                Spacer()
                let count = rows.filter(\.identified).count
                Text(count > 0 ? "\(count) account\(count == 1 ? "" : "s")" : "Account unverified")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            RetainedProviderResetSummary(entries: rows.flatMap { row in
                (provider == .antigravity ? row.modelLimits : row.mainLimits).map(\.entry)
            }, modelOnly: provider == .antigravity, now: store.now, clock: store.$now.eraseToAnyPublisher())
            DisclosureGroup("Account details", isExpanded: Binding(get: { expandedProviders.contains(provider) }, set: {
                if $0 { expandedProviders.insert(provider) } else { expandedProviders.remove(provider) }
            })) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider() }
                    accountRow(row, range: range)
                }
            }.font(.system(size: 9))
            if let summary = planning.result?.planning.providerSummaries.first(where: { $0.id == provider }) {
                Text(summary.unknownWeight >= 100 ? "\(summary.supported)/\(summary.count) forecasts · index unknown" : "\(summary.supported)/\(summary.count) forecasts · \(Int(summary.headroom.rounded())) \(summary.conditionalCount > 0 ? "conditional index" : "index")\(summary.unknownWeight > 0 ? " + \(Int(summary.unknownWeight.rounded()))% unknown" : "")")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                let pace = scenario == .idle ? summary.idlePace : summary.observedPace
                Text("\(scenario == .idle ? "Idle scenario pace" : "Last measured pace (limiting quota)"): \(pace.indexRate.map { String(format: "%.2f index points/h", $0) } ?? "unmeasured") · \(pace.covered)/\(pace.total) members covered\(pace.covered < pace.total ? " · partial" : "")")
                    .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
    }

    private func accountRow(_ row: CapacityOverviewModel.Row, range: ClosedRange<Date>) -> some View {
        let tint = ActivityPalette.series(row.input.provider.colorSlot, scheme)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(tint).frame(width: 5, height: 5)
                Text(row.input.report.plan ?? "Plan unknown")
                    .font(.system(size: 10, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 2)
                Text(row.input.source.label).font(.system(size: 8)).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(accountIdentityLabel(row))
                .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(hideEmails ? "Account emails are hidden." : row.input.report.account ?? row.input.report.accountIdentity?.value ?? "This provider does not report a verified account identity.")
                .accessibilityLabel(hideEmails ? accountIdentityLabel(row) : row.input.report.accountIdentity.map { "Cursor account \($0.value)" } ?? (row.input.provider == .claude ? accountIdentityLabel(row) : row.input.report.account ?? "Provider readings"))
            if row.identified {
                Picker("Category", selection: Binding(get: {
                    classifications.category(provider: row.input.provider, report: row.input.report)
                }, set: { classifications.set($0, provider: row.input.provider, report: row.input.report) })) {
                    ForEach(AccountCategory.allCases) { Text($0.label).tag($0) }
                }.font(.system(size: 9)).controlSize(.mini)
                    .accessibilityLabel("Category for \(row.input.provider.name) \(row.input.provider == .claude || hideEmails ? accountIdentityLabel(row) : row.input.report.workspace ?? row.input.report.account ?? row.input.report.accountIdentity?.value ?? "account")")
            }
            planningEvidence(row)
            HStack(alignment: .center, spacing: 7) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.mainLimits.isEmpty && !row.modelLimits.isEmpty ? "Model limits" : row.remaining.map { "\(Int($0.rounded()))% left" } ?? "Unknown")
                        .font(.system(size: 13, weight: .semibold)).monospacedDigit().lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
                sparkline(row, range: range, tint: tint).frame(width: 92, height: 31)
            }
            RetainedAccountWindows(main: row.mainLimits.map(\.entry), models: row.modelLimits.map(\.entry),
                labels: Dictionary(row.limits.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first }),
                observedAt: row.input.observedAt, sourceHealthy: row.input.sourceHealthy, announcedResetAt: row.input.report.announcedResetAt, quotaUnconfirmed: row.input.report.quotaUnconfirmed,
                now: store.now, clock: store.$now.eraseToAnyPublisher())
            if row.input.provider == .codex {
                Text("Codex credits: \(CodexCredits.text(row.input.report.codexCredits, stale: !row.fresh))")
                    .font(.system(size: 8)).foregroundStyle(.secondary)
            }
            Text(row.allocatedHours.map { "\(hours($0)) h in reset-order plan" } ?? row.reason)
                .font(.system(size: 8)).foregroundStyle(.secondary).lineLimit(1).help(row.reason)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
    }

    private func accountIdentityLabel(_ row: CapacityOverviewModel.Row) -> String {
        let report = row.input.report
        let planned = planning.result?.planning.accounts.first { $0.id == row.id }
        if report.accountIdentity != nil, row.identified, let planned { return AccountPrivacy.redact(planned.label, hide: hideEmails) }
        let name = AccountPrivacy.workspace(report.workspace, hide: hideEmails) ?? AccountPrivacy.redact(report.account, hide: hideEmails)
            ?? report.accountIdentity?.label(hide: hideEmails) ?? "Provider readings"
        return planned?.identityLabel.map { AccountPrivacy.redact($0, hide: hideEmails) + " · " + name } ?? name
    }

    private func planningEvidence(_ row: CapacityOverviewModel.Row) -> some View {
        let account = planning.result?.planning.accounts.first { $0.id == row.id }
        return VStack(alignment: .leading, spacing: 2) {
            Text(row.input.observedAt.map { "Last read \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "No successful read")
                .font(.system(size: 8)).foregroundStyle(.secondary)
            Text(row.input.sourceHealthy ? (row.fresh ? "Last successful reading" : "Out of date · last successful reading retained")
                 : "Read unavailable · last successful reading retained")
                .font(.system(size: 8)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let account {
                DisclosureGroup("Pace by limit") {
                    ForEach(account.main, id: \.entry.id) { limit in
                        let observed = limit.historicRate.map { String(format: "%.2f points/h", $0) } ?? "unmeasured"
                        Text("\(limit.entry.window.label) · last cadence \(observed)")
                            .font(.system(size: 8)).foregroundStyle(.secondary)
                        if scenario == .idle {
                            Text(limit.idleRate.map { String(format: "If unused since last read: %.2f points/h", $0) } ?? "Idle scenario unavailable")
                                .font(.system(size: 8)).foregroundStyle(.secondary)
                        }
                    }
                }.font(.system(size: 10))
                if row.input.provider == .antigravity {
                    DisclosureGroup("Model cadence · separate allowances") {
                        ForEach(account.limits, id: \.entry.id) { limit in
                            Text("\(limit.entry.window.label) · last measured model pace \(limit.historicRate.map { String(format: "%.2f points/h", $0) } ?? "unmeasured")")
                                .font(.system(size: 8)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("Idle scenario unavailable · allowance duration unreported")
                            .font(.system(size: 8)).foregroundStyle(.secondary)
                    }.font(.system(size: 8))
                }
                Text(account.reason).font(.system(size: 8)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sparkline(_ row: CapacityOverviewModel.Row, range: ClosedRange<Date>, tint: Color) -> some View {
        Chart {
            QuotaResetMarks(markers: row.resetMarkers, range: range, compact: true)
            ForEach(row.trace) { point in
                LineMark(x: .value("Time", point.time), y: .value("Remaining", point.remaining), series: .value("Series", point.series))
                    .foregroundStyle(tint.opacity(point.series.hasPrefix("legacy") || point.series.hasPrefix("earlierProvider") ? 0.45 : 0.9))
                    .lineStyle(StrokeStyle(lineWidth: 1.3, dash: point.projected ? [3, 2] : []))
                if !point.projected {
                    PointMark(x: .value("Time", point.time), y: .value("Remaining", point.remaining))
                        .foregroundStyle(tint).symbolSize(4)
                }
            }
            RuleMark(x: .value("Now", store.now)).foregroundStyle(Color.secondary.opacity(0.3))
        }.chartXScale(domain: range).chartYScale(domain: 0...100).chartXAxis(.hidden).chartYAxis(.hidden)
            .help("\(row.traceLabel) remaining · last 24 hours and next 6 hours. Dashed segments use covered cadence; gaps stay unknown. Vertical dashed rules mark reported resets; teal ticks mark lower usage readings. Faded older points have unknown historical plan.")
            .accessibilityLabel("\(row.traceLabel) remaining trajectory")
    }

    private func hours(_ value: Double) -> String { String(format: "%.1f", value) }

    @MainActor private func inputs() -> [CapacityOverviewModel.Input] {
        store.activeMeters.flatMap { meter in
            var result = [makeInput(meter, report: meter.report ?? UsageReport(entries: []), observedAt: meter.updatedAt, source: .current)]
            let cache = meter.provider == .codex ? codex : meter.provider == .claude ? claude : nil
            for account in cache?.currentAccounts ?? []
                where !account.entries.isEmpty || account.codexCredits != nil {
                let report = account.usageReport
                result.append(makeInput(meter, report: report, observedAt: account.quotaObservedAt,
                                        source: account.device.map(CapacityOverviewModel.Source.peer) ?? .saved))
            }
            if meter.provider == .cursor {
                for account in cursor.accounts {
                    result.append(makeInput(meter, report: account.report, observedAt: account.updatedAt, source: .saved))
                }
            }
            if meter.provider == .antigravity {
                for account in antigravity.accounts {
                    result.append(makeInput(meter, report: account.report, observedAt: account.updatedAt, source: .saved))
                }
            }
            return result
        }
    }

    #if METER_TESTS
    @MainActor func inputsForTests() -> [CapacityOverviewModel.Input] { inputs() }
    #endif

    @MainActor private func makeInput(_ meter: ProviderMeter, report: UsageReport, observedAt: Date?,
                                      source: CapacityOverviewModel.Source) -> CapacityOverviewModel.Input {
        CapacityOverviewModel.Input(provider: meter.provider, report: report, observedAt: observedAt,
                                    source: source, healthy: source != .current || meter.error == nil)
    }
}
