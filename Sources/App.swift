import AppKit
import Combine
import SwiftUI
#if !METER_TESTS
import UserNotifications
#endif

private let meterLocale = Locale(identifier: "en_GB")

func percentage(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "—" }
    return "\(Int(value.rounded()))%"
}

func postDateLabel(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return "Today" }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
       calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
    return date.formatted(.dateTime.locale(meterLocale).day().month(.abbreviated))
}

func remainingTime(_ reset: Double?, now: Date = Date()) -> String {
    RetainedResetPresentation.countdown(reset, now: now)
}

func resetDate(_ timestamp: Double?) -> String? {
    guard let timestamp, timestamp.isFinite else { return nil }
    let formatter = DateFormatter()
    formatter.locale = meterLocale
    formatter.dateFormat = "d MMM, HH:mm"
    return formatter.string(from: Date(timeIntervalSince1970: timestamp))
}

/// Countdown text for a window. An unused window without a reset time has not started yet.
func resetSummary(_ window: RateLimitWindow, now: Date) -> String {
    guard let reset = window.resetsAt else {
        let timedUnused = window.usedPercent == 0 && window.windowDurationMins.map { $0 > 0 } == true
        return timedUnused ? "Not started" : "Reset time unavailable"
    }
    guard reset.isFinite else { return "Reset time unavailable" }
    return reset <= now.timeIntervalSince1970 ? "Reset unconfirmed" : "Resets in \(remainingTime(reset, now: now))"
}

func meterColor(_ value: Double?) -> Color {
    guard let value else { return .secondary }
    if value >= 95 { return .red }
    if value >= 80 { return .orange }
    return .accentColor
}

/// How much the panel shows. Compact keeps headlines; Expanded adds budgets and account detail.
enum Density: String, CaseIterable, Identifiable {
    case compact, standard, expanded
    var id: String { rawValue }
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var symbol: String {
        switch self {
        case .compact: return "rectangle.compress.vertical"
        case .standard: return "rectangle"
        case .expanded: return "rectangle.expand.vertical"
        }
    }
    var next: Density { self == .compact ? .standard : (self == .standard ? .expanded : .compact) }
    var columnWidth: CGFloat {
        switch self {
        case .compact: return 368
        case .standard: return 286
        case .expanded: return 256
        }
    }
    var summary: String {
        switch self {
        case .compact: return "Headlines and a small activity chart"
        case .standard: return "Quota and charts; details on demand"
        case .expanded: return "Account, model and pace details inline"
        }
    }
}

/// A one-click remedy for a provider error.
enum ProviderFix: Equatable {
    case renewClaude
    case openApp(String)

    var title: String {
        switch self {
        case .renewClaude: return "Sign In to Claude Code…"
        case .openApp(let name): return "Open \(name)"
        }
    }

    static func suggested(for error: Error) -> ProviderFix? {
        if (error as? ClaudeClientError)?.offersSignIn == true { return .renewClaude }
        if error is CursorClientError { return .openApp("Cursor") }
        if let error = error as? AntigravityClientError, case .notRunning = error { return .openApp("Antigravity") }
        return nil
    }
}

/// Usage, freshness and window selection for one provider.
@MainActor
final class ProviderMeter: ObservableObject, Identifiable {
    let provider: Provider
    nonisolated var id: String { provider.rawValue }
    @Published var report: UsageReport?
    @Published var updatedAt: Date?
    @Published var error: String?
    @Published var fix: ProviderFix?
    @Published var refreshing = false
    @Published var now = Date()
    @Published var selectedID: String? {
        didSet {
            var saved = preferences.dictionary(forKey: "selectedWindows") as? [String: String] ?? [:]
            saved[provider.rawValue] = selectedID
            preferences.set(saved, forKey: "selectedWindows")
            onChange?()
        }
    }
    @Published var calibrationEnabled: Bool {
        didSet {
            preferences.set(calibrationEnabled, forKey: "antigravityCalibration.enabled")
            if !calibrationEnabled { calibrationState.invalidatePendingSamples(); saveCalibration() }
            onChange?()
        }
    }
    @Published private(set) var calibrationState: AntigravityCalibrationState
    @Published var planCalibrationEnabled: Bool {
        didSet {
            preferences.set(planCalibrationEnabled, forKey: "planYield.enabled." + provider.rawValue)
            if !planCalibrationEnabled { invalidatePlanYield() }
            onChange?()
        }
    }
    @Published private(set) var planYieldState: PlanYieldState
    /// Supplied by the local native telemetry receiver; activity display selections never bind ownership.
    var planYieldRead: ((UsageReport, Date) -> PlanYieldReading)?
    var onChange: (() -> Void)?
    /// Applies retained invalidation before publication, telemetry, burn and routing can see a read.
    var qualifyReport: ((UsageReport, Date) -> UsageReport)?
    /// Called after every read: the report on success, nil on failure.
    var onResult: ((UsageReport?, Date) -> Void)?
    /// Called after every successful read, for burn history.
    var onSample: ((UsageReport, Date) -> Void)?
    /// Invalidate only existing retained Cursor observations; rejected quotas never reach onResult/onSample.
    var onCursorInvalidation: (([ProviderAccountIdentity]) -> Void)?
    /// Used by the desktop display only. A saved observation never enters the refresh callbacks.
    var loadSavedQuota: ((ProviderAccountIdentity?) -> (report: UsageReport, updatedAt: Date)?)? {
        didSet { savedQuota = loadSavedQuota?(nil) }
    }
    private var savedQuota: (report: UsageReport, updatedAt: Date)?
    private(set) var lastAttempt: Date?
    private let preferences: UserDefaults
    private let read: () async throws -> ProviderRead
    private let calibrationRead: ((Date) async throws -> AntigravityCalibrationRead)?
    private let cursorCalibrationReader: CursorPlanCalibrationReader?
    private var fetchTask: Task<Void, Never>?
    private var resetRequestedFor: Double?

    init(provider: Provider, preferences: UserDefaults = .standard, read: (() async throws -> UsageReport)? = nil,
         publicationRead: (() async throws -> ProviderRead)? = nil) {
        self.provider = provider
        self.preferences = preferences
        planCalibrationEnabled = preferences.object(forKey: "planYield.enabled." + provider.rawValue) as? Bool ?? true
        var savedYield = preferences.data(forKey: "planYield.state.v1." + provider.rawValue)
            .flatMap { $0.count <= 2_097_152 ? try? JSONDecoder().decode(PlanYieldState.self, from: $0) : nil } ?? .init()
        // An app restart cannot certify delivery of native events while the receiver was closed.
        savedYield.invalidatePendingSamples()
        planYieldState = savedYield
        calibrationEnabled = preferences.object(forKey: "antigravityCalibration.enabled") as? Bool ?? true
        calibrationState = preferences.data(forKey: "antigravityCalibration.v1")
            .flatMap { try? JSONDecoder().decode(AntigravityCalibrationState.self, from: $0) } ?? .init()
        calibrationRead = provider == .antigravity && read == nil && publicationRead == nil
            ? { since in try await AntigravityClient().readCalibration(since: since) } : nil
        cursorCalibrationReader = provider == .cursor && read == nil && publicationRead == nil
            ? CursorPlanCalibrationReader() : nil
        if let publicationRead { self.read = publicationRead }
        else if let read { self.read = { ProviderRead(report: try await read()) } }
        else if provider == .cursor { self.read = { try await CursorClient().readForPublication() } }
        else { self.read = { ProviderRead(report: try await provider.read()) } }
        _selectedID = Published(initialValue: (preferences.dictionary(forKey: "selectedWindows") as? [String: String])?[provider.rawValue])
    }

    /// The newest reset the provider announced for everyone; one that postdates the last read shows
    /// the meter as reset until a read lands (see `MeterStore.applyUniversalResets`).
    @Published var universalReset: UniversalReset?
    /// The last read predates the announced reset.
    var awaitsUniversalReset: Bool {
        guard let reset = universalReset, let updatedAt else { return false }
        return updatedAt < reset.date
    }

    /// A current session can project a reset. Saved quota always shows the measured value.
    var projection: (report: UsageReport, assumed: [String: AssumedReset])? {
        displayReport.map {
            if showingSavedQuota { return ($0, [:]) }
            return ResetProjection.apply($0, observedAt: updatedAt, announced: universalReset, now: now)
        }
    }
    var showingSavedQuota: Bool {
        if report == nil { return savedQuota != nil }
        return (provider == .cursor || provider == .antigravity) && error != nil && report?.sourceDevice == nil
    }
    var displayReport: UsageReport? { report ?? savedQuota?.report }
    var displayUpdatedAt: Date? { report == nil ? (savedQuota?.updatedAt ?? updatedAt) : updatedAt }
    var shownReport: UsageReport? { projection?.report }
    var assumedResets: [String: AssumedReset] { projection?.assumed ?? [:] }
    /// Set while the headline window shows a reset that no read has confirmed yet.
    var headlineAssumedReset: AssumedReset? {
        // Antigravity's combined estimate has no single reset of its own.
        guard !showsAggregate, let projection, let id = (resolvedMeterSelection(provider: provider, report: projection.report, selectedID: selectedID)
            ?? projection.report.preferredEntry)?.id else { return nil }
        return projection.assumed[id]
    }

    var selectedEntry: UsageEntry? {
        resolvedMeterSelection(provider: provider, report: shownReport, selectedID: selectedID)
    }
    var entry: UsageEntry? { selectedEntry ?? shownReport?.preferredEntry }
    /// The headline window exactly as last read, before any local reset.
    var readEntry: UsageEntry? {
        resolvedMeterSelection(provider: provider, report: report, selectedID: selectedID) ?? report?.preferredEntry
    }
    var showsAggregate: Bool { provider == .antigravity && selectedEntry == nil && !showingSavedQuota }
    var allowanceProfile: AntigravityAllowanceProfile? { calibrationState.profile(for: report, at: now) }
    var aggregate: AntigravityAggregate {
        AntigravityAggregate(report: report, profile: allowanceProfile, now: now, stale: stale)
    }
    var headlineEntry: UsageEntry? { showsAggregate ? aggregate.entry : entry }
    var headlineUncertain: Bool { showsAggregate ? stale || aggregate.remainingPercent == nil : uncertain }
    var calibrationProgress: String { calibrationState.progress(for: report, at: now) }
    var calibrationSummary: String {
        if !calibrationEnabled { return "Calibration paused" }
        let count = aggregate
        return "Learning from normal use · \(count.calibratedCount) of \(count.modelCount) models ready"
    }
    var yieldLearningEnabled: Bool {
        get { provider == .antigravity ? calibrationEnabled : planCalibrationEnabled }
        set { if provider == .antigravity { calibrationEnabled = newValue } else { planCalibrationEnabled = newValue } }
    }
    var yieldEstimates: [LimitYieldEstimate] {
        yieldEstimates(at: now)
    }
    func yieldEstimates(at date: Date) -> [LimitYieldEstimate] {
        if provider == .antigravity { return antigravityYieldEstimates(at: date) }
        return planYieldState.estimates(provider: provider, report: report, at: date, stale: isStale(at: date),
                                        paused: !planCalibrationEnabled)
    }
    private func antigravityYieldEstimates(at date: Date) -> [LimitYieldEstimate] {
        let evidence = calibrationState.evidence(for: report, at: date)
        let profile = calibrationState.profile(for: report, at: date)
        return (report?.entries ?? []).map { entry in
            let full = profile?.fullAllowances[entry.id]
            let fresh = !isStale(at: date) && report?.sourceDevice == nil && report?.sourceUnavailable == false
                && (entry.window.resetsAt.map { $0 > date.timeIntervalSince1970 } ?? false)
            let remaining = fresh ? full.flatMap { amount in entry.window.usedPercent.map { amount * (1 - $0 / 100) } } : nil
            let state: LimitYieldEstimate.State = !calibrationEnabled ? .paused : !fresh ? .unavailable : full == nil ? .learning : .estimated
            return LimitYieldEstimate(id: entry.id, label: entry.window.label, state: state, unit: .tokens,
                basis: "input_output_tokens", fullAllowance: full, remainingAllowance: remaining,
                observations: evidence[entry.id]?.count ?? 0, observedQuotaPoints: evidence[entry.id]?.points ?? 0,
                reason: !calibrationEnabled ? "Learning paused" : !fresh ? "Current quota unavailable; remaining yield is unknown"
                    : full == nil ? "Learning from normal model usage" : "Estimated from this model's observed workload",
                learnedAt: evidence[entry.id]?.learnedAt, sourceUpdatedAt: updatedAt)
        }
    }
    func restartPlanYield() {
        if provider == .antigravity { restartCalibration(); return }
        planYieldState.reset(provider: provider, report: report)
        cursorCalibrationReader?.invalidate()
        savePlanYield()
        planCalibrationEnabled = true
        refresh()
    }
    fileprivate func invalidatePlanYield() {
        planYieldState.invalidatePendingSamples()
        cursorCalibrationReader?.invalidate()
        savePlanYield()
    }
    private func savePlanYield() {
        if let data = try? JSONEncoder().encode(planYieldState), data.count <= 2_097_152 {
            preferences.set(data, forKey: "planYield.state.v1." + provider.rawValue)
        }
    }
    func restartCalibration() {
        calibrationState.reset(for: report)
        saveCalibration()
        calibrationEnabled = true
        refresh()
    }
    private func saveCalibration() {
        if let data = try? JSONEncoder().encode(calibrationState) {
            preferences.set(data, forKey: "antigravityCalibration.v1")
        }
    }
    var modelAllowanceContext: String {
        if showsAggregate { return aggregate.context }
        guard let entry, entry.window.usedPercent != nil else { return "Model allowance unknown · quotas are separate" }
        return selectedEntry != nil ? "Selected model allowance · quotas are separate" : "Most remaining model allowance · quotas are separate"
    }
    var mainBucketId: String? { displayReport?.entries.first?.bucketId }
    var stale: Bool { isStale(at: now) }
    func isStale(at date: Date) -> Bool {
        (report?.quotaUnconfirmed == true || report?.awaitsAnnouncedReset == true) || error != nil || (updatedAt.map { date < $0 || date.timeIntervalSince($0) > 600 } ?? true)
    }
    var resetPending: Bool { isResetPending(at: now) }
    /// The last read's headline reset time has passed and no read has confirmed it yet.
    func isResetPending(at date: Date) -> Bool {
        let window = showingSavedQuota ? entry?.window : readEntry?.window
        return window?.resetsAt.map { $0 <= date.timeIntervalSince1970 } ?? false
    }
    /// A locally reset headline is unused since its reset as far as this meter knows; otherwise an
    /// old or failed read leaves current usage uncertain.
    var uncertain: Bool { headlineAssumedReset == nil && (stale || resetPending) }
    var statusResetCount: Int? { stale ? nil : report?.availableResetCount }
    var creditAvailabilityText: String { CodexCredits.text(report?.codexCredits, stale: stale) }
    var resetAvailabilityText: String {
        guard let count = report?.availableResetCount else { return "Unavailable" }
        return stale ? "\(count) · Out of date" : "\(count) available"
    }

    /// A short label for a window relative to this provider's main limit.
    func label(for entry: UsageEntry) -> String {
        StripState.label(for: entry, mainBucket: mainBucketId, headline: self.entry)
    }

    func refreshIfDue() {
        // An attempt dated ahead of the clock means the clock was set back; waiting for it could take hours.
        guard lastAttempt.map({ let age = Date().timeIntervalSince($0); return age < 0 || age >= provider.refreshInterval }) ?? true else { return }
        refresh()
    }

    /// Remove only the current display; accepted account history remains in AccountCache.
    func invalidateClaudeSelection() {
        guard provider == .claude else { return }
        cancel()
        report = nil
        updatedAt = nil
        error = nil
        fix = nil
        onChange?()
    }

    func tick(_ date: Date) {
        if now != date { now = date }
        // Any window whose reset time has passed (the week or its five-hour session) is re-read once.
        let passed = report?.entries.compactMap(\.window.resetsAt).filter { $0 <= date.timeIntervalSince1970 }.max()
        if let reset = passed, resetRequestedFor != reset {
            resetRequestedFor = reset
            refresh()
        }
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        lastAttempt = Date()
        onChange?()
        fetchTask = Task {
            do {
                let pending: ProviderRead
                var calibration: AntigravityCalibrationRead?
                if calibrationEnabled, let calibrationRead {
                    let observation = try await calibrationRead(calibrationState.samplingSince(for: report, at: Date()))
                    calibration = observation
                    pending = ProviderRead(report: observation.report)
                } else if planCalibrationEnabled, let cursorCalibrationReader {
                    pending = try await cursorCalibrationReader.read()
                } else { pending = try await read() }
                guard !Task.isCancelled else { return }
                var result = pending.report
                let receivedAt = Date()
                try pending.validatePublication()
                if let reset = universalReset, reset.date <= receivedAt,
                   (result.observedAt ?? receivedAt) < reset.date {
                    result.announcedResetAt = reset.date
                }
                result = qualifyReport?(result, receivedAt) ?? result
                if provider != .antigravity, planCalibrationEnabled {
                    let reading = result.permitsQuotaSampling ? (result.planYieldReading ?? planYieldRead?(result, receivedAt)) : nil
                    result.planYieldReading = reading
                    planYieldState.observe(provider: provider, report: result, reading: reading, at: receivedAt)
                    savePlanYield()
                }
                if let calibration, calibrationEnabled {
                    calibrationState.observe(report: result, samples: calibration.samples,
                        at: calibration.sampledAt ?? receivedAt, coverageComplete: calibration.coverageComplete)
                    saveCalibration()
                }
                report = result
                // Another device's synced reading keeps its own time, so its age shows as staleness.
                updatedAt = result.observedAt ?? receivedAt
                error = result.quotaUnconfirmed ? "Quota is unconfirmed. A retained API response conflicts with reset evidence; awaiting a new API reading."
                    : result.sourceUnavailable ? "The source device could not refresh \(provider.name) usage. Saved limits are out of date." : nil
                fix = nil
                onResult?(result, result.observedAt ?? receivedAt)
                // Burn history records only reads made on this Mac.
                if result.permitsQuotaSampling { onSample?(result, result.observedAt ?? receivedAt) }
            } catch ClaudeClientError.profileChangedDuringRead {
                // Same selected owner; discard the obsolete receipt and keep accepted quota.
                guard !Task.isCancelled else { return }
            } catch {
                guard !Task.isCancelled else { return }
                if provider == .antigravity { calibrationState.invalidatePendingSamples(); saveCalibration() }
                invalidatePlanYield()
                if provider == .cursor {
                    let failure = error as? CursorReadFailure
                    let issue = error as? CursorClientError
                    let identity = failure?.identity ?? issue?.invalidatedIdentity
                    if failure != nil || issue?.invalidatesLiveReading == true {
                        onCursorInvalidation?([report?.accountIdentity, identity].compactMap { $0 })
                    }
                    if failure?.invalidatesLiveReading == true || issue?.invalidatesLiveReading == true ||
                        (identity != nil && identity != report?.accountIdentity && report?.sourceDevice == nil) {
                        report = nil
                        updatedAt = nil
                    }
                    savedQuota = loadSavedQuota?(identity)
                }
                if provider == .claude {
                    let changed = (error as? ClaudeClientError)?.invalidatesLiveIdentity == true
                    if changed || (error as? ClaudeReadFailure)?.invalidates(report) == true {
                        report = nil
                        updatedAt = nil
                    }
                }
                onResult?(nil, Date())
                self.error = (error as? LocalizedError)?.errorDescription ?? "Could not read \(provider.name) usage. Try again shortly."
                fix = ProviderFix.suggested(for: (error as? CursorReadFailure)?.cause ?? (error as? ClaudeReadFailure)?.cause ?? error)
            }
            now = Date()
            refreshing = false
            onChange?()
        }
    }

    /// Where work can run on the signed-in account, from the latest successful read. After a failed
    /// or old read the last good windows still count, marked stale (see `Router.liveSeat`).
    func seat(now: Date) -> Seat? {
        guard !showingSavedQuota, !awaitsUniversalReset else { return nil }
        return report.flatMap { Router.liveSeat(provider, report: $0, now: now, stale: isStale(at: now)) }
    }

    /// Peer knowledge changes availability immediately, without a new quota observation or sample.
    func adoptInvalidation(from cache: AccountCache) {
        guard let current = report else { return }
        let qualified = cache.applyingInvalidation(to: current, observedAt: updatedAt)
        guard qualified.quotaUnconfirmed != current.quotaUnconfirmed
            || qualified.quotaUnconfirmedAt != current.quotaUnconfirmedAt
            || qualified.announcedResetAt != current.announcedResetAt
            || qualified.sourceUnavailable != current.sourceUnavailable else { return }
        report = qualified
        if qualified.quotaUnconfirmed {
            error = "Quota is unconfirmed. A retained API response conflicts with reset evidence; awaiting a new API reading."
        }
        invalidatePlanYield()
        onChange?()
    }

    func cancel() {
        invalidatePlanYield()
        if provider == .antigravity { calibrationState.invalidatePendingSamples(); saveCalibration() }
        fetchTask?.cancel()
        fetchTask = nil
        refreshing = false
    }
}

@MainActor
final class MeterStore: ObservableObject {
    let updater = ReleaseChecker()
    let login = LoginPreference()
    let announcements: ResetAnnouncements
    let codexAccounts: AccountCache
    let claudeAccounts: AccountCache
    let cursorAccounts: CursorAccountCache
    let antigravityAccounts: AntigravityAccountCache
    let planTelemetry: PlanTelemetryStore
    let planTelemetryServer: PlanTelemetryServer
    private let planTelemetryToken: String
    @Published private(set) var planTelemetryNotice: String?
    let renewal: SignInRenewal
    /// Every Claude Code sign-in on this Mac with its latest read (in memory only).
    let claudeLogins: ClaudeLogins
    let activity: ActivityStore
    let promoFeed: PromoFeed
    let burn: BurnHistory
    let quotaArchive: QuotaArchiveStore
    let officialUpdates: OfficialUpdates
    let alerts: AlertCenter
    let guidance: GuidanceSettings
    let sync: SyncClient
    private var syncSubscription: AnyCancellable?
    let meters: [ProviderMeter]
    @Published var enabled: Set<Provider> {
        didSet {
            preferences.set(Provider.allCases.filter(enabled.contains).map(\.rawValue), forKey: "enabledProviders")
            if let scope = activity.scope, !enabled.contains(scope) { activity.scope = nil }
            if started { activity.refresh(enabled: enabled) }
            for meter in meters where !enabled.contains(meter.provider) { meter.cancel() }
            if started {
                for meter in activeMeters where !oldValue.contains(meter.provider) { meter.refresh() }
            }
            onChange?()
        }
    }
    @Published var iconOnly: Bool {
        didSet { preferences.set(iconOnly, forKey: "iconOnly"); onChange?() }
    }
    /// Masks account emails, workspace names and Cursor IDs everywhere the panel, dock and menu bar
    /// show them (`AccountPrivacy`). Display only; stored identities are unchanged.
    @Published var hideAccountEmails: Bool {
        didSet {
            preferences.set(hideAccountEmails, forKey: AccountPrivacy.preferenceKey)
            AccountPrivacy.hidden = hideAccountEmails
            onChange?()
        }
    }
    /// What the top dock shows: Minimal, Standard or Detailed (see `DockStyle`).
    @Published var dockStyle: DockStyle {
        didSet { preferences.set(dockStyle.rawValue, forKey: "dockStyle"); onChange?() }
    }
    @Published var showActivity: Bool {
        didSet { preferences.set(showActivity, forKey: "showActivity"); if showActivity && started { activity.refresh(enabled: enabled) } }
    }
    @Published var density: Density {
        didSet { preferences.set(density.rawValue, forKey: "density"); onChange?() }
    }
    /// The floating top dock; the menu bar item can be hidden when the dock is shown.
    @Published var showDock: Bool {
        didSet { preferences.set(showDock, forKey: "showDock"); if !showDock { showMenuBarItem = true }; onChange?() }
    }
    @Published var dockLockedToTop: Bool {
        didSet { preferences.set(dockLockedToTop, forKey: "dockLockedToTop"); onChange?() }
    }
    @Published var dockVisibilityMode: DockVisibilityMode {
        didSet { preferences.set(dockVisibilityMode.rawValue, forKey: "dockVisibilityMode"); onChange?() }
    }
    @Published var showMenuBarItem: Bool {
        didSet { preferences.set(showMenuBarItem, forKey: "showMenuBarItem"); if !showMenuBarItem { showDock = true }; onChange?() }
    }
    @Published var now = Date() {
        didSet { meters.forEach { if $0.now != now { $0.now = now } } }
    }
    @Published var pinned = false
    @Published private(set) var backgroundOpacity: Double
    var onAppearanceChange: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    func openSettings() { onOpenSettings?() }
    var onConnectPhone: (() -> Void)?
    func connectPhone() { onConnectPhone?() }

    /// Preview continuously; only save when the slider finishes (or a discrete change is made).
    func setBackgroundOpacity(_ value: Double, persist: Bool = true) {
        let value = MeterAppearance.boundedOpacity(value)
        if backgroundOpacity != value {
            backgroundOpacity = value
            onAppearanceChange?()
        }
        if persist, preferences.object(forKey: "backgroundOpacity") as? Double != value {
            preferences.set(value, forKey: "backgroundOpacity")
        }
    }

    var onChange: (() -> Void)?
    private let preferences: UserDefaults
    private var started = false
    private var refreshTimer: Timer?
    private var clockTimer: Timer?
    private var followsClaudeDesktop = true

    init(preferences: UserDefaults = .standard, announcements: ResetAnnouncements? = nil,
         readers: [Provider: () async throws -> UsageReport] = [:], activity: ActivityStore? = nil,
         renewal: SignInRenewal? = nil, promoFeed: PromoFeed? = nil, burn: BurnHistory? = nil,
         officialUpdates: OfficialUpdates? = nil, sync: SyncClient? = nil, overrides: UserOverrides? = nil,
         claudeLogins suppliedClaudeLogins: ClaudeLogins? = nil) {
        self.preferences = preferences
        followsClaudeDesktop = readers[.claude] == nil
        let telemetry = PlanTelemetryStore(preferences: preferences)
        planTelemetry = telemetry
        let telemetryToken = preferences.string(forKey: "planTelemetry.localToken")
            ?? UUID().uuidString + UUID().uuidString
        planTelemetryToken = telemetryToken
        preferences.set(telemetryToken, forKey: "planTelemetry.localToken")
        planTelemetryServer = PlanTelemetryServer(store: telemetry, token: telemetryToken)
        #if METER_TESTS
        self.sync = sync ?? SyncClient(ownID: "synthetic-meter", cacheDirectory: nil)
        #else
        self.sync = sync ?? SyncClient(ownID: SnapshotWriter.deviceID)
        #endif
        self.promoFeed = promoFeed ?? PromoFeed(cache: preferences)
        self.officialUpdates = officialUpdates ?? OfficialUpdates()
        #if METER_TESTS
        let burn = burn ?? BurnHistory(url: nil)
        #else
        let burn = burn ?? BurnHistory(hydrating: LocalLogScanner.defaultCacheURL?.appendingPathComponent("burn-history.plist"))
        #endif
        self.burn = burn
        let quotaArchive = QuotaArchiveStore(url: burn.displayArchiveURL)
        self.quotaArchive = quotaArchive
        quotaArchive.capture(burn.samples)
        alerts = AlertCenter(preferences: preferences)
        guidance = GuidanceSettings(preferences: preferences)
        let announcements = announcements ?? ResetAnnouncements(preferences: preferences)
        self.announcements = announcements
        let codexAccounts = AccountCache(preferences: preferences, legacyAccountType: codexAccountKind)
        self.codexAccounts = codexAccounts
        let claudeAccounts = AccountCache(preferences: preferences, key: "claudeAccountCache",
                                          correctPlan: { (overrides ?? UserOverrides.shared).plan(reported: $0, email: $1) })
        #if METER_TESTS
        let initialClaudeIdentities: [ClaudeOwnerIdentity] = []
        #else
        let initialClaudeIdentities = ClaudeLogin.listed(preferences: preferences).compactMap(\.identity).map {
            ClaudeOwnerIdentity(email: $0.email, workspace: $0.workspace,
                                accountUuid: $0.accountUuid, organizationUuid: $0.organizationUuid)
        }
        #endif
        claudeAccounts.reconcileLegacyClaudeAccounts(localIdentities: initialClaudeIdentities)
        self.claudeAccounts = claudeAccounts
        let cursorAccounts = CursorAccountCache(preferences: preferences)
        self.cursorAccounts = cursorAccounts
        let antigravityAccounts = AntigravityAccountCache(preferences: preferences)
        self.antigravityAccounts = antigravityAccounts
        let renewal = renewal ?? SignInRenewal()
        self.renewal = renewal
        let claudeLogins = suppliedClaudeLogins ?? ClaudeLogins(preferences: preferences)
        self.claudeLogins = claudeLogins
        self.activity = activity ?? ActivityStore(accounts: codexAccounts, preferences: preferences)
        let claude: () async throws -> ProviderRead = {
            try await claudeLogins.readForPublication(peerReading: { claudeAccounts.peerReading(accountUuid: $0) })
        }
        meters = Provider.allCases.map { provider in
            ProviderMeter(provider: provider, preferences: preferences, read: readers[provider],
                          publicationRead: provider == .claude && readers[.claude] == nil ? claude : nil)
        }
        let saved = (preferences.array(forKey: "enabledProviders") as? [String])?.compactMap(Provider.init(rawValue:))
        enabled = Set(saved ?? Provider.allCases.filter { provider in
            provider.detected || (provider == .cursor && !cursorAccounts.accounts.isEmpty)
                || (provider == .antigravity && antigravityAccounts.lastQuota != nil)
        })
        iconOnly = preferences.bool(forKey: "iconOnly")
        let hideEmails = preferences.bool(forKey: AccountPrivacy.preferenceKey)
        hideAccountEmails = hideEmails
        AccountPrivacy.hidden = hideEmails
        dockStyle = preferences.string(forKey: "dockStyle").flatMap(DockStyle.init(rawValue:)) ?? .standard
        showActivity = preferences.object(forKey: "showActivity") as? Bool ?? true
        density = preferences.string(forKey: "density").flatMap(Density.init(rawValue:)) ?? .standard
        backgroundOpacity = MeterAppearance.boundedOpacity(preferences.object(forKey: "backgroundOpacity") as? Double ?? MeterAppearance.defaultOpacity)
        workType = preferences.string(forKey: "workType").flatMap(WorkType.init(rawValue:)) ?? .coding
        ActivitySplit.migrate(preferences)
        let savedDock = preferences.object(forKey: "showDock") as? Bool
        let savedMenu = preferences.object(forKey: "showMenuBarItem") as? Bool
        let visibility = DockDisplayPreferences.resolve(dock: savedDock, menu: savedMenu)
        showDock = visibility.dock
        showMenuBarItem = visibility.menu
        dockLockedToTop = preferences.object(forKey: "dockLockedToTop") as? Bool ?? true
        dockVisibilityMode = preferences.string(forKey: "dockVisibilityMode").flatMap(DockVisibilityMode.init(rawValue:)) ?? .always
        self.activity.onSuccessfulRead = { [weak self] receivedAt in
            // Assess fresh activity against its local receipt time before the next UI tick.
            // Assign directly so an actual wall-clock rollback still invalidates future evidence.
            self?.now = receivedAt
        }
        self.sync.onSuccessfulRead = { [weak self] receivedAt in
            self?.now = receivedAt
        }
        for meter in meters {
            let provider = meter.provider
            let cache = provider == .claude ? claudeAccounts : provider == .codex ? codexAccounts : nil
            meter.qualifyReport = { [weak cache] report, at in cache?.qualify(report, receivedAt: at) ?? report }
            meter.planYieldRead = { [weak telemetry] report, at in
                telemetry?.reading(provider: provider, report: report, at: at)
                    ?? PlanYieldReading()
            }
            meter.onChange = { [weak self] in self?.onChange?() }
            meter.onSample = { [weak self] report, date in
                // A completed local read is newer than the periodic UI clock. Advance
                // that clock immediately so fresh account cards never appear future-dated.
                self?.now = date
                if burn.record(provider, report: report, at: date) {
                    quotaArchive.capture(burn.samples)
                }
            }
        }
        burn.onHydrationChange = { [weak self] in
            guard let self else { return }
            self.quotaArchive.capture(self.burn.samples)
            // History loading/publication invalidates snapshots and planning without
            // claiming a new provider read or advancing the receipt clock.
            self.objectWillChange.send()
            self.onChange?()
        }
        syncSubscription = self.sync.$peers.combineLatest(self.sync.$lastErrors, self.sync.$peerIDByHost, self.sync.$historyLoading).sink { [weak self] peers, errors, identities, historyLoading in
            guard let self else { return }
            let sortedPeers = peers.values.sorted { $0.name < $1.name }
            if self.activity.peers != sortedPeers
                || zip(self.activity.peers, sortedPeers).contains(where: { $0.name != $1.name || $0.platform != $1.platform }) {
                self.activity.peers = sortedPeers
            }
            #if METER_TESTS
            let configuredHosts: [String] = []
            #else
            let configuredHosts = SyncConfig.peers
            #endif
            let nextPeerHistoryLoading = historyLoading && !configuredHosts.isEmpty
            if self.activity.peerHistoryLoading != nextPeerHistoryLoading {
                self.activity.peerHistoryLoading = nextPeerHistoryLoading
            }
            let nextSyncProblems: [String] = configuredHosts.compactMap { host in
                if let issue = errors[host] { return "Device sync: \(issue) (\(host))" }
                return identities[host] == nil ? "Device sync: waiting for \(host)" : nil
            }
            if self.activity.syncProblems != nextSyncProblems {
                self.activity.syncProblems = nextSyncProblems
            }
            self.adoptPeerAccounts(Array(peers.values), receivedAt: Date())
        }
        meter(.claude).onResult = { [weak self] report, date in
            claudeAccounts.updateClaudeOwnership(claudeLogins.statuses)
            // A synced reading is already cached under its own device and time.
            if let report, report.sourceDevice == nil { claudeAccounts.record(report, at: date, receivedAt: Date()) }
            // The other sign-ins read alongside the headline one.
            for status in claudeLogins.statuses where !status.headline {
                if let report = status.report { claudeAccounts.record(report, at: status.readAt, receivedAt: Date()) }
            }
            self?.reconcileClaudeAccountsLocally()
            self?.refreshQuotaArchiveResolver()
        }
        meter(.cursor).onCursorInvalidation = { identities in cursorAccounts.markUnavailable(identities) }
        meter(.cursor).loadSavedQuota = cursorAccounts.lastQuota
        meter(.cursor).onResult = { report, date in
            if let report { cursorAccounts.record(report, at: date) }
        }
        meter(.antigravity).onResult = { report, date in
            antigravityAccounts.record(report, at: date)
        }
        meter(.antigravity).loadSavedQuota = { _ in antigravityAccounts.lastQuota }
        meter(.codex).onResult = { [weak self] report, date in
            announcements.observeResetCount(report?.availableResetCount, at: date)
            if let report { codexAccounts.record(report, at: date) }
            self?.refreshExtraCodexHomes()
            self?.refreshQuotaArchiveResolver()
        }
        self.promoFeed.onUniversalResets = { [weak self] in self?.applyUniversalResets($0) }
        applyUniversalResets(self.promoFeed.universalResets)
        refreshQuotaArchiveResolver()
    }

    private func localClaudeOwnerIdentities() -> [ClaudeOwnerIdentity] {
        ClaudeLogin.listed(preferences: preferences).compactMap(\.identity).map {
            ClaudeOwnerIdentity(email: $0.email, workspace: $0.workspace,
                                accountUuid: $0.accountUuid, organizationUuid: $0.organizationUuid)
        }
    }

    private func reconcileClaudeAccountsLocally() {
        #if METER_TESTS
        let localIdentities: [ClaudeOwnerIdentity] = []
        #else
        let localIdentities = localClaudeOwnerIdentities()
        #endif
        claudeAccounts.reconcileLegacyClaudeAccounts(localIdentities: localIdentities)
    }

    private func refreshQuotaArchiveResolver() {
        #if METER_TESTS
        let claudeLocal: [ClaudeOwnerIdentity] = []
        let codexLocal: [CodexLocalIdentity] = []
        #else
        let claudeLocal = localClaudeOwnerIdentities()
        let codexLocal = CodexLocalIdentity.discover(homes: [CodexHomes.defaultHome] + CodexHomes.extra())
        #endif
        quotaArchive.updateResolver(.build(claudeAccounts: claudeAccounts.accounts,
                                           codexAccounts: codexAccounts.accounts,
                                           claudeLocal: claudeLocal,
                                           codexLocal: codexLocal))
    }

    private var extraCodexTask: Task<Void, Never>?
    private var extraCodexReadAt: Date?

    /// Reads every other Codex sign-in folder (`~/.codex-*`) after the headline read, one CLI
    /// process at a time, and saves each identified reading as that account's latest. The headline
    /// keeps the default folder's login, as with Claude's other sign-in folders. A folder that fails
    /// is skipped and its saved account keeps its last reading.
    func refreshExtraCodexHomes(now: Date = Date()) {
        guard extraCodexTask == nil, enabled.contains(.codex) else { return }
        if let last = extraCodexReadAt, now.timeIntervalSince(last) < 150 { return }
        extraCodexReadAt = now
        let accounts = codexAccounts
        extraCodexTask = Task { [weak self] in
            let homes = await Task.detached(priority: .utility) { CodexHomes.extra() }.value
            for home in homes {
                guard !Task.isCancelled else { break }
                guard let data = try? await CodexClient(codexHome: home).readLimits(),
                      var report = try? UsageSnapshot(data: data).report,
                      report.account?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { continue }
                let at = Date()
                if report.observedAt == nil { report.observedAt = at }
                accounts.record(report, at: at, receivedAt: at)
            }
            self?.extraCodexTask = nil
            self?.refreshQuotaArchiveResolver()
            self?.onChange?()
        }
    }

    /// Used by peer publication and cache loading alike. Merge metadata first, then invalidate
    /// any already-published reading of the same account without advancing its observation clock.
    func adoptPeerAccounts(_ peers: [PeerDevice], receivedAt: Date) {
        for peer in peers {
            for (provider, report, date) in peer.accounts {
                (provider == .codex ? codexAccounts : claudeAccounts).record(report, at: date,
                    device: peer.name, receivedAt: receivedAt)
            }
            for (email, accountType, usage, date) in peer.codexHistories {
                codexAccounts.mergePeerTokenUsage(usage, account: email, accountType: accountType, at: date)
            }
        }
        reconcileClaudeAccountsLocally()
        meter(.claude).adoptInvalidation(from: claudeAccounts)
        meter(.codex).adoptInvalidation(from: codexAccounts)
        refreshQuotaArchiveResolver()
    }

    /// Gives each meter its provider's newest universal reset. A reset newer than a visible
    /// meter's last read re-reads it now; until a read lands the meter shows the reset.
    func applyUniversalResets(_ resets: [UniversalReset]) {
        for meter in meters {
            let latest = resets.filter { $0.provider == meter.provider }.max { $0.date < $1.date }
            guard latest != meter.universalReset else { continue }
            meter.universalReset = latest
            if let latest, let readAt = meter.updatedAt, readAt < latest.date {
                meter.report?.observedAt = readAt
                meter.report?.announcedResetAt = latest.date
                meter.invalidatePlanYield()
            }
            if started, enabled.contains(meter.provider), meter.awaitsUniversalReset { meter.refresh() }
        }
        // Saved logins read before it refilled too, not only the signed-in one.
        let caches: [(Provider, AccountCache)] = [(.codex, codexAccounts), (.claude, claudeAccounts)]
        for (provider, cache) in caches {
            cache.applyAnnouncedReset(resets.filter { $0.provider == provider }.max { $0.date < $1.date }, now: max(now, Date()))
        }
        onChange?()
    }

    var activeMeters: [ProviderMeter] { meters.filter { enabled.contains($0.provider) } }
    var refreshing: Bool { activeMeters.contains { $0.refreshing } }
    /// The oldest successful read among visible providers with a reading.
    var updatedAt: Date? {
        activeMeters.compactMap(\.displayUpdatedAt).min()
    }
    var updatedLabel: String? {
        guard let latest = activeMeters.compactMap(\.displayUpdatedAt).max() else { return nil }
        return "Updated \(ageText(latest, now: now))"
    }

    var refreshHelp: String {
        let missing = activeMeters.filter { $0.displayUpdatedAt == nil }.map { $0.provider.name }
        guard let updatedAt else { return "No provider has updated yet. Refresh now" }
        let date = updatedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(meterLocale))
        let detail = missing.isEmpty ? "Last updated: \(date)" : "Oldest available update: \(date). Waiting for \(missing.joined(separator: ", "))."
        return detail + "\nRefresh now"
    }

    func meter(_ provider: Provider) -> ProviderMeter { meters.first { $0.provider == provider }! }

    /// Credits, banked resets and bonuses from every visible provider plus recent reset news:
    /// things you can still use first, then newest.
    var promotions: [Promotion] { promotions(at: now) }

    func promotions(at now: Date) -> [Promotion] {
        var seen = Set<String>()
        let all = activeMeters.filter { !$0.isStale(at: now) }.flatMap { $0.report?.promotions ?? [] }
            .filter { $0.expires.map { $0 > now } ?? true }
            + promoFeed.items.filter { enabled.contains($0.provider) }
        return all.filter { seen.insert($0.id).inserted }.sorted {
            if $0.actionable != $1.actionable { return $0.actionable }
            return ($0.date ?? $0.expires ?? .distantPast) > ($1.date ?? $1.expires ?? .distantPast)
        }
    }

    /// Only fresh provider-reported benefits belong in the primary UI or dock.
    var actionablePromotions: [Promotion] {
        let ids = Set(activeMeters.filter { !$0.stale }.flatMap { $0.report?.promotions.map(\.id) ?? [] })
        return promotions.filter { $0.actionable && ids.contains($0.id) }
    }

    /// Tokens per hour so far today across providers (local logs, Cursor events, Codex history).
    var burnPerHour: Double? {
        let today = activity.daily(enabled: enabled)[dayKey(now)] ?? 0
        let hours = now.timeIntervalSince(Calendar.current.startOfDay(for: now)) / 3_600
        return today > 0 && hours > 0.25 ? Double(today) / hours : nil
    }

    /// Everything the alert rules watch: every window with its runway, promotions, sign-in state.
    var alertInput: AlertInput {
        var input = AlertInput()
        for meter in activeMeters where meter.error == nil && !meter.stale {
            let bonus = meter.report?.promotions.contains { $0.kind == .bonus } == true
            for entry in meter.report?.entries ?? [] {
                guard let used = entry.window.usedPercent else { continue }
                input.windows.append(.init(provider: meter.provider, id: entry.id, label: meter.label(for: entry), used: used,
                                           resetsAt: entry.window.resetsAt, runway: Runway(window: entry.window, now: now), bonus: bonus,
                                           observedForecast: CadenceForecast.make(window: entry.window,
                                               hours: burn.cadenceHours(meter.provider, window: entry, report: meter.report),
                                               now: now, fresh: !meter.stale),
                                           accountIdentity: meter.report.flatMap { verifiedAccountIdentity(meter.provider, report: $0) }))
            }
        }
        input.promotions = actionablePromotions
        input.universalResets = promoFeed.universalResets.filter { enabled.contains($0.provider) }
        input.claudeSignInNeeded = enabled.contains(.claude) && meter(.claude).fix == .renewClaude
        return input
    }

    /// Capability scores used to suggest where to run each kind of work.
    @Published private(set) var capabilities = ModelCapabilities.load()
    @Published var workType: WorkType {
        didSet { preferences.set(workType.rawValue, forKey: "workType") }
    }

    /// Every place work can run: each provider's signed-in account, plus other Codex logins.
    var seats: [Provider: [Seat]] { seats(at: now) }

    func seats(at now: Date) -> [Provider: [Seat]] {
        var seats: [Provider: [Seat]] = [:]
        for meter in activeMeters {
            guard let seat = meter.seat(now: now) else { continue }
            seats[meter.provider, default: []].append(seat)
        }
        for (provider, cache) in [(Provider.codex, codexAccounts), (.claude, claudeAccounts)] where enabled.contains(provider) {
            for account in cache.others(than: meter(provider).report, now: now) {
                let report = account.usageReport
                guard let seat = Router.liveSeat(provider, report: report, now: now,
                    fresh: (0...600).contains(now.timeIntervalSince(account.updatedAt)), live: false) else { continue }
                seats[provider, default: []].append(seat)
            }
        }
        return seats
    }

    func recommendations(_ work: WorkType, limit: Int = 3) -> [Recommendation] {
        recommendations(work, now: now, limit: limit)
    }

    func recommendations(_ work: WorkType, now: Date, limit: Int = 3) -> [Recommendation] {
        guard let capabilities else { return [] }
        var reports: [Provider: UsageReport] = [:]
        for meter in activeMeters where !meter.isStale(at: now) { reports[meter.provider] = meter.report }
        return Router.recommend(work, table: capabilities, seats: seats(at: now),
                                modelLimits: Router.modelLimits(table: capabilities, reports: reports, now: now), limit: limit)
    }

    var guidanceCandidate: GuidanceTip? {
        guard guidance.enabled else { return nil }
        let since = Calendar.current.startOfDay(for: daysAgo(6, from: now))
        let complete = activity.hasCompleteHistory(enabled: enabled, since: since, now: now)
        let counts = guidance.useHistory && complete
            ? activity.counts(enabled: enabled, since: dayKey(since)) : nil
        let label = activity.scope?.name ?? "enabled sources"
        return GuidanceEngine.suggest(work: workType, pick: recommendations(workType, limit: 1).first,
                                      counts: counts, historyLabel: label)
    }

    /// Routing recommendations for the snapshot, once a capability table is installed.
    var routing: [String: Any]? { routing(at: now) }

    func routing(at now: Date) -> [String: Any]? {
        guard let capabilities else { return nil }
        var recommendations: [String: Any] = [:]
        for work in WorkType.allCases {
            recommendations[work.rawValue] = self.recommendations(work, now: now, limit: 5).map(\.snapshot)
        }
        return ["capabilities_version": capabilities.version, "capabilities_as_of": capabilities.as_of,
                "catalog": capabilities.catalogMetadata, "recommendations": recommendations]
    }

    func reloadCapabilities() {
        capabilities = ModelCapabilities.load(previous: capabilities)
        onChange?()
    }

    #if METER_TESTS
    func setCapabilitiesForTests(_ value: ModelCapabilities?) { capabilities = value }
    #endif

    func runway(for meter: ProviderMeter) -> Runway? {
        runway(for: meter, now: now)
    }

    func runway(for meter: ProviderMeter, now: Date) -> Runway? {
        guard !meter.isStale(at: now), !meter.isResetPending(at: now), let window = meter.entry?.window else { return nil }
        return Runway(window: window, now: now)
    }

    func setEnabled(_ provider: Provider, _ value: Bool) {
        if value { enabled.insert(provider) } else { enabled.remove(provider); meter(provider).cancel() }
    }

    func connectPlanTelemetry(_ provider: Provider, config: URL? = nil) {
        let path = provider == .claude ? "metrics" : "logs"
        guard let config = config ?? PlanTelemetrySetup.defaultURL(for: provider),
              let endpoint = URL(string: "http://127.0.0.1:\(PlanTelemetryServer.defaultPort)/v1/\(path)") else { return }
        do {
            try PlanTelemetrySetup.connect(provider: provider, config: config, endpoint: endpoint, token: planTelemetryToken)
            let key = "planTelemetry.configs." + provider.rawValue
            let connected = Set(preferences.stringArray(forKey: key) ?? []).union([config.standardizedFileURL.path])
            preferences.set(connected.sorted(), forKey: key)
            preferences.set(true, forKey: "planTelemetry.connected." + provider.rawValue)
            planTelemetryServer.start()
            planTelemetryNotice = "Connected locally. New \(provider.name) CLI sessions will send usage metadata while AI Meter is open."
            objectWillChange.send()
        } catch {
            planTelemetryNotice = (error as? LocalizedError)?.errorDescription ?? "Could not connect local usage metadata."
        }
    }

    func disconnectPlanTelemetry(_ provider: Provider, config: URL? = nil) {
        let path = provider == .claude ? "metrics" : "logs"
        guard let config = config ?? PlanTelemetrySetup.defaultURL(for: provider),
              let endpoint = URL(string: "http://127.0.0.1:\(PlanTelemetryServer.defaultPort)/v1/\(path)") else { return }
        do {
            try PlanTelemetrySetup.disconnect(provider: provider, config: config, endpoint: endpoint, token: planTelemetryToken)
            let key = "planTelemetry.configs." + provider.rawValue
            let connected = Set(preferences.stringArray(forKey: key) ?? []).subtracting([config.standardizedFileURL.path])
            preferences.set(connected.sorted(), forKey: key)
            preferences.set(!connected.isEmpty, forKey: "planTelemetry.connected." + provider.rawValue)
            if connected.isEmpty { meter(provider).yieldLearningEnabled = false }
            planTelemetryNotice = connected.isEmpty
                ? "Local usage connection removed. Existing CLI sessions keep their launch settings until closed."
                : "This profile is disconnected. Other local usage connections remain active."
            objectWillChange.send()
        } catch {
            planTelemetryNotice = (error as? LocalizedError)?.errorDescription ?? "Could not remove local usage connection."
        }
    }

    func isPlanTelemetryConnected(_ provider: Provider, config: URL? = nil) -> Bool {
        guard let target = config ?? PlanTelemetrySetup.defaultURL(for: provider) else { return false }
        let connected = Set(preferences.stringArray(forKey: "planTelemetry.configs." + provider.rawValue) ?? [])
        return connected.contains(target.standardizedFileURL.path)
    }

    func start() {
        started = true
        if [Provider.codex, .claude].contains(where: { preferences.bool(forKey: "planTelemetry.connected." + $0.rawValue) }) {
            planTelemetryServer.start()
        }
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshIfDue()
                if self.showActivity { self.activity.refresh(enabled: self.enabled) }
            }
        }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.now = Date()
                self.sync.poll()
                self.refreshClaudeSelectionIfChanged()
                self.renewal.observeHandoff()
                await self.refreshClaudeCredentialsIfChanged()
                self.activeMeters.forEach { $0.tick(self.now) }
                self.onChange?()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
    }
    @objc private func woke() { now = Date(); refresh() }
    func stop() {
        planTelemetryServer.stop()
        burn.flush()
        quotaArchive.capture(burn.samples)
        quotaArchive.flush()
        refreshTimer?.invalidate()
        clockTimer?.invalidate()
        meters.forEach { $0.cancel() }
    }
    func refresh() {
        reloadCapabilities()
        refreshClaudeSelectionIfChanged()
        activeMeters.forEach { $0.refresh() }
        if showActivity { activity.refresh(enabled: enabled, force: started) }
        promoFeed.refresh(force: started)
        sync.poll(force: started)
    }
    func refreshIfDue() {
        refreshClaudeSelectionIfChanged()
        activeMeters.forEach { $0.refreshIfDue() }
        promoFeed.refresh()
        sync.poll()
    }

    /// Desktop switches bypass the normal quota cadence on the existing 15-second clock.
    func refreshClaudeSelectionIfChanged() {
        guard followsClaudeDesktop, enabled.contains(.claude), claudeLogins.selectionChanged() else { return }
        let claude = meter(.claude)
        claude.invalidateClaudeSelection()
        claude.refresh()
    }

    func refreshClaudeCredentialsIfChanged() async {
        let claude = meter(.claude)
        let lastAttempt = claude.lastAttempt
        await claudeLogins.retryChangedCredentials(ifEligible: {
            followsClaudeDesktop && enabled.contains(.claude) && !claude.refreshing
                && claude.lastAttempt == lastAttempt && !renewal.renewing
        }, retry: { claude.refresh() })
    }

    func perform(_ fix: ProviderFix, for meter: ProviderMeter) {
        switch fix {
        case .renewClaude:
            refreshClaudeSelectionIfChanged()
            if let login = claudeLogins.headline { renewClaudeLogin(login) }
        case .openApp(let name):
            let home = FileManager.default.homeDirectoryForCurrentUser
            let url = [URL(fileURLWithPath: "/Applications/\(name).app"), home.appendingPathComponent("Applications/\(name).app")]
                .first { FileManager.default.fileExists(atPath: $0.path) }
            guard let url else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
                // Give the app time to start its services before reading again.
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { meter.refresh() }
            }
        }
    }

    /// A separate profile keeps an unlinked Desktop account from replacing a saved sign-in.
    func setUpDesktopSignIn() {
        refreshClaudeSelectionIfChanged()
        guard let setup = claudeLogins.desktopSetup else { return }
        let manager = FileManager.default
        let folder = ClaudeSignInSetup.folder(home: manager.homeDirectoryForCurrentUser, email: setup.email,
                                              accountUuid: setup.accountUuid, exists: { manager.fileExists(atPath: $0.path) })
        let login = ClaudeLogin(directory: folder, configDir: folder.path,
                               identity: setup.email.map { ClaudeIdentity(email: $0, accountUuid: setup.accountUuid) })
        openClaudeSignIn(login, setup: true)
    }

    func renewClaudeLogin(_ login: ClaudeLogin) {
        refreshClaudeSelectionIfChanged()
        guard claudeLogins.contains(login) else { return }
        openClaudeSignIn(login, setup: false)
    }

    private func openClaudeSignIn(_ login: ClaudeLogin, setup: Bool) {
        let selected = claudeLogins.currentSelection
        guard selected.hasSameRouting(as: claudeLogins.publishedSelection) else { return }
        Task {
            guard claudeLogins.currentSelection == selected else { refreshClaudeSelectionIfChanged(); return }
            do {
                if try await renewal.renewClaude(login) { claudeLogins.allowCredentialRetry(for: login) }
            } catch {
                guard claudeLogins.currentSelection == selected else { refreshClaudeSelectionIfChanged(); return }
                let message = (error as? LocalizedError)?.errorDescription ?? "Could not open Claude Code sign-in in Terminal."
                if !setup { claudeLogins.noteRenewalFailure(login, message: message) }
                if setup || claudeLogins.headline == login { meter(.claude).error = message }
            }
        }
    }
}

func quotaAmount(_ value: Double) -> String {
    if value > 0 && value < 0.1 { return "<0.1%" }
    return value.formatted(.number.locale(meterLocale).precision(.fractionLength(0...1))) + "%"
}

func statRow(_ label: String, _ value: String, prominent: Bool = false, warning: Bool = false,
             valueColor: Color? = nil) -> some View {
    let color = warning ? Color.orange : (valueColor ?? Color.primary)
    return HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(label).foregroundStyle(.secondary)
        Spacer(minLength: 2)
        Text(value).fontWeight(prominent ? .semibold : .regular)
            .foregroundStyle(color)
            .monospacedDigit()
    }.font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
}

struct ConsumptionTrack: View {
    let used: Double?
    let elapsed: Double?
    let faded: Bool
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                if let used {
                    Capsule().fill(meterColor(used)).frame(width: geometry.size.width * used / 100)
                }
                if let elapsed {
                    Rectangle().fill(Color.primary.opacity(0.7)).frame(width: 1, height: 9)
                        .offset(x: max(0, min(geometry.size.width - 1, geometry.size.width * elapsed)))
                }
            }
        }.frame(height: 4).opacity(faded ? 0.4 : 1)
            .help("The bar shows usage. The marker shows how much quota you would have used at a uniform pace throughout the period.")
            .accessibilityLabel("Used \(percentage(used))")
    }
}

/// Compact view of a secondary window: label, usage bar and countdown. `faded` fades only the bar;
/// the text says "last known" and stays readable.
struct WindowRow: View {
    let label: String
    let window: RateLimitWindow
    let now: Date
    let faded: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 2)
                Text("\(percentage(window.usedPercent.map { 100 - $0 })) \(faded ? "last known" : "left")").monospacedDigit()
            }.font(.system(size: 11))
            ConsumptionTrack(used: window.usedPercent,
                             elapsed: ComputeBudget(window: window, now: now)?.elapsedFraction, faded: faded)
            HStack(spacing: 3) {
                Text(resetSummary(window, now: now))
                Spacer(minLength: 2)
                if let date = resetDate(window.resetsAt) { Text(date) }
            }.font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Runway for the headline window: when it empties at the current pace versus when it resets.
struct RunwayLine: View {
    let runway: Runway
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: runway.state == .ok ? "gauge.with.dots.needle.33percent" : "gauge.with.dots.needle.67percent")
                .font(.system(size: 9))
            Text(runway.shortSummary)
            if let pace = runway.paceRatio {
                Spacer(minLength: 2)
                Text(String(format: "%.1f× pace", pace)).foregroundStyle(.secondary).monospacedDigit()
            }
        }.font(.system(size: 10)).lineLimit(1)
            .foregroundStyle(runway.state == .ok ? Color.secondary : Color.orange)
            .help("Runway at the average pace since this window started. Pace compares use so far with an even spread across the window; above 1× uses quota faster than it refills.")
    }
}

/// The 5-hour window's pace, shown in every density so it never needs expanding.
struct FiveHourPaceLine: View {
    let pace: SessionPace
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: pace.tone == .ahead ? "hare.fill" : pace.tone == .under ? "tortoise.fill" : "equal.circle.fill")
                .font(.system(size: 10))
            Text("5-hour pace").foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(pace.text).fontWeight(.semibold).monospacedDigit()
                .foregroundStyle(pace.tone == .ahead ? Color.orange : Color.primary)
        }.font(.system(size: 11)).lineLimit(1)
            .foregroundStyle(pace.tone == .ahead ? Color.orange : Color.secondary)
            .help(SessionPace.help)
            .accessibilityElement(children: .combine)
    }
}

/// One-line window for compact density: label, a short bar and the used percentage.
struct CompactWindowRow: View {
    let label: String
    let window: RateLimitWindow
    let faded: Bool
    /// Expanded keeps each reset in the same column, including when a limit has no reading.
    var detailNow: Date? = nil
    var body: some View {
        Group {
            if let now = detailNow {
                HStack(spacing: 4) {
                    Text(label).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    ConsumptionTrack(used: window.usedPercent, elapsed: nil, faded: faded).frame(width: 22)
                    Text(amount).monospacedDigit().frame(width: 48, alignment: .trailing)
                    HStack(spacing: 3) {
                        Image(systemName: "clock").accessibilityHidden(true)
                        Text(Self.resetTime(window, now: now)).monospacedDigit()
                    }.foregroundStyle(.secondary).frame(width: 53, alignment: .trailing)
                }.lineLimit(1)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(label), \(amount), \(resetSummary(window, now: now))")
            } else {
                amountLine
            }
        }.font(.system(size: 10))
    }

    private var amountLine: some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 2)
            ConsumptionTrack(used: window.usedPercent, elapsed: nil, faded: faded).frame(width: 44)
            Text(amount).monospacedDigit().frame(width: 54, alignment: .trailing)
        }
    }

    private var amount: String {
        if detailNow != nil && window.usedPercent == nil { return "Unknown" }
        if detailNow != nil && faded { return "Last \(percentage(window.usedPercent.map { 100 - $0 }))" }
        return "\(percentage(window.usedPercent.map { 100 - $0 })) \(faded ? "then" : "left")"
    }

    static func resetTime(_ window: RateLimitWindow, now: Date) -> String {
        guard let reset = window.resetsAt, reset.isFinite else {
            return window.usedPercent == 0 && (window.windowDurationMins ?? 0) > 0 ? "Unused" : "—"
        }
        let minutes = ceil((reset - now.timeIntervalSince1970) / 60)
        guard minutes.isFinite, minutes < Double(Int.max) else { return "—" }
        guard minutes > 0 else { return "Pending" }
        let total = Int(minutes)
        if total < 60 { return "\(total)m" }
        let days = total / 1440, hours = total / 60 % 24
        if days > 0 { return hours == 0 ? "\(days)d" : "\(days)d \(hours)h" }
        return total % 60 == 0 ? "\(hours)h" : "\(hours)h \(total % 60)m"
    }
}

/// One provider's column in the horizontal panel.
struct ProviderColumn: View {
    @Environment(\.hideAccountEmails) private var hideEmails
    static let width: CGFloat = 236
    @ObservedObject var meter: ProviderMeter
    var announcements: ResetAnnouncements?
    var accounts: AccountCache?
    /// Claude Code sign-ins behind the Claude card's account rows. Read, not observed: the meter
    /// publishes after each read, once these are current.
    var logins: ClaudeLogins? = nil
    var density: Density = .standard
    var width: CGFloat? = nil
    /// Takes the width its container proposes (the Expanded masonry) instead of a fixed one.
    var flexibleWidth = false
    var fillHeight = false
    var fixing = false
    var onFix: (ProviderFix) -> Void = { _ in }
    var onRenewLogin: (ClaudeLogin) -> Void = { _ in }
    var onSetUpLogin: () -> Void = {}

    private var budget: ComputeBudget? {
        guard !meter.showsAggregate, !meter.uncertain, let window = meter.entry?.window else { return nil }
        return ComputeBudget(window: window, now: meter.now)
    }
    private var daily: Bool { (budget?.remainingSeconds ?? 0) >= 86_400 }

    var body: some View {
        let isCompact = density == .compact
        let isStandard = density == .standard
        VStack(alignment: .leading, spacing: isCompact ? 4 : 5) {
            if isCompact {
                compactHeader
            } else {
                standardOrExpandedHeader(inlineAccount: isStandard)
            }
            if let setup = logins?.desktopSetup {
                Button("Set up \(AccountPrivacy.redact(setup.label, hide: hideEmails)) for AI Meter") { onSetUpLogin() }
                    .controlSize(.small)
                    .disabled(fixing)
                    .help("Opens Claude Code’s sign-in in Terminal and the browser. Use the same account as Claude Desktop.")
            }

            if meter.showingSavedQuota, let text = StripState(meter).lastKnownText {
                Text(text + " · current usage unknown")
                    .font(.system(size: 10)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let error = meter.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 10)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                if let fix = meter.fix {
                    HStack(spacing: 6) {
                        Button(fix.title) { onFix(fix) }.controlSize(.small).disabled(fixing)
                        if fixing { Text("Finish in Terminal").font(.caption2).foregroundStyle(.secondary) }
                    }.help(fix == .renewClaude ? "Opens Claude Code’s sign-in in Terminal and the browser." : "")
                }
            } else if meter.uncertain && !meter.showingSavedQuota {
                Text(meter.resetPending ? "Reset unconfirmed. Stats paused." : "Data is out of date. Stats paused.")
                    .font(.system(size: 10)).foregroundStyle(.orange)
            }
            if let assumed = meter.headlineAssumedReset {
                Label(assumed.summary, systemImage: "arrow.counterclockwise")
                    .font(.system(size: 10)).foregroundStyle(Color(nsColor: .systemGreen))
                    .fixedSize(horizontal: false, vertical: true)
                    .help("The meter shows this limit as reset. The next successful read confirms current usage.")
            }

            if let entry = meter.headlineEntry {
                VStack(alignment: .leading, spacing: isCompact ? 4 : 5) {
                    if !isCompact {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(percentage(entry.window.usedPercent.map { 100 - $0 }))
                                .font(.system(size: isStandard ? 20 : 24, weight: .semibold, design: .rounded)).monospacedDigit()
                            Text(meter.showsAggregate ? "estimated left" : (meter.uncertain ? "last known" : "left")).font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            if isStandard {
                                Text(meter.showsAggregate ? "Separate resets" : resetSummary(entry.window, now: meter.now))
                                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                    .help(resetDate(entry.window.resetsAt).map { "Resets \($0)" } ?? meter.label(for: entry))
                            } else {
                                Text(meter.showsAggregate ? "Combined" : meter.label(for: entry)).font(.system(size: 10)).foregroundStyle(.secondary)
                                    .lineLimit(1).help(meter.label(for: entry))
                            }
                        }.opacity(meter.headlineUncertain ? 0.55 : 1)
                    }
                    if meter.provider == .antigravity && !isCompact {
                        Text(meter.modelAllowanceContext)
                            .font(.system(size: isStandard ? 9.5 : 10)).foregroundStyle(.secondary).lineLimit(isStandard ? 1 : 2)
                            .fixedSize(horizontal: false, vertical: !isStandard)
                            .help(isStandard ? meter.modelAllowanceContext : meter.modelAllowanceContext + "\n" + meter.calibrationSummary)
                    }
                    ConsumptionTrack(used: entry.window.usedPercent, elapsed: budget?.elapsedFraction, faded: meter.headlineUncertain)
                    if density == .expanded {
                        HStack(spacing: 3) {
                            Text(meter.showsAggregate ? "Separate model resets" : resetSummary(entry.window, now: meter.now))
                            Spacer(minLength: 2)
                            if let date = resetDate(entry.window.resetsAt) {
                                Text(date).foregroundStyle(.secondary)
                            }
                        }.font(.system(size: 10)).lineLimit(1)
                    }
                    if let pace = StripState(meter).fiveHourPace { FiveHourPaceLine(pace: pace) }
                    // Any used-up main window stops the login, even while the Week still has room.
                    if let blocked = StripState(meter).blockedText {
                        Label(blocked, systemImage: "nosign").font(.system(size: 10))
                            .foregroundStyle(Color(nsColor: MeterHealth.criticalText)).fixedSize(horizontal: false, vertical: true)
                    }
                    if let runway = meter.uncertain || meter.showsAggregate ? nil : Runway(window: entry.window, now: meter.now),
                       runway.state != .ok || (runway.paceRatio != nil && density == .expanded),
                       !(runway.state == .exhausted && meter.report?.promotions.contains(where: { $0.kind == .bonus }) == true) {
                        RunwayLine(runway: runway)
                    }
                }
                if meter.provider == .codex && isCompact {
                    statRow("Codex credits", meter.creditAvailabilityText)
                        .help("Provider-reported usage credits, separate from usage limit resets. Credit units do not imply dollars, tokens, or additional quota percentages.")
                }
                if meter.showsAggregate, meter.aggregate.remainingPercent == nil {
                    Text("Combined estimate unavailable · \(meter.shownReport?.entries.count ?? 0) model quotas available")
                        .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                let others = meter.shownReport?.entries.filter { $0.id != entry.id } ?? []
                let main = others.filter { meter.provider != .antigravity && $0.bucketId == meter.mainBucketId }
                let models = others.filter { meter.provider == .antigravity || $0.bucketId != meter.mainBucketId }
                if !main.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(main) { other in
                            CompactWindowRow(label: meter.label(for: other), window: other.window, faded: uncertain(other),
                                             detailNow: density == .expanded ? meter.now : nil)
                                .help(density == .expanded ? resetHelp(other.window) : resetSummary(other.window, now: meter.now))
                        }
                    }
                }
                if density == .standard {
                    let usageDetails = meter.report?.details.filter { meter.provider != .codex || $0.label != "Codex credits" } ?? []
                    let servingBeyondPlan = budget?.remainingPercent == 0 && meter.report?.details.contains(where: \.highlight) == true
                    let activeBudget = servingBeyondPlan ? nil : budget
                    let hasDetails = !models.isEmpty || !meter.yieldEstimates.isEmpty || !usageDetails.isEmpty || activeBudget != nil || announcements != nil
                    if meter.provider == .codex || accounts != nil || hasDetails {
                        Spacer(minLength: 0)
                        Divider()
                        HStack(spacing: 8) {
                            if meter.provider == .codex {
                                Text("Credits \(meter.creditAvailabilityText)")
                                    .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                                    .help("Provider-reported usage credits, separate from usage limit resets. Credit units do not imply dollars, tokens, or additional quota percentages.")
                            }
                            Spacer(minLength: 4)
                            if let accounts { accountsSection(accounts) }
                            if hasDetails {
                                detailsHover(models: models, activeBudget: activeBudget, usageDetails: usageDetails)
                            }
                        }
                    }
                } else if density == .expanded {
                    let usageDetails = meter.report?.details.filter { meter.provider != .codex || $0.label != "Codex credits" } ?? []
                    let servingBeyondPlan = budget?.remainingPercent == 0 && meter.report?.details.contains(where: \.highlight) == true
                    let activeBudget = servingBeyondPlan ? nil : budget
                    if !models.isEmpty { modelGlance(models) }
                    if let activeBudget {
                        Divider()
                        paceGrid(activeBudget)
                    }
                    if !usageDetails.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(usageDetails, id: \.label) { detail in
                                statRow(detail.label, detail.value, prominent: detail.highlight && !meter.stale,
                                        valueColor: detail.highlight && !meter.stale ? Color(nsColor: .systemGreen) : nil)
                                    .help(detail.help ?? "")
                            }
                        }
                    }
                    expandedFooter
                }
            } else {
                if meter.provider == .codex && isCompact {
                    statRow("Codex credits", meter.creditAvailabilityText)
                        .help("Provider-reported usage credits, separate from usage limit resets. Credit units do not imply dollars, tokens, or additional quota percentages.")
                }
                Text(meter.refreshing ? "Reading usage…" : "Usage unavailable")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(.vertical, isCompact ? 2 : 4)
                // Saved accounts and credit-only readings remain visible without quota windows.
                if density == .standard {
                    if meter.provider == .codex || accounts != nil || announcements != nil {
                        Spacer(minLength: 0)
                        Divider()
                        HStack(spacing: 8) {
                            if meter.provider == .codex {
                                Text("Credits \(meter.creditAvailabilityText)")
                                    .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if let accounts { accountsSection(accounts) }
                            if let announcements {
                                HoverDetails("Resets", triggerOnHover: false) {
                                    CodexExtras(meter: meter, announcements: announcements)
                                }.font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if density == .expanded {
                    expandedFooter
                }
            }

        }
        .padding(.horizontal, isCompact ? 10 : isStandard ? 11 : 12)
        .padding(.vertical, isCompact ? 7 : isStandard ? 9 : 10)
        .frame(width: flexibleWidth ? nil : width ?? density.columnWidth, alignment: .topLeading)
        .frame(maxWidth: flexibleWidth ? .infinity : nil, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .background(isCompact ? AnyShapeStyle(Color.clear) : AnyShapeStyle(Color.primary.opacity(0.035)), in: RoundedRectangle(cornerRadius: isCompact ? 0 : 9))
        .overlay(RoundedRectangle(cornerRadius: isCompact ? 0 : 9).strokeBorder(isCompact ? Color.clear : Color.primary.opacity(0.08), lineWidth: 0.5))
    }

    private var compactHeader: some View {
        HStack(spacing: 5) {
            Image(nsImage: ProviderGlyph.image(meter.provider, size: 13)).frame(width: 13, height: 13)
            Text(meter.provider.name).font(.system(size: 12, weight: .semibold))
            if let plan = meter.displayReport?.plan {
                Text(plan).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .help(PlanPricing.help(meter.provider, plan: plan))
            }
            Spacer(minLength: 4)
            if meter.refreshing && meter.displayReport != nil {
                ProgressView().controlSize(.mini).frame(width: 11, height: 11)
            }
            if let entry = meter.headlineEntry {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(percentage(entry.window.usedPercent.map { 100 - $0 }))
                        .font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text(meter.uncertain ? "last known" : "left").font(.system(size: 10)).foregroundStyle(.secondary)
                    if !meter.showsAggregate, let reset = entry.window.resetsAt, reset > meter.now.timeIntervalSince1970 {
                        Text("· \(remainingTime(reset, now: meter.now))").font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }.opacity(meter.headlineUncertain ? 0.55 : 1)
            }
        }.lineLimit(1)
    }

    private func standardOrExpandedHeader(inlineAccount: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(nsImage: ProviderGlyph.image(meter.provider, size: 13)).frame(width: 13, height: 13)
                Text(meter.provider.name).font(.system(size: 12, weight: .semibold))
                if let plan = meter.displayReport?.plan {
                    Text(plan).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                        .help(PlanPricing.help(meter.provider, plan: plan))
                }
                if inlineAccount, let report = meter.displayReport {
                    let identity = AccountPrivacy.redact(report.account, hide: hideEmails)
                        ?? report.accountIdentity?.label(hide: hideEmails) ?? "Account not reported"
                    Text(meter.showingSavedQuota ? "Saved · \(identity)" : identity)
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(AccountPrivacy.accountHelp(account: report.account, identity: report.accountIdentity, hide: hideEmails))
                }
                Spacer(minLength: 4)
                if meter.refreshing && meter.displayReport != nil {
                    ProgressView().controlSize(.mini).frame(width: 11, height: 11)
                } else if inlineAccount, let entry = meter.headlineEntry {
                    Text(meter.showsAggregate ? "Combined" : meter.label(for: entry))
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
            }.lineLimit(1)
            if !inlineAccount, let report = meter.displayReport {
                let identity = AccountPrivacy.redact(report.account, hide: hideEmails)
                    ?? report.accountIdentity?.label(hide: hideEmails) ?? "Account not reported"
                // Expanded keeps identity and workspace on one line; the tooltip carries both in full.
                let workspace = AccountPrivacy.workspace(report.workspace, hide: hideEmails).flatMap { $0.isEmpty ? nil : $0 }
                let workspaceSuffix = workspace.map { " · " + $0 } ?? ""
                let prefix = meter.showingSavedQuota ? "Saved reading · " : ""
                let spokenIdentity = hideEmails ? identity : (report.accountIdentity.map { "Cursor account " + $0.value } ?? identity)
                Text(prefix + identity + workspaceSuffix).font(.system(size: 10)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(AccountPrivacy.accountHelp(account: report.account, identity: report.accountIdentity,
                                                     workspace: workspace, hide: hideEmails))
                    .accessibilityLabel(prefix + spokenIdentity + workspaceSuffix)
            }
            if density == .expanded, let basis = AccountPrivacy.redact(logins?.basis, hide: hideEmails) {
                Text(basis).font(.system(size: 9)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                    .help("Which Claude Code sign-in the meter shows. \(basis)")
            }
        }
    }

    private func detailsHover(models: [UsageEntry], activeBudget: ComputeBudget?, usageDetails: [UsageDetail]) -> some View {
        HoverDetails(detailsSummary(models), width: 380, triggerOnHover: false) {
            VStack(alignment: .leading, spacing: 10) {
                if !models.isEmpty {
                    detailSection(modelLimitSummary(models)) {
                        ForEach(models) { other in
                            WindowRow(label: meter.label(for: other), window: other.window, now: meter.now, faded: uncertain(other))
                        }
                    }
                }
                if let activeBudget {
                    if !models.isEmpty { Divider() }
                    detailSection("Pace details") { budgetStats(activeBudget) }
                }
                if !usageDetails.isEmpty {
                    if !models.isEmpty || activeBudget != nil { Divider() }
                    detailSection("Usage details") {
                        ForEach(usageDetails, id: \.label) { detail in
                            statRow(detail.label, detail.value, prominent: detail.highlight && !meter.stale,
                                    valueColor: detail.highlight && !meter.stale ? Color(nsColor: .systemGreen) : nil)
                                .help(detail.help ?? "")
                        }
                    }
                }
                if !meter.yieldEstimates.isEmpty {
                    if !models.isEmpty || activeBudget != nil || !usageDetails.isEmpty { Divider() }
                    detailSection("Plan yield · \(meter.yieldEstimates.filter { $0.fullAllowance != nil }.count) of \(meter.yieldEstimates.count) calibrated") {
                        PlanYieldView(estimates: meter.yieldEstimates, label: { id in
                            meter.report?.entries.first(where: { $0.id == id }).map { meter.label(for: $0) } ?? id
                        })
                    }
                }
                if let announcements {
                    CodexExtras(meter: meter, announcements: announcements)
                }
            }.padding(.top, 4)
        }.font(.system(size: 10)).foregroundStyle(.secondary)
    }

    private func detailsSummary(_ models: [UsageEntry]) -> String {
        let limited = exhaustedCount(models)
        return limited > 0 ? "Details · \(limited) limit\(limited == 1 ? "" : "s") hit" : "Details"
    }

    private func resetHelp(_ window: RateLimitWindow) -> String {
        resetDate(window.resetsAt).map { "Resets \($0)" } ?? resetSummary(window, now: meter.now)
    }

    /// Used-up allowances whose reset is still ahead; none are claimed while a saved reading is shown.
    private func exhaustedCount(_ models: [UsageEntry]) -> Int {
        meter.showingSavedQuota ? 0 : models.filter {
            ($0.window.resetsAt.map { $0 > meter.now.timeIntervalSince1970 } ?? false) && ($0.window.usedPercent ?? 0) >= 100
        }.count
    }

    /// Model allowances in the order they constrain work: used up with the reset still ahead first,
    /// then least remaining, then unknown usage. Ties keep the provider's order.
    static func limitingOrder(_ models: [UsageEntry], now: Date) -> [UsageEntry] {
        let time = now.timeIntervalSince1970
        func key(_ entry: UsageEntry) -> (rank: Int, used: Double) {
            guard let used = entry.window.usedPercent, used.isFinite else { return (2, 0) }
            let exhausted = used >= 100 && (entry.window.resetsAt.map { $0 > time } ?? false)
            return (exhausted ? 0 : 1, used)
        }
        return models.enumerated().sorted { lhs, rhs in
            let a = key(lhs.element), b = key(rhs.element)
            if a.rank != b.rank { return a.rank < b.rank }
            if a.used != b.used { return a.used > b.used }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Antigravity has separate model quotas instead of the multi-login list.
    private func modelGlance(_ models: [UsageEntry]) -> some View {
        let exhausted = exhaustedCount(models)
        let unknown = models.filter { $0.window.usedPercent == nil }.count
        let visible = meter.provider == .antigravity ? 7 : 4
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if models.count > visible {
                    HoverDetails("All \(models.count) models", width: 380, triggerOnHover: false) {
                        detailSection(modelLimitSummary(models)) {
                            ForEach(models) { other in
                                WindowRow(label: meter.label(for: other), window: other.window, now: meter.now, faded: uncertain(other))
                            }
                        }.padding(.top, 4)
                    }.fontWeight(.semibold).layoutPriority(1)
                } else {
                    Text(models.count == 1 ? "Model limit" : "Model limits").fontWeight(.semibold)
                }
                Spacer(minLength: 0)
                if exhausted > 0 { Text("\(exhausted) at limit").foregroundStyle(.orange) }
                if unknown > 0 && models.count > visible { Text("\(unknown) unknown") }
            }.font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            ForEach(Self.limitingOrder(models, now: meter.now).prefix(visible)) { other in
                CompactWindowRow(label: meter.label(for: other), window: other.window, faded: uncertain(other), detailNow: meter.now)
                    .help(meter.label(for: other) + " · " + resetHelp(other.window))
            }
        }
    }

    /// Expanded footer: account glance rows, then credits and the remaining details.
    @ViewBuilder private var expandedFooter: some View {
        let hasExtras = !meter.yieldEstimates.isEmpty || announcements != nil
        if accounts != nil || hasExtras || meter.provider == .codex {
            Divider()
            if let accounts { accountsSection(accounts) }
            if meter.provider == .codex || hasExtras {
                HStack(spacing: 8) {
                    if meter.provider == .codex {
                        Text("Credits \(meter.creditAvailabilityText)")
                            .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                            .help("Provider-reported usage credits, separate from usage limit resets. Credit units do not imply dollars, tokens, or additional quota percentages.")
                    }
                    Spacer(minLength: 4)
                    if hasExtras {
                        HoverDetails(meter.yieldEstimates.isEmpty ? "Resets" : "More details", width: 380, triggerOnHover: false) {
                            VStack(alignment: .leading, spacing: 10) {
                                if !meter.yieldEstimates.isEmpty {
                                    detailSection("Plan yield · \(meter.yieldEstimates.filter { $0.fullAllowance != nil }.count) of \(meter.yieldEstimates.count) calibrated") {
                                        PlanYieldView(estimates: meter.yieldEstimates, label: { id in
                                            meter.report?.entries.first(where: { $0.id == id }).map { meter.label(for: $0) } ?? id
                                        })
                                    }
                                }
                                if let announcements {
                                    if !meter.yieldEstimates.isEmpty { Divider() }
                                    CodexExtras(meter: meter, announcements: announcements)
                                }
                            }.padding(.top, 4)
                        }.font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func detailSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func uncertain(_ entry: UsageEntry) -> Bool {
        meter.assumedResets[entry.id] == nil && meter.stale
    }

    private func accountsSection(_ accounts: AccountCache) -> some View {
        AccountsSection(accounts: accounts, live: meter, now: meter.now, compact: density == .compact,
                        glanceLimit: density == .expanded ? 6 : 0,
                        logins: logins?.statuses ?? [], basisShown: logins?.basis != nil, renewing: fixing, onRenew: onRenewLogin)
    }

    private func modelLimitSummary(_ models: [UsageEntry]) -> String {
        let limited = exhaustedCount(models)
        return limited > 0 ? "Model limits · \(limited) exhausted" : "Model limits · \(models.count)"
    }

    struct PaceFigure: Identifiable {
        let label: String
        let value: String
        var shortLabel: String? = nil
        var shortValue: String? = nil
        var help: String? = nil
        var prominent = false
        var warning = false
        var id: String { label }
    }

    /// One source for the pace rows (Standard's details list) and the Expanded pace grid.
    private func paceFigures(_ budget: ComputeBudget) -> [PaceFigure] {
        var figures = [PaceFigure(label: daily ? "Daily budget" : "Hourly budget",
                                  value: quotaAmount(daily ? budget.budgetPerDay : budget.budgetPerHour),
                                  help: "Remaining quota divided by time until reset. Percentage points of the total quota available every \(daily ? "24 hours" : "hour"), starting now.",
                                  prominent: true)]
        if let endOfDay = Calendar.current.dateInterval(of: .day, for: meter.now)?.end,
           endOfDay.timeIntervalSince(meter.now) < budget.remainingSeconds {
            figures.append(PaceFigure(label: "Today, from now",
                                      value: quotaAmount(budget.remainingPercent * endOfDay.timeIntervalSince(meter.now) / budget.remainingSeconds),
                                      shortLabel: "Today",
                                      help: "Quota available from now until midnight at the budgeted pace."))
        }
        figures.append(PaceFigure(label: daily ? "Average / day" : "Average / hour",
                                  value: budget.averagePerDay.map { quotaAmount(daily ? $0 : $0 / 24) } ?? "—",
                                  shortLabel: daily ? "Avg / day" : "Avg / hour",
                                  help: "Estimated average since the start of the period: usage divided by elapsed time. The start is inferred from the reset and duration; this is not a record of daily usage."))
        if budget.remainingPercent == 0 {
            figures.append(PaceFigure(label: "Quota used up", value: "Wait for reset", warning: true))
        } else if let exhaustion = budget.projectedExhaustion,
                  exhaustion.timeIntervalSince(meter.now) < budget.remainingSeconds {
            figures.append(PaceFigure(label: "Runway at this pace", value: remainingTime(exhaustion.timeIntervalSince1970, now: meter.now),
                                      shortLabel: "Runway",
                                      help: "Estimate at the average pace since the start of the period. Future usage may change.", warning: true))
        } else if let remaining = budget.projectedRemainingAtReset {
            figures.append(PaceFigure(label: "Projected at reset", value: "\(quotaAmount(remaining)) remaining",
                                      shortLabel: "At reset", shortValue: "\(quotaAmount(remaining)) left",
                                      help: "Quota that would remain at reset if you kept the average pace since the start of the period."))
        } else {
            figures.append(PaceFigure(label: "Pace estimate", value: "Not enough data"))
        }
        return figures
    }

    private func budgetStats(_ budget: ComputeBudget) -> some View {
        VStack(spacing: 7) {
            ForEach(paceFigures(budget)) { figure in
                statRow(figure.label, figure.value, prominent: figure.prominent, warning: figure.warning)
                    .help(figure.help ?? "")
            }
        }
    }

    /// Expanded keeps the pace figures in two rows when both values fit.
    private func paceGrid(_ budget: ComputeBudget) -> some View {
        let figures = paceFigures(budget)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(stride(from: 0, to: figures.count, by: 2)), id: \.self) { start in
                HStack(alignment: .top, spacing: 10) {
                    paceCell(figures[start])
                    if start + 1 < figures.count {
                        paceCell(figures[start + 1])
                    } else {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                    }
                }
            }
        }
    }

    private func paceCell(_ figure: PaceFigure) -> some View {
        let label = Text(figure.shortLabel ?? figure.label).font(.system(size: 10)).foregroundStyle(.secondary)
        let value = Text(figure.shortValue ?? figure.value)
            .font(.system(size: 11, weight: figure.prominent ? .semibold : .regular)).monospacedDigit()
            .foregroundStyle(figure.warning ? Color.orange : Color.primary)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 4) { label; Spacer(minLength: 0); value }
            VStack(alignment: .leading, spacing: 1) { label; value }
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            .help([figure.label, figure.help].compactMap { $0 }.joined(separator: "\n"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(figure.label), \(figure.value)")
    }
}

/// Account-by-account limits; a passed reset requires another read. On the Claude card each row
/// also shows its Claude Code sign-in's state, and sign-ins without a saved reading get a row.
struct AccountsSection: View {
    @ObservedObject var accounts: AccountCache
    @ObservedObject var live: ProviderMeter
    let now: Date
    var compact = false
    /// Expanded: with several accounts, this many one-line rows show under the Accounts link.
    var glanceLimit = 0
    var logins: [ClaudeLoginStatus] = []
    var basisShown = false
    var renewing = false
    var onRenew: (ClaudeLogin) -> Void = { _ in }

    private var currentReading: CachedAccount? {
        guard let report = live.report, let email = report.account, let date = live.updatedAt else { return nil }
        var account = CachedAccount(email: email, plan: report.plan, accountType: report.accountType,
                                    workspace: report.workspace, entries: report.entries,
                                    availableResetCount: report.availableResetCount, updatedAt: date,
                                    codexCredits: report.codexCredits?.markingStale(live.stale))
        account.device = report.sourceDevice
        account.accountUuid = report.accountUuid
        account.claudeOrganizationUuid = report.calibrationOrganizationID
        account.quotaSource = report.quotaSource
        account.quotaUnconfirmed = report.quotaUnconfirmed
        account.quotaUnconfirmedAt = report.quotaUnconfirmedAt
        account.announcedResetAt = report.announcedResetAt ?? live.universalReset.flatMap { $0.date > date ? $0.date : nil }
        account.sourceUnavailable = report.sourceUnavailable || live.error != nil
        return account
    }

    var body: some View {
        let saved = accounts.others(than: live.report, now: now)
        let current = currentReading
        let known = [current].compactMap { $0 } + saved
        let unmatched = logins.filter { status in !known.contains { status.matches($0) } }
        let ownerLabels = live.provider == .claude
            ? ClaudeQuotaOwner.displayLabels((known + unmatched.map(placeholder)).map(\.usageReport)) : [:]
        let count = known.count + unmatched.count
        let details = HoverDetails("Accounts · \(count)", width: 430, triggerOnHover: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if let current {
                        row(current, isCurrent: true, login: login(for: current), ownerLabels: ownerLabels, forget: {})
                    }
                    if !saved.isEmpty {
                        if current != nil { Divider() }
                        ForEach(saved) { account in
                            row(account, login: login(for: account), ownerLabels: ownerLabels) { accounts.forget(account) }
                        }
                    }
                    // Sign-ins with no saved reading yet (never read, or expired before their first read).
                    if !unmatched.isEmpty {
                        if count > unmatched.count { Divider() }
                        ForEach(unmatched) { status in
                            row(placeholder(status), isCurrent: status.headline, login: status, ownerLabels: ownerLabels, forget: {})
                        }
                    }
                }
            }.font(.system(size: 10)).foregroundStyle(.secondary)
        if glanceLimit > 0 && count > 1 {
            // Current first, then saved accounts by headroom, then sign-ins never read.
            let glance: [AccountGlance] = [current].compactMap { $0 }.map { AccountGlance(account: $0, isCurrent: true, login: login(for: $0)) }
                + saved.map { AccountGlance(account: $0, isCurrent: false, login: login(for: $0)) }
                + unmatched.map { AccountGlance(account: placeholder($0), isCurrent: $0.headline, login: $0) }
            let readings = glance.map { AccountGlanceRow.summary($0.account, now: now, loginError: $0.login?.error).reading }
            let exhausted = readings.filter { $0.currentUsageKnown && $0.reportedUsed == 100 }.count
            let unknown = readings.filter { $0.reportedUsed == nil || $0.state == .unconfirmed }.count
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    details.fontWeight(.semibold).layoutPriority(1)
                    if exhausted > 0 { Text("\(exhausted) exhausted").foregroundStyle(.orange) }
                    if unknown > 0 { Text("\(unknown) unknown") }
                    Spacer(minLength: 0)
                }.font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                ForEach(Array(glance.prefix(glanceLimit).enumerated()), id: \.offset) { _, item in
                    AccountGlanceRow(account: item.account, now: now, isCurrent: item.isCurrent, loginError: item.login?.error,
                                     ownerLabel: item.account.claudeOwnerKey.flatMap { ownerLabels[$0] })
                }
            }
        } else if count > 0 {
            details
        }
    }

    private struct AccountGlance {
        let account: CachedAccount
        let isCurrent: Bool
        let login: ClaudeLoginStatus?
    }

    private func login(for account: CachedAccount) -> ClaudeLoginStatus? {
        logins.first { $0.headline && $0.matches(account) } ?? logins.first { $0.matches(account) }
    }

    /// A row for a sign-in with no saved reading: its account (or folder) and no windows.
    private func placeholder(_ status: ClaudeLoginStatus) -> CachedAccount {
        let identity = status.login.identity
        return CachedAccount(email: identity?.email ?? status.login.name, plan: nil,
            accountType: identity?.accountType, workspace: identity?.workspace,
            entries: [], availableResetCount: nil, updatedAt: status.readAt,
            accountUuid: identity?.accountUuid, claudeOrganizationUuid: identity?.organizationUuid)
    }

    private func row(_ account: CachedAccount, isCurrent: Bool = false, login: ClaudeLoginStatus?,
                     ownerLabels: [String: String], forget: @escaping () -> Void) -> CachedAccountRow {
        CachedAccountRow(account: account, now: now, provider: live.provider, isCurrent: isCurrent, login: login,
                         onDock: basisShown && login?.headline == true, renewing: renewing, onRenew: onRenew,
                         ownerLabel: account.claudeOwnerKey.flatMap { ownerLabels[$0] }, forget: forget)
    }
}

/// Expanded account glance: identity, a short bar and what remains in the most constrained main
/// window. Unknown, unconfirmed and last-known readings stay labelled as such; the full reading is
/// in the tooltip and the Accounts list.
struct AccountGlanceRow: View {
    let account: CachedAccount
    let now: Date
    let isCurrent: Bool
    var loginError: String? = nil
    var ownerLabel: String? = nil
    @Environment(\.hideAccountEmails) private var hideEmails

    /// A missing or expired window cannot certify headroom, even if another window looks healthy.
    static func summary(_ account: CachedAccount, now: Date, loginError: String? = nil)
        -> (reading: RetainedResetPresentation, neverRead: Bool, resetsAt: Double?) {
        let neverRead = account.entries.isEmpty && account.codexCredits == nil && account.availableResetCount == nil
        let windows = account.windows(now: now)
        let limiting = windows.first { $0.used == nil } ?? windows.max { ($0.used ?? -1) < ($1.used ?? -1) }
        let window = limiting?.entry.window ?? RateLimitWindow(usedPercent: nil, windowDurationMins: nil, resetsAt: nil)
        let reading = RetainedResetPresentation(window: window, observedAt: neverRead ? nil : account.updatedAt,
                                                sourceHealthy: !account.sourceUnavailable && loginError == nil, now: now,
                                                announcedResetAt: account.announcedResetAt, quotaUnconfirmed: account.quotaUnconfirmed)
        return (reading, neverRead, window.resetsAt)
    }

    var body: some View {
        let (reading, neverRead, reset) = Self.summary(account, now: now, loginError: loginError)
        let name = hideEmails ? AccountPrivacy.mask(account.email) : account.email + (ownerLabel.map { " · " + $0 } ?? "")
        HStack(spacing: 5) {
            if loginError != nil {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9)).foregroundStyle(.orange)
            }
            Text(name).lineLimit(1).truncationMode(.tail)
            if isCurrent {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Current account")
            }
            Spacer(minLength: 4)
            ConsumptionTrack(used: reading.state == .unconfirmed ? nil : reading.reportedUsed, elapsed: nil,
                             faded: !reading.currentUsageKnown).frame(width: 32)
            Text(Self.amount(reading, neverRead: neverRead, resetsAt: reset, now: now))
                .monospacedDigit().lineLimit(1).fixedSize()
                .foregroundStyle(reading.currentUsageKnown ? Color.primary : Color.secondary)
        }.font(.system(size: 10))
            .help([name, isCurrent ? "Current account" : nil, reading.amount, reading.status, reading.evidence,
                   AccountPrivacy.redact(loginError, hide: hideEmails)].compactMap { $0 }.joined(separator: "\n"))
            .accessibilityElement(children: .combine)
    }

    static func amount(_ reading: RetainedResetPresentation, neverRead: Bool, resetsAt: Double?, now: Date) -> String {
        if neverRead { return "Never read" }
        if reading.state == .unconfirmed { return "Unconfirmed" }
        guard let used = reading.reportedUsed else { return "Unknown" }
        let remaining = Int((100 - used).rounded())
        let text = "\(remaining)% \(reading.currentUsageKnown ? "left" : "saved")"
        return used == 100 && reading.state == .scheduled && reading.currentUsageKnown
            ? text + " · " + RetainedResetPresentation.countdown(resetsAt, now: now) : text
    }
}

struct CachedAccountRow: View {
    let account: CachedAccount
    let now: Date
    var provider: Provider? = nil
    var isCurrent = false
    /// The Claude Code sign-in behind this account, when known.
    var login: ClaudeLoginStatus? = nil
    /// The headline row while several sign-ins are shown.
    var onDock = false
    var renewing = false
    var onRenew: (ClaudeLogin) -> Void = { _ in }
    var ownerLabel: String? = nil
    let forget: () -> Void
    @Environment(\.hideAccountEmails) private var hideEmails

    var body: some View {
        let stale = account.sourceUnavailable || now.timeIntervalSince(account.updatedAt) > 600 || now < account.updatedAt
        // A sign-in without a saved reading has no windows yet.
        let neverRead = account.entries.isEmpty && account.codexCredits == nil && account.availableResetCount == nil
        let prefix = isCurrent ? (onDock ? "On dock · " : "Current · ") + (account.device.map { "\($0) · " } ?? "")
            : (neverRead ? "" : account.device.map { "Saved · \($0) · " } ?? "Saved · ")
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(hideEmails ? AccountPrivacy.mask(account.email) : account.email).lineLimit(1).truncationMode(.middle)
                    .help(hideEmails ? "" : login.map { "Claude Code folder \($0.login.name)" } ?? "")
                if let plan = account.plan {
                    Text(plan).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 4).background(Capsule().fill(Color.primary.opacity(0.08)))
                        .help(PlanPricing.help(provider, plan: plan))
                }
            }.font(.system(size: 10))
            Text(prefix + (neverRead ? "never read" : "Last read " + (RetainedResetPresentation.calendarLabel(account.updatedAt.timeIntervalSince1970) ?? "time unavailable")))
                .font(.system(size: 9)).foregroundStyle(.secondary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if let workspace = AccountPrivacy.workspace(account.workspace, hide: hideEmails), !workspace.isEmpty {
                Text("Workspace: \(workspace)").font(.system(size: 9)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let ownerLabel {
                Text(ownerLabel).font(.system(size: 9)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help("Organization: \(account.claudeOrganizationUuid ?? "Unknown") · Account: \(account.accountUuid ?? "Unknown")")
            }
            if provider == .codex || account.codexCredits != nil {
                statRow("Codex credits", CodexCredits.text(account.codexCredits, stale: stale))
            }
            Text(RetainedResetPresentation(window: account.entries.first?.window ?? RateLimitWindow(usedPercent: nil, windowDurationMins: nil, resetsAt: nil),
                                           observedAt: neverRead ? nil : account.updatedAt,
                                           sourceHealthy: !account.sourceUnavailable && login?.error == nil, now: now, announcedResetAt: account.announcedResetAt, quotaUnconfirmed: account.quotaUnconfirmed).evidence)
                .font(.system(size: 9)).foregroundStyle(.secondary)
                .lineLimit(2).frame(height: 22, alignment: .topLeading)
            let mainBucket = account.entries.first?.bucketId
            ForEach(account.entries.filter { $0.bucketId == mainBucket }) { entry in
                RetainedWindowReading(entry: entry, observedAt: account.updatedAt,
                                      sourceHealthy: !account.sourceUnavailable && login?.error == nil, now: now, announcedResetAt: account.announcedResetAt, quotaUnconfirmed: account.quotaUnconfirmed)
            }
            let modelEntries = account.entries.filter { $0.bucketId != mainBucket }
            if !modelEntries.isEmpty {
                DisclosureGroup("Model limits · \(modelEntries.count)") {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(modelEntries) { entry in
                                RetainedWindowReading(entry: entry, label: "\(entry.bucketName) \(entry.window.label)",
                                                      observedAt: account.updatedAt,
                                                      sourceHealthy: !account.sourceUnavailable && login?.error == nil, now: now, announcedResetAt: account.announcedResetAt, quotaUnconfirmed: account.quotaUnconfirmed)
                            }
                        }
                    }.frame(height: min(CGFloat(modelEntries.count) * 99, 220))
                }.font(.system(size: 9))
            }
            if let login, let error = login.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 10)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                if login.offersSignIn {
                    HStack(spacing: 6) {
                        Button("Sign In…") { onRenew(login.login) }.controlSize(.small).disabled(renewing)
                        if renewing { Text("Finish in Terminal").font(.caption2).foregroundStyle(.secondary) }
                    }.help("Opens Claude Code’s sign-in for this profile in Terminal and the browser.")
                }
            }
        }.contextMenu {
            if !isCurrent && !neverRead {
                Button("Forget " + (ownerLabel ?? (hideEmails ? AccountPrivacy.mask(account.email) : account.email)), action: forget)
            }
        }
    }
}

/// One row across the panel: each provider's runway, today's burn and everything claimable.
struct OverviewStrip: View {
    @ObservedObject var store: MeterStore
    let width: CGFloat

    init(store: MeterStore, width: CGFloat) {
        self.store = store
        self.width = width
    }

    var body: some View {
        let promotions = store.actionablePromotions
        VStack(alignment: .leading, spacing: 6) {
            if store.capabilities != nil {
                RoutingRow(store: store, limit: store.density == .compact ? 1 : store.density == .standard ? 2 : 3)
            }
            if store.guidance.enabled { GuidanceButton(store: store) }
            if !promotions.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        ForEach(promotions.prefix(8)) { PromotionChip(promotion: $0, now: store.now) }
                    }.fixedSize(horizontal: true, vertical: false)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: min(width, 300)), alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(promotions.prefix(8)) { PromotionChip(promotion: $0, now: store.now) }
                    }
                }
            }
        }.frame(width: width, alignment: .leading)
    }
}

/// "Best for <work>": the top places to run that kind of work right now.
struct RoutingRow: View {
    @ObservedObject var store: MeterStore
    var limit = 3

    var body: some View {
        let picks = store.recommendations(store.workType, limit: limit)
        HStack(spacing: 6) {
            Menu {
                Picker("Work", selection: $store.workType) { ForEach(WorkType.allCases) { Text($0.title).tag($0) } }
            } label: {
                Text("Best for \(store.workType.title.lowercased())").font(.system(size: 10, weight: .semibold))
            }.menuStyle(.borderlessButton).fixedSize()
                .help("Ranks rated models using relative capability estimates and known quota headroom. Check model access in the provider app.")
            if picks.isEmpty {
                Text("No verified capacity").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            ForEach(Array(picks.enumerated()), id: \.offset) { index, pick in
                HStack(spacing: 4) {
                    Text("\(index + 1)").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    Image(nsImage: ProviderGlyph.image(pick.seat.provider, size: 11)).frame(width: 11, height: 11)
                    Text(pick.display).fontWeight(pick.highlighted(at: index) ? .semibold : .regular)
                    if pick.confidence != "high" { Text("Estimated").foregroundStyle(.secondary) }
                    if let account = pick.seat.account, !pick.seat.live {
                        let label = pick.seat.workspace ?? account.split(separator: "@").first.map(String.init) ?? account
                        Text(pick.seat.ownerLabel.map { $0 + " · " + label } ?? label)
                            .foregroundStyle(.secondary)
                    }
                    Text(pick.headroomText).foregroundStyle(pick.seat.state == .ok ? Color.secondary : Color.orange).monospacedDigit()
                }
                .font(.system(size: 10)).lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Capsule().fill(pick.highlighted(at: index) ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)))
                .help(pick.reason + (pick.confidence == "high" ? " · High-confidence relative rating" : " · Estimated relative rating; results depend on the task and tools"))
            }
            Spacer(minLength: 0)
            if let catalog = store.capabilities {
                HoverDetails("", width: 320, symbol: "info.circle", triggerOnHover: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(catalog.source == "bundled" ? "Included ratings" : "Custom ratings") · \(catalog.as_of)")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        if let warning = catalog.warning {
                            Text(warning).font(.system(size: 10)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        if !catalog.unrankedModels.isEmpty {
                            Text("Not yet rated: " + catalog.unrankedModels.map(\.displayWithProvider).joined(separator: ", "))
                                .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(catalog.warning != nil ? Color.orange : Color.secondary)
                .accessibilityLabel("Model catalog details")
            }
        }
    }
}

struct PromotionChip: View {
    let promotion: Promotion
    let now: Date

    var body: some View {
        Button {
            if let url = promotion.url { NSWorkspace.shared.open(url) }
        } label: {
            HStack(spacing: 5) {
                Image(nsImage: ProviderGlyph.image(promotion.provider, size: 11)).frame(width: 11, height: 11)
                Image(systemName: icon).font(.system(size: 9)).foregroundStyle(promotion.actionable ? Color(nsColor: .systemGreen) : .secondary)
                Text(promotion.title).fontWeight(.medium)
                Text(promotion.value).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: 220, alignment: .leading)
                if let expires = promotion.expires, promotion.actionable {
                    Text("· until \(shortDay(dayKey(expires)))").foregroundStyle(.secondary)
                } else if let date = promotion.date {
                    Text("· \(postDateLabel(date, now: now))").foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 10))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(promotion.actionable ? Color(nsColor: .systemGreen).opacity(0.12) : Color.primary.opacity(0.06)))
        }.buttonStyle(.plain)
            .help("\(promotion.provider.name) · \(promotion.title)\n\(promotion.value)\(promotion.url == nil ? "" : "\nClick to open.")")
    }

    private var icon: String {
        switch promotion.kind {
        case .credit: return "gift"
        case .reset: return "arrow.counterclockwise"
        case .bonus: return "sparkles"
        case .announcement: return "megaphone"
        }
    }
}

/// Codex reset credits, announcements and separately attributed global predictors.
struct CodexExtras: View {
    @ObservedObject var meter: ProviderMeter
    @ObservedObject var announcements: ResetAnnouncements

    private var resetAvailabilityColor: Color {
        guard let count = meter.report?.availableResetCount else { return .secondary }
        if meter.stale { return .orange }
        return Color(nsColor: count > 1 ? .systemGreen : .systemRed)
    }

    var body: some View {
        Divider()
        statRow("Usage limit resets", meter.resetAvailabilityText, valueColor: resetAvailabilityColor)
            .help("Banked resets for the Codex CLI account. A fresh count above one is green; one or zero is red. Out-of-date counts stay orange. Availability does not mean a quota window is eligible. Redeem resets in Codex.")
        GlobalResetPredictorLinks()
        if announcements.enabled {
            if let post = announcements.latest, meter.now.timeIntervalSince(post.date) <= ResetFeed.maximumAge {
                HStack(spacing: 6) {
                    Button { announcements.openLatest() } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                if announcements.hasUnread { Circle().fill(Color.orange).frame(width: 4, height: 4) }
                                Text("𝕏").font(.system(size: 11)).accessibilityHidden(true)
                                Text("Codex reset notice")
                                if announcements.unavailable { Text("· cached").foregroundStyle(.secondary) }
                                Spacer(minLength: 2)
                                Text(postDateLabel(post.date, now: meter.now))
                                Image(systemName: "arrow.up.right").font(.system(size: 8))
                            }
                            Text(post.excerpt)
                                .lineLimit(2).multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }.font(.system(size: 10)).foregroundStyle(.primary)
                    }.buttonStyle(.plain).help("\(post.date.formatted(Date.FormatStyle(date: .complete, time: .shortened).locale(meterLocale)))\n\(post.text.prefix(500))\nVia x.noodl3.net · Keyword match, not confirmation of an account reset.")
                    if announcements.hasUnread {
                        Button { announcements.markRead() } label: {
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .medium))
                                .frame(width: 14, height: 14).contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(.secondary)
                            .help("Mark as seen").accessibilityLabel("Mark reset notice as seen")
                    }
                }
            } else if announcements.unavailable {
                Text("Reset announcements unavailable").font(.system(size: 10)).foregroundStyle(.secondary)
                    .help("The public RSS source x.noodl3.net could not be refreshed. Quota data is unaffected.")
            }
        }
    }
}

struct MeterPanel: View {
    @ObservedObject var store: MeterStore
    @ObservedObject private var updater: ReleaseChecker
    @ObservedObject private var announcements: ResetAnnouncements
    @ObservedObject private var renewal: SignInRenewal
    @ObservedObject private var officialUpdates: OfficialUpdates
    @ObservedObject private var activity: ActivityStore

    private let staticPreview: Bool
    private let availableSize: CGSize?
    private let anchorScreen: (() -> NSScreen?)?
    @State private var contentHeight: CGFloat = 600
    @State private var selectedSection: PanelChartSection
    @State private var showingUpdates = false

    private var hasActivity: Bool { store.showActivity && !store.activity.providers(enabled: store.enabled).isEmpty }

    private var hasOfficialSources: Bool { UpdateSource.allCases.contains { store.enabled.contains($0.provider) } }
    private var hasRecentUpdate: Bool {
        UpdateSource.allCases.contains { source in
            store.enabled.contains(source.provider)
                && (store.officialUpdates.state(source).items.first.map { store.now.timeIntervalSince($0.date) <= 7 * 86_400 } ?? false)
        }
    }

    private var layout: MeterPanelLayout {
        let screenSize = (anchorScreen?() ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size
        let size = availableSize ?? screenSize ?? CGSize(width: 1440, height: 900)
        return MeterPanelLayout(density: store.density, providerCount: store.activeMeters.count, availableSize: size,
                                showActivity: store.density == .expanded && hasActivity)
    }

    init(store: MeterStore, announcements: ResetAnnouncements? = nil, staticPreview: Bool = false,
         availableSize: CGSize? = nil, initialSection: PanelChartSection = .activity,
         anchorScreen: (() -> NSScreen?)? = nil) {
        self._selectedSection = State(initialValue: initialSection)
        self.staticPreview = staticPreview
        self.availableSize = availableSize
        self.anchorScreen = anchorScreen
        self.store = store
        updater = store.updater
        renewal = store.renewal
        officialUpdates = store.officialUpdates
        activity = store.activity
        self.announcements = announcements ?? store.announcements
    }

    var body: some View {
        VStack(alignment: .leading, spacing: store.density == .expanded ? 10 : 8) {
            header
            if store.activeMeters.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Choose the providers you use.").font(.system(size: 12)).foregroundStyle(.secondary)
                    Button("Open Settings…") { store.openSettings() }.controlSize(.small)
                }.padding(.vertical, 8).frame(width: layout.contentWidth, alignment: .leading)
            } else {
                ScrollView(.vertical, showsIndicators: contentHeight > layout.maxContentHeight) {
                    panelContent
                        .background(GeometryReader { Color.clear.preference(key: ContentHeightKey.self, value: $0.size.height) })
                }
                .frame(width: layout.contentWidth, height: min(max(contentHeight, 1), layout.maxContentHeight))
                .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
            }
        }.padding(store.density == .expanded ? 14 : 11).fixedSize().environment(\.locale, meterLocale)
            .environment(\.hideAccountEmails, store.hideAccountEmails)
            .onChange(of: hasActivity) { available in
                if !available { selectedSection = .quotaHistory }
            }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Link(destination: ReleaseChecker.repository) {
                Text("AI Meter").font(.system(size: 12, weight: .semibold))
            }.buttonStyle(.plain).help("AI Meter on GitHub")
            // In every density, so ignored plan corrections are visible even when no project split is shown.
            if let problem = UserOverrides.shared.problem {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.orange)
                    .help(problem).accessibilityLabel(problem)
            }
            if layout.contentWidth >= 460, let updated = store.updatedLabel {
                Text(updated).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Menu {
                Picker("Density", selection: $store.density) {
                    ForEach(Density.allCases) { density in
                        Text("\(density.title) — \(density.summary)").tag(density)
                    }
                }
            } label: {
                Label(store.density.title, systemImage: store.density.symbol).font(.system(size: 11))
            }.menuStyle(.borderlessButton).fixedSize()
                .help(store.density.summary)
                .accessibilityLabel("Panel density: \(store.density.title)")
            if hasOfficialSources {
                Button { showingUpdates.toggle() } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "sparkles").font(.system(size: 11))
                        if hasRecentUpdate {
                            Circle().fill(Color.accentColor).frame(width: 5, height: 5).offset(x: 2, y: -1)
                        }
                    }.frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help("What's new")
                    .accessibilityLabel("What's new")
                    .popover(isPresented: $showingUpdates, arrowEdge: .bottom) {
                        OfficialUpdatesSection(updates: store.officialUpdates, enabled: store.enabled, width: 520).padding(12)
                    }
            }
            if store.hideAccountEmails {
                Button { store.hideAccountEmails.toggle() } label: {
                    Image(systemName: "eye.slash").font(.system(size: 11))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help("Show account emails")
                    .accessibilityLabel("Show account emails")
            }
            if store.pinned {
                Button { store.pinned.toggle() } label: {
                    Image(systemName: "pin.fill").font(.system(size: 11))
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help("Unpin panel")
                    .accessibilityLabel("Unpin panel")
            }
            Button { store.refresh() } label: {
                ZStack {
                    if store.refreshing { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "arrow.clockwise").font(.system(size: 11)) }
                }.frame(width: 22, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(store.refreshing)
                .help(store.refreshHelp)
                .accessibilityLabel(store.refreshing ? "Refreshing" : "Refresh now")
            Button { store.openSettings() } label: {
                Image(systemName: "gearshape").font(.system(size: 12)).frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).help("Settings…").accessibilityLabel("Open Settings")
            if staticPreview {
                Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium)).frame(width: 18, height: 22)
            } else {
                optionsMenu
            }
        }.frame(width: layout.contentWidth)
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: store.density == .compact ? 8 : store.density == .standard ? 9 : 10) {
            providerGrid
            OverviewStrip(store: store, width: layout.contentWidth)
            if !store.sync.lastErrors.isEmpty || store.sync.archiveError != nil {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.orange)
                    Text("Device sync issue · check Settings → General").font(.system(size: 10)).foregroundStyle(.orange)
                    Spacer(minLength: 4)
                    Button("Settings…") { store.openSettings() }.buttonStyle(.link).font(.system(size: 10))
                }
            }
            if store.density == .standard {
                Divider()
                standardCharts
            } else if store.density == .expanded {
                Divider()
                if hasActivity && layout.contentWidth >= MeterPanelLayout.pairedChartWidth {
                    let splitWidth = floor((layout.contentWidth - 18) / 2)
                    HStack(alignment: .top, spacing: 18) {
                        BurnSection(store: store, width: splitWidth)
                        activitySection(width: splitWidth)
                    }.frame(width: layout.contentWidth, alignment: .leading)
                } else {
                    BurnSection(store: store, width: layout.contentWidth)
                    if hasActivity {
                        Divider()
                        activitySection(width: layout.contentWidth)
                    }
                }
            } else if hasActivity {
                Divider()
                CompactActivitySummary(activity: store.activity, enabled: store.enabled, now: store.now,
                                       width: layout.contentWidth, showDetails: {
                                           selectedSection = .activity
                                           store.density = .standard
                                       })
            }
        }
    }

    private var standardCharts: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasActivity {
                HStack(spacing: 8) {
                    Picker("Chart section", selection: $selectedSection) {
                        ForEach(PanelChartSection.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
                        .frame(width: min(210, layout.contentWidth))
                        .accessibilityLabel("Chart section")
                    Spacer(minLength: 4)
                    if selectedSection == .activity {
                        Picker("Range", selection: $activity.rangeDays) {
                            ForEach(ActivityStore.ranges, id: \.self) { Text(ActivityStore.rangeTitle($0)).tag($0) }
                        }.pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize()
                            .help("Activity period")
                    }
                }
            }
            if hasActivity && selectedSection == .activity {
                activitySection(width: layout.contentWidth)
            } else {
                BurnSection(store: store, width: layout.contentWidth, standardCompact: true)
            }
        }
    }

    private func activitySection(width: CGFloat) -> some View {
        ActivitySection(activity: store.activity, accounts: store.codexAccounts, enabled: store.enabled,
                        width: width, now: store.now,
                        expanded: store.density == .expanded,
                        standardCompact: store.density == .standard,
                        capabilities: store.capabilities,
                        plans: Dictionary(uniqueKeysWithValues: store.activeMeters.compactMap { meter in
                            meter.report?.plan.map { (meter.provider, $0) }
                        }))
    }

    private var providerGrid: some View {
        let meters = store.activeMeters
        let rows = (meters.count + layout.columnCount - 1) / layout.columnCount
        return Group {
            if store.density == .compact {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(meters.enumerated()), id: \.element.id) { index, meter in
                        if index > 0 { Divider() }
                        ProviderColumn(meter: meter, announcements: meter.provider == .codex ? announcements : nil,
                                       accounts: meter.provider == .codex ? store.codexAccounts : (meter.provider == .claude ? store.claudeAccounts : nil),
                                       logins: meter.provider == .claude ? store.claudeLogins : nil,
                                       density: .compact, width: layout.contentWidth,
                                       fixing: meter.provider == .claude && renewal.renewing,
                                       onFix: { store.perform($0, for: meter) },
                                       onRenewLogin: { store.renewClaudeLogin($0) },
                                       onSetUpLogin: { store.setUpDesktopSignIn() })
                            .environment(\.inlineHoverDetails, false)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.035)))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                .clipShape(RoundedRectangle(cornerRadius: 9))
            } else if store.density == .expanded {
                ProviderMasonry(maxColumns: layout.columnCount, spacing: layout.columnGap) {
                    ForEach(meters) { meter in
                        ProviderColumn(meter: meter, announcements: meter.provider == .codex ? announcements : nil,
                                       accounts: meter.provider == .codex ? store.codexAccounts : (meter.provider == .claude ? store.claudeAccounts : nil),
                                       logins: meter.provider == .claude ? store.claudeLogins : nil,
                                       density: .expanded, flexibleWidth: true,
                                       fixing: meter.provider == .claude && renewal.renewing,
                                       onFix: { store.perform($0, for: meter) },
                                       onRenewLogin: { store.renewClaudeLogin($0) },
                                       onSetUpLogin: { store.setUpDesktopSignIn() })
                    }
                }.environment(\.inlineHoverDetails, false)
            } else {
                VStack(alignment: .leading, spacing: layout.columnGap) {
                    ForEach(0..<rows, id: \.self) { row in
                        HStack(alignment: .top, spacing: layout.columnGap) {
                            ForEach(Array(meters.dropFirst(row * layout.columnCount).prefix(layout.columnCount))) { meter in
                                ProviderColumn(meter: meter, announcements: meter.provider == .codex ? announcements : nil,
                                               accounts: meter.provider == .codex ? store.codexAccounts : (meter.provider == .claude ? store.claudeAccounts : nil),
                                               logins: meter.provider == .claude ? store.claudeLogins : nil,
                                               density: store.density, width: layout.columnWidth,
                                               fillHeight: store.density == .standard,
                                               fixing: meter.provider == .claude && renewal.renewing,
                                               onFix: { store.perform($0, for: meter) },
                                               onRenewLogin: { store.renewClaudeLogin($0) },
                                               onSetUpLogin: { store.setUpDesktopSignIn() })
                                    .environment(\.inlineHoverDetails, store.density == .expanded)
                            }
                        }.fixedSize(horizontal: false, vertical: store.density == .standard)
                    }
                }
            }
        }.frame(width: layout.contentWidth, alignment: .leading)
    }

    private var optionsMenu: some View {
        Menu {
            Button { store.pinned.toggle() } label: {
                if store.pinned { Label("Pin Panel Open", systemImage: "checkmark") }
                else { Text("Pin Panel Open") }
            }
            Button { store.hideAccountEmails.toggle() } label: {
                if store.hideAccountEmails { Label("Hide Account Emails", systemImage: "checkmark") }
                else { Text("Hide Account Emails") }
            }
            Divider()
            Button("Connect iPhone…") { store.connectPhone() }
            let selectable = store.activeMeters.filter { ($0.displayReport?.entries.count ?? 0) > 1 }
            if !selectable.isEmpty {
                Menu("Headline Limit") {
                    ForEach(selectable) { meter in
                        Menu(meter.provider.name) {
                            let selectedID = meter.selectedEntry?.id
                            Button { meter.selectedID = nil } label: {
                                let automatic = meter.provider == .antigravity ? "Combined calibrated estimate" : "Main limit"
                                if selectedID == nil { Label(automatic, systemImage: "checkmark") }
                                else { Text(automatic) }
                            }
                            Divider()
                            ForEach(meter.displayReport?.entries ?? []) { entry in
                                Button { meter.selectedID = entry.id } label: {
                                    if selectedID == entry.id { Label(meter.label(for: entry), systemImage: "checkmark") }
                                    else { Text(meter.label(for: entry)) }
                                }
                            }
                        }
                    }
                }
            }
            if store.enabled.contains(.claude) {
                Button(renewal.renewing ? "Complete Claude Sign-in in Terminal" : "Sign In to Claude Code…") {
                    store.perform(.renewClaude, for: store.meter(.claude))
                }.disabled(renewal.renewing || store.claudeLogins.headline == nil)
            }
            if store.enabled.contains(.codex), announcements.hasUnread {
                Button("Mark Reset Notice as Read") { announcements.markRead() }
            }
            Divider()
            if let release = updater.availableRelease {
                Button("Install \(release.version.text)…") { updater.openRelease() }
            }
            Button(updater.checking ? "Checking for Updates…" : "Check for Updates…") { updater.check() }
                .disabled(updater.checking)
            Divider()
            Button("Quit AI Meter") { NSApplication.shared.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Actions")
            .accessibilityLabel("Actions")
    }

}

@MainActor
final class MeterDelegate: NSObject, NSApplicationDelegate {
    private let store = MeterStore()
    private var statusItem: NSStatusItem!
    private lazy var panel = StatusPanel(content: AnyView(MeterPanel(store: store, anchorScreen: { [weak self] in self?.statusItem?.button?.window?.screen })),
                                         anchor: { [weak self] in self?.statusItem?.button?.window },
                                         backgroundOpacity: { [weak self] in self?.store.backgroundOpacity ?? MeterAppearance.defaultOpacity },
                                         isPinned: { [weak self] in self?.store.pinned ?? false })
    private var pendingPanelOpen = false
    private var openAttempts = 0
    private struct RenderedStatusKey: Equatable {
        let rings: [StatusRing]
        let showPercentage: Bool
        let appearance: NSAppearance.Name
    }
    private var appearanceObservation: NSKeyValueObservation?
    private var statusAppearance = StatusAppearanceGate()
    private var lastRenderedStatus: RenderedStatusKey?
    private var lastStatusToolTip: String?
    private var dock: TopDock?
    private lazy var dockPanel = StatusPanel(content: AnyView(MeterPanel(store: store, anchorScreen: { [weak self] in self?.dock?.dockWindow.screen })),
                                             anchor: { [weak self] in self?.dock?.dockWindow },
                                             backgroundOpacity: { [weak self] in self?.store.backgroundOpacity ?? MeterAppearance.defaultOpacity },
                                             isPinned: { [weak self] in self?.store.pinned ?? false })
    private lazy var settingsWindow = MeterSettingsWindow(store: store)
    private lazy var phonePairingWindow = PhonePairingWindow()
    private let snapshots = SnapshotWriter()
    private lazy var syncServer = SyncServer(
        snapshot: { [unowned self] cancellation, completion in
            SnapshotWorker.shared.snapshot(self.store, cancellation: cancellation, completion: completion)
        },
        device: { completion in SnapshotWorker.shared.device(completion: completion) })

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            NSApplication.shared.terminate(nil)
            return
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.imagePosition = .imageOnly
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.store.showMenuBarItem,
                      let name = self.statusItem.button?.effectiveAppearance.name,
                      self.statusAppearance.changed(to: name) else { return }
                self.updateStatus()
            }
        }
        store.onChange = { [weak self] in self?.updateStatus() }
        store.onAppearanceChange = { [weak self] in
            self?.panel.updateAppearance()
            self?.dockPanel.updateAppearance()
        }
        store.onOpenSettings = { [weak self] in
            guard let self else { return }
            self.pendingPanelOpen = false
            self.panel.hide()
            self.dockPanel.hide()
            self.settingsWindow.show()
        }
        store.onConnectPhone = { [weak self] in
            guard let self else { return }
            self.pendingPanelOpen = false
            self.panel.hide()
            self.dockPanel.hide()
            self.phonePairingWindow.show()
        }
        updateStatus()
        store.start()
        store.updater.onChange = { [weak self] in self?.updateStatus() }
        store.updater.start()
        store.announcements.onChange = { [weak self] in self?.updateStatus() }
        store.announcements.start()
        #if !METER_TESTS
        UNUserNotificationCenter.current().delegate = self
        if !store.alerts.enabled.isEmpty { store.alerts.requestPermission() }
        #endif
        let launchedAtLogin = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !launchedAtLogin {
            requestPanelOpen()
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        requestPanelOpen()
        return false
    }
    func applicationWillTerminate(_ notification: Notification) { store.stop(); store.updater.stop(); store.announcements.stop() }
    private func toggleDockPanel() {
        if dockPanel.isVisible { dockPanel.hide(); return }
        panel.hide()
        store.now = Date()
        store.refreshIfDue()
        dockPanel.show()
    }
    private func syncChrome() {
        statusItem.isVisible = store.showMenuBarItem
        if store.showDock {
            if dock == nil { dock = TopDock(store: store, onToggle: { [weak self] in self?.toggleDockPanel() }) }
            dock?.show()
        } else {
            dockPanel.hide()
            dock?.hide()
        }
    }
    @objc private func togglePanel() {
        dockPanel.hide()
        if panel.isVisible {
            pendingPanelOpen = false
            panel.hide()
        } else { requestPanelOpen() }
    }
    func openPanelFromNotification() { requestPanelOpen() }

    private func requestPanelOpen() {
        store.login.refresh()
        if !store.showMenuBarItem {
            pendingPanelOpen = false
            if dock == nil { dock = TopDock(store: store, onToggle: { [weak self] in self?.toggleDockPanel() }) }
            dock?.showForPanel()
            panel.hide()
            store.now = Date()
            store.refreshIfDue()
            dockPanel.show()
            return
        }
        guard !panel.isVisible else { return }
        pendingPanelOpen = true
        openAttempts = 0
        attemptPanelOpen()
    }
    private func attemptPanelOpen() {
        guard pendingPanelOpen, let button = statusItem?.button else { return }
        // Wait for AppKit to position the status item before using screen coordinates.
        if let window = button.window, window.isVisible, window.frame.height > 0 {
            pendingPanelOpen = false
            store.now = Date()
            store.refreshIfDue()
            if panel.show() { return }
            pendingPanelOpen = true
        }
        guard openAttempts < 10 else { return }
        openAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.attemptPanelOpen() }
    }
    private func updateStatus() {
        guard let button = statusItem.button else { return }
        syncChrome()
        snapshots.writeIfChanged(store)
        store.alerts.evaluate(store.alertInput)
        syncServer.startIfPossible()
        if store.showMenuBarItem {
            let appearance = button.effectiveAppearance
            _ = statusAppearance.changed(to: appearance.name)
            let codexUnread = store.enabled.contains(.codex) && store.announcements.hasUnread
            let rings = StatusIndicator.rings(store.activeMeters, codexUnread: codexUnread)
            let renderKey = RenderedStatusKey(rings: rings, showPercentage: !store.iconOnly, appearance: appearance.name)
            if lastRenderedStatus != renderKey || button.image == nil {
                button.image = rings.isEmpty
                    ? StatusIndicator.placeholder(appearance: appearance)
                    : StatusIndicator.strip(rings, showPercentage: !store.iconOnly, appearance: appearance)
                lastRenderedStatus = renderKey
            }
            var lines = store.activeMeters.map { meter -> String in
                if meter.showsAggregate { return DockHoverSummary(meter).lines.map(\.text).joined(separator: " · ") }
                let state = StripState(meter)
                return state.accessibilityText + (state.fiveHourPace.map { " · 5-hour pace \($0.text.lowercased())" } ?? "")
            }
            if lines.isEmpty { lines = ["AI Meter · no providers selected"] }
            if store.enabled.contains(.codex) {
                let codex = store.meter(.codex)
                lines.append("Codex usage limit resets: " + codex.resetAvailabilityText)
                for account in store.codexAccounts.others(than: codex.report, now: store.now) {
                    let left = account.remaining(now: store.now).map { "\(percentage($0)) left" } ?? "usage unknown"
                    let email = store.hideAccountEmails ? AccountPrivacy.mask(account.email) : account.email
                    lines.append("Codex \(email) · \(left) (as of \(ageText(account.updatedAt, now: store.now)))")
                }
            }
            if let release = store.updater.availableRelease { lines.append("Update available: " + release.version.text) }
            if codexUnread { lines.append("Unread Codex reset announcement") }
            let toolTip = lines.joined(separator: "\n")
            if lastStatusToolTip != toolTip {
                button.toolTip = toolTip
                button.setAccessibilityLabel(toolTip)
                lastStatusToolTip = toolTip
            }
        }
        panel.schedulePosition()
        dockPanel.schedulePosition()
        if pendingPanelOpen { attemptPanelOpen() }
    }
}

#if !METER_TESTS
@main
struct AIMeterApp {
    static func main() {
        if CommandLine.arguments.contains("--render-panel") {
            // Panel PNGs from saved data only, for visual checks; see PanelRender.
            PanelRender.run(arguments: CommandLine.arguments)
        } else if CommandLine.arguments.contains("--recover-activity-days") {
            let argument = CommandLine.arguments.first { $0.hasPrefix("--maximum-mib=") }
            let mib = argument.flatMap { Int64($0.dropFirst("--maximum-mib=".count)) } ?? 32
            guard (1...1_048_576).contains(mib) else { print("Invalid recovery byte budget"); exit(1) }
            Task {
                for source in [LocalLogScanner.Source.claude, .codex] {
                    print("Reconstructing owned \(source.rawValue) prefixes; budget \(mib) MiB")
                    let result = await Task.detached {
                        let scanner = LocalLogScanner(source: source)
                        scanner.recoveryProgress = { bytes in print("\(source.rawValue): inspected \(bytes / 1_024 / 1_024) MiB") }
                        return scanner.recoverDays(maximumBytes: mib * 1_024 * 1_024)
                    }.value
                    print("\(source.rawValue): read \(result.bytesRead) bytes; \(result.ledger.dayBuckets.count) recorded/reconstructed buckets")
                    for issue in result.issues { print(issue) }
                }
                exit(0)
            }
            RunLoop.main.run()
        } else if CommandLine.arguments.contains("--activity") {
            // Token totals and top models per source, read the same way the panel does.
            Task {
                let now = Date()
                let month = dayKey(now.addingTimeInterval(-29 * 86_400))
                func show(_ name: String, _ ledger: ActivityLedger) {
                    let dated = ledger.dated()
                    let daily = dated.dailyTotals
                    print("Gregorian · \(ActivityDayContext.current.timeZone) · \(name) · today \(tokenAmount(daily[dayKey(now)] ?? 0)) · 30 days \(tokenAmount(daily.filter { $0.key >= month }.values.reduce(0, +))) · \(daily.count) active days")
                    print("   All retained observations: \(tokenAmount(ledger.observedTotal)); dated totals are observed only. Unresolved: \(ledger.hasUnresolvedDays); possible overlap: \(ledger.hasPotentialOverlap)")
                    for (model, counts) in dated.models(since: month).prefix(4) {
                        print("   \(modelDisplayName(model)) · \(tokenAmount(counts.total))\(counts.cents > 0 ? " · " + CursorUsage.dollars(counts.cents) : "")")
                    }
                }
                for source in [LocalLogScanner.Source.claude, .codex, .antigravity] {
                    let start = Date()
                    let ledger = await Task.detached { LocalLogScanner(source: source).scan() }.value
                    let label = source == .claude ? "Claude" : source == .codex ? "Codex" : "Antigravity"
                    show("\(label) logs (\(String(format: "%.1f", Date().timeIntervalSince(start))) s)", ledger)
                }
                do {
                    let usage = try CodexTokenUsage.parse(try await CodexClient().readTokenUsage()).usage
                    print("OK · Codex account history · \(usage.daily.count) days · lifetime \(usage.lifetimeTokens.map(tokenAmount) ?? "—")")
                } catch { print("ERROR · Codex account history · \((error as? LocalizedError)?.errorDescription ?? "\(error)")") }
                do { show("Cursor events", try await CursorClient().readActivity(since: now.addingTimeInterval(-7 * 86_400))) }
                catch { print("ERROR · Cursor events · \((error as? LocalizedError)?.errorDescription ?? "\(error)")") }
                exit(0)
            }
            RunLoop.main.run()
        } else if CommandLine.arguments.contains("--renew-claude") {
            Task { @MainActor in
                do {
                    _ = try await ClaudeRenewal.open(.defaultLogin)
                    print("PENDING · Finish Claude Code sign-in in Terminal and the browser.")
                    exit(0)
                } catch {
                    print("ERROR · \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
                    exit(1)
                }
            }
            RunLoop.main.run()
        } else if CommandLine.arguments.contains("--probe") {
            // Response structure only (strings redacted), for adapting to service changes.
            Task {
                do { print("claude usage: " + redactedShape(try await ClaudeClient().rawUsage())) }
                catch { print("ERROR · Claude · \((error as? LocalizedError)?.errorDescription ?? "\(error)")") }
                do { print(try await CursorClient().probe()) } catch { print("ERROR · \((error as? LocalizedError)?.errorDescription ?? "\(error)")") }
                do {
                    let data = try await CodexClient().readTokenUsage()
                    print("codex account/usage/read: \(redactedShape(data))")
                } catch { print("ERROR · Codex usage · \((error as? LocalizedError)?.errorDescription ?? "\(error)")") }
                exit(0)
            }
            RunLoop.main.run()
        } else if let flag = CommandLine.arguments.firstIndex(of: "--check") {
            // `--check [provider …]` reads the named providers, or the selected ones by default.
            let named = CommandLine.arguments[(flag + 1)...].compactMap(Provider.init(rawValue:))
            Task { @MainActor in
                let providers = named.isEmpty ? Provider.allCases.filter(MeterStore().enabled.contains) : named
                var failed = false
                for provider in providers {
                    do {
                        let report = try await provider.read()
                        guard let entry = report.preferredEntry else {
                            print("ERROR · \(provider.name) · No usage window is available.")
                            failed = true
                            continue
                        }
                        let account = [report.account, report.plan].compactMap { $0 }.joined(separator: ", ")
                        print("OK · \(provider.name)\(account.isEmpty ? "" : " (\(account))") · \(entry.bucketName) · \(entry.window.label) · \(percentage(entry.window.usedPercent)) used · reset \(resetDate(entry.window.resetsAt) ?? "unavailable")")
                        if CommandLine.arguments.contains("--verbose") {
                            for other in report.entries {
                                print("   \(other.bucketName) · \(other.window.label) · \(percentage(other.window.usedPercent)) used · reset \(resetDate(other.window.resetsAt) ?? "unavailable")")
                            }
                        }
                    } catch {
                        failed = true
                        print("ERROR · \(provider.name) · \((error as? LocalizedError)?.errorDescription ?? "Could not read usage. Try again shortly.")")
                    }
                }
                exit(failed ? 1 : 0)
            }
            RunLoop.main.run()
        } else {
            MainActor.assumeIsolated {
                let app = NSApplication.shared
                let delegate = MeterDelegate()
                app.delegate = delegate
                withExtendedLifetime(delegate) { app.run() }
            }
        }
    }
}
#endif

#if !METER_TESTS
extension MeterDelegate: UNUserNotificationCenterDelegate {
    /// Show banners even while AI Meter is the active app.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Clicking an alert opens the panel.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in self.openPanelFromNotification() }
        completionHandler()
    }
}
#endif
