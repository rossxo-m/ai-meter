import Foundation
import Combine

/// A panel owns one worker and one replaceable pending request. Render and hover only read values.
@MainActor
final class AccountPlanningController: ObservableObject {
    struct Result {
        let capacity: CapacityOverviewModel
        let planning: AccountPlanningModel
        let revision: UInt64
    }
    struct Request {
        let inputs: [AccountPlanningModel.Input]
        let now: Date
        let evidence: BurnEvidence?
        let scope: AccountPlanningModel.Scope
        let grouping: AccountPlanningModel.Grouping
        let scenario: AccountPlanningModel.Scenario
        let horizon: TimeInterval
        let revision: UInt64
    }
    @Published private(set) var result: Result?
    @Published private(set) var computing = false
    private var revision: UInt64 = 0
    private var captureScheduled = false
    private var lastMinute: Int?
    private var lastClock: Date?
    private var boundaries: [Date] = []
    private let worker = Worker()
    private var cachedSourceChanges: AnyPublisher<Void, Never>?
    private var sourceMeterIDs: [ObjectIdentifier] = []

    deinit { worker.cancel() }

    /// The view and publisher regression use the same source-selective update path.
    static func sourceChanges(_ meters: [ProviderMeter]) -> AnyPublisher<Void, Never> {
        Publishers.MergeMany(meters.map { meter in
            Publishers.Merge3(meter.$report.map { _ in () }, meter.$updatedAt.removeDuplicates().map { _ in () },
                              meter.$error.removeDuplicates().map { _ in () }).eraseToAnyPublisher()
        }).eraseToAnyPublisher()
    }

    /// Persisted with the panel's StateObject, including when its parent redraws.
    /// A fresh erased publisher would re-emit @Published initial values on subscription.
    func sourceChangesForView(_ meters: [ProviderMeter]) -> AnyPublisher<Void, Never> {
        let identities = meters.map(ObjectIdentifier.init)
        if identities == sourceMeterIDs, let cachedSourceChanges { return cachedSourceChanges }
        sourceMeterIDs = identities
        let publisher = Self.sourceChanges(meters)
        cachedSourceChanges = publisher
        return publisher
    }

    func captureAfterChange(_ capture: @escaping () -> Void) {
        guard !captureScheduled else { return }
        captureScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.captureScheduled = false
            capture()
        }
    }

    func clockNeedsUpdate(_ now: Date) -> Bool {
        guard now.timeIntervalSince1970.isFinite else {
            let update = lastClock?.timeIntervalSince1970.isFinite != false
            lastClock = now; lastMinute = nil
            return update
        }
        let rawMinute = floor(now.timeIntervalSince1970 / 60)
        guard rawMinute >= Double(Int.min), rawMinute < Double(Int.max) else {
            let update = lastClock != now
            lastClock = now; lastMinute = nil
            return update
        }
        let minute = Int(rawMinute)
        let crossed = lastClock.map { before in
            now < before || boundaries.contains { before < $0 && $0 <= now }
        } ?? true
        let update = minute != lastMinute || crossed
        lastMinute = minute; lastClock = now
        return update
    }

    func submit(inputs: [AccountPlanningModel.Input], now: Date, evidence: BurnEvidence? = nil, scope: AccountPlanningModel.Scope,
                grouping: AccountPlanningModel.Grouping, scenario: AccountPlanningModel.Scenario, horizon: TimeInterval) {
        revision &+= 1
        computing = true
        boundaries = inputs.flatMap { input -> [Date] in
            let freshness = input.source.observedAt.map { [$0, $0.addingTimeInterval(600.001)] } ?? []
            return freshness + input.source.report.entries.compactMap { $0.window.resetsAt.map(Date.init(timeIntervalSince1970:)) }
        }.filter { $0.timeIntervalSince1970.isFinite }.sorted()
        _ = clockNeedsUpdate(now)
        let request = Request(inputs: inputs, now: now, evidence: evidence, scope: scope, grouping: grouping,
                              scenario: scenario, horizon: horizon, revision: revision)
        worker.submit(request) { [weak self] completed in
            Task { @MainActor in
                guard let self, completed.revision == self.revision else { return }
                self.result = completed
                self.computing = false
            }
        }
    }

    #if METER_TESTS
    func beforeComputeForTests(_ hook: @escaping (UInt64) -> Void) { worker.beforeCompute = hook }
    #endif

    private final class Worker: @unchecked Sendable {
        // All popup lifetimes share one queue; abandoned panels cannot start parallel work.
        private static let queue = DispatchQueue(label: "ai-meter.account-planning", qos: .utility)
        private let lock = NSLock()
        private var pending: (Request, (Result) -> Void)?
        private var running = false
        private var cancelled = false
        #if METER_TESTS
        var beforeCompute: ((UInt64) -> Void)?
        #endif

        func submit(_ request: Request, completion: @escaping (Result) -> Void) {
            lock.lock()
            guard !cancelled else { lock.unlock(); return }
            pending = (request, completion)
            if !running { running = true; Self.queue.async { self.drain() } }
            lock.unlock()
        }

        func cancel() { lock.lock(); cancelled = true; pending = nil; lock.unlock() }
        private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

        private func drain() {
            while true {
                lock.lock()
                guard let (request, completion) = pending else { running = false; lock.unlock(); return }
                pending = nil
                lock.unlock()
                #if METER_TESTS
                beforeCompute?(request.revision)
                #endif
                if isCancelled { continue }
                // Deduplicate raw snapshots before any retained-history sort or capacity join.
                let selected = CapacityOverviewModel.deduplicated(request.inputs.map(\.source))
                let captured = Dictionary(grouping: request.inputs, by: \.source.id)
                let enriched = selected.map { source -> AccountPlanningModel.Input in
                    // The deduplicated observation supplies its own category and cadence.
                    let original = captured[source.id]?.first {
                        $0.source.source == source.source && $0.source.observedAt == source.observedAt
                    }
                    let category = original?.category ?? .uncategorized
                    guard let evidence = request.evidence else {
                        return .init(source: source, category: category, cadence: original?.cadence ?? [:])
                    }
                    var value = source
                    var cadence: [String: [BurnHistory.CadenceHour]] = [:]
                    for entry in source.report.entries {
                        let display = evidence.retainedHistory(source.provider, window: entry, report: source.report,
                            observedAt: source.observedAt, now: request.now)
                        value.history[entry.id] = display.verified.map { .init(sample: $0, provenance: source.identified ? .observed : .providerReading) }
                            + display.legacyAccount.map { .init(sample: $0, provenance: .legacy) }
                        if !source.identified || source.provider == .antigravity {
                            value.history[entry.id, default: []] += display.providerReference.map { .init(sample: $0, provenance: .earlierProvider) }
                        }
                        cadence[entry.id] = evidence.cadenceHours(source.provider, window: entry, report: source.report)
                    }
                    if source.sourceHealthy, source.identified, source.source.local, let read = source.observedAt {
                        value.capacity = evidence.workCapacity(source.provider, report: source.report, updatedAt: read, now: request.now)
                    }
                    return .init(source: value, category: category, cadence: cadence)
                }
                if isCancelled { continue }
                let capacityInputs = enriched.filter { request.scope.includes($0.category) }.map { captured in
                    var source = captured.source
                    let fresh = source.sourceHealthy && source.observedAt.map { (0...600).contains(request.now.timeIntervalSince($0)) } == true
                    if fresh && source.identified && source.source.local {
                        for entry in source.report.entries {
                            source.forecasts[entry.id] = CadenceForecast.make(window: entry.window,
                                hours: captured.cadence[entry.id] ?? [], now: request.now)
                        }
                    }
                    return source
                }
                let capacityClock = request.now.timeIntervalSince1970.isFinite ? request.now : Date(timeIntervalSince1970: 0)
                let capacity = CapacityOverviewModel.make(capacityInputs, now: capacityClock)
                if isCancelled { continue }
                let planning = AccountPlanningModel.make(enriched, now: request.now, scope: request.scope,
                    grouping: request.grouping, scenario: request.scenario, horizon: request.horizon)
                if !isCancelled { completion(Result(capacity: capacity, planning: planning, revision: request.revision)) }
            }
        }
    }
}
