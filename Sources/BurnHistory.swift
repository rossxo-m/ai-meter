import Foundation

/// Readings of each provider's limit windows over time, so the burn chart can draw the real
/// consumption curve instead of a straight average. Kept for 8 days in Application Support.
@MainActor
final class BurnHistory: ObservableObject {
    /// Unchanged readings are retained at this interval; chart alignment must allow this cadence.
    nonisolated static let unchangedSampleInterval: TimeInterval = 1_800
    struct WorkCapacity: Equatable {
        let hours: Double
        let quality: String
        let observedHours: Double
        let observedDays: Int
        let through: Date
    }
    struct Sample: Codable, Equatable {
        let time: Date
        let used: Double
        /// Identifies the window instance: a new reset time means a new window.
        let resetsAt: Double?
    }

    /// Display provenance stays separate from account/plan evidence used by predictions.
    struct DisplayHistory: Equatable {
        let verified: [Sample]
        /// Same recorded account; the older format did not record its plan or duration.
        let legacyAccount: [Sample]
        /// Historical provider readings whose account cannot be established.
        let providerReference: [Sample]
    }

    /// Covered time and observed quota-point change in one real UTC hour. Missing hours stay missing.
    struct CadenceHour: Codable, Equatable {
        let start: Date
        var points: Double
        var coveredSeconds: Double
        var rate: Double { coveredSeconds > 0 ? points * 3_600 / coveredSeconds : 0 }
    }

    enum HydrationState: Equatable {
        case loading, ready, failed
        var isReady: Bool { self == .ready }
        var status: String {
            switch self { case .loading: return "loading"; case .ready: return "ready"; case .failed: return "failed" }
        }
        var notice: String? {
            switch self {
            case .loading: return "Loading saved quota history…"
            case .ready: return nil
            case .failed: return "Saved quota history is unavailable. New readings cannot be saved yet and may be lost when quitting."
            }
        }
    }

    @Published private(set) var hydrationState: HydrationState = .ready
    /// Loading/publication changes history evidence, never a provider successful-read time.
    var onHydrationChange: (() -> Void)?
    private var hydration: HydrationOperation?
    private var hydrationID: UUID?
    private var recoverySession = BurnRecoverySession()
    private var sessionRevision: UInt64 = 0
    #if METER_TESTS
    private var beforeReplayForTests: (() -> Void)?
    func pauseReplayForTests(_ hook: @escaping () -> Void) { beforeReplayForTests = hook }
    var recoveryCountsForTests: (windows: Int, samples: Int, hours: Int) { recoverySession.counts }
    var recoveryWorkForTests: (bulkArchives: Int, stateAdvances: Int, bulkPasses: Int, convergedWindows: Int) { recoverySession.work }
    var recoveryBoundaryForTests: (choices: Int, liveStates: Int, prefixHours: Int) { recoverySession.boundary }
    var recoveryPrefixForTests: (samples: Int, activeWindows: Int) { recoverySession.prefixCounts }
    #endif

    /// Evidence namespace (identity/plan or quarantined legacy) → window → samples, oldest first.
    @Published private(set) var samples: [String: [String: [Sample]]] = [:]
    @Published private(set) var cadence: [String: [String: [CadenceHour]]] = [:]
    private let url: URL?
    private let cadenceURL: URL?
    var displayArchiveURL: URL? { url?.deletingLastPathComponent().appendingPathComponent("quota-display-archive-v1.plist") }
    /// Owns at most the in-flight archive and its newest replacement. Live state stays on MainActor.
    private final class Persistence: @unchecked Sendable {
        struct Archive {
            let samples: [String: [String: [Sample]]]
            let cadence: [String: [String: [CadenceHour]]]
        }
        private let queue = DispatchQueue(label: "ai-meter.burn-history", qos: .utility)
        private let lock = NSLock()
        private var pending: Archive?
        private var running = false
        #if METER_TESTS
        var beforeWrite: (() -> Void)?
        #endif

        func submit(_ archive: Archive, url: URL, cadenceURL: URL?) {
            lock.lock()
            pending = archive
            if !running {
                running = true
                queue.async { self.drain(url: url, cadenceURL: cadenceURL) }
            }
            lock.unlock()
        }

        private func drain(url: URL, cadenceURL: URL?) {
            while true {
                lock.lock()
                guard let archive = pending else { running = false; lock.unlock(); return }
                pending = nil
                lock.unlock()
                #if METER_TESTS
                beforeWrite?()
                #endif
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
                Self.write(try? encoder.encode(archive.samples), to: url)
                if let cadenceURL { Self.write(try? encoder.encode(archive.cadence), to: cadenceURL) }
            }
        }

        private static func write(_ data: Data?, to url: URL) {
            guard let data else { return }
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".burn-\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try? FileManager.default.replaceItemAt(url, withItemAt: temporary, options: .usingNewMetadataOnly)
            } else { try? FileManager.default.moveItem(at: temporary, to: url) }
        }

        func flush() { queue.sync {} }
    }
    private let persistence = Persistence()

    /// Wait only at orderly termination or explicit persistence checks, never on a refresh.
    func flush() {
        // A worker can finish while its MainActor callback is waiting behind termination.
        // Consume its value here before draining persistence; the callback then becomes a no-op.
        while let id = hydrationID { hydration?.wait(); finishHydration(id) }
        persistence.flush()
    }
    #if METER_TESTS
    func beforePersistenceForTests(_ hook: @escaping () -> Void) { persistence.beforeWrite = hook }
    #endif

    #if METER_TESTS
    /// Already-decoded metadata evidence; no archive reads, recovery, writes or provider calls.
    init(evidenceForTests: BurnEvidence) {
        url = nil
        cadenceURL = nil
        samples = evidenceForTests.samples
        cadence = evidenceForTests.cadence
        hydrationState = evidenceForTests.hydrationState
    }
    #endif

    /// Explicit tools and existing fixtures may load synchronously. Production uses `hydrating:`.
    convenience init(url: URL? = LocalLogScanner.defaultCacheURL?.appendingPathComponent("burn-history.plist"), now: Date = Date()) {
        self.init(url: url, now: now, asynchronously: false, beforeHydration: nil)
    }

    convenience init(hydrating url: URL? = LocalLogScanner.defaultCacheURL?.appendingPathComponent("burn-history.plist"), now: Date = Date()) {
        self.init(url: url, now: now, asynchronously: true, beforeHydration: nil)
    }

    #if METER_TESTS
    convenience init(hydrating url: URL?, now: Date, beforeHydrationForTests: @escaping () -> Void) {
        self.init(url: url, now: now, asynchronously: true, beforeHydration: beforeHydrationForTests)
    }
    private var hydrationWaiters: [CheckedContinuation<Void, Never>] = []
    func waitForHydrationForTests() async {
        guard hydrationState == .loading else { return }
        await withCheckedContinuation { hydrationWaiters.append($0) }
    }
    #endif

    private init(url: URL?, now: Date, asynchronously: Bool, beforeHydration: (() -> Void)?) {
        self.url = url
        cadenceURL = url?.deletingLastPathComponent().appendingPathComponent("burn-cadence.plist")
        if asynchronously, url != nil {
            startHydration(now: now, beforeRead: beforeHydration)
        } else {
            publish(BurnArchive.load(url: url, cadenceURL: cadenceURL, now: now))
        }
    }

    /// Retry only on explicit request. Successful publication replays every locally accepted
    /// observation that could not be persisted while loading or after an unreadable archive.
    func retryHydration(now: Date = Date()) {
        guard hydrationState == .failed else { return }
        startHydration(now: now, beforeRead: nil)
    }

    private func startHydration(now: Date, beforeRead: (() -> Void)?) {
        let id = UUID(), operation = HydrationOperation()
        hydrationID = id
        hydration = operation
        hydrationState = .loading
        let url = self.url, cadenceURL = self.cadenceURL
        operation.start(url: url, cadenceURL: cadenceURL, now: now, session: recoverySession,
                        revision: sessionRevision, beforeRead: beforeRead, beforeReplay: replayHook) { [weak self] in
            Task { @MainActor in self?.finishHydration(id) }
        }
        onHydrationChange?()
    }

    private var replayHook: (() -> Void)? {
        #if METER_TESTS
        return beforeReplayForTests
        #else
        return nil
        #endif
    }

    private func finishHydration(_ id: UUID) {
        guard hydrationID == id, let completed = hydration?.takeResult() else { return }
        guard completed.revision == sessionRevision else {
            // Only the newest immutable capture is retried; no raw-poll jobs accumulate.
            hydration?.replay(session: recoverySession, revision: sessionRevision, beforeReplay: replayHook) { [weak self] in
                Task { @MainActor in self?.finishHydration(id) }
            }
            return
        }
        hydrationID = nil
        hydration = nil
        publish(completed.loaded)
        recoverySession = hydrationState.isReady ? BurnRecoverySession() : completed.session
        onHydrationChange?()
        #if METER_TESTS
        let waiters = hydrationWaiters; hydrationWaiters.removeAll()
        waiters.forEach { $0.resume() }
        #endif
    }

    private func publish(_ loaded: BurnArchive.Loaded) {
        samples = loaded.archive.samples
        cadence = loaded.archive.cadence
        hydrationState = loaded.failed ? .failed : .ready
        if loaded.recovered { save() }
    }

    /// Loading/failed polls first pass the normal acceptance rules, then retain only the
    /// session's bounded samples and cadence. MainActor never replays accumulated history.
    @discardableResult
    func record(_ provider: Provider, report: UsageReport, at date: Date) -> Bool {
        guard report.permitsQuotaSampling else { return false }
        let date = report.observedAt ?? date
        let evidence = evidenceSnapshot()
        let observation = BurnArchive.Observation(series: evidence.accountKey(provider, report: report) ?? evidence.unidentifiedKey(provider),
                                                  entries: report.entries, date: date)
        if !hydrationState.isReady {
            guard recoverySession.record(observation, baseline: BurnArchive(samples: samples, cadence: cadence)) else { return false }
            sessionRevision &+= 1
            guard hydrationState != .loading else { return false }
        }
        var archive = BurnArchive(samples: samples, cadence: cadence)
        guard archive.record(observation) else { return false }
        samples = archive.samples
        cadence = archive.cadence
        save()
        return true
    }

    /// Cheap immutable COW capture; sorting, joins and forecasts run in the caller's worker.
    func evidenceSnapshot() -> BurnEvidence { BurnEvidence(samples: samples, cadence: cadence, hydrationState: hydrationState) }

    func workCapacity(_ provider: Provider, report: UsageReport, updatedAt: Date, now: Date) -> WorkCapacity? {
        evidenceSnapshot().workCapacity(provider, report: report, updatedAt: updatedAt, now: now)
    }
    func current(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil) -> [Sample] {
        evidenceSnapshot().current(provider, window: window, report: report)
    }
    func displayHistory(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil, observedAt: Date? = nil) -> DisplayHistory {
        evidenceSnapshot().displayHistory(provider, window: window, report: report, observedAt: observedAt)
    }
    func retainedHistory(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil,
                         observedAt: Date? = nil, now: Date = Date()) -> DisplayHistory {
        evidenceSnapshot().retainedHistory(provider, window: window, report: report, observedAt: observedAt, now: now)
    }
    func cadenceHours(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil) -> [CadenceHour] {
        evidenceSnapshot().cadenceHours(provider, window: window, report: report)
    }

    private func save() {
        guard hydrationState.isReady, let url else { return }
        persistence.submit(.init(samples: samples, cadence: cadence), url: url, cadenceURL: cadenceURL)
    }
}

/// Value-only startup operation. Filesystem work and recovery never retain a live actor.
private final class HydrationOperation: @unchecked Sendable {
    struct Result {
        let loaded: BurnArchive.Loaded
        let revision: UInt64
        let session: BurnRecoverySession
    }
    private let queue = DispatchQueue(label: "ai-meter.burn-hydration", qos: .utility)
    private let lock = NSLock()
    private var result: Result?
    /// Owned exclusively by the serial worker; revision retries never reread the files.
    private var baseline: BurnArchive.Loaded?

    func start(url: URL?, cadenceURL: URL?, now: Date, session: BurnRecoverySession, revision: UInt64,
               beforeRead: (() -> Void)?, beforeReplay: (() -> Void)?, completion: @escaping () -> Void) {
        queue.async {
            beforeRead?()
            self.baseline = BurnArchive.load(url: url, cadenceURL: cadenceURL, now: now)
            self.compute(session: session, revision: revision, beforeReplay: beforeReplay, completion: completion)
        }
    }
    func replay(session: BurnRecoverySession, revision: UInt64, beforeReplay: (() -> Void)?, completion: @escaping () -> Void) {
        queue.async { self.compute(session: session, revision: revision, beforeReplay: beforeReplay, completion: completion) }
    }
    private func compute(session: BurnRecoverySession, revision: UInt64, beforeReplay: (() -> Void)?, completion: () -> Void) {
        guard let baseline else { return }
        beforeReplay?()
        let loaded = session.merging(into: baseline)
        lock.lock(); result = Result(loaded: loaded, revision: revision, session: session); lock.unlock()
        completion()
    }
    func takeResult() -> Result? {
        lock.lock(); defer { lock.unlock() }
        let completed = result; result = nil
        return completed
    }
    func wait() { queue.sync {} }
}

/// One shared retained stream and one initial continuity capsule per window. The capsule
/// keeps actual accepted boundary candidates until a reset/decline makes continuity
/// independent of the unread disk run. No speculative prefix cadence survives repair.
private struct BurnRecoverySession {
    struct Key: Hashable { let series: String; let window: String }
    struct Candidate { let first: BurnHistory.Sample; var state: BurnHistory.Sample? }
    struct Boundary {
        var earlier: [BurnHistory.Sample] = []
        var through: Date
        var suffixFirst: BurnHistory.Sample?
        var incomplete = false
        var active: Bool { suffixFirst == nil }
    }
    struct Window {
        let entry: UsageEntry
        var candidates: [Candidate]
        var boundary: Boundary
        var shared = BurnArchive()
        var choicesOpen: Bool
        var lastCandidateTime: Date
        var converged = false
        var stateAdvances = 0
        var bulkPasses = 0
        var lastPrefixTrimHour: Double?
    }
    private var windows: [Key: Window] = [:]
    var counts: (windows: Int, samples: Int, hours: Int) {
        (windows.count, windows.values.reduce(0) { $0 + $1.shared.samples.values.flatMap { $0.values }.reduce(0) { $0 + $1.count } },
         windows.values.reduce(0) { $0 + $1.shared.cadence.values.flatMap { $0.values }.reduce(0) { $0 + $1.count } })
    }
    var work: (bulkArchives: Int, stateAdvances: Int, bulkPasses: Int, convergedWindows: Int) {
        (windows.count, windows.values.reduce(0) { $0 + $1.stateAdvances },
         windows.values.reduce(0) { $0 + $1.bulkPasses }, windows.values.filter(\.converged).count)
    }
    var boundary: (choices: Int, liveStates: Int, prefixHours: Int) {
        let candidates = windows.values.flatMap(\.candidates)
        return (candidates.count, candidates.filter { $0.state != nil }.count, 0)
    }

    var prefixCounts: (samples: Int, activeWindows: Int) {
        let samples = windows.reduce(0) { total, pair in
            let (key, window) = pair
            return total + window.boundary.earlier.count
                + (window.shared.samples[key.series]?[key.window] ?? []).filter { $0.time <= window.boundary.through }.count
        }
        return (samples, windows.values.filter { $0.boundary.active }.count)
    }

    mutating func record(_ observation: BurnArchive.Observation, baseline: BurnArchive) -> Bool {
        var changed = false
        for entry in observation.entries {
            guard let used = entry.window.usedPercent, used.isFinite, (0...100).contains(used),
                  observation.date.timeIntervalSince1970.isFinite else { continue }
            let key = Key(series: observation.series, window: baseline.evidence.windowKey(entry))
            let accepted = BurnArchive.Observation(series: key.series, entries: [entry], date: observation.date)
            if var window = windows[key] {
                guard advance(&window, key: key, observation: accepted, used: used) else { continue }
                windows[key] = window; changed = true
                trim(key, at: observation.date)
            } else {
                let previous = baseline.samples[key.series]?[key.window]?.last
                if let previous, observation.date <= previous.time { continue }
                if let previous, previous.used == used, previous.resetsAt == entry.window.resetsAt,
                   observation.date.timeIntervalSince(previous.time) < BurnHistory.unchangedSampleInterval { continue }
                let first = BurnHistory.Sample(time: observation.date, used: used, resetsAt: entry.window.resetsAt)
                var window = Window(entry: entry, candidates: [.init(first: first, state: first)],
                                    boundary: .init(through: first.time),
                                    choicesOpen: previous == nil, lastCandidateTime: observation.date)
                _ = window.shared.record(accepted)
                window.converged = previous != nil
                if window.converged { window.candidates[0].state = nil }
                windows[key] = window; changed = true
                trim(key, at: observation.date)
            }
        }
        return changed
    }

    private func advance(_ window: inout Window, key: Key, observation: BurnArchive.Observation, used: Double) -> Bool {
        let next = BurnHistory.Sample(time: observation.date, used: used, resetsAt: observation.entries[0].window.resetsAt)
        let wasIndependent = independent(next, of: window, key: key)
        if window.converged {
            window.bulkPasses += 1
            // Live recording trims its own eight-day samples. Transfer expiring prefix
            // evidence before that trim, including unusually long unresolved windows.
            let list = window.shared.samples[key.series]?[key.window] ?? []
            for sample in list where next.time.timeIntervalSince(sample.time) >= 8 * 86_400 && sample.time <= window.boundary.through {
                window.boundary.earlier.append(sample)
            }
            guard window.shared.record(observation) else { return false }
        } else {
            var acceptedAny = false
            for index in window.candidates.indices {
                window.stateAdvances += 1
                guard let tail = window.candidates[index].state, accepts(next, after: tail) else { continue }
                window.candidates[index].state = next
                acceptedAny = true
            }
            let first = window.candidates[0].first
            if window.choicesOpen, next.time > window.lastCandidateTime {
                window.candidates.append(.init(first: next, state: next))
                window.lastCandidateTime = next.time
                acceptedAny = true
                if next.used != first.used || next.resetsAt != first.resetsAt || next.time.timeIntervalSince(first.time) >= BurnHistory.unchangedSampleInterval { window.choicesOpen = false }
            }
            guard acceptedAny else { return false }
            window.shared.samples[key.series, default: [:]][key.window, default: []].append(next)
            if !window.choicesOpen, let state = window.candidates.first?.state,
               window.candidates.allSatisfy({ $0.state == state }) {
                // Acceptance tails now agree. The single prefix capsule retains the
                // unresolved continuity itself; no per-candidate anchor/history is needed.
                window.converged = true
                window.candidates = [.init(first: first, state: nil)]
            }
        }
        if window.boundary.active {
            if wasIndependent {
                // Everything before this sample belongs to the replayable prefix. This
                // reset/decline cannot create a cadence interval from its previous run.
                window.boundary.suffixFirst = next
                window.shared.cadence = [:]
                window.choicesOpen = false; window.converged = true
                window.candidates = [.init(first: next, state: nil)]
            } else {
                window.boundary.through = max(window.boundary.through, next.time)
            }
        }
        return true
    }

    private func independent(_ next: BurnHistory.Sample, of window: Window, key: Key) -> Bool {
        guard window.boundary.active, window.converged,
              let last = window.shared.samples[key.series]?[key.window]?.last,
              accepts(next, after: last) else { return false }
        // All acceptance alternatives must already share this preceding sample. A break
        // even with its own reset as anchor is then a break for every possible disk run.
        // Cumulative reset jitter is not a break: only actual adjacent evidence can close
        // the prefix and make the following compact cadence independent of disk history.
        return !window.shared.evidence.continues(last, next, anchor: last.resetsAt,
                                                 minutes: window.entry.window.windowDurationMins)
    }
    private func accepts(_ next: BurnHistory.Sample, after previous: BurnHistory.Sample) -> Bool {
        next.time > previous.time && !(next.used == previous.used && next.resetsAt == previous.resetsAt && next.time.timeIntervalSince(previous.time) < BurnHistory.unchangedSampleInterval)
    }

    private mutating func trim(_ key: Key, at now: Date) {
        guard var window = windows[key] else { return }
        let list = window.shared.samples[key.series]?[key.window] ?? []
        // Like normal recording, retention advances only for this window. Another
        // account's newer reading cannot discard an inactive account's last evidence.
        for sample in list where now.timeIntervalSince(sample.time) >= 8 * 86_400 && sample.time <= window.boundary.through {
            window.boundary.earlier.append(sample)
        }
        window.shared.samples[key.series]?[key.window] = list.filter { now.timeIntervalSince($0.time) < 8 * 86_400 }
        let hour = floor(now.timeIntervalSince1970 / 3_600)
        if hour != window.lastPrefixTrimHour {
            if window.boundary.earlier.contains(where: { now.timeIntervalSince($0.time) >= 35 * 86_400 }) {
                window.boundary.incomplete = true
            }
            window.boundary.earlier.removeAll { now.timeIntervalSince($0.time) >= 35 * 86_400 }
            window.lastPrefixTrimHour = hour
        }
        // The one shared recorder already bounds measured cadence to at most 840 hours.
        windows[key] = window
    }

    /// Normal acceptance against the real disk run resolves duplicates and reset jitter.
    /// All prefix replay and suffix joining occur on the hydration worker.
    func merging(into baseline: BurnArchive.Loaded) -> BurnArchive.Loaded {
        var combined = baseline.archive, incomplete = false
        for (key, window) in windows {
            let list = window.shared.samples[key.series]?[key.window] ?? []
            let lastTime = list.last?.time ?? window.boundary.through
            let prefix = window.boundary.earlier + list.filter { $0.time <= window.boundary.through }
            for sample in prefix { _ = combined.recordSample(sample, series: key.series, entry: window.entry) }
            if let first = window.boundary.suffixFirst {
                let suffix = list.filter { $0.time >= first.time }
                let newerDiskTail = prefix.first.flatMap { origin in
                    baseline.archive.samples[key.series]?[key.window]?.last.map { $0.time > origin.time }
                } ?? false
                let compacted = suffix.first.map { $0.time > first.time } ?? false
                // A repaired archive newer than the session origin can invalidate its
                // presumed independent suffix. Without those compacted intervals, do not
                // add their cadence or certify the session until the ambiguity ages out.
                let ambiguous = newerDiskTail && compacted && lastTime.timeIntervalSince(first.time) < 35 * 86_400
                combined.mergeSession(series: key.series, window: key.window, entry: window.entry, first: first,
                                      readings: suffix, hours: ambiguous ? [] : window.shared.cadence[key.series]?[key.window] ?? [])
                incomplete = incomplete || ambiguous
            }
            if window.boundary.incomplete && (window.boundary.suffixFirst.map { lastTime.timeIntervalSince($0.time) < 35 * 86_400 } ?? true) { incomplete = true }
        }
        return .init(archive: combined, recovered: baseline.recovered || !windows.isEmpty, failed: baseline.failed || incomplete,
                     samplesReadable: baseline.samplesReadable)
    }
}

/// Mutating archive operations are shared by synchronous fixtures, startup hydration and
/// live recording. Recovery semantics and accepted-observation ordering have one implementation.
private struct BurnArchive {
    typealias Sample = BurnHistory.Sample
    typealias CadenceHour = BurnHistory.CadenceHour
    var samples: [String: [String: [Sample]]] = [:]
    var cadence: [String: [String: [CadenceHour]]] = [:]
    var evidence: BurnEvidence { BurnEvidence(samples: samples, cadence: cadence) }
    struct Observation {
        let series: String
        let entries: [UsageEntry]
        let date: Date
    }
    struct Loaded {
        let archive: BurnArchive
        let recovered: Bool
        let failed: Bool
        var samplesReadable = true
    }

    static func load(url: URL?, cadenceURL: URL?, now: Date) -> Loaded {
        var archive = BurnArchive(), failed = false, samplesReadable = true
        do { archive.samples = try read([String: [String: [Sample]]].self, url: url) ?? [:] }
        catch { failed = true; samplesReadable = false }
        do { archive.cadence = try read([String: [String: [CadenceHour]]].self, url: cadenceURL) ?? [:] }
        catch { failed = true }
        let recovered = archive.recoverMissingCadence(now: now)
        return Loaded(archive: archive, recovered: recovered, failed: failed, samplesReadable: samplesReadable)
    }

    private static func read<T: Decodable>(_ type: T.Type, url: URL?) throws -> T? {
        guard let url else { return nil }
        do { return try PropertyListDecoder().decode(type, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    /// Replay the retention-bounded reading set on the worker using normal acceptance and
    /// disk continuity. Session cadence older than those readings survives as a compact delta.
    mutating func mergeSession(series: String, window: String, entry: UsageEntry, first: Sample,
                               readings: [Sample], hours: [CadenceHour]) {
        guard let last = readings.last else { return }
        let diskLast = samples[series]?[window]?.last
        var represented = BurnArchive()
        _ = represented.recordSample(first, series: series, entry: entry)
        let firstAccepted = recordSample(first, series: series, entry: entry)
        for sample in readings where sample.time > first.time {
            _ = represented.recordSample(sample, series: series, entry: entry)
            _ = recordSample(sample, series: series, entry: entry)
        }
        let representedHours = represented.cadence[series]?[window] ?? []
        var merged = cadence[series]?[window] ?? []
        for hour in hours {
            // A repaired file may contain newer readings. Compact summaries overlapping
            // that newer disk tail cannot establish which intervals it has already included.
            guard firstAccepted || (diskLast.map({ hour.start >= $0.time }) ?? true) else { continue }
            let representedHour = representedHours.last { $0.start == hour.start }
            let points = max(0, hour.points - (representedHour?.points ?? 0))
            let seconds = max(0, hour.coveredSeconds - (representedHour?.coveredSeconds ?? 0))
            guard seconds > 0 else { continue }
            if let index = merged.lastIndex(where: { $0.start == hour.start }) {
                merged[index].points += points
                merged[index].coveredSeconds += seconds
            } else { merged.append(.init(start: hour.start, points: points, coveredSeconds: seconds)) }
        }
        if !hours.isEmpty {
            merged = merged.filter { last.time.timeIntervalSince($0.start) < 35 * 86_400 }.sorted { $0.start < $1.start }
            cadence[series, default: [:]][window] = Array(merged.suffix(840))
        }
    }

    @discardableResult mutating func recordSample(_ sample: Sample, series: String, entry: UsageEntry) -> Bool {
        let restored = UsageEntry(id: entry.id, bucketId: entry.bucketId, bucketName: entry.bucketName,
                                  window: RateLimitWindow(usedPercent: sample.used, windowDurationMins: entry.window.windowDurationMins,
                                                         resetsAt: sample.resetsAt))
        return record(.init(series: series, entries: [restored], date: sample.time))
    }

    @discardableResult mutating func recoverMissingCadence(now: Date) -> Bool {
        var recovered = false
        for (series, windows) in samples where series.hasPrefix("account-v2/") || series.hasPrefix("cursor-account-v1/") || series.hasPrefix("unattributed-v2/") {
            for (window, list) in windows {
                recovered = rebuildCadence(series, window: window, list: list, now: now) || recovered
            }
        }
        return recovered
    }

    /// Recompute covered hours from retained readings, retaining older summaries and
    /// partial edge hours. Replacing an hour (rather than adding) makes restart idempotent.
    private mutating func rebuildCadence(_ series: String, window: String, list: [Sample], now: Date) -> Bool {
        let ordered = list.sorted { $0.time < $1.time }
        guard let first = ordered.first, let last = ordered.last, ordered.count > 1 else { return false }
        let saved = cadence[series]?[window] ?? []
        cadence[series, default: [:]][window] = []
        let minutes = window.components(separatedBy: "/minutes:").last.flatMap(Int.init)
        var anchor = first.resetsAt
        for index in 1..<ordered.count {
            let previous = ordered[index - 1], next = ordered[index]
            if !evidence.continues(previous, next, anchor: anchor, minutes: minutes) { anchor = next.resetsAt; continue }
            // Recovery evaluates an inactive namespace at its last actual read. Wall-clock
            // age cannot erase its last measured pace after logout or application restart.
            addCadence(from: previous, to: next, provider: series, window: window, now: last.time,
                       minutes: minutes, anchor: anchor)
        }
        let rebuilt = cadence[series]?[window] ?? []
        let start = ceil(first.time.timeIntervalSince1970 / 3_600) * 3_600
        let end = floor(last.time.timeIntervalSince1970 / 3_600) * 3_600
        let retained = saved.filter { $0.start.timeIntervalSince1970 < start || $0.start.timeIntervalSince1970 >= end }
        let existing = Set(retained.map(\.start))
        let result = (retained + rebuilt.filter { !existing.contains($0.start) }).sorted { $0.start < $1.start }
        cadence[series, default: [:]][window] = result
        return saved != result
    }

    mutating func record(_ observation: Observation) -> Bool {
        let series = observation.series, date = observation.date
        var byWindow = samples[series] ?? [:]
        var changed = false
        for entry in observation.entries {
            guard let used = entry.window.usedPercent, used.isFinite, (0...100).contains(used),
                  date.timeIntervalSince1970.isFinite else { continue }
            let window = evidence.windowKey(entry)
            var list = byWindow[window] ?? []
            // Older imports and duplicate polls must never run an interval backwards.
            if let last = list.last, date <= last.time { continue }
            if let last = list.last, last.used == used, last.resetsAt == entry.window.resetsAt,
               date.timeIntervalSince(last.time) < BurnHistory.unchangedSampleInterval { continue }
            if let last = list.last {
                let anchor = evidence.latestRun(list, minutes: entry.window.windowDurationMins).first?.resetsAt
                addCadence(from: last, to: Sample(time: date, used: used, resetsAt: entry.window.resetsAt),
                           provider: series, window: window, now: date,
                           minutes: entry.window.windowDurationMins, anchor: anchor)
            }
            list.append(Sample(time: date, used: used, resetsAt: entry.window.resetsAt))
            byWindow[window] = list.filter { date.timeIntervalSince($0.time) < 8 * 86_400 }
            changed = true
        }
        guard changed else { return false }
        samples[series] = byWindow
        return true
    }

    static func intervalCadence(from previous: Sample, to next: Sample, minutes: Int?, anchor: Double?) -> [CadenceHour] {
        let duration = next.time.timeIntervalSince(previous.time), change = next.used - previous.used
        guard BurnEvidence(samples: [:], cadence: [:]).continues(previous, next, anchor: anchor, minutes: minutes),
              duration >= 60, duration <= 3_600, change.isFinite, (0...100).contains(change),
              (0...100).contains(previous.used), (0...100).contains(next.used) else { return [] }
        var result: [CadenceHour] = [], cursor = previous.time
        while cursor < next.time {
            let start = Date(timeIntervalSince1970: floor(cursor.timeIntervalSince1970 / 3_600) * 3_600)
            let end = min(next.time, start.addingTimeInterval(3_600)), seconds = end.timeIntervalSince(cursor)
            result.append(.init(start: start, points: change * seconds / duration, coveredSeconds: seconds))
            cursor = end
        }
        return result
    }

    @discardableResult private mutating func addCadence(from previous: Sample, to next: Sample, provider: String, window: String,
                                                       now: Date, minutes: Int?, anchor: Double?) -> Bool {
        guard next.time <= now else { return false }
        let portions = Self.intervalCadence(from: previous, to: next, minutes: minutes, anchor: anchor)
        guard !portions.isEmpty else { return false }
        var hours = cadence[provider]?[window] ?? []
        for portion in portions {
            if let index = hours.lastIndex(where: { $0.start == portion.start }) {
                hours[index].points += portion.points; hours[index].coveredSeconds += portion.coveredSeconds
            } else { hours.append(portion) }
        }
        hours = hours.filter { now.timeIntervalSince($0.start) < 35 * 86_400 }.sorted { $0.start < $1.start }
        cadence[provider, default: [:]][window] = Array(hours.suffix(840))
        return true
    }

}

/// Pure read-side evaluation of a captured archive. Identity, plan, duration, provenance,
/// freshness, and optimized duplicate-coverage joins are identical to live BurnHistory APIs.
struct BurnEvidence {
    typealias Sample = BurnHistory.Sample
    typealias CadenceHour = BurnHistory.CadenceHour
    typealias WorkCapacity = BurnHistory.WorkCapacity
    typealias DisplayHistory = BurnHistory.DisplayHistory
    let samples: [String: [String: [Sample]]]
    let cadence: [String: [String: [CadenceHour]]]
    let hydrationState: BurnHistory.HydrationState

    init(samples: [String: [String: [Sample]]], cadence: [String: [String: [CadenceHour]]],
         hydrationState: BurnHistory.HydrationState = .ready) {
        self.samples = samples
        self.cadence = cadence
        self.hydrationState = hydrationState
    }

    fileprivate func accountKey(_ provider: Provider, report: UsageReport) -> String? {
        guard let identity = seriesIdentity(provider, report: report) else { return nil }
        let plan = basePlan(report.plan)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let namespace = provider == .cursor ? "cursor-account-v1" : "account-v2"
        return "\(namespace)/\(provider.rawValue)/\(identity)/\(plan.utf8.count):\(plan)"
    }

    /// A Codex plan class is derived from the plan, which the series key already contains, so Codex series keep
    /// their email-only identity and history recorded before plan classes continues under the same key.
    private func seriesIdentity(_ provider: Provider, report: UsageReport) -> String? {
        guard provider == .codex, report.accountType == codexAccountKind(report.providerPlan) else {
            return verifiedAccountIdentity(provider, report: report)
        }
        var unclassified = report
        unclassified.accountType = nil
        return verifiedAccountIdentity(provider, report: unclassified)
    }

    fileprivate func unidentifiedKey(_ provider: Provider) -> String { "unattributed-v2/\(provider.rawValue)" }
    fileprivate func windowKey(_ entry: UsageEntry) -> String {
        "\(entry.id)/minutes:\(entry.window.windowDurationMins.map(String.init) ?? "unknown")"
    }

    private func validHours(_ key: String, entry: UsageEntry, now: Date) -> [CadenceHour] {
        (cadence[key]?[windowKey(entry)] ?? []).filter {
            $0.start.addingTimeInterval(3_600) <= now && now.timeIntervalSince($0.start) < 35 * 86_400 &&
            $0.coveredSeconds >= 900 && $0.coveredSeconds <= 3_600 &&
            $0.points.isFinite && $0.points >= 0 && $0.rate.isFinite && $0.rate <= 100
        }
    }

    /// Modeled work hours at observed quota rates, not a calibrated productivity forecast.
    /// Use the shortest main limit to identify active hours; coarse windows include their
    /// observed zero ticks in those same hours, avoiding integer-percent selection bias.
    func workCapacity(_ provider: Provider, report: UsageReport, updatedAt: Date, now: Date) -> WorkCapacity? {
        let updatedAt = report.observedAt ?? updatedAt
        guard hydrationState.isReady, report.permitsQuotaSampling,
              let key = accountKey(provider, report: report),
              (0...600).contains(now.timeIntervalSince(updatedAt)) else { return nil }
        let limits = report.entries.filter { $0.bucketId == report.entries.first?.bucketId }
        guard !limits.isEmpty, limits.allSatisfy({ ($0.window.windowDurationMins ?? 0) > 0 }),
              let reference = limits.min(by: { $0.window.windowDurationMins! < $1.window.windowDurationMins! }) else { return nil }
        let active = validHours(key, entry: reference, now: now).filter { $0.points > 0 }
        // A coarse row must match at least one active row at that hour. Retained
        // archives can contain duplicate starts; preserve the least required coverage.
        let activeCoverage = active.reduce(into: [Date: Double]()) { coverage, hour in
            coverage[hour.start] = min(coverage[hour.start] ?? hour.coveredSeconds, hour.coveredSeconds)
        }
        let observed = active.reduce(0.0) { $0 + $1.coveredSeconds / 3_600 }
        let days = Set(active.map { dayKey($0.start) }).count
        guard observed >= 3, days >= 2,
              active.contains(where: { now.timeIntervalSince($0.start) <= 7 * 86_400 }) else { return nil }
        var estimates: [Double] = [], boundaries: [Date] = []
        for entry in limits {
            guard let used = entry.window.usedPercent, used.isFinite, (0...100).contains(used),
                  let reset = entry.window.resetsAt, reset.isFinite, reset > now.timeIntervalSince1970 else { return nil }
            let evidence = validHours(key, entry: entry, now: now).filter { activeCoverage[$0.start] != nil }
            // Every limiting window must cover the same hours. Missing coarse readings are
            // unknown, not free capacity. The coarser window must cover at least as
            // much of each active hour; its rate uses its own observed duration.
            guard evidence.count == active.count,
                  evidence.allSatisfy({ hour in hour.coveredSeconds >= activeCoverage[hour.start]! }) else { return nil }
            let covered = evidence.reduce(0.0) { $0 + $1.coveredSeconds / 3_600 }
            let rate = evidence.reduce(0.0) { $0 + $1.points } / covered
            guard rate.isFinite, rate > 0 else { return nil }
            estimates.append(min((100 - used) / rate, (reset - now.timeIntervalSince1970) / 3_600))
            boundaries.append(Date(timeIntervalSince1970: reset))
        }
        guard let hours = estimates.min(), let through = boundaries.min(), hours.isFinite else { return nil }
        // These evidence tiers describe sample volume, not validated accuracy.
        return WorkCapacity(hours: max(0, hours), quality: observed >= 12 && days >= 3 ? "ready" : "early",
                            observedHours: observed, observedDays: days, through: through)
    }

    /// Only this verified identity, plan and window duration. Known fixed windows
    /// tolerate one second of provider reset rounding within a continuous instance.
    /// No fallback to old provider-wide or plan-unknown account samples is permitted.
    func current(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil) -> [Sample] {
        let key = report.flatMap { accountKey(provider, report: $0) } ?? unidentifiedKey(provider)
        let list = samples[key]?[windowKey(window)] ?? []
        return matchingRun(list, window: window.window)
    }

    /// Read-only display recovery: never copies legacy samples into verified storage.
    func displayHistory(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil,
                        observedAt: Date? = nil) -> DisplayHistory {
        let key = report.flatMap { accountKey(provider, report: $0) } ?? unidentifiedKey(provider)
        let recorded = (samples[key]?[windowKey(window)] ?? []).filter { sample in
            observedAt.map { sample.time <= $0 } ?? true
        }
        let verified = matchingRun(recorded, window: window.window)
        let readingTime = observedAt ?? verified.last?.time
        let boundary = verified.first ?? readingTime.flatMap { time in
            window.window.usedPercent.map { Sample(time: time, used: $0, resetsAt: window.window.resetsAt) }
        }
        let legacy = boundary.flatMap { legacyDisplay(provider, window: window, report: report, boundary: $0) } ?? []
        let cutoff = legacy.first?.time ?? boundary?.time
        let reference = cutoff.map { time in
            matchingRun(((samples[provider.rawValue]?[window.id] ?? []) +
                         earlierAntigravityReference(provider, window: window)).filter { $0.time < time }, window: window.window)
        } ?? []
        return DisplayHistory(verified: verified, legacyAccount: legacy, providerReference: reference)
    }

    /// Historical display only, including prior resets and sliding-window readings.
    /// `verified` keeps the exact v2 account/plan/duration namespace; with no account it
    /// contains current provider readings, as in `displayHistory`. Legacy account data
    /// has no recorded plan/duration. Provider references never establish ownership.
    /// Groups are sorted and bounded by the last report and now, with stronger provenance
    /// taking precedence at overlapping timestamps. This accessor never changes storage.
    func retainedHistory(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil,
                         observedAt: Date? = nil, now: Date = Date()) -> DisplayHistory {
        let through = min(observedAt ?? now, now)
        let identified = report.flatMap { accountKey(provider, report: $0) }
        let key = identified ?? unidentifiedKey(provider)
        let verified = retainedSamples(samples[key]?[windowKey(window)] ?? [], through: through)
        let verifiedTimes = Set(verified.map(\.time))
        let legacyKey = identified.flatMap { _ in report.flatMap(CachedAccount.identity) }
            .map { "account/\(provider.rawValue)/\($0)" }
        let legacySamples = legacyKey.flatMap { samples[$0]?[window.id] } ?? []
        let ownedClaude = provider == .claude && report?.claudeOwnerKey != nil
        let legacy = ownedClaude ? [] : retainedSamples(legacySamples, through: through, excluding: verifiedTimes)
        var reference = samples[provider.rawValue]?[window.id] ?? []
        if identified != nil { reference += samples[unidentifiedKey(provider)]?[windowKey(window)] ?? [] }
        if ownedClaude {
            reference += legacySamples + earlierClaudeDisplaySeries(provider, window: window, report: report)
        }
        reference += earlierAntigravityReference(provider, window: window)
        let referenceSamples = retainedSamples(reference, through: through,
                                                excluding: verifiedTimes.union(legacy.map(\.time)))
        return DisplayHistory(verified: verified, legacyAccount: legacy, providerReference: referenceSamples)
    }

    /// Samples saved under Claude display labels have no attested organization.
    /// Show them as earlier evidence, outside the verified series and cadence.
    private func earlierClaudeDisplaySeries(_ provider: Provider, window: UsageEntry, report: UsageReport?) -> [Sample] {
        guard provider == .claude, let report, report.claudeOwnerKey != nil else { return [] }
        var displayReport = report
        displayReport.calibrationOrganizationID = nil
        guard let key = accountKey(provider, report: displayReport) else { return [] }
        return samples[key]?[windowKey(window)] ?? []
    }

    /// Earlier suffix-merged Antigravity readings remain unowned display references.
    /// This accessor never copies them into exact model evidence or imports their cadence.
    private func earlierAntigravityReference(_ provider: Provider, window: UsageEntry) -> [Sample] {
        guard provider == .antigravity, window.id.hasPrefix("antigravity/model-v2/") else { return [] }
        let label = window.window.label
        let oldLabel = label.hasSuffix(")") ? label.range(of: " (", options: .backwards).map {
            String(label[..<$0.lowerBound])
        } ?? label : label
        let oldID = "antigravity/\(oldLabel)"
        return (samples[provider.rawValue]?[oldID] ?? []) +
            (samples[unidentifiedKey(provider)]?["\(oldID)/minutes:unknown"] ?? [])
    }

    /// Saved observation values remain displayable after their reset passes. The last
    /// saved value at a duplicate timestamp wins within a single provenance group.
    private func retainedSamples(_ list: [Sample], through: Date, excluding: Set<Date> = []) -> [Sample] {
        guard through.timeIntervalSince1970.isFinite else { return [] }
        var unique: [Date: Sample] = [:]
        for sample in list {
            guard sample.time.timeIntervalSince1970.isFinite, sample.time <= through,
                  sample.used.isFinite, (0...100).contains(sample.used),
                  sample.resetsAt.map(\.isFinite) ?? true, !excluding.contains(sample.time) else { continue }
            unique[sample.time] = sample
        }
        return unique.values.sorted { $0.time < $1.time }
    }

    private func legacyDisplay(_ provider: Provider, window: UsageEntry, report: UsageReport?, boundary: Sample) -> [Sample] {
        guard let report, let key = accountKey(provider, report: report),
              let identity = seriesIdentity(provider, report: report) else { return [] }
        let legacyKey = "account/\(provider.rawValue)/\(identity)"
        let list = (samples[legacyKey]?[window.id] ?? []).filter { $0.time < boundary.time }
        let run = matchingRun(list, window: window.window)
        guard let first = run.first, let last = run.last,
              boundary.time.timeIntervalSince(last.time) <= 3_600,
              continues(last, boundary, anchor: first.resetsAt, minutes: window.window.windowDurationMins),
              !conflictingEvidence(key, identityPrefix: "account-v2/\(provider.rawValue)/\(identity)/",
                                   window: window, from: first.time, through: boundary.time) else { return [] }
        return run
    }

    private func conflictingEvidence(_ key: String, identityPrefix: String, window: UsageEntry,
                                     from start: Date, through end: Date) -> Bool {
        for (series, windows) in samples where series.hasPrefix(identityPrefix) {
            for (id, list) in windows where id.hasPrefix(window.id + "/minutes:") {
                if series == key && id == windowKey(window) { continue }
                if list.contains(where: { $0.time >= start && $0.time <= end }) { return true }
            }
        }
        return false
    }

    private func matchingRun(_ list: [Sample], window: RateLimitWindow) -> [Sample] {
        guard let reset = window.resetsAt else { return Array(list.suffix(1)) }
        let run = latestRun(list, minutes: window.windowDurationMins)
        guard let first = run.first, let last = run.last,
              resetMatches(first.resetsAt, reset, minutes: window.windowDurationMins),
              resetMatches(last.resetsAt, reset, minutes: window.windowDurationMins),
              window.usedPercent.map({ $0.isFinite && $0 >= last.used }) ?? false else { return [] }
        return run
    }

    fileprivate func latestRun(_ list: [Sample], minutes: Int?) -> [Sample] {
        var run: [Sample] = []
        for sample in list.sorted(by: { $0.time < $1.time }) {
            guard valid(sample, minutes: minutes) else { run = []; continue }
            if sample == run.last { continue }
            if let previous = run.last,
               !continues(previous, sample, anchor: run.first?.resetsAt, minutes: minutes) { run = [] }
            run.append(sample)
        }
        return run
    }

    private func resetMatches(_ lhs: Double?, _ rhs: Double?, minutes: Int?) -> Bool {
        guard let lhs, let rhs, lhs.isFinite, rhs.isFinite else { return false }
        let tolerance: Double = (minutes ?? 0) > 0 ? 1 : 0
        return abs(lhs - rhs) <= tolerance
    }

    private func valid(_ sample: Sample, minutes: Int?) -> Bool {
        guard sample.time.timeIntervalSince1970.isFinite, sample.used.isFinite, (0...100).contains(sample.used),
              let reset = sample.resetsAt, reset.isFinite, sample.time.timeIntervalSince1970 <= reset else { return false }
        guard let minutes, minutes > 0 else { return true }
        return sample.time.timeIntervalSince1970 >= reset - Double(minutes) * 60 - 1
    }

    fileprivate func continues(_ previous: Sample, _ next: Sample, anchor: Double?, minutes: Int?) -> Bool {
        guard valid(previous, minutes: minutes), valid(next, minutes: minutes),
              next.time > previous.time, next.used >= previous.used,
              resetMatches(previous.resetsAt, next.resetsAt, minutes: minutes),
              resetMatches(anchor, next.resetsAt, minutes: minutes),
              let reset = previous.resetsAt, next.time.timeIntervalSince1970 <= reset else { return false }
        return true
    }

    func cadenceHours(_ provider: Provider, window: UsageEntry, report: UsageReport? = nil) -> [CadenceHour] {
        guard hydrationState.isReady else { return [] }
        // Passing a current report requests a forecast for that account. An unidentified
        // report has no account-specific evidence; omitted reports inspect the quarantine.
        if let report, accountKey(provider, report: report) == nil { return [] }
        let key = report.flatMap { accountKey(provider, report: $0) } ?? unidentifiedKey(provider)
        return cadence[key]?[windowKey(window)] ?? []
    }

}
