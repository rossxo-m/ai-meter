import Foundation

/// Synthetic JSON exercises live ingestion and the real MeterStore subscription.
/// No test assigns or directly invokes an onSuccessfulRead callback.
enum PeerClockTests {
    static let origin = Date(timeIntervalSince1970: 1_800_000_000)
    static let receipt = origin.addingTimeInterval(5)
    static let host = "100.64.0.2"
    static let peerID = "synthetic-peer-clock"

    @MainActor final class Clock {
        var value: Date
        var reads = 0
        init(_ value: Date) { self.value = value }
        func read() -> Date { reads += 1; return value }
    }

    @MainActor final class Fixture {
        let suite = "AIMeter.PeerClock.\(UUID().uuidString)"
        let preferences: UserDefaults
        let clock: Clock
        let sync: SyncClient
        let activity: ActivityStore
        let store: MeterStore

        init(initialReceipt: Date = receipt, cacheDirectory: URL? = nil) {
            preferences = UserDefaults(suiteName: suite)!
            preferences.set(["codex"], forKey: "enabledProviders")
            preferences.set("peer:\(peerID)", forKey: "activityDeviceScope")
            let clock = Clock(initialReceipt)
            self.clock = clock
            sync = SyncClient(ownID: "synthetic-receiver-clock", cacheDirectory: cacheDirectory,
                              clock: { clock.read() }, overrides: UserOverrides())
            activity = ActivityStore(accounts: AccountCache(preferences: preferences),
                preferences: preferences, cacheDirectory: nil,
                scanLocal: { _ in preconditionFailure("Local logs must not be read") },
                readCodexUsage: { preconditionFailure("Account history must not be requested") },
                readCursor: { _ in preconditionFailure("Cursor must not be requested") },
                clock: { preconditionFailure("Local activity must not be refreshed") })
            let forbiddenQuota: () async throws -> UsageReport = {
                preconditionFailure("Provider quota must not be requested")
            }
            let readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, forbiddenQuota) })
            store = MeterStore(preferences: preferences, readers: readers, activity: activity,
                promoFeed: PromoFeed(fetch: { preconditionFailure("Promotions must not be requested") }),
                burn: BurnHistory(url: nil), officialUpdates: OfficialUpdates(cacheURL: nil), sync: sync)
            store.now = origin
        }

        func cleanup() { preferences.removePersistentDomain(forName: suite) }

        func assess(through: Date) -> ActivityCoverageAssessment {
            activity.coverage(enabled: [.codex], since: origin.addingTimeInterval(-30), through: through,
                              bucketMinutes: 1440, now: store.now)
        }

        var accountSummary: AccountPoolSummary {
            AccountPoolSummary(accounts: store.codexAccounts.accounts, current: nil,
                               currentFresh: false, now: store.now)
        }
    }

    static func evidence(through: Date, partial: Bool = false) -> ActivityCoverage {
        let run = ActivityCoverageInterval(since: origin.addingTimeInterval(-60), through: through)
        return .init(status: partial ? "partial" : "complete",
                     reason: partial ? "Synthetic incomplete source" : nil,
                     dailyIntervals: [run], hourlyIntervals: [run], fineIntervals: [run])
    }

    static func document(generatedAt: Date, coverage: ActivityCoverage? = nil,
                         accountAt: Date? = nil, sourceHealthy: Bool = true,
                         qualifiedHistory: Bool = true) throws -> Data {
        let formatter = ISO8601DateFormatter()
        var activity: [String: Any] = [:]
        if let coverage {
            activity["device_coverage"] = ["codex": coverage.snapshot]
            if qualifiedHistory {
                // Daily coverage requires a supplied qualified full set, including an idle one.
                activity["day_history_version"] = 1
                activity["device_day_history"] = ["codex": ["daySchema": 1, "days": [:],
                    "projects": [:], "dailyTotalsOnly": [:], "dayBuckets": [:]]]
                activity["device_day_coverage"] = ["codex": coverage.snapshot]
            }
        }
        var providers: [[String: Any]] = []
        if let accountAt {
            providers = [["provider": "codex", "status": sourceHealthy ? "ok" : "error", "account": "fixture@example.invalid",
                "updated_at": formatter.string(from: accountAt),
                "windows": [["id": "codex/primary", "bucket": "codex", "used_pct": 25,
                    "duration_min": 300, "resets_at": formatter.string(from: origin.addingTimeInterval(3600))]]]]
        }
        return try JSONSerialization.data(withJSONObject: [
            "schema": "ai-meter.snapshot/1", "generated_at": formatter.string(from: generatedAt),
            "device": ["id": peerID, "name": "Synthetic peer", "platform": "synthetic"],
            "activity": activity, "providers": providers
        ])
    }

    @MainActor static func run() async throws {
        try await adoptionAdvancesClock()
        try await legacyDailyCoverageRemainsUnknown()
        try await rejectedInputPreservesClock()
        try await smallPeerClockSkewIsAccepted()
        try await correctedPeerClockIsAccepted()
        try await failedSourceRetainsReportedQuota()
        try await futureAccountDoesNotChooseClock()
        try await rollbackInvalidatesRetainedReadings()
        try await loadingArchiveDoesNotCompleteARead()
        print("Peer receipt-clock tests passed.")
    }

    @MainActor static func adoptionAdvancesClock() async throws {
        for partial in [false, true] {
            let fixture = Fixture()
            defer { fixture.cleanup() }
            let sourceTime = origin.addingTimeInterval(2)
            let sourceEvidence = evidence(through: sourceTime, partial: partial)
            let payload = try document(generatedAt: sourceTime, coverage: sourceEvidence, accountAt: sourceTime)
            let accepted = await fixture.sync.ingestAsync(payload, from: host,
                                                          fetchedAt: origin.addingTimeInterval(3))
            precondition(accepted && fixture.sync.peerIDByHost[host] == peerID)
            precondition(fixture.activity.selectedPeers.count == 1 && fixture.store.codexAccounts.accounts.count == 1,
                         "The fixture must exercise actual peer and account adoption")
            precondition(fixture.store.now == receipt,
                         "Asynchronous peer adoption must advance the shared clock before a timer tick")
            precondition(fixture.clock.reads == 1, "An accepted peer must capture its completion clock only once")
            precondition(fixture.store.meters.allSatisfy { $0.now == receipt },
                         "Peer completion must propagate the shared clock to every provider meter")
            precondition(fixture.assess(through: sourceTime).contains(since: origin, through: sourceTime),
                         "Coverage newer than the old display clock must be usable immediately")
            precondition(fixture.accountSummary.fiveHours.known == 1 && fixture.accountSummary.fiveHours.recent == 1,
                         "The synced quota observation must be fresh immediately")
            precondition(fixture.sync.peers[peerID]?.coverage[.codex]?.status == sourceEvidence.status,
                         "Local receipt time cannot relabel partial source evidence as complete")
            precondition(fixture.store.codexAccounts.accounts.first?.updatedAt == sourceTime,
                         "The local display clock cannot rewrite the peer's quota observation timestamp")
            precondition(fixture.sync.peers[peerID]?.fetchedAt == origin.addingTimeInterval(3),
                         "Transport receipt metadata remains independent of the adoption clock")
        }
    }

    @MainActor static func legacyDailyCoverageRemainsUnknown() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let sourceTime = origin.addingTimeInterval(2)
        let payload = try document(generatedAt: sourceTime, coverage: evidence(through: sourceTime),
                                   qualifiedHistory: false)
        let accepted = await fixture.sync.ingestAsync(payload, from: host, fetchedAt: receipt)
        precondition(accepted && fixture.store.now == receipt)
        precondition(fixture.assess(through: sourceTime).intervals.isEmpty,
                     "A newer receipt cannot certify legacy daily boundaries")
        let hourly = fixture.activity.coverage(enabled: [.codex], since: origin, through: sourceTime,
                                               bucketMinutes: 60, now: fixture.store.now)
        precondition(hourly.contains(since: origin, through: sourceTime),
                     "The same legacy report retains its independent UTC detail coverage")
    }

    @MainActor static func rejectedInputPreservesClock() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let tooLate = PeerClock.horizon(after: receipt).addingTimeInterval(1)
        let badInputs = [Data("invalid JSON".utf8),
            try document(generatedAt: tooLate),
            try document(generatedAt: origin, coverage: evidence(through: tooLate))]
        for payload in badInputs {
            let accepted = await fixture.sync.ingestAsync(payload, from: host, fetchedAt: receipt)
            precondition(!accepted && fixture.sync.peers.isEmpty && fixture.sync.lastErrors[host] != nil)
            precondition(fixture.store.now == origin,
                         "Malformed or genuinely future source data cannot signal successful completion")
            precondition(fixture.clock.reads == 0, "Rejected peer data cannot capture a successful receipt time")
        }
    }

    @MainActor static func smallPeerClockSkewIsAccepted() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        // A peer clock two minutes fast stamps its snapshot and coverage after this device's receipt.
        let ahead = receipt.addingTimeInterval(120)
        let payload = try document(generatedAt: ahead, coverage: evidence(through: ahead))
        let accepted = await fixture.sync.ingestAsync(payload, from: host, fetchedAt: receipt)
        precondition(accepted && fixture.sync.peers[peerID] != nil && fixture.sync.lastErrors[host] == nil,
                     "A peer clock within the skew tolerance is accepted")
        precondition(fixture.store.now == receipt, "A fast peer clock never chooses the local clock")
        let edge = PeerClock.horizon(after: receipt)
        let atEdge = try document(generatedAt: edge, coverage: evidence(through: edge))
        let edgeAccepted = await fixture.sync.ingestAsync(atEdge, from: host, fetchedAt: receipt)
        precondition(edgeAccepted, "The tolerance boundary itself is accepted")
    }

    @MainActor static func correctedPeerClockIsAccepted() async throws {
        // The peer's clock runs two minutes fast, then is corrected before the next poll.
        let fastAt = receipt.addingTimeInterval(120)
        let nextReceipt = receipt.addingTimeInterval(60)
        let correctedAt = nextReceipt.addingTimeInterval(-1)
        for restart in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peer-clock-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let seeding = Fixture(cacheDirectory: directory)
            defer { seeding.cleanup() }
            while seeding.sync.historyLoading { await Task.yield() }
            let fast = try document(generatedAt: fastAt)
            let seeded = await seeding.sync.ingestAsync(fast, from: host, fetchedAt: receipt)
            precondition(seeded, "A peer clock within the skew tolerance is accepted")
            await seeding.sync.waitForHistoryForTests()

            // The saved fast stamp must not lock the peer out after a restart either.
            let fixture = restart ? Fixture(cacheDirectory: directory) : seeding
            defer { if restart { fixture.cleanup() } }
            while fixture.sync.historyLoading { await Task.yield() }
            precondition(fixture.sync.peers[peerID]?.generatedAt == fastAt)

            let corrected = try document(generatedAt: correctedAt)
            let accepted = await fixture.sync.ingestAsync(corrected, from: host, fetchedAt: nextReceipt)
            precondition(accepted && fixture.sync.lastErrors[host] == nil
                         && fixture.sync.peers[peerID]?.generatedAt == correctedAt,
                         "A corrected peer clock is accepted although it stamps earlier than the fast snapshot (restart: \(restart))")

            // Behind a snapshot that was not dated ahead of its receipt, an older one is still ignored.
            let older = try document(generatedAt: correctedAt.addingTimeInterval(-10))
            let olderAccepted = await fixture.sync.ingestAsync(older, from: host, fetchedAt: nextReceipt.addingTimeInterval(1))
            precondition(!olderAccepted && fixture.sync.lastErrors[host] == "Older snapshot ignored"
                         && fixture.sync.peers[peerID]?.generatedAt == correctedAt,
                         "Older snapshots cannot regress a correctly dated one (restart: \(restart))")
            await fixture.sync.waitForHistoryForTests()
        }
    }

    @MainActor static func failedSourceRetainsReportedQuota() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let sourceTime = origin.addingTimeInterval(2)
        let payload = try document(generatedAt: sourceTime, coverage: evidence(through: sourceTime),
                                   accountAt: sourceTime, sourceHealthy: false)
        let accepted = await fixture.sync.ingestAsync(payload, from: host, fetchedAt: origin.addingTimeInterval(3))
        precondition(accepted && fixture.store.now == receipt, "A successful device contact updates only the local clock")
        precondition(fixture.store.codexAccounts.accounts.first?.sourceUnavailable == true
                     && fixture.accountSummary.fiveHours.known == 1 && fixture.accountSummary.fiveHours.recent == 0,
                     "A failed provider reading retains its last reported quota without becoming recent")
    }

    @MainActor static func futureAccountDoesNotChooseClock() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let sourceTime = origin.addingTimeInterval(2)
        let payload = try document(generatedAt: sourceTime, coverage: evidence(through: sourceTime),
                                   accountAt: receipt.addingTimeInterval(1))
        let accepted = await fixture.sync.ingestAsync(payload, from: host, fetchedAt: origin.addingTimeInterval(3))
        precondition(accepted, "Valid activity can coexist with an unusable future quota observation")
        precondition(fixture.store.now == receipt, "A peer account timestamp must never choose the local clock")
        precondition(fixture.accountSummary.total == 1 && fixture.accountSummary.fiveHours.known == 0
                     && fixture.accountSummary.fiveHours.recent == 0,
                     "A future account timestamp must remain unknown after the local receipt clock advances")
    }

    @MainActor static func rollbackInvalidatesRetainedReadings() async throws {
        let laterReceipt = origin.addingTimeInterval(10)
        let futureObservation = origin.addingTimeInterval(6)
        let fixture = Fixture(initialReceipt: laterReceipt)
        defer { fixture.cleanup() }
        let initial = try document(generatedAt: futureObservation,
                                   coverage: evidence(through: futureObservation), accountAt: futureObservation)
        let seeded = await fixture.sync.ingestAsync(initial, from: host, fetchedAt: laterReceipt)
        precondition(seeded && fixture.store.now == laterReceipt)
        precondition(fixture.assess(through: futureObservation).contains(since: origin, through: futureObservation)
                     && fixture.accountSummary.fiveHours.recent == 1)
        fixture.clock.value = receipt
        // The response was received before the wall clock rolled back during async processing.
        let following = try document(generatedAt: origin.addingTimeInterval(7))
        let accepted = await fixture.sync.ingestAsync(following, from: host, fetchedAt: laterReceipt)
        precondition(accepted && fixture.store.now == receipt,
                     "A real local rollback must assign receipt time directly instead of retaining a later UI time")
        precondition(fixture.sync.peers[peerID]?.coverage[.codex]?.intervals(bucketMinutes: 1440).last?.through == futureObservation,
                     "Omitted source coverage must retain prior metadata for the rollback regression")
        let assessment = fixture.assess(through: receipt)
        precondition(assessment.intervals.isEmpty && assessment.problems.contains { $0.contains("dated in the future") },
                     "Rollback must invalidate retained source coverage now later than the local clock")
        precondition(fixture.store.codexAccounts.accounts.first?.updatedAt == futureObservation
                     && fixture.accountSummary.fiveHours.known == 0 && fixture.accountSummary.fiveHours.recent == 0,
                     "Rollback must invalidate the retained account observation without deleting its timestamp")
    }

    @MainActor static func loadingArchiveDoesNotCompleteARead() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peer-clock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let archived = PeerDevice(id: peerID, name: "Synthetic peer", platform: "synthetic",
            generatedAt: origin.addingTimeInterval(2), fetchedAt: origin.addingTimeInterval(3), ledgers: [:],
            coverage: [.codex: evidence(through: origin.addingTimeInterval(2))])
        let archive = directory.appendingPathComponent("peer-activity.plist")
        try PropertyListEncoder().encode([PeerActivityArchive(archived)]).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let fixture = Fixture(cacheDirectory: directory)
        defer { fixture.cleanup() }
        while fixture.sync.historyLoading { await Task.yield() }
        precondition(fixture.sync.peers.count == 1 && fixture.activity.selectedPeers.count == 1)
        precondition(fixture.clock.reads == 0 && fixture.store.now == origin,
                     "Loading historical metadata cannot fabricate a successful live adoption time")
        precondition(fixture.sync.peerIDByHost.isEmpty && fixture.store.codexAccounts.accounts.isEmpty,
                     "Saved metadata cannot restore live contact identity or quota readings")
    }
}
