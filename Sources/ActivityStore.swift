import Combine
import Foundation

/// Token history for the activity calendar, model spread and totals.
/// Sources: Claude Code, Codex, and Antigravity local logs, Codex account history per login,
/// and Cursor dashboard usage events. Refreshes are incremental and rate-limited.
@MainActor
final class ActivityStore: ObservableObject {
    static let activityProviders: [Provider] = [.codex, .claude, .cursor, .antigravity]
    /// Negative ranges are trailing hours; positive ranges are days; 0 is All time.
    static let ranges = [-6, -24, 7, 30, 90, 0]

    struct Span: Equatable {
        let days: Int
        let start: DayKey
        let label: String
    }

    static func rangeTitle(_ range: Int) -> String { range == 0 ? "All time" : range < 0 ? "\(-range)H" : "\(range)D" }

    /// The days a range covers, ending today. All time starts at the first day with data (today
    /// when there is none), matching the Windows panel.
    static func span(range: Int, daily: [DayKey: Int64], now: Date, calendar: Calendar = ActivityDayContext.current.calendar) -> Span {
        if range < 0 {
            let start = calendar.startOfDay(for: now.addingTimeInterval(Double(range) * 3600)),
                end = calendar.startOfDay(for: now)
            let days = (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1
            return Span(days: max(1, days), start: dayKey(start, calendar: calendar), label: "\(-range) hours")
        }
        if range != 0 {
            let days = range > 0 ? range : 30
            return Span(days: days, start: dayKey(daysAgo(days - 1, from: now, calendar: calendar), calendar: calendar), label: "\(days) days")
        }
        let today = dayKey(now, calendar: calendar)
        let first = daily.filter { $0.value > 0 && $0.key <= today && $0.key.count == 10 }.keys.min() ?? today
        let parts = first.split(separator: "-").compactMap { Int($0) }
        let firstDate = parts.count == 3 ? calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) : nil
        let days = firstDate.map { (calendar.dateComponents([.day], from: $0, to: calendar.startOfDay(for: now)).day ?? 0) + 1 } ?? 1
        return Span(days: max(1, days), start: first, label: "All time")
    }

    @Published private(set) var local: [Provider: ActivityLedger] = [:]
    @Published private(set) var authoritativeDayHistory: Set<Provider> = []
    @Published private(set) var cursor = ActivityLedger()
    @Published private(set) var cursorActivityAccounts = CursorActivityAccounts()
    @Published private(set) var cursorUnownedActivity = ActivityLedger()
    var cursorActivityOwner: String? { cursorActivityAccounts.lastSelectedSubject }
    var cursorActivityOwnerStatus: String { cursorActivityOwner == nil ? "unowned" : "last-verified-account" }

    @Published private(set) var loading: Set<Provider> = []
    @Published private(set) var errors: [Provider: String] = [:]
    @Published private(set) var localCoverage: [Provider: String] = [:]
    @Published private(set) var localCoverageEvidence: [Provider: ActivityCoverage] = [:]
    @Published private(set) var lastSuccessfulRead: [Provider: Date] = [:]
    /// Local receipt time keeps the shared display clock current after activity reads.
    var onSuccessfulRead: ((Date) -> Void)?
    /// A successful provider read can still fail to persist on this Mac.
    @Published private(set) var cursorPersistenceWarning: String?
    @Published private(set) var cursorHistoryLoading = true
    private var cursorPersistenceBlocked = false
    private var cursorLegacyStamp: Date?
    private var cursorLegacySize: Int?
    private var cursorMigration: (url: URL, bytes: Data)?
    /// Account history has independent freshness and errors from the local Codex scan.
    @Published private(set) var codexHistoryLoading = false
    @Published private(set) var codexHistoryError: String?
    /// nil shows every provider together.
    @Published var scope: Provider? {
        didSet { preferences.set(scope?.rawValue ?? "all", forKey: "activityScope") }
    }
    /// Providers toggled out of combined Activity views without disabling their quota columns.
    @Published var excludedProviders: Set<Provider> = [] {
        didSet {
            revision += 1
            let raw = excludedProviders.map(\.rawValue).sorted()
            preferences.set(raw, forKey: "activityExcludedProviders")
        }
    }
    @Published var rangeDays: Int {
        didSet { preferences.set(rangeDays, forKey: "activityRange") }
    }
    /// A Codex account email for its own history, or nil for all accounts.
    @Published var codexAccount: String?
    /// Other devices' local-log activity, from sync.
    @Published var peers: [PeerDevice] = []
    /// Configured sources that cannot currently contribute to combined-device completeness.
    @Published var peerHistoryLoading = false
    @Published var syncProblems: [String] = []
    /// Stable device identity survives temporary peer loss; unknown selections never become local.
    @Published var deviceScope: String {
        didSet { preferences.set(deviceScope, forKey: "activityDeviceScope") }
    }

    /// Compatibility for older callers. New selectors bind to deviceScope.
    var allDevices: Bool {
        get { deviceScope == "all" }
        set { deviceScope = newValue ? "all" : "local" }
    }

    var isDeviceScoped: Bool { !allDevices }
    var includesLocalDevice: Bool { allDevices || deviceScope == "local" }
    private var usesCodexAccountHistory: Bool { !isDeviceScoped && codexAccount != nil }

    /// A repeated discovery address must not count one device twice. Prefer its newest snapshot.
    var availablePeers: [PeerDevice] {
        var byID: [String: PeerDevice] = [:]
        for peer in peers {
            if let saved = byID[peer.id], saved.generatedAt > peer.generatedAt ||
                (saved.generatedAt == peer.generatedAt && saved.fetchedAt >= peer.fetchedAt) { continue }
            byID[peer.id] = peer
        }
        return byID.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    var selectedPeers: [PeerDevice] {
        availablePeers.filter { allDevices || deviceScope == "peer:\($0.id)" }
    }

    var deviceScopeLabel: String {
        if allDevices { return "All devices" }
        if includesLocalDevice { return "This Mac" }
        return selectedPeers.first?.name ?? "Unavailable device"
    }

    /// Devices are added together. Nothing in a snapshot can show that two of them read the same logs.
    var deviceOverlapNotice: String? {
        allDevices && !availablePeers.isEmpty ? "usage in logs that devices share is counted once per device" : nil
    }

    let usageSourceImports: UsageSourceImports
    let accounts: AccountCache
    private let preferences: UserDefaults
    private let cacheDirectory: URL?
    private let scanLocal: @Sendable (LocalLogScanner.Source) -> LocalLogScanner.ScanResult
    private let readCodexUsage: () async throws -> Data
    /// Account history from the other Codex sign-in folders; a folder that fails is left out.
    private let readExtraCodexUsage: () async -> [Data]
    private let readCursor: ((Date) async throws -> ActivityLedger)?
    private let cursorOwnedWriter = CursorOwnedCacheWriter()
    private let readCursorAccount: ([String: CursorActivityAccount], Date) async throws -> CursorActivityRead
    private let clock: () -> Date
    private var lastAttempt: [Provider: Date] = [:]
    private var cursorFetchedThrough: Date?
    private var cursorCoveredSince: Date?
    /// Publication authority belongs to the source, independent of the selected UI scope.
    var cursorHistoryAvailability: String {
        if cursorHistoryLoading { return "loading" }
        if cursorPersistenceBlocked { return "unavailable" }
        let observed = !cursor.isEmpty || !cursor.projects.isEmpty || cursor.hasPotentialOverlap
        return cursorFetchedThrough != nil || lastSuccessfulRead[.cursor] != nil || observed ? "ready" : "unavailable"
    }
    var cursorHistoryReadAt: Date? { lastSuccessfulRead[.cursor] ?? cursorFetchedThrough }
    private var lastCodexHistory: Date?
    /// Bumped on any change that affects derived views; memoised results are keyed by it.
    private var revision = 0
    /// Read-only generation for view-owned preparation; never imports UI data into this store.
    var preparationRevision: Int { revision }
    private var memo: [String: Any] = [:]
    private struct DailyCoverageMemo {
        let revision: Int
        let axis: ActivityDailyAxis
        let now: Date
        let result: ActivityKnownIndices
    }
    private var subscriptions: Set<AnyCancellable> = []

    /// Returns a cached value for `key` until the data changes; views recompute on every clock tick.
    private func cached<T>(_ key: String, _ make: () -> T) -> T {
        let full = "\(revision)|\(key)"
        if let value = memo[full] as? T { return value }
        if memo.count > 64 { memo.removeAll() }
        let value = make()
        memo[full] = value
        return value
    }

    init(accounts: AccountCache, preferences: UserDefaults = .standard,
         cacheDirectory: URL? = LocalLogScanner.defaultCacheURL,
         scanLocal: (@Sendable (LocalLogScanner.Source) -> LocalLogScanner.ScanResult)? = nil,
         readCodexUsage: (() async throws -> Data)? = nil,
         readExtraCodexUsage: (() async -> [Data])? = nil,
         readCursor: ((Date) async throws -> ActivityLedger)? = nil,
         readCursorAccount: (([String: CursorActivityAccount], Date) async throws -> CursorActivityRead)? = nil,
         clock: @escaping () -> Date = Date.init) {
        self.usageSourceImports = UsageSourceImports(directory: cacheDirectory)
        self.accounts = accounts
        self.preferences = preferences
        self.cacheDirectory = cacheDirectory
        self.scanLocal = scanLocal ?? Self.makeDefaultScanner(cacheDirectory: cacheDirectory)
        self.readCodexUsage = readCodexUsage ?? { try await CodexClient().readTokenUsage() }
        // A supplied main reader (tests, previews) never starts real CLI processes for other folders.
        self.readExtraCodexUsage = readExtraCodexUsage ?? (readCodexUsage != nil ? { [] } : {
            var results: [Data] = []
            for home in CodexHomes.extra() {
                if let data = try? await CodexClient(codexHome: home).readTokenUsage() { results.append(data) }
            }
            return results
        })
        self.readCursor = readCursor
        self.readCursorAccount = readCursorAccount ?? { accounts, now in
            let context = ActivityDayContext.current
            return try await CursorClient().readActivityForPublication(now: now, recordingContext: context) { subject in
                cursorAttributedRefreshStart(account: accounts[subject], now: now, calendar: context.calendar)
            }
        }
        self.clock = clock
        let savedExcluded = preferences.stringArray(forKey: "activityExcludedProviders") ?? []
        excludedProviders = Set(savedExcluded.compactMap(Provider.init(rawValue:)))
        let savedScope = preferences.string(forKey: "activityScope")
        scope = savedScope.flatMap(Provider.init(rawValue:))
        // `integer(forKey:)` reads a missing key as 0, which is All time: only a saved value counts.
        let savedRange = preferences.object(forKey: "activityRange") as? Int
        rangeDays = savedRange.flatMap { Self.ranges.contains($0) ? $0 : nil } ?? 30
        deviceScope = preferences.string(forKey: "activityDeviceScope")
            ?? ((preferences.object(forKey: "activityAllDevices") as? Bool ?? true) ? "all" : "local")
        preferences.set(deviceScope, forKey: "activityDeviceScope")
        loadCursorCache()
        objectWillChange.sink { [weak self] in self?.invalidate() }.store(in: &subscriptions)
        accounts.$accounts.sink { [weak self] _ in self?.invalidate() }.store(in: &subscriptions)
    }

    /// Replaces the loaded ledgers directly, for previews and tests.
    func load(local: [Provider: ActivityLedger], cursor: ActivityLedger, at date: Date = Date(),
              coverage: [Provider: ActivityCoverage] = [:]) {
        self.local = local
        self.authoritativeDayHistory = Set(local.keys)
        self.cursor = cursor
        self.cursorHistoryLoading = false
        self.localCoverageEvidence = coverage
        for provider in local.keys { lastSuccessfulRead[provider] = date }
        lastSuccessfulRead[.cursor] = date
    }

    // MARK: Refresh

    /// Local logs every 5 minutes, Cursor every 15 and Codex account history every 30.
    func refresh(enabled: Set<Provider>, force: Bool = false) {
        let now = clock()
        func due(_ provider: Provider, _ interval: TimeInterval) -> Bool {
            enabled.contains(provider) && !loading.contains(provider)
                && (force || lastAttempt[provider].map { now.timeIntervalSince($0) >= interval } ?? true)
        }
        for provider in [Provider.claude, .codex, .antigravity] where due(provider, 300) {
            begin(provider)
            let source: LocalLogScanner.Source = provider == .claude ? .claude : provider == .codex ? .codex : .antigravity
            let scan = scanLocal
            Task {
                let result = await Task.detached(priority: .utility) { scan(source) }.value
                if result.authoritativeDayHistory {
                    self.authoritativeDayHistory.insert(provider)
                    self.local[provider] = result.ledger
                } else {
                    self.authoritativeDayHistory.remove(provider)
                    if provider == .codex && result.ledger.tokenAccountingBasis == "codex-accounting-unknown" {
                        self.local[provider] = result.ledger
                    } else if var retained = self.local[provider] {
                        retained.overlappingLegacyDays.merge(result.ledger.days) { _, new in new }
                        retained.overlappingLegacyProjects.merge(result.ledger.projects) { _, new in new }
                        retained.overlappingLegacyTotals.merge(result.ledger.dailyTotalsOnly) { _, new in new }
                        self.local[provider] = retained
                    } else { self.local[provider] = result.ledger }
                }
                self.localCoverage[provider] = result.coverage
                self.localCoverageEvidence[provider] = result.coverageEvidence
                self.finish(provider, error: nil)
            }
        }
        // Account history is tracked separately from the local Codex scan above.
        if enabled.contains(.codex), force || lastCodexHistory.map({ now.timeIntervalSince($0) >= 1_800 }) ?? true {
            lastCodexHistory = now
            Task { await refreshCodexHistory() }
        }
        if !cursorHistoryLoading && due(.cursor, 900) {
            begin(.cursor)
            Task {
                do {
                    if let readCursor {
                        // Compatibility injection is deliberately unowned. Production uses the typed reader.
                        let since = cursorRefreshStart(fetchedThrough: cursorFetchedThrough, coveredSince: cursorCoveredSince, now: now)
                        let fetched = try await readCursor(ActivityLedger.replacementFetchStart(since: since))
                        try Task.checkCancellation()
                        cursor.replaceDays(since: since, with: fetched)
                        cursorFetchedThrough = now; cursorCoveredSince = min(cursorCoveredSince ?? since, since)
                        saveCursorCache()
                    } else {
                        guard !cursorPersistenceBlocked else { throw ProviderError.invalidResponse("Cursor saved activity") }
                        let read = try await readCursorAccount(cursorActivityAccounts.accounts, now)
                        try Task.checkCancellation(); try read.validatePublication()
                        guard ProviderAccountIdentity(cursorSubject: read.subject) != nil,
                              read.since.timeIntervalSince1970.isFinite, read.through.timeIntervalSince1970.isFinite,
                              read.since <= read.through, read.through <= clock(),
                              read.ledger.hasValidDayEvidence, read.reportedCost.hasValidDayEvidence else { throw CursorClientError.activityIncomplete }
                        var owned = cursorActivityAccounts.accounts[read.subject] ?? CursorActivityAccount(subject: read.subject)
                        owned.ledger.replaceDays(since: read.since, with: read.ledger)
                        owned.reportedCost.replaceDays(since: read.since, with: read.reportedCost)
                        if let cloud = read.cloudLedger, let costs = read.cloudReportedCost {
                            var subset = owned.cloudLedger ?? ActivityLedger()
                            var subsetCosts = owned.cloudReportedCost ?? ActivityLedger()
                            subset.replaceDays(since: read.since, with: cloud)
                            subsetCosts.replaceDays(since: read.since, with: costs)
                            let fullCloud = owned.attributionSince.map { read.since <= $0 } ?? true
                            owned.cloudLedger = subset; owned.cloudReportedCost = subsetCosts
                            owned.attributionSince = min(owned.attributionSince ?? read.since, read.since)
                            // A partial earlier segment stays unknown until a full backfill replaces it.
                            let full = owned.coveredSince.map { read.since <= $0 } ?? true
                            owned.tokenFieldsComplete = full ? read.tokenFieldsComplete : ((owned.tokenFieldsComplete ?? false) && (read.tokenFieldsComplete ?? false))
                            owned.cloudTokenFieldsComplete = fullCloud ? read.cloudTokenFieldsComplete : ((owned.cloudTokenFieldsComplete ?? false) && (read.cloudTokenFieldsComplete ?? false))
                        } else {
                            owned.cloudLedger = nil; owned.cloudReportedCost = nil; owned.attributionSince = nil
                            owned.tokenFieldsComplete = nil; owned.cloudTokenFieldsComplete = nil
                        }
                        owned.fetchedThrough = read.through
                        owned.coveredSince = min(owned.coveredSince ?? read.since, read.since)
                        var candidate = cursorActivityAccounts
                        candidate.accounts[read.subject] = owned
                        candidate.lastSelectedSubject = read.subject
                        guard candidate.valid else { throw CursorClientError.activityIncomplete }
                        cursorActivityAccounts = candidate
                        cursor = owned.ledger; cursorFetchedThrough = owned.fetchedThrough; cursorCoveredSince = owned.coveredSince
                        saveCursorOwnedCache(validate: read.validatePublication)
                    }
                    finish(.cursor, error: nil)
                } catch {
                    finish(.cursor, error: (error as? LocalizedError)?.errorDescription ?? "Could not read Cursor activity.")
                }
            }
        }
    }

    func refreshCodexHistory() async {
        guard !codexHistoryLoading else { return }
        codexHistoryLoading = true
        defer { codexHistoryLoading = false }
        do {
            let (usage, account, accountType) = try CodexTokenUsage.parse(try await readCodexUsage())
            guard let account else { throw ProviderError.invalidResponse("Codex account history") }
            accounts.recordTokenUsage(usage, account: account, accountType: accountType, at: Date())
            codexHistoryError = nil
        } catch {
            // A successful local scan does not refresh or validate saved account totals.
            // Keep the history and its original observation dates when a read fails.
            codexHistoryError = "Could not refresh Codex account history. Saved totals are retained."
        }
        for data in await readExtraCodexUsage() {
            guard let parsed = try? CodexTokenUsage.parse(data), let account = parsed.1,
                  !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            accounts.recordTokenUsage(parsed.0, account: account, accountType: parsed.2, at: Date())
        }
    }

    private func begin(_ provider: Provider) {
        loading.insert(provider)
        lastAttempt[provider] = clock()
    }

    private func finish(_ provider: Provider, error: String?) {
        loading.remove(provider)
        errors[provider] = error
        if error == nil {
            let receivedAt = clock()
            lastSuccessfulRead[provider] = receivedAt
            onSuccessfulRead?(receivedAt)
        }
    }

    // MARK: Views of the data

    /// Local-log detail for Claude, Codex, and Antigravity from exactly the selected devices.
    func retainedDeviceLedger(_ provider: Provider) -> ActivityLedger {
        guard provider == .claude || provider == .codex || provider == .antigravity else { return ActivityLedger() }
        return cached(key("retainedDeviceLedger", [provider])) {
            var ledger = includesLocalDevice ? (local[provider] ?? ActivityLedger()) : ActivityLedger()
            for peer in selectedPeers { if let theirs = peer.ledgers[provider] { ledger.merge(theirs) } }
            return ledger
        }
    }

    func deviceLedger(_ provider: Provider) -> ActivityLedger {
        cached(key("datedDeviceLedger", [provider], ActivityDayContext.current.id)) {
            retainedDeviceLedger(provider).dated()
        }
    }

    struct RetainedDayRow: Identifiable {
        let id: String
        let source: String
        let label: String
        var basis: String
        let models: [String: TokenCounts]
        let projects: [String: Int64]
        let total: Int64
        var totalKnown = true
        var isSummary = false
        var accountingDetails: [String: Int64] = [:]
    }

    struct RetainedDayInput {
        let source: String
        let ledger: ActivityLedger?
        var reported: [String: Int64] = [:]
        var context: String = ""
    }

    /// Captures COW metadata only. Expanding the disclosure prepares rows on a
    /// serial utility worker; collapsed views never traverse retained labels.
    func retainedDayInputs(enabled: Set<Provider>) -> [RetainedDayInput] {
        var inputs: [RetainedDayInput] = []
        for provider in selectedProviders(enabled: enabled) {
            for peer in selectedPeers {
                if let account = peer.accountActivity[provider] {
                    inputs.append(.init(source: "\(peer.name) [\(peer.id)] · \(provider.name) account events", ledger: account.ledger,
                        context: "Account identity and workspace unknown for this event cache. Reported source read: \(account.reportedReadAt.map { $0.formatted(.iso8601) } ?? "unknown"). Snapshot produced: \(peer.generatedAt.formatted(.iso8601)). Account-wide data may overlap another device; never summed across devices."))
                }
            }
            if provider == .cursor {
                if includesLocalDevice {
                    if cursorActivityAccounts.accounts.isEmpty {
                        inputs.append(.init(source: "This Mac · Cursor unowned events", ledger: readCursor == nil ? cursorUnownedActivity : cursor,
                            context: "Account identity unknown. Never assigned to the current Cursor login or used for a subscription ratio."))
                    } else {
                        for account in cursorActivityAccounts.accounts.values {
                            inputs.append(.init(source: "This Mac · Cursor account \(account.subject)", ledger: account.ledger,
                                context: "Opaque event account from the captured session; workspace and historical paying plan unknown. Last verified read: \(account.fetchedThrough.map { $0.formatted(.iso8601) } ?? "unknown"). Separate accounts are never merged."))
                        }
                        if !cursorUnownedActivity.isEmpty || cursorUnownedActivity.hasPotentialOverlap {
                            inputs.append(.init(source: "This Mac · Cursor earlier unowned events", ledger: cursorUnownedActivity,
                                context: "Legacy cache has no proven account owner. May overlap owned histories; excluded from primary totals."))
                        }
                    }
                }
                continue
            }
            if !usesCodexAccountHistory {
                if includesLocalDevice, let ledger = local[provider] { inputs.append(.init(source: "This Mac · \(provider.name)", ledger: ledger)) }
                for peer in selectedPeers {
                    if let ledger = peer.ledgers[provider] { inputs.append(.init(source: "\(peer.name) [\(peer.id)] · \(provider.name)", ledger: ledger)) }
                }
            }
            if provider == .codex && !isDeviceScoped {
                for account in accounts.accounts where codexAccount == nil || account.email.lowercased() == codexAccount?.lowercased() {
                    inputs.append(.init(source: "Codex · \(account.email)", ledger: nil, reported: account.tokenUsage?.daily ?? [:]))
                }
            }
        }
        return inputs
    }

    nonisolated static func prepareRetainedDayRows(_ inputs: [RetainedDayInput]) -> [RetainedDayRow] {
        var rows: [RetainedDayRow] = []
            func append(_ ledger: ActivityLedger, source: String) {
                rows.append(RetainedDayRow(id: "\(source)/all-observed", source: source, label: "All retained labels",
                    basis: "Observed total for this source, including unresolved dates. Other sources and account reports may overlap; this is not reconciled unique usage.", models: [:], projects: [:], total: ledger.observedTotal, totalKnown: !ledger.days.isEmpty || !ledger.dailyTotalsOnly.isEmpty, isSummary: true))
                let unknown = ledger.unresolved
                let unknownTotals = unknown.dailyTotals
                let labels = Set(unknown.days.keys).union(unknown.projects.keys).union(unknown.dailyTotalsOnly.keys)
                for label in labels {
                    rows.append(RetainedDayRow(id: "\(source)/unknown/\(label)", source: source, label: label,
                        basis: "Unresolved calendar and timezone", models: unknown.days[label] ?? [:],
                        projects: unknown.projects[label] ?? [:], total: unknownTotals[label] ?? 0, totalKnown: unknownTotals[label] != nil))
                }
                for bucket in ledger.dayBuckets.values {
                    rows.append(RetainedDayRow(id: "\(source)/\(bucket.id)", source: source, label: bucket.label,
                        basis: "Gregorian · \(bucket.context.timeZone) · \(bucket.context.reconstruction ? "reconstructed from timestamps" : "recorded") · \(bucket.start.formatted(.iso8601)) to \(bucket.end.formatted(.iso8601))",
                        models: bucket.models, projects: bucket.projects, total: bucket.total))
                }
                for bucket in ledger.overlappingDayBuckets.values {
                    rows.append(RetainedDayRow(id: "\(source)/overlap/\(bucket.id)", source: source, label: bucket.label,
                        basis: "Overlapping Gregorian bucket · \(bucket.context.timeZone) · \(bucket.start.formatted(.iso8601)) to \(bucket.end.formatted(.iso8601)) · excluded from totals",
                        models: bucket.models, projects: bucket.projects, total: bucket.total))
                }
                for (kind, days, totals) in [
                    ("Earlier publisher", ledger.priorPublisherDays, ledger.priorPublisherTotals),
                    ("Separate retained source", ledger.overlappingLegacyDays, ledger.overlappingLegacyTotals)
                ] where !days.isEmpty || !totals.isEmpty {
                    let total = Set(days.keys).union(totals.keys).reduce(Int64(0)) { sum, label in
                        sum + max((days[label] ?? [:]).values.reduce(0) { $0 + $1.total }, totals[label] ?? 0)
                    }
                    rows.append(RetainedDayRow(id: "\(source)/\(kind)/all-observed", source: source, label: "\(kind) · all retained labels",
                        basis: "Observed total within this retained source. Dates and overlap with other sources are unresolved; excluded from reconciled totals.", models: [:], projects: [:], total: total, isSummary: true))
                }
                let prior = Set(ledger.priorPublisherDays.keys).union(ledger.priorPublisherProjects.keys).union(ledger.priorPublisherTotals.keys)
                for label in prior {
                    let models = ledger.priorPublisherDays[label] ?? [:]
                    rows.append(RetainedDayRow(id: "\(source)/prior-publisher/\(label)", source: source, label: label,
                        basis: "Earlier publisher · retained by this receiver · unresolved dates and overlap · excluded from totals",
                        models: models, projects: ledger.priorPublisherProjects[label] ?? [:],
                        total: max(models.values.reduce(0) { $0 + $1.total }, ledger.priorPublisherTotals[label] ?? 0), totalKnown: ledger.priorPublisherDays[label] != nil || ledger.priorPublisherTotals[label] != nil))
                }
                let overlap = Set(ledger.overlappingLegacyDays.keys).union(ledger.overlappingLegacyProjects.keys).union(ledger.overlappingLegacyTotals.keys)
                for label in overlap {
                    let models = ledger.overlappingLegacyDays[label] ?? [:]
                    rows.append(RetainedDayRow(id: "\(source)/overlap/\(label)", source: source, label: label,
                        basis: "Separate retained source · overlap unknown · excluded from totals", models: models,
                        projects: ledger.overlappingLegacyProjects[label] ?? [:],
                        total: max(models.values.reduce(0) { $0 + $1.total }, ledger.overlappingLegacyTotals[label] ?? 0), totalKnown: ledger.overlappingLegacyDays[label] != nil || ledger.overlappingLegacyTotals[label] != nil))
                }
            }
        for input in inputs {
            let first = rows.count
            if let ledger = input.ledger {
                append(ledger, source: input.source)
                if ledger.accountingDetailUnavailable == true {
                    rows.append(RetainedDayRow(id: "\(input.source)/accounting-unknown", source: input.source,
                        label: "Codex accounting detail", basis: "Project and time detail is unknown because the retained cache-write allocation is unavailable. Original observations are shown separately and never added to corrected totals or API value.",
                        models: [:], projects: [:], total: 0, totalKnown: false, isSummary: true))
                }
                if let original = ledger.accountingRawEvidence?.first {
                    let rawSource = "\(input.source) · original Codex accounting"
                    let rawStart = rows.count
                    append(original, source: rawSource)
                    for index in rawStart..<rows.count {
                        rows[index].basis = "Original accounting evidence: input may include cache writes. The displayed field sum may double-count writes; excluded from corrected totals and API value. " + rows[index].basis
                    }
                    for (hour, total) in original.hours {
                        var detail = original.hourModels[hour] ?? [:]
                        detail["Original hour total"] = total
                        for (project, count) in original.hourProjects[hour] ?? [:] { detail["Project · " + project] = count }
                        rows.append(RetainedDayRow(id: "\(rawSource)/hour/\(hour)", source: rawSource, label: "UTC hour · \(hour)",
                            basis: "Original derived counts may duplicate cache writes. Corrected time detail is unknown; excluded from charts and API value.", models: [:], projects: [:], total: 0, totalKnown: false, accountingDetails: detail))
                    }
                    for (minute, models) in original.fine {
                        var detail = models
                        for (project, count) in original.fineProjects[minute] ?? [:] { detail["Project · " + project] = count }
                        rows.append(RetainedDayRow(id: "\(rawSource)/fine/\(minute)", source: rawSource, label: "UTC five minutes · \(minute)",
                            basis: "Original derived counts may duplicate cache writes. Corrected time detail is unknown; excluded from charts and API value.", models: [:], projects: [:], total: 0, totalKnown: false, accountingDetails: detail))
                    }
                }
            }
            for (label, total) in input.reported {
                rows.append(RetainedDayRow(id: "account/\(input.source)/\(label)", source: input.source, label: label,
                    basis: "Provider-reported date · boundaries unspecified · may overlap local logs", models: [:], projects: [:], total: total))
            }
            if !input.context.isEmpty { for index in first..<rows.count { rows[index].basis += " " + input.context } }
        }
        return rows.sorted {
            if $0.isSummary != $1.isSummary { return $0.isSummary }
            return ($0.label, $0.source, $0.id) > ($1.label, $1.source, $1.id)
        }
    }

    #if METER_TESTS
    func retainedDayRows(enabled: Set<Provider>) -> [RetainedDayRow] {
        cached(key("retainedDayRows", enabled)) { Self.prepareRetainedDayRows(retainedDayInputs(enabled: enabled)) }
    }
    #endif

    /// Dated timestamp-derived detail. Provider account labels remain separate evidence.
    func ledger(for provider: Provider) -> ActivityLedger {
        switch provider {
        case .claude: return deviceLedger(.claude)
        case .cursor: return isDeviceScoped ? ActivityLedger() : cached(key("datedCursor", [.cursor], ActivityDayContext.current.id)) { cursor.dated() }
        case .antigravity: return deviceLedger(.antigravity)
        case .codex: return usesCodexAccountHistory ? ActivityLedger() : deviceLedger(.codex)
        }
    }

    func chartEnabled(_ enabled: Set<Provider>) -> Set<Provider> {
        excludedProviders.isEmpty ? enabled : enabled.subtracting(excludedProviders)
    }

    func setProviderExcluded(_ provider: Provider, _ excluded: Bool) {
        if excluded { excludedProviders.insert(provider) }
        else { excludedProviders.remove(provider) }
    }

    func providers(enabled: Set<Provider>) -> [Provider] {
        Self.activityProviders.filter(enabled.contains)
    }

    /// Whether observations are available to display. Only coverage() can certify idle zeros.
    func hasRead(_ provider: Provider) -> Bool {
        if provider == .cursor { return !isDeviceScoped && (cursorFetchedThrough != nil || !cursor.isEmpty) }
        if provider == .codex, !isDeviceScoped {
            let selected = codexAccount?.lowercased()
            let historyRead = accounts.accounts.contains {
                $0.tokenUsage != nil && (selected == nil || $0.email.lowercased() == selected)
            }
            // Device logs cannot identify which account produced their observations.
            if selected != nil || historyRead { return historyRead }
        }
        return (includesLocalDevice && local[provider] != nil) || selectedPeers.contains { $0.ledgers[provider] != nil }
    }

    /// Freshness belongs to every included source, never an unrelated local scan or account read.
    func lastSelectedRead(_ provider: Provider) -> Date? {
        guard !allDevices || syncProblems.isEmpty else { return nil }
        if provider == .cursor { return isDeviceScoped ? nil : lastSuccessfulRead[provider] }
        var dates: [Date] = []
        if includesLocalDevice {
            guard let date = lastSuccessfulRead[provider] else { return nil }
            dates.append(date)
        }
        for peer in selectedPeers {
            guard peer.ledgers[provider] != nil,
                  let scannedThrough = peer.coverage[provider]?.intervals(bucketMinutes: 1440).map(\.through).max() else { return nil }
            dates.append(min(scannedThrough, min(peer.generatedAt, peer.fetchedAt)))
        }
        return dates.min()
    }

    /// Only the selected, enabled providers participate in charts or their coverage warnings.
    func selectedProviders(enabled: Set<Provider>) -> [Provider] {
        guard let scope else { return providers(enabled: enabled) }
        return providers(enabled: enabled).contains(scope) ? [scope] : []
    }

    #if METER_TESTS
    func appendSnapshotTokensForTests(at now: Date) {
        for provider in [Provider.codex, .claude] {
            local[provider, default: ActivityLedger()].add(day: dayKey(now), model: "mutation", TokenCounts(input: 1))
            local[provider, default: ActivityLedger()].hours[hourKey(now), default: 0] += 1
        }
        cursor.add(day: dayKey(now), model: "mutation", TokenCounts(input: 1))
    }
    func replaceSnapshotEvidenceForTests(local: [Provider: ActivityLedger], cursor: ActivityLedger,
                                        coverage: [Provider: ActivityCoverage], issues: [Provider: String] = [:]) {
        self.local = local
        self.cursor = cursor
        self.cursorHistoryLoading = false
        localCoverageEvidence = coverage
        localCoverage = issues
    }
    #endif

    func sourceCoverage(_ provider: Provider) -> ActivityCoverage {
        if provider == .cursor, let since = cursorCoveredSince, let through = cursorFetchedThrough {
            let interval = ActivityCoverageInterval(since: since, through: through)
            let hourly = ActivityCoverageInterval(since: max(since, through.addingTimeInterval(-90 * 86400)), through: through)
            let fine = ActivityCoverageInterval(since: max(since, through.addingTimeInterval(-48 * 3600)), through: through)
            return ActivityCoverage(status: "complete", daily: interval, hourly: hourly, fine: fine)
        }
        return localCoverageEvidence[provider] ?? ActivityCoverage(reason: localCoverage[provider])
    }

    /// A recent read establishes zeros only inside its explicit source and resolution bounds.
    /// Historical intervals can remain complete while their device is offline.
    func coverage(enabled: Set<Provider>, since: Date, through: Date, bucketMinutes: Int,
                  now: Date) -> ActivityCoverageAssessment {
        let providers = selectedProviders(enabled: enabled)
        guard since <= through, since <= now else { return ActivityCoverageAssessment(knownThrough: nil, problems: ["Invalid activity range"]) }
        var problems = allDevices ? syncProblems : []
        var ends: [Date] = []
        let requested = ActivityCoverageInterval(since: since, through: min(through, now))
        var common = problems.isEmpty ? [requested] : []
        func inspect(_ evidence: ActivityCoverage, label: String, freshness: TimeInterval, error: String? = nil) {
            let intervals = evidence.intervals(bucketMinutes: bucketMinutes)
            guard !intervals.isEmpty else {
                problems.append("\(label): \(error ?? evidence.reason ?? "coverage unknown at this resolution")")
                common = []
                return
            }
            guard intervals.allSatisfy({ $0.through <= now }) else {
                problems.append("\(label): activity report is dated in the future")
                common = []
                return
            }
            common = ActivityCoverageInterval.intersection(common, intervals)
            let lastRead = intervals.map(\.through).max()!
            let availableEnd = min(through, lastRead)
            if !intervals.contains(where: { $0.contains(since: since, through: availableEnd) }) {
                let formatter = ISO8601DateFormatter()
                let latest = intervals.last!
                let verified = "verified scan interval \(formatter.string(from: latest.since)) to \(formatter.string(from: latest.through))"
                problems.append("\(label): \(evidence.reason ?? "selected range includes unverified intervals"); \(verified)")
            }
            if through > lastRead, let error {
                problems.append("\(label): \(error)")
            } else if through > lastRead && now.timeIntervalSince(lastRead) > freshness {
                problems.append("\(label): no recent activity report")
            }
            ends.append(availableEnd)
        }
        for provider in providers {
            let raw = provider == .cursor ? cursor : retainedDeviceLedger(provider)
            let ambiguous: Bool = cached(key("dayAmbiguity", [provider])) {
                raw.hasUnresolvedDays || raw.hasPotentialOverlap || raw.dayBuckets.values.contains { $0.context.timeZone != ActivityDayContext.current.timeZone }
            }
            if bucketMinutes >= 1440 && ambiguous {
                problems.append("\(provider.name): unresolved or other-timezone daily history; use retained evidence or UTC detail")
                common = []
                continue
            }
            if provider == .cursor, isDeviceScoped {
                problems.append("Cursor account activity cannot be attributed to a device")
                common = []
                continue
            }
            if provider == .codex, usesCodexAccountHistory {
                problems.append("Codex: account history has no verified scan interval")
                common = []
                continue
            }
            if includesLocalDevice || provider == .cursor {
                inspect(sourceCoverage(provider), label: provider.name, freshness: provider == .cursor ? 1800 : 600,
                        error: errors[provider])
            }
            if !includesLocalDevice && selectedPeers.isEmpty {
                problems.append("\(provider.name): selected device is unavailable")
                common = []
            }
            if provider == .claude || provider == .codex || provider == .antigravity {
                for peer in selectedPeers {
                    inspect(peer.coverage[provider] ?? ActivityCoverage(), label: "\(peer.name) · \(provider.name)", freshness: 900)
                }
            }
        }
        return ActivityCoverageAssessment(knownThrough: !providers.isEmpty && problems.isEmpty ? ends.min() : nil,
                                          problems: problems, intervals: providers.isEmpty ? [] : common)
    }

    /// Guidance needs continuous verified history, not merely a recent peer contact.
    /// Normal polling lag is allowed by coverage's source-specific freshness bounds.
    func hasCompleteHistory(enabled: Set<Provider>, since: Date, now: Date) -> Bool {
        let assessment = coverage(enabled: enabled, since: since, through: now, bucketMinutes: 1440, now: now)
        guard let through = assessment.knownThrough, through >= since else { return false }
        return assessment.contains(since: since, through: through)
    }

    func knownDailyIndices(enabled: Set<Provider>, axis: ActivityDailyAxis, now: Date) -> ActivityKnownIndices {
        guard axis.count > 0, axis.hasUnambiguousKeys else { return ActivityKnownIndices() }
        let memoKey = key("knownDailyIndices", enabled)
        if let saved = memo[memoKey] as? DailyCoverageMemo,
           saved.revision == revision, saved.axis == axis, saved.now == now { return saved.result }
        let today = axis.date(at: axis.count - 1)
        let history = coverage(enabled: enabled, since: axis.start, through: now, bucketMinutes: 1440, now: now)
        let current = coverage(enabled: enabled, since: today, through: now, bucketMinutes: 1440, now: now)
        let result = ActivityKnownIndices(axis: axis, history: history, current: current)
        // Reuse only the same source generation, full axis/calendar and exact clock
        // instant. A new tick still reassesses freshness and today's partial interval.
        if memo.count > 64 { memo.removeAll() }
        memo[memoKey] = DailyCoverageMemo(revision: revision, axis: axis, now: now, result: result)
        return result
    }

    func knownDays(enabled: Set<Provider>, now: Date, days: Int) -> Set<DayKey> {
        guard days > 0 else { return [] }
        let calendar = ActivityDayContext.current.calendar
        let axis = ActivityDailyAxis(now: now, days: days, calendar: calendar)
        guard axis.hasUnambiguousKeys else {
            let today = calendar.startOfDay(for: now)
            let since = calendar.startOfDay(for: daysAgo(days - 1, from: now, calendar: calendar))
            let history = coverage(enabled: enabled, since: since, through: now, bucketMinutes: 1440, now: now)
            let current = coverage(enabled: enabled, since: today, through: now, bucketMinutes: 1440, now: now)
            return Set((0..<days).compactMap { back in
                let start = calendar.startOfDay(for: daysAgo(back, from: now, calendar: calendar))
                let end = calendar.date(byAdding: .day, value: 1, to: start)!
                if back == 0 {
                    guard let through = current.knownThrough, through >= start,
                          current.contains(since: start, through: through) else { return nil }
                } else if !history.contains(since: start, through: end) { return nil }
                return dayKey(start, calendar: calendar)
            })
        }
        let known = knownDailyIndices(enabled: enabled, axis: axis, now: now)
        var keys = Set<DayKey>()
        keys.reserveCapacity(known.count)
        for range in known.ranges {
            for index in range {
                keys.insert(axis.key(at: index))
            }
        }
        return keys
    }

    /// Tokens per day for the scope: each provider's own daily totals, summed.
    private func invalidate() {
        revision &+= 1
        memo.removeAll()
    }

    private func key(_ name: String, _ enabled: Set<Provider>, _ extra: String = "") -> String {
        "\(ActivityDayContext.current.id)|\(name)|\(enabled.map(\.rawValue).sorted().joined(separator: ","))|\(scope?.rawValue ?? "all")|\(codexAccount ?? "")|\(deviceScope)|\(extra)"
    }

    func daily(enabled: Set<Provider>) -> [DayKey: Int64] {
        cached(key("daily", enabled)) { computeDaily(enabled: enabled) }
    }

    /// Clock updates within the same civil day cannot change the observed streak.
    /// The store revision and source selection invalidate it when usage changes.
    func observedStreak(enabled: Set<Provider>, now: Date) -> Int {
        let context = ActivityDayContext.current
        return cached(key("observedStreak", enabled, dayKey(now, calendar: context.calendar))) {
            var ledger = ActivityLedger()
            ledger.dailyTotalsOnly = daily(enabled: enabled)
            return ledger.currentStreak(today: now, calendar: context.calendar)
        }
    }

    private func computeDaily(enabled: Set<Provider>) -> [DayKey: Int64] {
        var totals: [DayKey: Int64] = [:]
        for provider in scopeProviders(enabled: enabled) {
            for (day, tokens) in ledger(for: provider).dailyTotals { totals[day, default: 0] += tokens }
        }
        return totals
    }

    /// Daily model, project, category or work-type detail with provider-specific reasons for every remainder.
    func dailyBreakdown(enabled: Set<Provider>, split: ActivitySplit) -> [DayKey: [String: Int64]] {
        cached(key("dailyBreakdown", enabled, split.rawValue)) {
            var result: [DayKey: [String: Int64]] = [:]
            let byProject = split != .models
            let group: (String) -> String = { name in
                switch split {
                case .category: return ProjectCategories.tag(for: name).overview
                case .workType: return ProjectCategories.tag(for: name).workType
                case .models, .projects: return name
                }
            }
            for provider in scopeProviders(enabled: enabled) {
                let source = ledger(for: provider)
                for day in source.dailyTotals.keys {
                    let parts = source.breakdown(day: day, provider: provider, projects: byProject, group: group)
                    for (name, tokens) in parts { result[day, default: [:]][name, default: 0] += tokens }
                }
            }
            return result
        }
    }

    /// Real time detail only: no allocation of daily totals into intraday buckets.
    /// Missing named dimensions remain provider-specific remainders, never inferred names.
    func timedBreakdown(enabled: Set<Provider>, since: Date, bucketMinutes: Int,
                        split: ActivitySplit, fineDetail: Bool = false) -> [Date: [String: Int64]] {
        guard bucketMinutes > 0, bucketMinutes < 1440 else { return [:] }
        let seconds = Double(bucketMinutes * 60)
        let sourceFine = bucketMinutes < 60 || fineDetail
        let sourceSeconds = sourceFine ? 300.0 : 3600.0
        let first = fineDetail ? ceil(since.timeIntervalSince1970 / sourceSeconds) * sourceSeconds
            : floor(since.timeIntervalSince1970 / seconds) * seconds
        return cached(key("timedBreakdown", enabled, "\(first)|\(bucketMinutes)|\(split.rawValue)|\(fineDetail)")) {
            var result: [Date: [String: Int64]] = [:]
            for provider in scopeProviders(enabled: enabled) {
                if provider == .codex && usesCodexAccountHistory { continue }
                if provider == .cursor && isDeviceScoped { continue }
                let source = provider == .cursor ? ledger(for: provider) : deviceLedger(provider)
                let totals = sourceFine ? source.fine.mapValues { $0.values.reduce(0, +) } : source.hours
                let names = split == .models
                    ? (sourceFine ? source.fine : source.hourModels)
                    : (sourceFine ? source.fineProjects : source.hourProjects)
                for (bucket, total) in totals {
                    let date = sourceFine ? fineDate(bucket) : hourDate(bucket)
                    guard let date, date.timeIntervalSince1970 >= first else { continue }
                    let slot = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / seconds) * seconds)
                    let detail = Self.timedParts(names[bucket] ?? [:], total: total, provider: provider, split: split)
                    for (name, tokens) in detail { result[slot, default: [:]][name, default: 0] += tokens }
                }
            }
            return result
        }
    }

    private static func timedParts(_ names: [String: Int64], total: Int64,
                                   provider: Provider, split: ActivitySplit) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for (name, tokens) in names {
            let label: String
            switch split {
            case .models: label = modelDisplayName(name)
            case .projects: label = name
            case .category: label = ProjectCategories.tag(for: name).overview
            case .workType: label = ProjectCategories.tag(for: name).workType
            }
            result[label, default: 0] += tokens
        }
        let remainder = max(0, total - names.values.reduce(0, +))
        if remainder > 0 {
            let reason: ActivityRemainder.Reason = split == .models ? .modelNotRecorded
                : provider == .cursor ? .projectUnavailable : .projectNotRecorded
            result[ActivityRemainder(provider: provider, reason: reason).key] = remainder
        }
        return result
    }

    /// Local Codex logs have no verified account attribution.
    func models(enabled: Set<Provider>, since start: DayKey) -> [(model: String, counts: TokenCounts)] {
        cached(key("models", enabled, start)) { computeModels(enabled: enabled, since: start) }
    }

    private func computeModels(enabled: Set<Provider>, since start: DayKey) -> [(model: String, counts: TokenCounts)] {
        var merged = ActivityLedger()
        for provider in scopeProviders(enabled: enabled) {
            if provider == .codex && usesCodexAccountHistory { continue }
            merged.merge(provider == .codex ? deviceLedger(.codex) : ledger(for: provider))
        }
        return merged.models(since: start)
    }

    /// Everything known about one day in the current scope, for the calendar's hover card.
    func detail(for day: DayKey, enabled: Set<Provider>) -> DayDetail {
        var detail = DayDetail(day: day)
        var models: [String: Int64] = [:]
        for provider in scopeProviders(enabled: enabled) {
            let ledger = ledger(for: provider)
            let total = ledger.dailyTotals[day] ?? 0
            if total > 0 { detail.providers.append((provider, total)) }
            detail.total += total
            let source = provider == .codex ? (usesCodexAccountHistory ? ActivityLedger() : deviceLedger(.codex)) : ledger
            for (model, counts) in source.days[day] ?? [:] {
                models[model, default: 0] += counts.total
                detail.requests += counts.requests
                detail.cents += counts.cents
            }
            // Keep device labels aligned with the selected local-log sources.
            if provider == .claude || provider == .antigravity || (provider == .codex && !usesCodexAccountHistory) {
                let mineDays: [DayKey: Int64] = cached(key("localDated", [provider])) { local[provider]?.dated().dailyTotals ?? [:] }
                let mine = includesLocalDevice ? (mineDays[day] ?? 0) : 0
                if mine > 0 { detail.devices["This Mac", default: 0] += mine }
                for peer in selectedPeers {
                    let theirDays: [DayKey: Int64] = cached(key("peerDated", [provider], peer.id)) { peer.ledgers[provider]?.dated().dailyTotals ?? [:] }
                    let theirs = theirDays[day] ?? 0
                    if theirs > 0 { detail.devices[peer.name, default: 0] += theirs }
                }
            }
        }
        detail.models = models.sorted { $0.value > $1.value }.prefix(4).map { ($0.key, $0.value) }
        return detail
    }

    /// Tokens per hour by provider since `start`, for the burn chart (peers included when on).
    func hourly(enabled: Set<Provider>, since start: HourKey) -> [HourKey: [Provider: Int64]] {
        cached(key("hourly", enabled, start)) { computeHourly(enabled: enabled, since: start) }
    }

    private func computeHourly(enabled: Set<Provider>, since start: HourKey) -> [HourKey: [Provider: Int64]] {
        var result: [HourKey: [Provider: Int64]] = [:]
        for provider in scopeProviders(enabled: enabled) {
            if provider == .codex && usesCodexAccountHistory { continue }
            let ledger: ActivityLedger = provider == .cursor ? ledger(for: .cursor) : deviceLedger(provider)
            for (hour, tokens) in ledger.hours where hour >= start { result[hour, default: [:]][provider, default: 0] += tokens }
        }
        return result
    }

    /// Published equivalents for the scope's tokens. Historical paying plans are unknown;
    /// reported Cursor charges remain separate and never substitute for missing model prices.
    func value(enabled: Set<Provider>, since start: DayKey, days: Int, capabilities: ModelCapabilities?,
               plans: [Provider: String]) -> PlanValue {
        // Catalog overrides can change independently of activity; price current counts on each read.
        var result = PlanValue()
        var unpriced = Set<String>()
        for provider in scopeProviders(enabled: enabled) {
            if provider == .codex && usesCodexAccountHistory { continue }
            if provider == .cursor && isDeviceScoped { continue }
            let ledger: ActivityLedger = provider == .cursor ? ledger(for: .cursor) : deviceLedger(provider)
            for (model, counts) in ledger.models(since: start) {
                let quote = capabilities?.priceQuote(for: model)
                let estimate = quote?.price.estimate(counts) ?? TokenValueEstimate(unpricedTokens: counts.total)
                if estimate.pricedTokens > 0, let quote {
                    if let basis = quote.equivalentBasis { result.equivalentBases.insert(basis) }
                    if let date = quote.verifiedAt { result.pricingVerificationDates.insert(date) }
                    if let context = quote.context { result.pricingContexts.insert(context) }
                }
                if estimate.pricedTokens > 0 || estimate.minimum > 0 {
                    result.byProvider[provider, default: 0] += estimate.minimum
                    result.byProviderMax[provider, default: 0] += estimate.maximum
                }
                result.pricedTokens += estimate.pricedTokens
                result.rangeTokens += estimate.rangeTokens
                result.unpricedTokens += estimate.unpricedTokens
                if estimate.unpricedTokens > 0 { unpriced.insert(model) }
            }
            // Token/event ownership does not establish the paying plan for historical periods.
            // Do not divide historical API equivalents by the current subscription price.
        }
        result.unpricedModels = unpriced.sorted()
        return result
    }

    func cursorReportedCost(since start: DayKey) -> (cents: Double?, reported: Int, missing: Int) {
        guard let subject = cursorActivityOwner, let owned = cursorActivityAccounts.accounts[subject] else { return (nil, 0, 0) }
        let rows = owned.reportedCost.dated().models(since: start)
        let reported = rows.first { $0.model == "reported" }?.counts
        let missing = rows.first { $0.model == "missing" }?.counts.requests ?? 0
        return (reported.map { $0.cents }, reported?.requests ?? 0, missing)
    }

    /// Projects by tokens since `start` for the scope (local and peer logs).
    func projects(enabled: Set<Provider>, since start: DayKey) -> [(name: String, tokens: Int64)] {
        cached(key("projects", enabled, start)) {
            var merged = ActivityLedger()
            for provider in scopeProviders(enabled: enabled) where provider == .claude || provider == .codex || provider == .antigravity {
                if provider == .codex && usesCodexAccountHistory { continue }
                merged.merge(deviceLedger(provider))
            }
            return merged.projectTotals(since: start)
        }
    }

    /// One bar segment of the token burn chart.
    struct BurnBar: Identifiable, Equatable {
        var id: String { "\(start.timeIntervalSince1970)/\(series)" }
        let start: Date
        let series: String
        let provider: Provider
        let tokens: Int64
    }

    /// Daily history remains available after the fine/hourly retention window expires.
    private func dailyBurnBars(enabled: Set<Provider>, since: Date, byModel: Bool) -> [BurnBar] {
        var values: [Date: [Provider: [String: Int64]]] = [:]
        for provider in scopeProviders(enabled: enabled) {
            for bucket in ledger(for: provider).dayBuckets.values where bucket.start >= since {
                if byModel {
                    for (model, counts) in bucket.models {
                        values[bucket.start, default: [:]][provider, default: [:]][modelDisplayName(model), default: 0] += counts.total
                    }
                } else { values[bucket.start, default: [:]][provider, default: [:]][provider.name, default: 0] += bucket.total }
            }
        }
        return values.flatMap { date, providers in
            providers.flatMap { provider, models in models.map { BurnBar(start: date, series: $0.key, provider: provider, tokens: $0.value) } }
        }.sorted { ($0.start, $0.series) < ($1.start, $1.series) }
    }

    /// Tokens in `bucketMinutes` buckets since `since`, by provider or by model. Buckets under an
    /// hour come from the 5-minute data (48 h); an hour or more from the hourly totals (by provider).
    func burnBars(enabled: Set<Provider>, since: Date, bucketMinutes: Int, byModel: Bool) -> [BurnBar] {
        cached(key("burn", enabled, "\(Int(since.timeIntervalSince1970) / 300)|\(bucketMinutes)|\(byModel)")) {
            if bucketMinutes >= 1440 { return dailyBurnBars(enabled: enabled, since: since, byModel: byModel) }
            let bucketSeconds = Double(bucketMinutes * 60)
            func floor(_ date: Date) -> Date {
                Date(timeIntervalSince1970: (date.timeIntervalSince1970 / bucketSeconds).rounded(.down) * bucketSeconds)
            }
            let firstBucket = floor(since)
            var totals: [Date: [String: (Provider, Int64)]] = [:]
            for provider in scopeProviders(enabled: enabled) {
                if provider == .codex && usesCodexAccountHistory { continue }
                if provider == .cursor && isDeviceScoped { continue }
                let ledger: ActivityLedger = provider == .cursor ? ledger(for: .cursor) : deviceLedger(provider)
                if bucketMinutes < 60 {
                    for (bucket, models) in ledger.fine {
                        guard let date = fineDate(bucket), date >= firstBucket else { continue }
                        for (model, tokens) in models {
                            let series = byModel ? model : provider.name
                            let slot = floor(date)
                            let current = totals[slot]?[series]?.1 ?? 0
                            totals[slot, default: [:]][series] = (provider, current + tokens)
                        }
                    }
                } else {
                    for (hour, tokens) in ledger.hours {
                        guard let date = hourDate(hour), date >= firstBucket else { continue }
                        let slot = floor(date)
                        let current = totals[slot]?[provider.name]?.1 ?? 0
                        totals[slot, default: [:]][provider.name] = (provider, current + tokens)
                    }
                }
            }
            return totals.flatMap { start, series in
                series.map { BurnBar(start: start, series: $0.key, provider: $0.value.0, tokens: $0.value.1) }
            }.sorted { ($0.start, $0.series) < ($1.start, $1.series) }
        }
    }

    func counts(enabled: Set<Provider>, since start: DayKey) -> TokenCounts {
        var sum = TokenCounts()
        for (_, counts) in models(enabled: enabled, since: start) { sum.add(counts) }
        return sum
    }

    /// Stable color slots: models ranked by tokens over 90 days across every provider, so a
    /// model keeps its color when the scope or range changes.
    func colorSlots(enabled: Set<Provider>, now: Date = Date()) -> [String: Int] {
        cached(key("slots", enabled, dayKey(now))) { computeColorSlots(enabled: enabled, now: now) }
    }

    private func computeColorSlots(enabled: Set<Provider>, now: Date) -> [String: Int] {
        var merged = ActivityLedger()
        for provider in providers(enabled: enabled) {
            merged.merge(provider == .codex ? deviceLedger(.codex) : ledger(for: provider))
        }
        let start = dayKey(daysAgo(89, from: now))
        var slots: [String: Int] = [:]
        for (index, entry) in merged.models(since: start).prefix(7).enumerated() { slots[entry.model] = index }
        return slots
    }

    var codexSummary: CodexTokenUsage? {
        guard !isDeviceScoped else { return nil }
        let selected = accounts.accounts.filter { codexAccount == nil || $0.email.lowercased() == codexAccount?.lowercased() }
        let history = selected.compactMap(\.tokenUsage)
        guard !history.isEmpty else { return nil }
        if selected.count == 1 { return history[0] }
        var total = CodexTokenUsage()
        let lifetimes = history.compactMap(\.lifetimeTokens)
        // An absent history or summary is unknown, never a zero-valued account.
        total.lifetimeTokens = lifetimes.count == selected.count ? lifetimes.reduce(0, +) : nil
        total.longestTurnSeconds = history.compactMap(\.longestTurnSeconds).max()
        return total
    }

    private func scopeProviders(enabled: Set<Provider>) -> [Provider] {
        selectedProviders(enabled: enabled)
    }

    // MARK: Cursor cache


    private struct CursorCache: Codable {
        var ledger: ActivityLedger
        var fetchedThrough: Date?
        var coveredSince: Date?
        var bucketVersion: Int?
        var dayStorageVersion: Int? = 1
        var legacyModified: Date?
        var legacySize: Int?
    }

    /// Accessed exclusively on cursorCacheQueue; never read or mutated on MainActor.
    private final class CursorMigrationState: @unchecked Sendable {
        var published = false
        var retainedLegacy = ActivityLedger()
        var legacyModified: Date?
        var legacySize: Int?
    }
    private let cursorMigrationState = CursorMigrationState()
    private let cursorCacheQueue = DispatchQueue(label: "ai-meter.cursor-cache", qos: .utility)
    private var cursorCacheGeneration = 0
    #if METER_TESTS
    private var cursorCacheCompletedGeneration = 0
    private var cursorCacheWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    var beforePublishingCursorDayCacheForTests: (@Sendable () -> Void)?
    func saveCursorCacheForTests() { saveCursorCache() }
    func waitForCursorHistoryForTests() async { while cursorHistoryLoading { await Task.yield() } }
    func waitForCursorCacheForTests() async {
        guard cursorCacheCompletedGeneration < cursorCacheGeneration else { return }
        await withCheckedContinuation { continuation in
            cursorCacheWaiters.append((cursorCacheGeneration, continuation))
        }
    }
    #endif
    private var cursorCacheURL: URL? { cacheDirectory?.appendingPathComponent("activity-cursor.day-v1.plist") }

    private func loadCursorCache() {
        guard let target = cursorCacheURL, let directory = cacheDirectory else { cursorHistoryLoading = false; return }
        let legacy = directory.appendingPathComponent("activity-cursor.plist"), ownedWriter = cursorOwnedWriter
        cursorCacheQueue.async { [weak self] in
            let selected = FileManager.default.fileExists(atPath: target.path) ? target : legacy
            let exists = FileManager.default.fileExists(atPath: selected.path)
            let size = (try? selected.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            let bytes = size.map { $0 <= 64 * 1_024 * 1_024 } == true ? try? Data(contentsOf: selected) : nil
            var cache = bytes.flatMap { try? ActivityCacheDecoder.decode(CursorCache.self, from: $0) }
            let legacyAttributes = try? legacy.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            if selected != legacy, let current = cache,
               current.legacyModified != legacyAttributes?.contentModificationDate || current.legacySize != legacyAttributes?.fileSize,
               let size = legacyAttributes?.fileSize, size <= 64 * 1_024 * 1_024,
               let olderBytes = try? Data(contentsOf: legacy),
               let older = try? ActivityCacheDecoder.decode(CursorCache.self, from: olderBytes) {
                cache?.ledger.overlappingLegacyDays.merge(older.ledger.days) { _, new in new }
                cache?.ledger.overlappingLegacyProjects.merge(older.ledger.projects) { _, new in new }
                cache?.ledger.overlappingLegacyTotals.merge(older.ledger.dailyTotalsOnly) { _, new in new }
            }
            var migrationIssue: String?
            if selected == legacy, let bytes {
                do {
                    for prior in try ActivityMigrationBackup.priorSources(legacy, excluding: bytes) {
                        let old = try ActivityCacheDecoder.decode(CursorCache.self, from: prior)
                        cache?.ledger.overlappingLegacyDays.merge(old.ledger.days) { _, new in new }
                        cache?.ledger.overlappingLegacyProjects.merge(old.ledger.projects) { _, new in new }
                        cache?.ledger.overlappingLegacyTotals.merge(old.ledger.dailyTotalsOnly) { _, new in new }
                    }
                } catch { migrationIssue = "Cursor migration backups cannot be verified within capacity; original history is preserved." }
            }
            let ownedURL = directory.appendingPathComponent("activity-cursor.accounts-v1.plist")
            var owned: CursorActivityAccounts?
            var ownedFailure: String?
            if FileManager.default.fileExists(atPath: ownedURL.path) {
                do {
                    let bytes = try ActivityMigrationBackup.read(ownedURL)
                    let decoded = try ActivityCacheDecoder.decode(CursorActivityAccounts.self, from: bytes)
                    guard decoded.valid else { throw CocoaError(.fileReadCorruptFile) }
                    owned = decoded
                    ownedWriter.loaded(decoded)
                } catch { ownedFailure = "Cursor account activity cache is unreadable or unsupported; original files are preserved." }
            }
            let ownedHistory = owned, ownedWarning = ownedFailure
            let loaded = cache, migrationWarning = migrationIssue
            Task { @MainActor [weak self] in
                guard let self, self.cursorHistoryLoading else { return }
                defer {
                    self.cursorUnownedActivity = self.cursor
                    if let ownedHistory {
                        self.cursorActivityAccounts = ownedHistory
                        if let subject = ownedHistory.lastSelectedSubject, let selected = ownedHistory.accounts[subject] {
                            self.cursor = selected.ledger
                            self.cursorFetchedThrough = selected.fetchedThrough; self.cursorCoveredSince = selected.coveredSince
                            self.lastSuccessfulRead[.cursor] = selected.fetchedThrough
                        }
                    }
                    if self.readCursor == nil && self.cursorActivityOwner == nil {
                        self.cursor = ActivityLedger()
                        self.cursorFetchedThrough = nil; self.cursorCoveredSince = nil
                        self.lastSuccessfulRead[.cursor] = nil
                    }
                    if let ownedWarning { self.cursorPersistenceBlocked = true; self.cursorPersistenceWarning = ownedWarning }
                    self.cursorHistoryLoading = false
                }
                guard let cache = loaded, selected == legacy || cache.dayStorageVersion == 1 else {
                    if exists { self.cursorPersistenceBlocked = true; self.cursorPersistenceWarning = "Cursor history is unreadable or unsupported; its original cache is preserved." }
                    return
                }
                self.cursor = cache.ledger
                if let migrationWarning {
                    self.cursorPersistenceBlocked = true; self.cursorPersistenceWarning = migrationWarning
                }
                self.cursorLegacyStamp = legacyAttributes?.contentModificationDate
                self.cursorLegacySize = legacyAttributes?.fileSize
                if cache.bucketVersion == 3 {
                    self.cursorFetchedThrough = cache.fetchedThrough
                    self.lastSuccessfulRead[.cursor] = cache.fetchedThrough
                    self.cursorCoveredSince = cache.coveredSince
                }
                if selected == legacy, let bytes { self.cursorMigration = (legacy, bytes) }
            }
        }
    }

    private func saveCursorOwnedCache(validate: @escaping () throws -> Void) {
        guard !cursorPersistenceBlocked, let directory = cacheDirectory else { return }
        cursorCacheGeneration += 1
        let generation = cursorCacheGeneration, history = cursorActivityAccounts, writer = cursorOwnedWriter
        let url = directory.appendingPathComponent("activity-cursor.accounts-v1.plist")
        cursorCacheQueue.async { [weak self] in
            var warning: String?, committed: CursorActivityAccounts?
            do { committed = try writer.commit(history, to: url, validate: validate) }
            catch { warning = (error as? LocalizedError)?.errorDescription ?? CursorOwnedCacheWriter.Failure.storage.errorDescription }
            let result = warning, saved = committed
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let saved {
                    // A callback may arrive after another account/read has advanced in memory.
                    // Only replace rows that still match this submitted generation; never
                    // discard a newer or unsaved local account while adopting external rows.
                    for (subject, row) in saved.accounts {
                        if self.cursorActivityAccounts.accounts[subject] == nil || self.cursorActivityAccounts.accounts[subject] == history.accounts[subject] {
                            self.cursorActivityAccounts.accounts[subject] = row
                        }
                    }
                    if generation == self.cursorCacheGeneration, let subject = self.cursorActivityOwner,
                       let selected = self.cursorActivityAccounts.accounts[subject] {
                        self.cursor = selected.ledger; self.cursorFetchedThrough = selected.fetchedThrough
                        self.cursorCoveredSince = selected.coveredSince; self.lastSuccessfulRead[.cursor] = selected.fetchedThrough
                    }
                }
                if generation == self.cursorCacheGeneration { self.cursorPersistenceWarning = result }
                #if METER_TESTS
                self.cursorCacheCompletedGeneration = max(self.cursorCacheCompletedGeneration, generation)
                let ready = self.cursorCacheWaiters.filter { $0.0 <= self.cursorCacheCompletedGeneration }
                self.cursorCacheWaiters.removeAll { $0.0 <= self.cursorCacheCompletedGeneration }
                ready.forEach { $0.1.resume() }
                #endif
            }
        }
    }

    private func saveCursorCache() {
        guard !cursorPersistenceBlocked, let url = cursorCacheURL else { return }
        cursorCacheGeneration += 1
        let generation = cursorCacheGeneration
        let cache = CursorCache(ledger: cursor, fetchedThrough: cursorFetchedThrough,
                                coveredSince: cursorCoveredSince, bucketVersion: 3,
                                legacyModified: cursorLegacyStamp, legacySize: cursorLegacySize)
        let migration = cursorMigration
        let migrationState = cursorMigrationState
        #if METER_TESTS
        let beforePublishing = beforePublishingCursorDayCacheForTests
        #endif
        let legacyURL = url.deletingLastPathComponent().appendingPathComponent("activity-cursor.plist")
        cursorCacheQueue.async { [weak self] in
            let saved: Bool
            var updated = cache
            if migrationState.published {
                // A queued capture can predate the first successful publication.
                // Carry only receiver-owned legacy evidence, never older fetched counts.
                updated.ledger.overlappingLegacyDays.merge(migrationState.retainedLegacy.days) { _, saved in saved }
                updated.ledger.overlappingLegacyProjects.merge(migrationState.retainedLegacy.projects) { _, saved in saved }
                updated.ledger.overlappingLegacyTotals.merge(migrationState.retainedLegacy.dailyTotalsOnly) { _, saved in saved }
                updated.legacyModified = migrationState.legacyModified
                updated.legacySize = migrationState.legacySize
            }
            do {
                let attributes = try? legacyURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                if migration == nil || migrationState.published, let attributes,
                   attributes.contentModificationDate != updated.legacyModified || attributes.fileSize != updated.legacySize {
                    guard let size = attributes.fileSize, size <= 64 * 1_024 * 1_024 else { throw CocoaError(.fileReadTooLarge) }
                    let older = try ActivityCacheDecoder.decode(CursorCache.self, from: Data(contentsOf: legacyURL))
                    updated.ledger.overlappingLegacyDays.merge(older.ledger.days) { _, new in new }
                    updated.ledger.overlappingLegacyProjects.merge(older.ledger.projects) { _, new in new }
                    updated.ledger.overlappingLegacyTotals.merge(older.ledger.dailyTotalsOnly) { _, new in new }
                    updated.legacyModified = attributes.contentModificationDate
                    updated.legacySize = attributes.fileSize
                }
                var sourceBytes: Data?
                if let migration, !migrationState.published {
                    // Preserve the initially loaded source even when a prior save
                    // failed and an older process has since advanced its cache.
                    try ActivityMigrationBackup.preserve(migration.url, bytes: migration.bytes)
                    let current = try ActivityMigrationBackup.read(migration.url)
                    _ = try ActivityCacheDecoder.decode(CursorCache.self, from: current)
                    try ActivityMigrationBackup.preserve(migration.url, bytes: current)
                    for prior in try ActivityMigrationBackup.priorSources(migration.url, excluding: migration.bytes) {
                        let advanced = try ActivityCacheDecoder.decode(CursorCache.self, from: prior)
                        updated.ledger.overlappingLegacyDays.merge(advanced.ledger.days) { _, new in new }
                        updated.ledger.overlappingLegacyProjects.merge(advanced.ledger.projects) { _, new in new }
                        updated.ledger.overlappingLegacyTotals.merge(advanced.ledger.dailyTotalsOnly) { _, new in new }
                    }
                    let attributes = try migration.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                    updated.legacyModified = attributes.contentModificationDate
                    updated.legacySize = attributes.fileSize
                    sourceBytes = current
                }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
                let data = try encoder.encode(updated)
                guard data.count <= 64 * 1_024 * 1_024 else { throw CocoaError(.fileWriteOutOfSpace) }
                if let migration, let sourceBytes {
                    #if METER_TESTS
                    beforePublishing?()
                    #endif
                    guard try ActivityMigrationBackup.read(migration.url) == sourceBytes else { throw CocoaError(.fileReadUnknown) }
                    try data.write(to: url, options: .withoutOverwriting)
                    guard try ActivityMigrationBackup.read(migration.url) == sourceBytes else {
                        try? FileManager.default.removeItem(at: url)
                        throw CocoaError(.fileReadUnknown)
                    }
                } else { try data.write(to: url, options: .atomic) }
                migrationState.retainedLegacy.days = updated.ledger.overlappingLegacyDays
                migrationState.retainedLegacy.projects = updated.ledger.overlappingLegacyProjects
                migrationState.retainedLegacy.dailyTotalsOnly = updated.ledger.overlappingLegacyTotals
                migrationState.legacyModified = updated.legacyModified
                migrationState.legacySize = updated.legacySize
                migrationState.published = true
                saved = true
            } catch { saved = false }
            let published = updated
            Task { @MainActor [weak self] in self?.finishCursorCacheSave(generation, saved: saved, cache: published) }
        }
    }

    private func finishCursorCacheSave(_ generation: Int, saved: Bool, cache: CursorCache) {
        // An older result must not clear or replace the newest save's warning.
        if saved { cursorMigration = nil }
        if generation == cursorCacheGeneration {
            if saved {
                cursorLegacyStamp = cache.legacyModified
                cursorLegacySize = cache.legacySize
                cursor.overlappingLegacyDays = cache.ledger.overlappingLegacyDays
                cursor.overlappingLegacyProjects = cache.ledger.overlappingLegacyProjects
                cursor.overlappingLegacyTotals = cache.ledger.overlappingLegacyTotals
            }
            let warning = saved ? nil : "Cursor activity was read, but could not be saved on this Mac (64 MiB cap, source change, or storage failure). A later refresh will retry. Quitting now may lose unsaved history."
            if cursorPersistenceWarning != warning { cursorPersistenceWarning = warning }
        }
        #if METER_TESTS
        cursorCacheCompletedGeneration = max(cursorCacheCompletedGeneration, generation)
        let ready = cursorCacheWaiters.filter { $0.0 <= cursorCacheCompletedGeneration }
        cursorCacheWaiters.removeAll { $0.0 <= cursorCacheCompletedGeneration }
        for (_, continuation) in ready { continuation.resume() }
        #endif
    }

    private final class AutoRecoveryState: @unchecked Sendable {
        private let lock = NSLock()
        private var attempted = Set<LocalLogScanner.Source>()
        func claim(_ source: LocalLogScanner.Source) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return attempted.insert(source).inserted
        }
    }

    private static func makeDefaultScanner(cacheDirectory: URL?) -> @Sendable (LocalLogScanner.Source) -> LocalLogScanner.ScanResult {
        let state = AutoRecoveryState()
        return { source in
            let scanner = LocalLogScanner(source: source, cacheURL: cacheDirectory)
            let initial = scanner.scanResult()
            if source != .antigravity, initial.ledger.hasUnresolvedDays, state.claim(source) {
                let recovered = scanner.recoverDays(maximumBytes: 64 * 1_024 * 1_024)
                if !recovered.ledger.isEmpty || recovered.authoritativeDayHistory {
                    return recovered
                }
            }
            return initial
        }
    }

    struct SourceVerificationSummary: Identifiable {
        let id: String
        let label: String
        let provider: Provider
        let verified: Bool
        let issue: String?
    }

    func sourceVerificationSummaries(enabled: Set<Provider>, since: Date, through: Date,
                                     bucketMinutes: Int, now: Date) -> [SourceVerificationSummary] {
        var summaries: [SourceVerificationSummary] = []
        let requested = ActivityCoverageInterval(since: since, through: min(through, now))
        func checkEvidence(_ evidence: ActivityCoverage, error: String?) -> (Bool, String?) {
            let intervals = evidence.intervals(bucketMinutes: bucketMinutes)
            guard !intervals.isEmpty else { return (false, error ?? evidence.reason ?? "coverage unknown at this resolution") }
            guard error == nil else { return (false, error) }
            let covered = intervals.contains { $0.contains(since: requested.since, through: requested.through) }
            return (covered && (evidence.reason == nil || evidence.status == "complete"), evidence.reason)
        }
        for provider in selectedProviders(enabled: enabled) {
            if provider == .codex, usesCodexAccountHistory {
                summaries.append(.init(id: "codex-account", label: provider.name, provider: provider, verified: false,
                                       issue: "Account history has no verified scan interval"))
                continue
            }
            if provider == .cursor, isDeviceScoped {
                summaries.append(.init(id: "cursor-device", label: provider.name, provider: provider, verified: false,
                                       issue: "Cursor account activity cannot be attributed to a device"))
                continue
            }
            if includesLocalDevice || provider == .cursor {
                let status = checkEvidence(sourceCoverage(provider), error: errors[provider])
                summaries.append(.init(id: "local-\(provider.rawValue)", label: "This Mac · \(provider.name)",
                                       provider: provider, verified: status.0, issue: status.1))
            }
            if provider == .claude || provider == .codex || provider == .antigravity {
                for peer in selectedPeers {
                    let cov = peer.coverage[provider] ?? ActivityCoverage()
                    let status = checkEvidence(cov, error: nil)
                    summaries.append(.init(id: "peer-\(peer.id)-\(provider.rawValue)",
                                           label: "\(peer.name) · \(provider.name)",
                                           provider: provider, verified: status.0, issue: status.1))
                }
            }
        }
        return summaries
    }
}

/// Old caches lack a coverage marker and need one full backfill before incremental reads.
func cursorRefreshStart(fetchedThrough: Date?, coveredSince: Date?, now: Date,
                        calendar: Calendar = ActivityDayContext.current.calendar) -> Date {
    let required = calendar.startOfDay(for: daysAgo(89, from: now, calendar: calendar))
    guard let coveredSince, coveredSince <= required, let fetchedThrough, fetchedThrough <= now else { return required }
    return daysAgo(1, from: calendar.startOfDay(for: fetchedThrough), calendar: calendar)
}

/// Classification backfills share the existing 90-civil-day fetch boundary. A rolling
/// seconds cutoff can bisect the oldest day, which replaceDays must exclude.
func cursorAttributedRefreshStart(account: CursorActivityAccount?, now: Date,
                                  calendar: Calendar = ActivityDayContext.current.calendar) -> Date {
    guard let account, account.attributionSince != nil else {
        return cursorRefreshStart(fetchedThrough: nil, coveredSince: nil, now: now, calendar: calendar)
    }
    return cursorRefreshStart(fetchedThrough: account.fetchedThrough, coveredSince: account.coveredSince,
                              now: now, calendar: calendar)
}
