import AppKit
import Foundation

/// Display selection only: no preference writes or changes to exact reported allowances.
func resolvedMeterSelection(provider: Provider, report: UsageReport?, selectedID: String?) -> UsageEntry? {
    guard let selectedID, let entries = report?.entries else { return nil }
    if let exact = entries.first(where: { $0.id == selectedID }) { return exact }
    guard provider == .antigravity, selectedID.hasPrefix("antigravity/"),
          !selectedID.hasPrefix("antigravity/model-v2/") else { return nil }
    let family = String(selectedID.dropFirst("antigravity/".count))
    guard !family.isEmpty else { return nil }
    return mostAvailableModelEntry(entries.filter {
        $0.bucketId == Provider.antigravity.rawValue &&
        $0.id == AntigravityUsage.modelID($0.window.label) &&
        AntigravityUsage.modelFamily($0.window.label) == family
    })
}

/// Value-only metadata capture. Collection copies retain Swift COW storage; no live stores,
/// provider readers, credentials, filesystem handles or callbacks cross to the assembly worker.
struct SnapshotMeter {
    let provider: Provider
    let report: UsageReport?
    let updatedAt: Date?
    let error: String?
    let selectedID: String?
    var antigravityProfile: AntigravityAllowanceProfile? = nil
    var planYields: [LimitYieldEstimate] = []

    var entry: UsageEntry? { resolvedMeterSelection(provider: provider, report: report, selectedID: selectedID) ?? report?.preferredEntry }
    func isStale(at now: Date) -> Bool {
        (report?.quotaUnconfirmed == true || report?.awaitsAnnouncedReset == true) || error != nil || (updatedAt.map { now < $0 || now.timeIntervalSince($0) > 600 } ?? true)
    }
    func label(for entry: UsageEntry) -> String {
        if entry.bucketId == report?.entries.first?.bucketId { return entry.window.label }
        if entry.window.periodName != nil || entry.window.label == self.entry?.window.label { return entry.bucketName }
        return "\(entry.bucketName) · \(entry.window.label)"
    }
}

struct SnapshotCapture {
    let now: Date
    let calendar: Calendar
    let meters: [SnapshotMeter]
    let enabled: Set<Provider>
    let claudeAccounts: [CachedAccount]
    let exportableClaudeAccounts: [CachedAccount]
    let codexAccounts: [CachedAccount]
    let cursorAccounts: [RetainedCursorAccount]
    let antigravityAccounts: [RetainedAntigravityAccount]
    let local: [Provider: ActivityLedger?]
    let authoritativeDayHistory: Set<Provider>
    let cursorActivity: ActivityLedger
    let cursorHistoryStatus: String
    let cursorHistoryReadAt: Date?
    let cursorOwnershipStatus: String
    let cursorReadError: String?
    let cursorReportedCost: (cents: Double?, reported: Int, missing: Int)
    let coverage: [Provider: ActivityCoverage]
    let feed: [Promotion]
    let capabilities: ModelCapabilities?
    let burn: BurnEvidence

    @MainActor init(_ store: MeterStore, now: Date, calendar: Calendar = ActivityDayContext.current.calendar) {
        self.now = now
        self.calendar = calendar
        meters = store.meters.map { SnapshotMeter(provider: $0.provider, report: $0.report,
            updatedAt: $0.updatedAt, error: $0.error, selectedID: $0.selectedID,
            antigravityProfile: $0.calibrationState.profile(for: $0.report, at: now), planYields: $0.yieldEstimates(at: now)) }
        enabled = store.enabled
        claudeAccounts = store.claudeAccounts.currentAccounts
        exportableClaudeAccounts = store.claudeAccounts.accountsForPeerExport
        codexAccounts = store.codexAccounts.accounts
        cursorAccounts = store.cursorAccounts.accounts
        antigravityAccounts = store.antigravityAccounts.accounts
        var capturedLocal: [Provider: ActivityLedger?] = [
            .claude: store.activity.local[.claude],
            .codex: store.activity.local[.codex]
        ]
        let antigravityCoverage = store.activity.sourceCoverage(.antigravity)
        if store.activity.local[.antigravity] != nil || antigravityCoverage.status != "unknown" {
            capturedLocal[.antigravity] = store.activity.local[.antigravity]
        }
        local = capturedLocal
        authoritativeDayHistory = store.activity.authoritativeDayHistory
        cursorActivity = store.activity.cursor
        cursorHistoryStatus = store.activity.cursorHistoryAvailability
        cursorHistoryReadAt = store.activity.cursorHistoryReadAt
        cursorOwnershipStatus = store.activity.cursorActivityOwnerStatus
        cursorReadError = store.activity.errors[.cursor]
        cursorReportedCost = store.activity.cursorReportedCost(since: "")
        var evidence: [Provider: ActivityCoverage] = [:]
        for provider in [Provider.claude, .codex] {
            evidence[provider] = store.activity.sourceCoverage(provider)
        }
        if capturedLocal.keys.contains(.antigravity) {
            evidence[.antigravity] = antigravityCoverage
        }
        coverage = evidence
        feed = store.promoFeed.items
        capabilities = store.capabilities
        burn = store.burn.evidenceSnapshot()
    }

    var activeMeters: [SnapshotMeter] { meters.filter { enabled.contains($0.provider) } }
    func meter(_ provider: Provider) -> SnapshotMeter { meters.first { $0.provider == provider }! }
    func runway(for meter: SnapshotMeter, now: Date) -> Runway? {
        guard !meter.isStale(at: now), let window = meter.entry?.window,
              !(window.resetsAt.map { $0 <= now.timeIntervalSince1970 } ?? false) else { return nil }
        return Runway(window: window, now: now)
    }
    func promotions(at now: Date) -> [Promotion] {
        var seen = Set<String>()
        let all = activeMeters.filter { !$0.isStale(at: now) }.flatMap { $0.report?.promotions ?? [] }
            .filter { $0.expires.map { $0 > now } ?? true } + feed.filter { enabled.contains($0.provider) }
        return all.filter { seen.insert($0.id).inserted }.sorted {
            if $0.actionable != $1.actionable { return $0.actionable }
            return ($0.date ?? $0.expires ?? .distantPast) > ($1.date ?? $1.expires ?? .distantPast)
        }
    }
    func routing(at now: Date) -> [String: Any]? {
        guard let capabilities else { return nil }
        var seats: [Provider: [Seat]] = [:]
        var reports: [Provider: UsageReport] = [:]
        for meter in activeMeters {
            if let report = meter.report {
                if let seat = Router.liveSeat(meter.provider, report: report, now: now, stale: meter.isStale(at: now)) {
                    seats[meter.provider, default: []].append(seat)
                }
                if !meter.isStale(at: now) { reports[meter.provider] = report }
            }
        }
        for (provider, accounts) in [(Provider.codex, codexAccounts), (.claude, claudeAccounts)] where enabled.contains(provider) {
            let report = meter(provider).report
            let others = CachedAccount.visibleAccounts(accounts).filter {
                !$0.matches(report) && (!$0.entries.isEmpty || $0.codexCredits != nil || $0.availableResetCount != nil)
            }.sorted { ($0.remaining(now: now) ?? -1, $0.updatedAt) > ($1.remaining(now: now) ?? -1, $1.updatedAt) }
            for account in others {
                let report = account.usageReport
                if let seat = Router.liveSeat(provider, report: report, now: now,
                    fresh: (0...600).contains(now.timeIntervalSince(account.updatedAt)), live: false) {
                    seats[provider, default: []].append(seat)
                }
            }
        }
        let limits = Router.modelLimits(table: capabilities, reports: reports, now: now)
        var recommendations: [String: Any] = [:]
        for work in WorkType.allCases {
            recommendations[work.rawValue] = Router.recommend(work, table: capabilities, seats: seats,
                modelLimits: limits, limit: 5).map(\.snapshot)
        }
        return ["capabilities_version": capabilities.version, "capabilities_as_of": capabilities.as_of,
                "catalog": capabilities.catalogMetadata, "recommendations": recommendations]
    }
}

/// Swift static initialization serializes the ID read/create even if startup and exports race.
private enum SnapshotDevice {
    static let id: String = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ai-meter/device-id")
        if let id = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty { return id }
        let id = UUID().uuidString
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? id.write(to: url, atomically: true, encoding: .utf8)
        return id
    }()
    static let metadata: [String: Any] = ["id": id,
        "name": Host.current().localizedName ?? ProcessInfo.processInfo.hostName, "platform": "macos",
        "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
        "build": BuildInfo.metadata]
}

/// One serial owner of assembly, coverage-key cache, date formatter, encoding and disk writes.
/// At most nine accepted jobs survive timed-out HTTP clients (eight peers plus one export).
@MainActor
final class SnapshotWorker {
    static let shared = SnapshotWorker()
    nonisolated let queue = DispatchQueue(label: "ai-meter.snapshot-assembly", qos: .utility)
    private let assembler: SnapshotAssembler
    init() { assembler = SnapshotAssembler() }
    #if METER_TESTS
    init(deviceForTests: [String: Any]) { assembler = SnapshotAssembler(device: deviceForTests) }
    #endif
    private var jobs = 0
    #if METER_TESTS
    var beforeAssembly: (() -> Void)?
    var beforeCapture: (() -> Void)?
    var afterCapture: ((Double) -> Void)?
    #endif

    @discardableResult
    func submit(_ store: MeterStore, now: Date? = nil, cancellation: SnapshotCancellation? = nil,
                consume: @escaping (SnapshotAssembler, SnapshotCapture) -> Bool,
                completion: @escaping (Bool, Date) -> Void) -> Bool {
        guard jobs < 9 else { return false }
        jobs += 1
        // Provider publication can call onChange before account-cache and burn updates finish.
        // This capture runs only after that entire MainActor publication returns.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard cancellation?.isCancelled != true else {
                    self.jobs -= 1
                    completion(false, now ?? Date())
                    return
                }
                #if METER_TESTS
                self.beforeCapture?()
                let start = DispatchTime.now().uptimeNanoseconds
                #endif
                let capture = SnapshotCapture(store, now: now ?? Date())
                #if METER_TESTS
                self.afterCapture?(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                #endif
                let assembler = self.assembler
                #if METER_TESTS
                let hook = self.beforeAssembly
                #endif
                self.queue.async {
                    #if METER_TESTS
                    hook?()
                    #endif
                    let succeeded = cancellation?.isCancelled == true ? false : consume(assembler, capture)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.jobs -= 1
                            completion(succeeded, capture.now)
                        }
                    }
                }
            }
        }
        return true
    }

    @discardableResult
    func snapshot(_ store: MeterStore, now: Date? = nil, device: [String: Any]? = nil,
                  cancellation: SnapshotCancellation? = nil,
                  completion: @escaping (Data?) -> Void) -> Bool {
        var payload: Data?
        return submit(store, now: now, cancellation: cancellation, consume: { assembler, capture in
            let document = assembler.document(capture, now: capture.now, device: device)
            payload = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
            return payload != nil
        }, completion: { _, _ in completion(payload) })
    }

    @discardableResult
    func device(completion: @escaping ([String: Any]) -> Void) -> Bool {
        guard jobs < 9 else { return false }
        jobs += 1
        queue.async {
            let metadata = SnapshotDevice.metadata
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.jobs -= 1; completion(metadata) }
            }
        }
        return true
    }
    #if METER_TESTS
    var jobsForTests: Int { jobs }
    func drainForTests() async {
        // Allow the next-turn captures to submit before placing the queue barrier.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                self.queue.async { DispatchQueue.main.async { continuation.resume() } }
            }
        }
    }
    #endif
}

/// Builds `ai-meter.snapshot/1` without credentials, cookies or message text.
@MainActor
final class SnapshotWriter {
    nonisolated static var fileURL: URL { ClaudeCredentials.configDirectory.appendingPathComponent("ai-meter.json") }
    nonisolated static var deviceID: String { SnapshotDevice.id }
    private static let reference = SnapshotAssembler()
    static func iso(_ date: Date) -> String { reference.iso(date) }
    static func document(_ store: MeterStore, now: Date, includeTimestamp: Bool = true,
                         device: [String: Any]? = nil) -> [String: Any] {
        reference.document(SnapshotCapture(store, now: now), now: now, includeTimestamp: includeTimestamp, device: device)
    }

    private final class Persistence: @unchecked Sendable {
        private var lastBody: Data?
        #if METER_TESTS
        var beforeEncoding: (() -> Void)?
        #endif
        func write(_ body: [String: Any], generatedAt: String, to url: URL) -> Bool {
            #if METER_TESTS
            beforeEncoding?()
            #endif
            guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return false }
            if bodyData == lastBody, FileManager.default.fileExists(atPath: url.path) { return true }
            var document = body
            document["generated_at"] = generatedAt
            guard let data = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .prettyPrinted]) else { return false }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let temporary = url.deletingLastPathComponent().appendingPathComponent(".ai-meter-snapshot-\(UUID().uuidString).tmp")
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                    attributes: [.posixPermissions: 0o600]) else { return false }
                if FileManager.default.fileExists(atPath: url.path) {
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary, options: .usingNewMetadataOnly)
                } else { try FileManager.default.moveItem(at: temporary, to: url) }
                lastBody = bodyData
                return true
            } catch { return false }
        }
    }
    private let persistence = Persistence()
    private let worker: SnapshotWorker
    private var lastCheck: Date?
    private var writing = false
    private let url: URL?
    init(url: URL? = SnapshotWriter.fileURL, worker: SnapshotWorker? = nil) { self.url = url; self.worker = worker ?? .shared }

    func writeIfChanged(_ store: MeterStore, now: Date? = nil) {
        guard shouldCapture(now: now ?? Date()), let url else { return }
        writing = true
        let persistence = persistence
        let accepted = worker.submit(store, now: now, consume: { assembler, capture in
            persistence.write(assembler.document(capture, now: capture.now, includeTimestamp: false),
                              generatedAt: assembler.iso(capture.now), to: url)
        }, completion: { [weak self] succeeded, capturedAt in
            self?.writing = false
            self?.lastCheck = succeeded ? capturedAt : nil
        })
        if !accepted { writing = false }
    }
    private func shouldCapture(now: Date) -> Bool {
        guard let url, !writing else { return false }
        return !FileManager.default.fileExists(atPath: url.path) || lastCheck.map { now.timeIntervalSince($0) >= 30 } ?? true
    }
    #if METER_TESTS
    func writeBodyForTests(_ body: [String: Any], now: Date) {
        guard shouldCapture(now: now), let url else { return }
        writing = true
        let persistence = persistence
        worker.queue.async { [weak self] in
            let succeeded = persistence.write(body, generatedAt: SnapshotAssembler().iso(now), to: url)
            DispatchQueue.main.async { self?.writing = false; self?.lastCheck = succeeded ? now : nil }
        }
    }
    func beforeEncodingForTests(_ hook: @escaping () -> Void) { persistence.beforeEncoding = hook }
    func waitForWritesForTests() async { await worker.drainForTests() }
    static func granularActivityForTests(_ ledger: ActivityLedger, provider: Provider,
                                        coverage: ActivityCoverage, now: Date) -> [String: Any] {
        reference.granularActivityForTests(ledger, provider: provider, coverage: coverage, now: now)
    }
    static func verifiedBucketKeysForTests(_ coverage: ActivityCoverage?, minutes: Int,
                                           retention: TimeInterval, now: Date) -> [String] {
        reference.verifiedBucketKeysForTests(coverage, minutes: minutes, retention: retention, now: now)
    }
    static var bucketCacheCountForTests: Int { reference.bucketCacheCountForTests }
    static func clearBucketCacheForTests() { reference.clearBucketCacheForTests() }
    #endif
}

/// Pure assembly methods are confined to their serial worker or the reference MainActor adapter.
final class SnapshotAssembler {
    private let device: [String: Any]?
    init(device: [String: Any]? = nil) { self.device = device }
    private var calendar = ActivityDayContext.current.calendar
    func document(_ store: SnapshotCapture, now: Date, includeTimestamp: Bool = true,
                         device: [String: Any]? = nil) -> [String: Any] {
        calendar = store.calendar
        let local = store.local
        var coverage = [Provider.claude: deviceCoverage(.claude, store: store), .codex: deviceCoverage(.codex, store: store)]
        if local.keys.contains(.antigravity) || (store.coverage[.antigravity]?.status ?? "unknown") != "unknown" {
            coverage[.antigravity] = deviceCoverage(.antigravity, store: store)
        }
        var document: [String: Any] = [
            "schema": "ai-meter.snapshot/1",
            "device": device ?? self.device ?? SnapshotDevice.metadata,
            "providers": store.activeMeters.map { provider($0, store: store, now: now) },
            "promotions": store.promotions(at: now).map(promotion),
            "cursor_accounts": store.cursorAccounts.sorted { $0.updatedAt > $1.updatedAt }.prefix(64).compactMap { account -> [String: Any]? in
                guard let identity = PeerQuotaReading.Identity(provider: .cursor, value: account.identity.value) else { return nil }
                return typedAccount(identity: identity, plan: account.plan, at: account.updatedAt,
                                    unavailable: account.sourceUnavailable, entries: account.entries)
            },
            "claude_accounts": CachedAccount.visibleAccounts(store.exportableClaudeAccounts).map { cachedAccount($0, provider: .claude, store: store, now: now) },
            "codex_accounts": CachedAccount.visibleAccounts(store.codexAccounts).map { account -> [String: Any] in
                var entry: [String: Any] = [
                    "email": account.email, "plan": account.plan as Any, "updated_at": iso(account.updatedAt),
                    "device": account.device as Any,
                    "source_unavailable": cachedSourceUnavailable(account, provider: .codex, store: store, now: now),
                    "available_resets": account.availableResetCount as Any,
                    "codex_credits": cachedCredits(account, store: store, now: now),
                    "windows": account.entries.map { window($0, label: $0.window.label) },
                    "work_capacity": workCapacity(account, provider: .codex, store: store, now: now),
                    "history": account.tokenUsage.map { ["lifetime_tokens": $0.lifetimeTokens as Any, "daily": $0.daily] } as Any
                ]
                // The plan class keeps a personal and a workspace login on one email apart on peers and the phone.
                if let accountType = account.accountType { entry["account_type"] = accountType }
                quotaProvenance(&entry, report: account.usageReport, observedAt: account.quotaObservedAt)
                return entry
            },
            "activity": [
                "device": [String: Any](),
                "day_history_version": 1,
                "device_day_history": local.reduce(into: [String: Any]()) { result, entry in
                    if store.authoritativeDayHistory.contains(entry.key), let ledger = entry.value {
                        result[entry.key.rawValue] = cachedDayHistoryWire(source: "device/\(entry.key.rawValue)", ledger: ledger)
                    }
                },
                "account_day_history": store.cursorHistoryStatus == "ready"
                    ? ["cursor": cachedDayHistoryWire(source: "account/cursor", ledger: store.cursorActivity)]
                    : [String: Any](),
                "account_day_read_at": store.cursorHistoryStatus == "ready" ? (store.cursorHistoryReadAt.map { ["cursor": $0.timeIntervalSince1970] } ?? [:]) : [:],
                "cursor_event_ownership": ["status": store.cursorOwnershipStatus, "identity_exported": false, "paying_plan": "unknown",
                    "read_at": store.cursorHistoryReadAt?.timeIntervalSince1970 as Any, "read_error": store.cursorReadError as Any],
                "cursor_reported_cost": ["basis": "provider-reported-charged-cents", "cents": store.cursorReportedCost.cents as Any,
                    "reported_events": store.cursorReportedCost.reported, "missing_events": store.cursorReportedCost.missing,
                    "coverage": store.cursorReportedCost.cents == nil ? "unknown" : store.cursorReportedCost.missing > 0 ? "partial" : "complete"],
                "history_state": ["cursor": store.cursorHistoryStatus,
                                  "claude": store.authoritativeDayHistory.contains(.claude) ? "ready" : "unavailable",
                                  "codex": store.authoritativeDayHistory.contains(.codex) ? "ready" : "unavailable"],
                "account": ["cursor": [String: Any]()],
                // Last 90 days of this device's local-log tokens: { hour: { provider: tokens } }.
                "device_hours": deviceHours(local, coverage: coverage, now: now),
                // Last 48 hours in 5-minute UTC buckets by model: { bucket: { provider: { model: tokens } } }.
                "device_fine": deviceFine(local, coverage: coverage, now: now),
                "device_hour_models": deviceNamedTime(local, coverage: coverage, now: now, field: .hourModels),
                "device_hour_projects": deviceNamedTime(local, coverage: coverage, now: now, field: .hourProjects),
                "device_fine_projects": deviceNamedTime(local, coverage: coverage, now: now, field: .fineProjects),
                // Last 90 days of tokens by project (working-directory name): { day: { provider: { project: tokens } } }.
                "device_projects": [String: Any](),
                "device_day_coverage": coverage.reduce(into: [String: Any]()) { $0[$1.key.rawValue] = $1.value.syncSnapshot(now: now) },
                "device_coverage": coverage.reduce(into: [String: Any]()) {
                    var evidence = $1.value
                    evidence.daily = nil; evidence.dailyIntervals = []
                    $0[$1.key.rawValue] = evidence.syncSnapshot(now: now)
                }
            ]
        ]
        if store.enabled.contains(.antigravity), !store.antigravityAccounts.isEmpty {
            document["antigravity_accounts"] = store.antigravityAccounts.sorted { $0.updatedAt > $1.updatedAt }
                .prefix(64).compactMap { account -> [String: Any]? in
                    guard let identity = PeerQuotaReading.Identity(provider: .antigravity, value: account.email) else { return nil }
                    return typedAccount(identity: identity, plan: account.plan, at: account.updatedAt,
                                        unavailable: account.sourceUnavailable, entries: account.entries)
                }
        }
        if !store.burn.hydrationState.isReady {
            document["burn_history"] = ["status": store.burn.hydrationState.status,
                                        "reason": store.burn.hydrationState.notice as Any]
        }
        if let routing = store.routing(at: now) { document["routing"] = routing }
        if includeTimestamp { document["generated_at"] = iso(now) }
        return document
    }

    /// A failed live read also invalidates its duplicate cached balance, but not another
    /// account or an independently newer observation of the same account.
    private func cachedCredits(_ account: CachedAccount, store: SnapshotCapture, now: Date) -> Any {
        let meter = store.meter(.codex)
        let sameReading = account.matches(meter.report) && meter.updatedAt == account.updatedAt
        return account.codexCredits?.markingStale(sameReading && meter.isStale(at: now)).snapshot as Any
    }

    private func provider(_ meter: SnapshotMeter, store: SnapshotCapture, now: Date) -> [String: Any] {
        let report = meter.report
        let identity = report.flatMap { typedIdentity(for: meter.provider, report: $0) }
        let stale = meter.isStale(at: now)
        var entry: [String: Any] = [
            "provider": meter.provider.rawValue,
            "status": meter.error != nil ? "error" : (report == nil ? "pending" : (stale ? "stale" : "ok")),
            "error": meter.error as Any,
            "updated_at": meter.updatedAt.map(iso) as Any,
            "plan": report?.plan as Any,
            "account": report?.account as Any,
            "account_uuid": report?.accountUuid as Any,
            // A synced reading shown here; peers skip it so their own reading is not echoed back.
            "source_device": report?.sourceDevice as Any,
            "account_type": report?.accountType as Any,
            "workspace": report?.workspace as Any,
            "headline": meter.entry?.id as Any,
            "windows": (report?.entries ?? []).map { usage in
                if identity?.provider == .antigravity { return typedWindow(usage, modelLabels: true) }
                return window(usage, label: meter.label(for: usage))
            },
            "details": (report?.details ?? []).map { ["label": $0.label, "value": $0.value] },
            "promotions": (report?.promotions ?? []).map(promotion)
        ]
        if let report {
            quotaProvenance(&entry, report: report, observedAt: meter.updatedAt)
            if meter.provider == .claude { entry["organization_uuid"] = report.calibrationOrganizationID }
        }
        entry["plan_yield"] = meter.planYields.map { estimate -> [String: Any] in
            ["window": estimate.id, "state": estimate.state.rawValue, "unit": estimate.unit.rawValue,
             "basis": estimate.basis, "full_allowance": estimate.fullAllowance.map(round1) as Any,
             "remaining_allowance": estimate.remainingAllowance.map(round1) as Any,
             "observations": estimate.observations, "observed_quota_points": round1(estimate.observedQuotaPoints),
             "reason": estimate.reason,
             "learned_at": estimate.learnedAt?.timeIntervalSince1970 as Any,
             "source_updated_at": estimate.sourceUpdatedAt?.timeIntervalSince1970 as Any]
        }
        if meter.provider == .antigravity {
            let aggregate = AntigravityAggregate(report: report, profile: meter.antigravityProfile, now: now, stale: stale)
            entry["aggregate_estimate"] = ["basis": "calibrated_input_output_tokens",
                "remaining_pct": aggregate.remainingPercent.map(round1) as Any,
                "context": aggregate.context, "model_count": aggregate.modelCount,
                "calibrated_count": aggregate.calibratedCount,
                "selected": resolvedMeterSelection(provider: meter.provider, report: report, selectedID: meter.selectedID) == nil]
        }
        if let report, let identity {
            entry["account_identity"] = identity.snapshot
            if report.sourceUnavailable || meter.error != nil { entry["source_unavailable"] = true }
        }
        if let report, report.planCorrected {
            // `plan` is this device's manual correction; peers keep the provider's own plan beside it.
            entry["plan_corrected"] = true
            entry["reported_plan"] = report.reportedPlan as Any
        }
        if meter.provider == .codex {
            entry["available_resets"] = report?.availableResetCount as Any
            entry["codex_credits"] = report?.codexCredits?.markingStale(stale).snapshot as Any
        }
        if let headline = meter.entry, let runway = store.runway(for: meter, now: now) {
            entry["runway"] = [
                "window": headline.id, "remaining_pct": round1(runway.remainingPercent),
                "hours_to_reset": round1(runway.hoursToReset), "hours_to_empty": runway.hoursToEmpty.map(round1) as Any,
                "pace_ratio": runway.paceRatio.map { (($0 * 100).rounded()) / 100 } as Any, "state": runway.state.rawValue
            ] as [String: Any]
        } else {
            entry["runway"] = NSNull()
        }
        if let report, let updatedAt = meter.updatedAt, !stale, meter.error == nil {
            entry["work_capacity"] = workCapacity(report, provider: meter.provider, updatedAt: updatedAt,
                                                   store: store, now: now)
        } else {
            entry["work_capacity"] = NSNull()
        }
        return entry
    }

    /// Old consumers see unknown capacity. New consumers can retain the exact provider
    /// evidence only alongside an explicit, newer invalidation; no deadline is rewritten.
    private func quotaProvenance(_ entry: inout [String: Any], report: UsageReport, observedAt: Date?) {
        if let observedAt { entry["observed_at"] = observedAt.timeIntervalSince1970 }
        if let source = report.quotaSource { entry["quota_source"] = source }
        guard report.awaitsAnnouncedReset || report.quotaUnconfirmed else { return }
        if report.awaitsAnnouncedReset, let reset = report.announcedResetAt { entry["announced_reset_at"] = reset.timeIntervalSince1970 }
        if report.quotaUnconfirmed {
            entry["quota_unconfirmed"] = true
            if let cutoff = report.quotaUnconfirmedAt { entry["quota_unconfirmed_at"] = cutoff.timeIntervalSince1970 }
        }
        entry["source_unavailable"] = true
        if report.awaitsAnnouncedReset { entry["reset_unconfirmed"] = true }
        entry["reported_windows"] = entry["windows"]
        entry["windows"] = report.entries.map { raw -> [String: Any] in
            var unknown = window(raw, label: raw.window.label)
            unknown["used_pct"] = NSNull()
            return unknown
        }
        if entry["status"] != nil { entry["status"] = report.quotaUnconfirmed ? "quota_unconfirmed" : "reset_unconfirmed" }
        entry["work_capacity"] = NSNull()
    }

    private func cachedSourceUnavailable(_ account: CachedAccount, provider: Provider,
                                                store: SnapshotCapture, now: Date) -> Bool {
        let meter = store.meter(provider)
        let sameReading = account.matches(meter.report) && meter.updatedAt == account.updatedAt
            && (provider != .claude || meter.report?.sourceDevice == account.device)
        return account.quotaUnconfirmed || account.awaitsAnnouncedReset || account.sourceUnavailable || (sameReading && meter.isStale(at: now))
    }

    private func cachedAccount(_ account: CachedAccount, provider: Provider,
                                      store: SnapshotCapture, now: Date) -> [String: Any] {
        var entry: [String: Any] = ["email": account.email, "plan": account.plan as Any,
         "account_type": account.accountType as Any, "workspace": account.workspace as Any,
         "updated_at": iso(account.updatedAt),
         "device": account.device as Any, "account_uuid": account.accountUuid as Any,
         "source_unavailable": cachedSourceUnavailable(account, provider: provider, store: store, now: now),
         "windows": account.entries.map { window($0, label: $0.window.label) },
         "work_capacity": workCapacity(account, provider: provider, store: store, now: now)]
        quotaProvenance(&entry, report: account.usageReport, observedAt: account.quotaObservedAt)
        if provider == .claude { entry["organization_uuid"] = account.claudeOrganizationUuid }
        if account.planCorrected {
            entry["plan_corrected"] = true
            entry["reported_plan"] = account.reportedPlan as Any
        }
        return entry
    }

    private func workCapacity(_ account: CachedAccount, provider: Provider,
                                     store: SnapshotCapture, now: Date) -> Any {
        let meter = store.meter(provider)
        guard account.device == nil, !account.sourceUnavailable, !account.awaitsAnnouncedReset, !account.quotaUnconfirmed, store.enabled.contains(provider), meter.error == nil,
              !meter.isStale(at: now), meter.report != nil else { return NSNull() }
        let report = account.usageReport
        return workCapacity(report, provider: provider, updatedAt: account.updatedAt, store: store, now: now)
    }

    private func workCapacity(_ report: UsageReport, provider: Provider, updatedAt: Date,
                                     store: SnapshotCapture, now: Date) -> Any {
        guard let capacity = store.burn.workCapacity(provider, report: report, updatedAt: updatedAt, now: now) else {
            return NSNull()
        }
        return ["hours": round1(capacity.hours), "quality": capacity.quality,
                "observed_hours": round1(capacity.observedHours), "observed_days": capacity.observedDays,
                "through": iso(capacity.through)] as [String: Any]
    }

    private func typedIdentity(for provider: Provider, report: UsageReport) -> PeerQuotaReading.Identity? {
        guard report.sourceDevice == nil else { return nil }
        switch provider {
        case .cursor:
            guard let identity = report.accountIdentity, identity.provider == .cursor else { return nil }
            return PeerQuotaReading.Identity(provider: .cursor, value: identity.value)
        case .antigravity:
            guard let email = AntigravityUsage.accountEmail(report.account), !report.entries.isEmpty,
                  report.entries.allSatisfy({ $0.bucketId == "antigravity" && $0.window.windowDurationMins == nil &&
                      $0.id == AntigravityUsage.modelID($0.window.label) && $0.window.periodName != nil }) else { return nil }
            return PeerQuotaReading.Identity(provider: .antigravity, value: email)
        default: return nil
        }
    }

    private func typedAccount(identity: PeerQuotaReading.Identity, plan: String?, at observed: Date,
                              unavailable: Bool, entries: [UsageEntry]) -> [String: Any] {
        ["account_identity": identity.snapshot, "plan": plan as Any, "updated_at": iso(observed),
         "observed_at": observed.timeIntervalSince1970, "source_unavailable": unavailable,
         "windows": entries.map { typedWindow($0, modelLabels: identity.provider == .antigravity) }]
    }

    private func typedWindow(_ entry: UsageEntry, modelLabels: Bool) -> [String: Any] {
        var value = window(entry, label: entry.window.label)
        if modelLabels { value["period_name"] = entry.window.periodName }
        return value
    }

    private func window(_ entry: UsageEntry, label: String) -> [String: Any] {
        ["id": entry.id, "bucket": entry.bucketId, "label": label, "used_pct": entry.window.usedPercent.map(round1) as Any,
         "duration_min": entry.window.windowDurationMins as Any, "resets_at": entry.window.resetsAt.map { iso(Date(timeIntervalSince1970: $0)) } as Any]
    }

    func promotion(_ promotion: Promotion) -> [String: Any] {
        ["id": promotion.id, "provider": promotion.provider.rawValue, "kind": promotion.kind.rawValue, "title": promotion.title,
         "value": promotion.value, "expires": promotion.expires.map(iso) as Any, "date": promotion.date.map(iso) as Any,
         "url": promotion.url?.absoluteString as Any, "actionable": promotion.actionable]
    }

    /// `{ day: { provider: { model: counts } } }` for this device's local logs.
    private func deviceDays(_ ledgers: [Provider: ActivityLedger?], coverage: [Provider: ActivityCoverage], now: Date) -> [String: Any] {
        var days: [String: [String: Any]] = [:]
        for (provider, ledger) in ledgers {
            guard let ledger else { continue }
            // Match the scanner's daily horizon; old observed totals are still exported below.
            for day in verifiedBucketKeys(coverage[provider], minutes: 1440, retention: 400 * 86_400, now: now) {
                days[day, default: [:]][provider.rawValue] = [String: Any]()
            }
            for (day, models) in modelDays(ledger) { days[day, default: [:]][provider.rawValue] = models }
        }
        return days
    }

    private func deviceCoverage(_ provider: Provider, store: SnapshotCapture) -> ActivityCoverage {
        store.coverage[provider] ?? ActivityCoverage()
    }

    private func deviceHours(_ ledgers: [Provider: ActivityLedger?], coverage: [Provider: ActivityCoverage], now: Date) -> [String: Any] {
        let cutoff = hourKey(now.addingTimeInterval(-ActivityLedger.hourRetention))
        var hours: [String: [String: Int64]] = [:]
        for (provider, ledger) in ledgers {
            guard let ledger else { continue }
            for hour in verifiedBucketKeys(coverage[provider], minutes: 60, retention: ActivityLedger.hourRetention, now: now) {
                hours[hour, default: [:]][provider.rawValue] = 0
            }
            for (hour, tokens) in ledger.hours where hour >= cutoff {
                hours[hour + "Z", default: [:]][provider.rawValue] = tokens
            }
        }
        return hours
    }

    private func deviceProjects(_ ledgers: [Provider: ActivityLedger?], coverage: [Provider: ActivityCoverage], now: Date) -> [String: Any] {
        let cutoff = dayKey(daysAgo(90, from: now, calendar: calendar), calendar: calendar)
        var days: [String: [String: [String: Int64]]] = [:]
        for (provider, ledger) in ledgers {
            guard let ledger else { continue }
            for day in verifiedBucketKeys(coverage[provider], minutes: 1440, retention: ActivityLedger.hourRetention, now: now) {
                days[day, default: [:]][provider.rawValue] = [:]
            }
            for (day, names) in ledger.projects where day >= cutoff { days[day, default: [:]][provider.rawValue] = names }
        }
        return days
    }

    private func deviceFine(_ ledgers: [Provider: ActivityLedger?], coverage: [Provider: ActivityCoverage], now: Date) -> [String: Any] {
        var buckets: [String: [String: [String: Int64]]] = [:]
        let cutoff = fineKey(now.addingTimeInterval(-ActivityLedger.fineRetention))
        for (provider, ledger) in ledgers {
            guard let ledger else { continue }
            for bucket in verifiedBucketKeys(coverage[provider], minutes: 5, retention: ActivityLedger.fineRetention, now: now) {
                buckets[bucket, default: [:]][provider.rawValue] = [:]
            }
            for (bucket, models) in ledger.fine where bucket >= cutoff {
                buckets[bucket + "Z", default: [:]][provider.rawValue] = models
            }
        }
        return buckets
    }

    #if METER_TESTS
    func granularActivityForTests(_ ledger: ActivityLedger, provider: Provider,
                                        coverage: ActivityCoverage, now: Date) -> [String: Any] {
        let local: [Provider: ActivityLedger?] = [provider: ledger]
        return ["device_hour_models": deviceNamedTime(local, coverage: [provider: coverage], now: now, field: .hourModels),
                "device_hour_projects": deviceNamedTime(local, coverage: [provider: coverage], now: now, field: .hourProjects),
                "device_fine_projects": deviceNamedTime(local, coverage: [provider: coverage], now: now, field: .fineProjects)]
    }
    #endif

    private enum NamedTimeField { case hourModels, hourProjects, fineProjects }

    private func deviceNamedTime(_ ledgers: [Provider: ActivityLedger?],
                                        coverage: [Provider: ActivityCoverage], now: Date,
                                        field: NamedTimeField) -> [String: Any] {
        let fine = field == .fineProjects
        let retention = fine ? ActivityLedger.fineRetention : ActivityLedger.hourRetention
        let cutoff = fine ? fineKey(now.addingTimeInterval(-retention)) : hourKey(now.addingTimeInterval(-retention))
        var result: [String: [String: [String: Int64]]] = [:]
        for (provider, ledger) in ledgers {
            guard let ledger else { continue }
            let names = field == .hourModels ? ledger.hourModels : fine ? ledger.fineProjects : ledger.hourProjects
            for bucket in verifiedBucketKeys(coverage[provider], minutes: fine ? 5 : 60, retention: retention, now: now) {
                result[bucket, default: [:]][provider.rawValue] = [:]
            }
            let observed = fine ? Array(ledger.fine.keys) : Array(ledger.hours.keys)
            for bucket in Set(observed).union(names.keys) where bucket >= cutoff {
                result[bucket + "Z", default: [:]][provider.rawValue] = names[bucket] ?? [:]
            }
        }
        return result
    }

    private struct DayWireCacheEntry {
        let source: String
        let ledger: ActivityLedger
        let wire: Any
    }
    private var dayWireCache: [DayWireCacheEntry] = []

    private func cachedDayHistoryWire(source: String, ledger: ActivityLedger) -> Any {
        var key = ledger
        key.hours = [:]; key.fine = [:]; key.hourModels = [:]; key.hourProjects = [:]; key.fineProjects = [:]
        if let saved = dayWireCache.first(where: { $0.source == source && $0.ledger == key }) {
            return saved.wire
        }
        let wire = key.dayHistoryWire
        if dayWireCache.count >= 8 { dayWireCache.removeFirst() }
        dayWireCache.append(DayWireCacheEntry(source: source, ledger: key, wire: wire))
        return wire
    }

    /// Existing-wire tombstones: only whole verified buckets may retract earlier peer data.
    /// Daily keys use the producer's calendar; subday keys are UTC. Gaps and partial edges stay omitted.
    private struct BucketCacheEntry {
        let minutes: Int
        let retention: TimeInterval
        let calendar: Calendar
        let runs: [ActivityCoverageInterval]
        let keys: [String]
    }
    /// Coverage and retention boundaries, rather than UI clock seconds, determine these keys.
    private var bucketCache: [BucketCacheEntry] = []

    private func verifiedBucketKeys(_ coverage: ActivityCoverage?, minutes: Int,
                                           retention: TimeInterval, now: Date) -> [String] {
        let daily = minutes == 1440
        let calendar = daily ? self.calendar : utcCalendar()
        let component: Calendar.Component = daily ? .day : .minute
        let amount = daily ? 1 : minutes
        let cutoff = now.addingTimeInterval(-retention)
        let seconds = Double(minutes * 60)
        let runs = (coverage?.intervals(bucketMinutes: minutes) ?? []).compactMap { interval -> ActivityCoverageInterval? in
            guard interval.through <= now else { return nil }
            let since = max(interval.since, cutoff)
            var start = daily ? calendar.startOfDay(for: since)
                : Date(timeIntervalSince1970: floor(since.timeIntervalSince1970 / seconds) * seconds)
            if start < since { start = calendar.date(byAdding: component, value: amount, to: start)! }
            let end = daily ? calendar.startOfDay(for: interval.through)
                : Date(timeIntervalSince1970: floor(interval.through.timeIntervalSince1970 / seconds) * seconds)
            return start < end ? ActivityCoverageInterval(since: start, through: end) : nil
        }
        if let saved = bucketCache.first(where: {
            $0.minutes == minutes && $0.retention == retention && $0.calendar == calendar && $0.runs == runs
        }) { return saved.keys }
        var keys: [String] = []
        for run in runs {
            var start = run.since
            while let end = calendar.date(byAdding: component, value: amount, to: start), end <= run.through {
                keys.append(daily ? dayKey(start, calendar: calendar) : minutes == 60 ? utcHourKey(start) : fineKey(start) + "Z")
                start = end
            }
        }
        if bucketCache.count >= 16 { bucketCache.removeFirst() }
        bucketCache.append(BucketCacheEntry(minutes: minutes, retention: retention, calendar: calendar, runs: runs, keys: keys))
        return keys
    }

    #if METER_TESTS
    func verifiedBucketKeysForTests(_ coverage: ActivityCoverage?, minutes: Int,
                                            retention: TimeInterval, now: Date) -> [String] {
        verifiedBucketKeys(coverage, minutes: minutes, retention: retention, now: now)
    }
    var bucketCacheCountForTests: Int { bucketCache.count }
    func clearBucketCacheForTests() { bucketCache.removeAll() }
    #endif

    /// `{ day: { model: counts } }`.
    private func modelDays(_ ledger: ActivityLedger) -> [String: Any] {
        ledger.days.mapValues { models in
            models.mapValues { counts -> Any in
                ["input": counts.input, "output": counts.output, "cache_read": counts.cacheRead,
                 "cache_write": counts.cacheWrite, "requests": counts.requests, "cents": round1(counts.cents)]
            }
        }
    }

    private func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    func iso(_ date: Date) -> String { isoFormatter.string(from: date) }
}
