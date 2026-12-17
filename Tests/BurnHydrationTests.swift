import Foundation
import Combine

/// Temporary synthetic metadata only. No scanners, provider reads or canonical cache writes.
@main enum BurnHydrationTests {
    static let origin = Date(timeIntervalSince1970: 1_800_000_000)
    static let hour = Date(timeIntervalSince1970: floor(origin.timeIntervalSince1970 / 3_600) * 3_600)
    typealias Samples = [String: [String: [BurnHistory.Sample]]]
    typealias Cadence = [String: [String: [BurnHistory.CadenceHour]]]

    @MainActor static func main() async throws {
        let cases: [(String, @MainActor () async throws -> Void)] = [
            ("recoveryParity", recoveryParity),
            ("observationsDuringLoading", observationsDuringLoading),
            ("corruptArchivesAndRetry", corruptArchivesAndRetry),
            ("longFailureRemainsBounded", longFailureRemainsBounded),
            ("delayedDuplicateUsesDiskAcceptance", delayedDuplicateUsesDiskAcceptance),
            ("unresolvedThirtyMinuteBoundary", unresolvedThirtyMinuteBoundary),
            ("compactBoundaryHourSurvivesRepair", compactBoundaryHourSurvivesRepair),
            ("sharedSuffixPollingDefaults", sharedSuffixPollingDefaults),
            ("compactPrefixUsesDiskContinuityAnchor", compactPrefixUsesDiskContinuityAnchor),
            ("compactSuffixRetainsItsActualContinuityAnchor", compactSuffixRetainsItsActualContinuityAnchor),
            ("prolongedPrefixRetainsEvidence", prolongedPrefixRetainsEvidence),
            ("inactiveWindowRetainsSessionEvidence", inactiveWindowRetainsSessionEvidence),
            ("publicationRefreshesWithoutNewProviderRead", publicationRefreshesWithoutNewProviderRead),
            ("shutdownConsumesPendingPublication", shutdownConsumesPendingPublication)
        ]
        for (name, run) in cases {
            FileHandle.standardError.write(Data("Burn hydration: \(name)\n".utf8))
            try await run()
        }
        print("Burn hydration: background progress, recovery parity, ordered readings, failure preservation, publication and shutdown passed")
    }

    static func report(_ used: Double, account: String? = "synthetic@example.test", jitter: Double = 0) -> UsageReport {
        UsageReport(entries: [
            UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
                window: RateLimitWindow(usedPercent: used, windowDurationMins: 300,
                    resetsAt: hour.addingTimeInterval(18_000 + jitter).timeIntervalSince1970)),
            UsageEntry(id: "model/sliding", bucketId: "model", bucketName: "Model",
                window: RateLimitWindow(usedPercent: used / 2, windowDurationMins: nil,
                    resetsAt: hour.addingTimeInterval(18_000).timeIntervalSince1970))
        ], plan: "Synthetic", account: account)
    }

    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("burn-hydration-synthetic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        try encoder.encode(value).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    static func bytes(_ url: URL) -> Data { try! Data(contentsOf: url) }
    static func cadenceURL(_ history: URL) -> URL { history.deletingLastPathComponent().appendingPathComponent("burn-cadence.plist") }

    @MainActor static func seed() -> (Samples, Cadence) {
        let seed = BurnHistory(url: nil, now: hour)
        for index in 0...4 {
            seed.record(.claude, report: report(Double(10 + index), jitter: Double(index % 2)),
                        at: hour.addingTimeInterval(Double(index) * 1_800))
            seed.record(.claude, report: report(Double(20 + index), account: "another@example.test"),
                        at: hour.addingTimeInterval(Double(index) * 1_800))
            seed.record(.claude, report: report(Double(30 + index), account: nil),
                        at: hour.addingTimeInterval(Double(index) * 1_800))
        }
        var samples = seed.samples
        // A provider-wide or older account namespace never acquires verified cadence.
        let legacy = [BurnHistory.Sample(time: hour, used: 10, resetsAt: hour.addingTimeInterval(18_000).timeIntervalSince1970),
                      BurnHistory.Sample(time: hour.addingTimeInterval(1_800), used: 20, resetsAt: hour.addingTimeInterval(18_000).timeIntervalSince1970)]
        samples["claude"] = ["main/session": legacy]
        samples["account/claude/legacy@example.test"] = ["main/session": legacy]
        return (samples, seed.cadence)
    }

    @MainActor static func recoveryParity() async throws {
        let (samples, complete) = seed()
        for mode in ["complete", "partial", "missing", "empty"] {
            let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("burn-history.plist")
            try write(samples, to: url)
            var expected = complete, stored = complete
            if mode == "complete" || mode == "partial" {
                for series in complete.keys {
                    for window in complete[series]!.keys {
                        let edges = [BurnHistory.CadenceHour(start: hour.addingTimeInterval(-3_600), points: 7, coveredSeconds: 1_800),
                                     BurnHistory.CadenceHour(start: hour.addingTimeInterval(7_200), points: 9, coveredSeconds: 1_800)]
                        expected[series]![window]! += edges
                        expected[series]![window]!.sort { $0.start < $1.start }
                        if mode == "partial" {
                            stored[series]![window] = stored[series]![window]!.map {
                                .init(start: $0.start, points: 0, coveredSeconds: 0)
                            }
                        }
                        stored[series]![window]! += edges
                        stored[series]![window]!.sort { $0.start < $1.start }
                    }
                }
                try write(stored, to: cadenceURL(url))
            } else if mode == "empty" { try write(Cadence(), to: cadenceURL(url)) }
            // The wall clock cannot discard an inactive account's last measured pace.
            let history = BurnHistory(hydrating: url, now: hour.addingTimeInterval(40 * 86_400))
            await history.waitForHydrationForTests(); history.flush()
            precondition(history.hydrationState == .ready && history.samples == samples)
            precondition(history.cadence == expected, "\(mode) recovery keeps exact hours, edge summaries and ownership")
            precondition(history.cadence["claude"] == nil && history.cadence["account/claude/legacy@example.test"] == nil)
            let once = try Data(contentsOf: cadenceURL(url))
            let restarted = BurnHistory(hydrating: url, now: hour.addingTimeInterval(50 * 86_400))
            await restarted.waitForHydrationForTests(); restarted.flush()
            precondition(restarted.cadence == expected && bytes(cadenceURL(url)) == once,
                         "Restart reconstruction is idempotent")
            for archive in [url, cadenceURL(url)] {
                let permissions = try FileManager.default.attributesOfItem(atPath: archive.path)[.posixPermissions] as! NSNumber
                precondition(permissions.intValue == 0o600, "Hydration persistence remains private")
            }
        }
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let absent = BurnHistory(hydrating: root.appendingPathComponent("burn-history.plist"), now: hour)
        await absent.waitForHydrationForTests(); absent.flush()
        precondition(absent.hydrationState == .ready && absent.samples.isEmpty && absent.cadence.isEmpty,
                     "A first installation is empty, not failed")
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(files.isEmpty, "Missing history alone never publishes an empty replacement")
    }

    @MainActor static func heartbeat() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor static func observationsDuringLoading() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), (samples, cadence) = seed()
        try write(samples, to: url); try write(cadence, to: cadenceURL(url))
        let before = try Data(contentsOf: url), beforeCadence = try Data(contentsOf: cadenceURL(url))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let history = BurnHistory(hydrating: url, now: hour, beforeHydrationForTests: {
            precondition(!Thread.isMainThread, "Archive reads and recovery start on the utility worker")
            entered.signal(); release.wait()
        })
        precondition(entered.wait(timeout: .now() + 5) == .success, "Worker must enter before the hang bound")
        await heartbeat() // This turn completes while the hydration worker is blocked.
        precondition(history.hydrationState == .loading && history.hydrationState.notice != nil)
        history.record(.claude, report: report(15), at: hour.addingTimeInterval(9_000))
        history.record(.claude, report: report(16), at: hour.addingTimeInterval(10_800))
        history.record(.claude, report: report(99), at: hour.addingTimeInterval(9_900)) // Later arrival with an older timestamp.
        precondition(history.samples.isEmpty && history.cadence.isEmpty, "Incomplete loaded evidence is not published")
        precondition(bytes(url) == before && bytes(cadenceURL(url)) == beforeCadence,
                     "Loading cannot overwrite retained history")
        let reference = BurnHistory(url: url, now: hour)
        reference.record(.claude, report: report(15), at: hour.addingTimeInterval(9_000))
        reference.record(.claude, report: report(16), at: hour.addingTimeInterval(10_800))
        reference.record(.claude, report: report(99), at: hour.addingTimeInterval(9_900))
        reference.flush()
        // Restore originals: the reference is an explicit temporary-file tool, never canonical history.
        try before.write(to: url); try beforeCadence.write(to: cadenceURL(url))
        release.signal(); await history.waitForHydrationForTests(); history.flush()
        precondition(history.samples == reference.samples && history.cadence == reference.cadence,
                     "Worker publication replays accepted readings in arrival order without losing other accounts")
        let restarted = BurnHistory(url: url, now: hour.addingTimeInterval(10_800)); restarted.flush()
        precondition(restarted.samples == history.samples && restarted.cadence == history.cadence)
    }

    @MainActor static func corruptArchivesAndRetry() async throws {
        let (samples, originalCadence) = seed(), corrupt = Data("synthetic corrupt archive".utf8)
        var cadence = originalCadence
        for series in cadence.keys {
            for window in cadence[series]!.keys {
                cadence[series]![window]!.insert(.init(start: hour.addingTimeInterval(-86_400), points: 2, coveredSeconds: 3_600), at: 0)
            }
        }
        let readAt = hour.addingTimeInterval(7_200)
        precondition(BurnEvidence(samples: samples, cadence: cadence).workCapacity(.claude, report: report(14), updatedAt: readAt, now: readAt) != nil,
                     "The synthetic complete archive qualifies; failure must explicitly gate this estimate")
        for broken in ["samples", "cadence"] {
            let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("burn-history.plist")
            try write(samples, to: url); try write(cadence, to: cadenceURL(url))
            let brokenURL = broken == "samples" ? url : cadenceURL(url)
            try corrupt.write(to: brokenURL)
            let initialSamples = try Data(contentsOf: url), initialCadence = try Data(contentsOf: cadenceURL(url))
            let history = BurnHistory(hydrating: url, now: hour.addingTimeInterval(7_200))
            await history.waitForHydrationForTests()
            precondition(history.hydrationState == .failed && history.hydrationState.notice != nil)
            precondition(history.cadenceHours(.claude, window: report(14).entries[0], report: report(14)).isEmpty)
            precondition(history.workCapacity(.claude, report: report(14), updatedAt: readAt, now: readAt) == nil)
            history.record(.claude, report: report(15), at: hour.addingTimeInterval(9_000)); history.flush()
            precondition(bytes(url) == initialSamples && bytes(cadenceURL(url)) == initialCadence,
                         "Failed hydration preserves every original archive byte, including after recording and shutdown")
            if broken == "samples" { try write(samples, to: url) } else { try write(cadence, to: cadenceURL(url)) }
            history.retryHydration(now: hour.addingTimeInterval(9_000))
            history.record(.claude, report: report(16), at: hour.addingTimeInterval(10_800))
            await history.waitForHydrationForTests(); history.flush()
            // Independently use the established synchronous archive path on another temporary copy.
            let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
            let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
            try write(samples, to: expectedURL); try write(cadence, to: cadenceURL(expectedURL))
            let expected = BurnHistory(url: expectedURL, now: hour)
            expected.record(.claude, report: report(15), at: hour.addingTimeInterval(9_000))
            expected.record(.claude, report: report(16), at: hour.addingTimeInterval(10_800)); expected.flush()
            precondition(history.hydrationState == .ready && history.samples == expected.samples && history.cadence == expected.cadence,
                         "Explicit retry restores saved evidence and all unpersisted accepted readings")
        }
    }

    @MainActor static func delayedDuplicateUsesDiskAcceptance() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), (samples, cadence) = seed()
        try write(samples, to: url); try write(cadence, to: cadenceURL(url))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let history = BurnHistory(hydrating: url, now: hour, beforeHydrationForTests: { entered.signal(); release.wait() })
        precondition(entered.wait(timeout: .now() + 5) == .success)
        let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
        let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
        try write(samples, to: expectedURL); try write(cadence, to: cadenceURL(expectedURL))
        let expected = BurnHistory(url: expectedURL, now: hour)
        for (used, offset) in [(14.0, 7_210.0), (15.0, 7_260.0), (16.0, 7_800.0)] {
            history.record(.claude, report: report(used), at: hour.addingTimeInterval(offset))
            expected.record(.claude, report: report(used), at: hour.addingTimeInterval(offset))
        }
        expected.flush(); release.signal(); await history.waitForHydrationForTests(); history.flush()
        precondition(history.samples == expected.samples && history.cadence == expected.cadence,
                     "A pre-load duplicate is checked against the disk tail before subsequent cadence is replayed")
    }

    @MainActor static func unresolvedThirtyMinuteBoundary() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), tail = hour.addingTimeInterval(300)
        let seed = BurnHistory(url: nil, now: tail)
        seed.record(.claude, report: report(10), at: tail)
        try write(seed.samples, to: url); try write(seed.cadence, to: cadenceURL(url))
        let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
        let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
        try write(seed.samples, to: expectedURL); try write(seed.cadence, to: cadenceURL(expectedURL))
        let expected = BurnHistory(url: expectedURL, now: tail)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let history = BurnHistory(hydrating: url, now: tail, beforeHydrationForTests: { entered.signal(); release.wait() })
        precondition(entered.wait(timeout: .now() + 5) == .success)
        for seconds in [10.0, 1_800.0] {
            history.record(.claude, report: report(10), at: tail.addingTimeInterval(seconds))
            expected.record(.claude, report: report(10), at: tail.addingTimeInterval(seconds))
        }
        expected.flush()
        release.signal(); await history.waitForHydrationForTests(); history.flush()
        precondition(history.samples == expected.samples && history.cadence == expected.cadence,
                     "An unresolved T+10 duplicate cannot suppress the disk-valid T+1800 zero-use observation")
        precondition(history.samples.values.flatMap { $0.values }.allSatisfy { $0.count == 2 })
        let windows = history.cadence.values.flatMap { $0.values }
        for hours in windows {
            precondition(hours.count == 1)
            precondition(hours[0].points == 0 && hours[0].coveredSeconds == 1_800)
        }
    }

    @MainActor static func compactBoundaryHourSurvivesRepair() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), tail = hour.addingTimeInterval(300)
        let seed = BurnHistory(url: nil, now: tail)
        seed.record(.claude, report: report(10), at: tail)
        let savedSamples = seed.samples, savedCadence = seed.cadence
        let corrupt = Data("synthetic unreadable sample archive".utf8)
        try corrupt.write(to: url); try write(savedCadence, to: cadenceURL(url))
        let history = BurnHistory(hydrating: url, now: tail)
        await history.waitForHydrationForTests()
        precondition(history.hydrationState == .failed)
        let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
        let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
        try write(savedSamples, to: expectedURL); try write(savedCadence, to: cadenceURL(expectedURL))
        let expected = BurnHistory(url: expectedURL, now: tail)
        for (used, offset) in [(10.0, 10.0), (11.0, 600.0), (12.0, 1_200.0), (13.0, 1_800.0)] {
            history.record(.claude, report: report(used), at: tail.addingTimeInterval(offset))
            expected.record(.claude, report: report(used), at: tail.addingTimeInterval(offset))
        }
        // Advance beyond sample retention while keeping the first hour inside cadence
        // retention. All intervals use the real synchronous recording rules.
        for index in 1...10 * 48 {
            let date = hour.addingTimeInterval(3_600 + Double(index) * 1_800)
            let value = longFailureReport(index, date: date)
            history.record(.claude, report: value, at: date)
            expected.record(.claude, report: value, at: date)
        }
        expected.flush()
        let compact = history.recoveryCountsForTests
        precondition(compact.windows == 2 && compact.samples <= 2 * (8 * 48 + 1) && compact.hours <= 2 * 840,
                     "The two unresolved initial alternatives compact independently within existing retention horizons")
        precondition(bytes(url) == corrupt, "Unknown disk boundaries never overwrite unreadable samples")
        try write(savedSamples, to: url)
        let now = hour.addingTimeInterval(3_600 + Double(10 * 48) * 1_800)
        history.retryHydration(now: now)
        await history.waitForHydrationForTests(); history.flush()
        precondition(history.samples == expected.samples && history.cadence == expected.cadence,
                     "Repair retains valid post-tail cadence in the saved tail's hour after the duplicate and bulk samples compact")
        let baselineHours = expected.cadence.values.flatMap { $0.values }.flatMap { $0 }.filter { $0.start == hour }
        precondition(baselineHours.contains { $0.points > 0 && $0.coveredSeconds > 0 }, "The boundary hour must contain measured cadence")
        let actualHours = history.cadence.values.flatMap { $0.values }.flatMap { $0 }.filter { $0.start == hour }
        precondition(actualHours.sorted { ($0.points, $0.coveredSeconds) < ($1.points, $1.coveredSeconds) }
                     == baselineHours.sorted { ($0.points, $0.coveredSeconds) < ($1.points, $1.coveredSeconds) },
                     "Boundary cadence has exact normal-acceptance points and covered seconds")
    }

    @MainActor static func sharedSuffixPollingDefaults() async throws {
        // Provider.refreshInterval is the production cadence; 30 seconds is an explicitly
        // synthetic boundary stress case, followed by normal half-hour changed readings.
        let cases: [(Provider, TimeInterval, String)] = [(.codex, Provider.codex.refreshInterval, "Codex default"),
            (.claude, Provider.claude.refreshInterval, "Claude default"), (.claude, 30, "Synthetic 30s boundary stress")]
        for (provider, interval, label) in cases {
            let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("burn-history.plist"), tail = hour.addingTimeInterval(300)
            let seed = BurnHistory(url: nil, now: tail)
            let initial = UsageReport(entries: [report(10).entries[0]], plan: "Synthetic", account: "synthetic@example.test")
            seed.record(provider, report: initial, at: tail)
            let savedSamples = seed.samples, savedCadence = seed.cadence
            try Data("synthetic unreadable samples".utf8).write(to: url); try write(savedCadence, to: cadenceURL(url))
            let history = BurnHistory(hydrating: url, now: tail)
            await history.waitForHydrationForTests()
            let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
            let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
            try write(savedSamples, to: expectedURL); try write(savedCadence, to: cadenceURL(expectedURL))
            let expected = BurnHistory(url: expectedURL, now: tail)
            let first = tail.addingTimeInterval(10), prefixCount = Int(1_800 / interval)
            for index in 0...prefixCount {
                let date = first.addingTimeInterval(Double(index) * interval)
                history.record(provider, report: initial, at: date)
                expected.record(provider, report: initial, at: date)
            }
            precondition(history.recoveryBoundaryForTests.choices == prefixCount + 1,
                         "\(label): the bounded acceptance capsule contains the actual initial alternatives")
            precondition(history.recoveryWorkForTests.bulkArchives == 1,
                         "\(label): alternatives share one retained sample/cadence stream")
            let changedAt = first.addingTimeInterval(1_800 + interval)
            let changed = UsageReport(entries: [UsageEntry(id: initial.entries[0].id, bucketId: initial.entries[0].bucketId,
                bucketName: initial.entries[0].bucketName, window: RateLimitWindow(usedPercent: 11, windowDurationMins: 300,
                    resetsAt: initial.entries[0].window.resetsAt))], plan: initial.plan, account: initial.account)
            history.record(provider, report: changed, at: changedAt)
            expected.record(provider, report: changed, at: changedAt)
            let afterConvergence = history.recoveryWorkForTests
            precondition(afterConvergence.convergedWindows == 1 && history.recoveryBoundaryForTests.liveStates == 0,
                         "\(label): a common changed reading collapses all live acceptance/continuity states")
            let prefixHours = history.recoveryBoundaryForTests.prefixHours
            let bulkInterval: TimeInterval = interval == 30 ? 1_800 : interval
            let bulkCount = Int(10 * 86_400 / bulkInterval)
            for index in 1...bulkCount {
                let date = changedAt.addingTimeInterval(Double(index) * bulkInterval)
                let value = longFailureReport(index, date: date)
                history.record(provider, report: value, at: date)
                expected.record(provider, report: value, at: date)
            }
            expected.flush()
            let afterBulk = history.recoveryWorkForTests
            precondition(afterBulk.bulkArchives == 1 && afterBulk.stateAdvances == afterConvergence.stateAdvances &&
                         afterBulk.bulkPasses - afterConvergence.bulkPasses == bulkCount,
                         "\(label): each suffix reading traverses exactly one bulk archive and zero candidate histories")
            precondition(history.recoveryBoundaryForTests.prefixHours == prefixHours &&
                         history.recoveryPrefixForTests.samples <= prefixCount + 2 && history.recoveryPrefixForTests.activeWindows == 0,
                         "\(label): one initial continuity capsule closes before the shared long suffix and never duplicates its samples")
            precondition(history.recoveryCountsForTests.samples <= Int(8 * 86_400 / bulkInterval) + 1 &&
                         history.recoveryCountsForTests.hours <= 840 + prefixHours,
                         "\(label): retained bulk samples and cadence exist once, plus only the fixed initial capsule")
            try write(savedSamples, to: url)
            let now = changedAt.addingTimeInterval(Double(bulkCount) * bulkInterval)
            history.retryHydration(now: now)
            await history.waitForHydrationForTests(); history.flush()
            precondition(history.samples == expected.samples && history.cadence == expected.cadence,
                         "\(label): capsule resolution and shared suffix exactly match synchronous normal recording")
        }
    }

    @MainActor static func compactPrefixUsesDiskContinuityAnchor() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), tail = hour.addingTimeInterval(300)
        let seed = BurnHistory(url: nil, now: tail)
        func value(_ used: Double, jitter: Double) -> UsageReport {
            let entry = report(used, jitter: jitter).entries[0]
            return UsageReport(entries: [entry], plan: "Synthetic", account: "synthetic@example.test")
        }
        seed.record(.claude, report: value(10, jitter: 0), at: tail)
        seed.record(.claude, report: value(11, jitter: 1), at: tail.addingTimeInterval(60))
        let savedSamples = seed.samples, savedCadence = seed.cadence
        let corrupt = Data("synthetic unreadable sample history".utf8)
        try corrupt.write(to: url); try write(savedCadence, to: cadenceURL(url))
        let history = BurnHistory(hydrating: url, now: tail)
        await history.waitForHydrationForTests()
        let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
        let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
        try write(savedSamples, to: expectedURL); try write(savedCadence, to: cadenceURL(expectedURL))
        let expected = BurnHistory(url: expectedURL, now: tail)
        for (used, seconds, jitter) in [(12.0, 120.0, 1.0), (13.0, 180.0, 2.0)] {
            history.record(.claude, report: value(used, jitter: jitter), at: tail.addingTimeInterval(seconds))
            expected.record(.claude, report: value(used, jitter: jitter), at: tail.addingTimeInterval(seconds))
        }
        let later = tail.addingTimeInterval(10 * 86_400), advanced = value(14, jitter: 10 * 86_400)
        history.record(.claude, report: advanced, at: later)
        expected.record(.claude, report: advanced, at: later); expected.flush()
        precondition(expected.samples.values.flatMap { $0.values }.allSatisfy { $0.count == 1 },
                     "Same-window advancement actually compacts the disputed original samples")
        precondition(bytes(url) == corrupt, "Compaction preserves unreadable canonical bytes")
        try write(savedSamples, to: url)
        history.retryHydration(now: later)
        await history.waitForHydrationForTests(); history.flush()
        precondition(history.hydrationState == .ready && history.samples == expected.samples && history.cadence == expected.cadence,
                     "Compacted reset jitter replays against disk anchor R, rather than session anchor R+1")
        let measured = history.cadence.values.flatMap { $0.values }.flatMap { $0 }.filter { $0.start == hour }
        precondition(measured.count == 1 && measured[0].points == 2 && measured[0].coveredSeconds == 120,
                     "R+2 is outside the original anchored run: retain 2 points/120 seconds, never 3/180")
        let restarted = BurnHistory(url: url, now: later); restarted.flush()
        precondition(restarted.samples == expected.samples && restarted.cadence == expected.cadence,
                     "Exact continuity survives normal synchronous restart recovery")
    }

    @MainActor static func compactSuffixRetainsItsActualContinuityAnchor() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), tail = hour.addingTimeInterval(300)
        func value(_ used: Double, jitter: Double) -> UsageReport {
            UsageReport(entries: [report(used, jitter: jitter).entries[0]], plan: "Synthetic", account: "synthetic@example.test")
        }
        let seed = BurnHistory(url: nil, now: tail)
        seed.record(.claude, report: value(10, jitter: -1), at: tail)
        let savedSamples = seed.samples, savedCadence = seed.cadence
        let corrupt = Data("synthetic unreadable sample history".utf8)
        try corrupt.write(to: url); try write(savedCadence, to: cadenceURL(url))
        let history = BurnHistory(hydrating: url, now: tail)
        await history.waitForHydrationForTests()
        let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
        let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
        try write(savedSamples, to: expectedURL); try write(savedCadence, to: cadenceURL(expectedURL))
        let expected = BurnHistory(url: expectedURL, now: tail)
        for index in 0...4 {
            let date = tail.addingTimeInterval(Double(index + 1) * 60)
            let reading = value(Double(11 + index), jitter: Double(index))
            history.record(.claude, report: reading, at: date)
            expected.record(.claude, report: reading, at: date)
        }
        precondition(history.recoveryPrefixForTests.activeWindows == 1,
                     "Adjacent R through R+4 jitter does not establish a disk-independent run anchor")
        let later = tail.addingTimeInterval(10 * 86_400)
        // Advance this same window, so its complete original suffix really leaves the
        // live eight-day sample list; another account would not exercise this loss.
        let advanced = value(16, jitter: 10 * 86_400)
        history.record(.claude, report: advanced, at: later)
        expected.record(.claude, report: advanced, at: later); expected.flush()
        precondition(expected.samples.values.flatMap { $0.values }.allSatisfy { $0.count == 1 },
                     "The normal recorder has actually compacted every disputed original sample")
        precondition(bytes(url) == corrupt, "Suffix compaction preserves unreadable bytes")
        try write(savedSamples, to: url)
        history.retryHydration(now: later)
        await history.waitForHydrationForTests(); history.flush()
        precondition(history.hydrationState == .ready && history.samples == expected.samples && history.cadence == expected.cadence,
                     "Disk R-1 and session R through R+4 replay with their actual anchors after same-window compaction")
        let measured = history.cadence.values.flatMap { $0.values }.flatMap { $0 }.filter { $0.start == hour }
        precondition(measured.count == 1 && measured[0].points == 3 && measured[0].coveredSeconds == 180,
                     "Disk R-1 to R, R+1 to R+2, and R+3 to R+4 contribute exactly 3 points/180 seconds")
        let restarted = BurnHistory(url: url, now: later); restarted.flush()
        precondition(restarted.samples == expected.samples && restarted.cadence == expected.cadence,
                     "The repaired compacted cadence survives synchronous restart")
    }

    @MainActor static func prolongedPrefixRetainsEvidence() async throws {
        for days in [10, 36] {
            let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("burn-history.plist")
            func value(_ used: Double) -> UsageReport {
                UsageReport(entries: [UsageEntry(id: "main/long", bucketId: "main", bucketName: "Main",
                    window: RateLimitWindow(usedPercent: used, windowDurationMins: nil,
                        resetsAt: hour.addingTimeInterval(90 * 86_400).timeIntervalSince1970))],
                    plan: "Synthetic", account: "synthetic@example.test")
            }
            let seed = BurnHistory(url: nil, now: hour)
            seed.record(.claude, report: value(10), at: hour)
            let savedSamples = seed.samples, savedCadence = seed.cadence
            let corrupt = Data("synthetic unreadable sample history".utf8)
            try corrupt.write(to: url); try write(savedCadence, to: cadenceURL(url))
            let originalCadence = bytes(cadenceURL(url))
            let history = BurnHistory(hydrating: url, now: hour)
            await history.waitForHydrationForTests()
            let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
            let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
            try write(savedSamples, to: expectedURL); try write(savedCadence, to: cadenceURL(expectedURL))
            let expected = BurnHistory(url: expectedURL, now: hour)
            for index in 1...(days * 48) {
                let date = hour.addingTimeInterval(Double(index) * 1_800)
                let reading = value(11 + Double(index) / 100)
                history.record(.claude, report: reading, at: date)
                expected.record(.claude, report: reading, at: date)
            }
            expected.flush()
            precondition(history.recoveryPrefixForTests.activeWindows == 1 &&
                         history.recoveryPrefixForTests.samples <= 35 * 48 + 1,
                         "Synthetic long unknown-duration run retains one prefix bounded to thirty-five days")
            precondition(bytes(url) == corrupt && bytes(cadenceURL(url)) == originalCadence,
                         "Unresolved long continuity never overwrites unreadable archives")
            try write(savedSamples, to: url)
            let repairedSamples = bytes(url)
            history.retryHydration(now: hour.addingTimeInterval(Double(days) * 86_400))
            await history.waitForHydrationForTests(); history.flush()
            if days == 10 {
                precondition(history.hydrationState == .ready && history.samples == expected.samples && history.cadence == expected.cadence,
                             "Prefix evidence moves before eight-day live trimming and exactly preserves normal cadence")
            } else {
                precondition(history.hydrationState == .failed && bytes(url) == repairedSamples && bytes(cadenceURL(url)) == originalCadence,
                             "Expired unresolved prefix remains explicitly unavailable after repair, with no destructive save")
            }
        }
    }

    @MainActor static func inactiveWindowRetainsSessionEvidence() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist")
        let seed = BurnHistory(url: nil, now: hour)
        seed.record(.claude, report: report(10), at: hour)
        let savedSamples = seed.samples, savedCadence = seed.cadence
        let corrupt = Data("synthetic unreadable samples".utf8)
        try corrupt.write(to: url); try write(savedCadence, to: cadenceURL(url))
        let history = BurnHistory(hydrating: url, now: hour)
        await history.waitForHydrationForTests()
        let expected = BurnHistory(evidenceForTests: .init(samples: savedSamples, cadence: savedCadence))
        for (used, seconds, jitter) in [(11.0, 60.0, 0.0), (12.0, 120.0, 0.0),
                                         (13.0, 180.0, 60.0), (14.0, 240.0, 60.0)] {
            let date = hour.addingTimeInterval(seconds), value = report(used, jitter: jitter)
            history.record(.claude, report: value, at: date)
            expected.record(.claude, report: value, at: date)
        }
        let later = hour.addingTimeInterval(40 * 86_400), other = report(5, account: "other@example.test")
        history.record(.claude, report: other, at: later)
        expected.record(.claude, report: other, at: later)
        precondition(bytes(url) == corrupt, "Another account cannot cause replacement of the unreadable archive")
        try write(savedSamples, to: url)
        history.retryHydration(now: later)
        await history.waitForHydrationForTests(); history.flush()
        precondition(history.hydrationState == .ready && history.samples == expected.samples && history.cadence == expected.cadence,
                     "Another account's forty-day advance preserves the inactive window's last samples, prefix and cadence")
    }

    static func longFailureReport(_ index: Int, date: Date) -> UsageReport {
        let reset = hour.timeIntervalSince1970 + ceil((date.timeIntervalSince1970 - hour.timeIntervalSince1970) / 18_000) * 18_000
        return UsageReport(entries: [UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
            window: RateLimitWindow(usedPercent: Double(index % 10), windowDurationMins: 300, resetsAt: reset))],
            plan: "Synthetic", account: "synthetic@example.test")
    }

    @MainActor static func longFailureRemainsBounded() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), corrupt = Data("synthetic unreadable cadence".utf8)
        let (samples, cadence) = seed()
        try write(samples, to: url); try corrupt.write(to: cadenceURL(url))
        let originalSamples = bytes(url)
        let history = BurnHistory(hydrating: url, now: hour)
        await history.waitForHydrationForTests()
        let expectedRoot = try directory(); defer { try? FileManager.default.removeItem(at: expectedRoot) }
        let expectedURL = expectedRoot.appendingPathComponent("burn-history.plist")
        try write(samples, to: expectedURL); try write(cadence, to: cadenceURL(expectedURL))
        let expected = BurnHistory(url: expectedURL, now: hour)
        let endIndex = 40 * 48
        for index in 1...endIndex {
            let date = hour.addingTimeInterval(7_200 + Double(index) * 1_800)
            let value = longFailureReport(index, date: date)
            history.record(.claude, report: value, at: date)
            expected.record(.claude, report: value, at: date)
        }
        expected.flush()
        let retained = history.recoveryCountsForTests
        precondition(retained.windows == 1 && retained.samples <= 8 * 48 + 1 && retained.hours <= 840,
                     "Forty days of accepted reads compact into eight days of samples and at most thirty-five days of cadence")
        let lastDate = hour.addingTimeInterval(7_200 + Double(endIndex) * 1_800)
        let last = longFailureReport(endIndex, date: lastDate)
        for index in 0..<10_000 {
            history.record(.claude, report: last, at: lastDate.addingTimeInterval(1)) // Unchanged before thirty minutes.
            history.record(.claude, report: last, at: lastDate.addingTimeInterval(-1)) // Older arrival.
            let invalid = UsageReport(entries: [UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
                window: RateLimitWindow(usedPercent: index % 2 == 0 ? .nan : .infinity, windowDurationMins: 300, resetsAt: nil))],
                plan: "Synthetic", account: "synthetic@example.test")
            precondition(invalid.entries[0].window.usedPercent == nil, "The invalid fixture must survive input normalization as absent usage")
            history.record(.claude, report: invalid, at: lastDate.addingTimeInterval(60))
            history.record(.claude, report: last, at: Date(timeIntervalSince1970: .infinity))
        }
        precondition(history.recoveryCountsForTests == retained,
                     "Invalid, unchanged and out-of-order polls do not allocate a recovery backlog")
        for _ in 0..<4 {
            history.retryHydration(now: lastDate)
            history.retryHydration(now: lastDate) // Single-flight retry cannot queue another load.
            await history.waitForHydrationForTests(); history.flush()
            precondition(history.hydrationState == .failed && history.recoveryCountsForTests == retained)
            precondition(bytes(url) == originalSamples && bytes(cadenceURL(url)) == corrupt,
                         "Repeated failed retries preserve the original bytes and compact session size")
        }
        // Stop accumulated retry merging on its utility queue. MainActor must advance and
        // accept another reading; its changed revision must prevent the older result publishing.
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        history.pauseReplayForTests { entered.signal(); release.wait() }
        try write(cadence, to: cadenceURL(url))
        history.retryHydration(now: lastDate)
        precondition(entered.wait(timeout: .now() + 5) == .success)
        await heartbeat()
        precondition(history.hydrationState == .loading)
        let nextDate = lastDate.addingTimeInterval(1_800), next = longFailureReport(endIndex + 1, date: nextDate)
        history.record(.claude, report: next, at: nextDate)
        expected.record(.claude, report: next, at: nextDate); expected.flush()
        history.pauseReplayForTests {} // Revision replay runs without the original one-time barrier.
        release.signal(); await history.waitForHydrationForTests(); history.flush()
        precondition(history.hydrationState == .ready && history.recoveryCountsForTests == (0, 0, 0))
        precondition(history.samples == expected.samples && history.cadence == expected.cadence,
                     "Repair preserves retained accepted samples, older compacted cadence and a reading accepted during worker replay")
        let restarted = BurnHistory(url: url, now: nextDate); restarted.flush()
        precondition(restarted.samples == expected.samples && restarted.cadence == expected.cadence)
    }

    @MainActor static func fixture(history: BurnHistory, prefs: UserDefaults) -> MeterStore {
        prefs.set(["claude"], forKey: "enabledProviders")
        let activity = ActivityStore(accounts: AccountCache(preferences: prefs), preferences: prefs, cacheDirectory: nil,
            scanLocal: { _ in preconditionFailure("Forbidden scanner") },
            readCodexUsage: { preconditionFailure("Forbidden account-history request") },
            readCursor: { _ in preconditionFailure("Forbidden Cursor request") })
        let forbidden: () async throws -> UsageReport = { preconditionFailure("Forbidden provider request") }
        return MeterStore(preferences: prefs, readers: Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, forbidden) }), activity: activity,
            renewal: SignInRenewal(run: { _ in preconditionFailure("Forbidden renewal") }),
            promoFeed: PromoFeed(fetch: { preconditionFailure("Forbidden promotion request") }), burn: history,
            officialUpdates: OfficialUpdates(cacheURL: nil, fetch: { _ in preconditionFailure("Forbidden news request") }),
            sync: SyncClient(ownID: "synthetic-device", cacheDirectory: nil, overrides: UserOverrides()), overrides: UserOverrides())
    }

    @MainActor static func publicationRefreshesWithoutNewProviderRead() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), (samples, cadence) = seed()
        try write(samples, to: url); try write(cadence, to: cadenceURL(url))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let history = BurnHistory(hydrating: url, now: hour, beforeHydrationForTests: { entered.signal(); release.wait() })
        precondition(entered.wait(timeout: .now() + 5) == .success)
        let suite = "AIMeter.BurnHydration.\(UUID().uuidString)", prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let store = fixture(history: history, prefs: prefs), meter = store.meter(.claude), readAt = hour.addingTimeInterval(7_200)
        store.now = readAt; meter.report = report(14); meter.updatedAt = readAt
        var publications = 0
        store.onChange = { publications += 1 }
        let device: [String: Any] = ["id": "synthetic-device", "name": "Synthetic", "platform": "macos"]
        let before = SnapshotWriter.document(store, now: readAt, device: device)
        precondition((before["burn_history"] as? [String: Any])?["status"] as? String == "loading")
        let controller = AccountPlanningController()
        var captures = 0
        let change = history.objectWillChange.sink {
            controller.captureAfterChange { captures += 1 }
        }
        release.signal(); await history.waitForHydrationForTests(); await heartbeat()
        let after = SnapshotWriter.document(store, now: readAt, device: device)
        precondition(after["burn_history"] == nil && publications == 1 && captures == 1,
                     "Hydration completion invalidates store export and the existing planning capture path")
        precondition(store.now == readAt && meter.updatedAt == readAt && meter.report?.entries == report(14).entries,
                     "Hydration never creates a provider success timestamp, refill or quota change")
        withExtendedLifetime(change) {}
        history.flush()
    }

    @MainActor static func shutdownConsumesPendingPublication() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("burn-history.plist"), (samples, cadence) = seed()
        try write(samples, to: url); try write(cadence, to: cadenceURL(url))
        let history = BurnHistory(hydrating: url, now: hour)
        var completions = 0; history.onHydrationChange = { completions += 1 }
        history.record(.claude, report: report(15), at: hour.addingTimeInterval(9_000))
        history.flush() // MainActor has not yielded to the worker's publication callback.
        precondition(history.hydrationState == .ready && completions == 1)
        let expected = history.samples, expectedCadence = history.cadence
        await heartbeat()
        precondition(completions == 1 && history.samples == expected && history.cadence == expectedCadence,
                     "The queued older callback cannot publish again after shutdown consumes its identity")
        let restarted = BurnHistory(url: url, now: hour); restarted.flush()
        precondition(restarted.samples == expected && restarted.cadence == expectedCadence,
                     "Orderly shutdown waits for hydration and retains accepted readings")
    }
}
