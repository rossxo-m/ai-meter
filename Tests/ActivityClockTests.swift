import Foundation

/// Exercise actual asynchronous activity completion with isolated preferences and synthetic readers.
@main enum ActivityClockTests {
    static let origin = Date(timeIntervalSince1970: 1_800_000_000)
    static let receipt = origin.addingTimeInterval(5)

    @MainActor final class Fixture {
        let suite = "AIMeter.ActivityClock.\(UUID().uuidString)"
        let preferences: UserDefaults
        let activity: ActivityStore
        let store: MeterStore

        init(evidence: ActivityCoverage = ActivityCoverage(), failCursor: Bool = false) {
            preferences = UserDefaults(suiteName: suite)!
            preferences.set(["claude", "cursor"], forKey: "enabledProviders")
            let accounts = AccountCache(preferences: preferences)
            activity = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil,
                scanLocal: { _ in .init(ledger: ActivityLedger(), coverage: evidence.reason, coverageEvidence: evidence) },
                readCodexUsage: { preconditionFailure("No account-history requests are allowed") },
                readCursor: { _ in
                    if failCursor { throw ProviderError.invalidResponse("Synthetic Cursor failure") }
                    return ActivityLedger()
                }, clock: { receipt })
            let forbiddenReader: () async throws -> UsageReport = {
                preconditionFailure("No quota requests are allowed")
            }
            let readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, forbiddenReader) })
            store = MeterStore(preferences: preferences, readers: readers, activity: activity,
                burn: BurnHistory(url: nil), officialUpdates: OfficialUpdates(cacheURL: nil))
            store.now = origin
        }

        func cleanup() { preferences.removePersistentDomain(forName: suite) }

        func refresh(_ provider: Provider) async throws {
            activity.refresh(enabled: [provider], force: true)
            for _ in 0..<200 where activity.loading.contains(provider) {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            precondition(!activity.loading.contains(provider), "Synthetic activity read must complete")
        }

        func assess(_ provider: Provider, through: Date) -> ActivityCoverageAssessment {
            activity.coverage(enabled: [provider], since: origin.addingTimeInterval(-60), through: through,
                              bucketMinutes: 1440, now: store.now)
        }
    }

    static func evidence(through: Date, partial: Bool = false) -> ActivityCoverage {
        let interval = ActivityCoverageInterval(since: origin.addingTimeInterval(-60), through: through)
        return .init(status: partial ? "partial" : "complete", reason: partial ? "Synthetic unreadable file" : nil,
                     dailyIntervals: [interval])
    }

    @MainActor static func main() async throws {
        try await localReadAdvancesClock()
        try await cursorReadAdvancesClock()
        try await failedReadPreservesClock()
        try await futureEvidenceRemainsInvalid()
        try await rollbackRemainsVisible()
        try await PeerClockTests.run()
        print("Activity receipt-clock tests passed.")
    }

    @MainActor static func localReadAdvancesClock() async throws {
        for partial in [false, true] {
            let through = origin.addingTimeInterval(4)
            let coverage = evidence(through: through, partial: partial)
            let fixture = Fixture(evidence: coverage)
            defer { fixture.cleanup() }
            try await fixture.refresh(.claude)
            precondition(fixture.activity.lastSuccessfulRead[.claude] == receipt)
            precondition(fixture.store.now == receipt, "Completed local activity must advance the shared display clock before a timer tick")
            precondition(fixture.assess(.claude, through: through).contains(since: origin, through: through),
                         "Fresh verified intervals must immediately remain visible")
            precondition(fixture.activity.localCoverageEvidence[.claude] == coverage,
                         "Advancing the display clock cannot change partial or complete source evidence")
        }
    }

    @MainActor static func cursorReadAdvancesClock() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        try await fixture.refresh(.cursor)
        precondition(fixture.store.now == receipt && fixture.activity.lastSuccessfulRead[.cursor] == receipt,
                     "Successful Cursor history must advance the display clock immediately")
        precondition(fixture.activity.cursor.isEmpty, "Synthetic Cursor history remains an observed idle read")
        precondition(fixture.assess(.cursor, through: receipt).contains(since: origin, through: receipt),
                     "An empty successful Cursor read must retain its verified idle interval")
    }

    @MainActor static func failedReadPreservesClock() async throws {
        let fixture = Fixture(failCursor: true)
        defer { fixture.cleanup() }
        let oldRead = origin.addingTimeInterval(-10)
        fixture.activity.load(local: [:], cursor: ActivityLedger(), at: oldRead)
        try await fixture.refresh(.cursor)
        precondition(fixture.activity.errors[.cursor] != nil)
        precondition(fixture.store.now == origin && fixture.activity.lastSuccessfulRead[.cursor] == oldRead,
                     "A failed read cannot advance the clock or relabel old history as freshly read")
    }

    @MainActor static func futureEvidenceRemainsInvalid() async throws {
        let fixture = Fixture(evidence: evidence(through: receipt.addingTimeInterval(1)))
        defer { fixture.cleanup() }
        try await fixture.refresh(.claude)
        precondition(fixture.store.now == receipt, "The clock must use receipt time, never a source endpoint")
        let assessment = fixture.assess(.claude, through: receipt)
        precondition(assessment.intervals.isEmpty && assessment.problems.contains { $0.contains("dated in the future") },
                     "Truly future-dated coverage must remain rejected")
    }

    @MainActor static func rollbackRemainsVisible() async throws {
        let future = origin.addingTimeInterval(10)
        let fixture = Fixture(evidence: evidence(through: future))
        defer { fixture.cleanup() }
        fixture.store.now = future
        try await fixture.refresh(.claude)
        precondition(fixture.store.now == receipt, "A wall-clock rollback cannot be clamped to the previous display time")
        precondition(fixture.assess(.claude, through: receipt).intervals.isEmpty,
                     "Clock rollback must invalidate retained evidence that is now in the future")
    }
}
