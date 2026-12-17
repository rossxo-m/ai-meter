import XCTest
import SwiftUI
@testable import AIMeterPhone

final class MeterPhoneTests: XCTestCase {
    @MainActor func testClaudeOrganizationIdentityAndLegacyCaches() async throws {
        try await ClaudeIdentityCases.run()
    }
    private let now = Date(timeIntervalSince1970: 1_790_640_000)

    func testPeerCacheRequiresCompleteProtectionAndPreservesLastGoodReading() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = directory.appendingPathComponent("cache.json")
        XCTAssertEqual(PeerCache.stagingWriteOptions, [.withoutOverwriting, .completeFileProtection])
        let original = Data("synthetic saved reading".utf8)
        try PeerCache.write(original, to: cache)
        XCTAssertEqual(try Data(contentsOf: cache), original)
        let attributes = try FileManager.default.attributesOfItem(atPath: cache.path)
        assertCompleteProtection(attributes)
        XCTAssertEqual(try cache.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertThrowsError(try PeerCache.write(Data("synthetic replacement".utf8), to: cache) { target in
            if target.lastPathComponent.hasPrefix(".readings-") { throw CocoaError(.fileWriteNoPermission) }
            try PeerCache.excludeFromBackup(target)
        })
        XCTAssertEqual(try Data(contentsOf: cache), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["cache.json"])
        let retained = try FileManager.default.attributesOfItem(atPath: cache.path)
        assertCompleteProtection(retained)
    }

    private func assertCompleteProtection(_ attributes: [FileAttributeKey: Any],
                                          file: StaticString = #filePath, line: UInt = #line) {
        #if targetEnvironment(simulator)
        // This simulator can omit the protection attribute. Policy flags are asserted above;
        // actual device metadata remains a separate physical-device test requirement.
        if let protection = attributes[.protectionKey] as? String {
            XCTAssertEqual(protection, FileProtectionType.complete.rawValue, file: file, line: line)
        }
        #else
        XCTAssertEqual(attributes[.protectionKey] as? String, FileProtectionType.complete.rawValue,
                       file: file, line: line)
        #endif
    }

    func testOnlyTailnetHTTPSNamesAndValidTokensAreAccepted() {
        XCTAssertEqual(PeerAddress.canonical(" Device.My-Tailnet.ts.net "), "device.my-tailnet.ts.net")
        for host in ["100.101.2.3", "device.ts.net", "device.tailnet.ts.net.evil", "-device.tailnet.ts.net", "device.tailnet.ts.net:443"] {
            XCTAssertNil(PeerAddress.canonical(host), host)
        }
        XCTAssertNotNil(PeerAddress.validToken(String(repeating: "a", count: 64)))
        XCTAssertNil(PeerAddress.validToken(String(repeating: "A", count: 128)))
        XCTAssertNil(PeerAddress.validToken(String(repeating: "a", count: 65)))
        XCTAssertNil(PeerAddress.validToken(String(repeating: "g", count: 64)))
        XCTAssertNil(PeerAddress.validToken("short"))
    }

    func testSameEmailInDifferentWorkspacesKeepsSeparateLimits() {
        let first = AccountReading(provider: "claude", email: "a@example.com", plan: "Team", accountType: "team",
                                   workspace: "Alpha", updatedAt: now, windows: [])
        let second = AccountReading(provider: "claude", email: "a@example.com", plan: "Team", accountType: "team",
                                    workspace: "Beta", updatedAt: now, windows: [])
        XCTAssertNotEqual(first.id, second.id)
        let upgraded = AccountReading(provider: "claude", email: "a@example.com", plan: "Enterprise", accountType: "team",
                                      workspace: "Alpha", updatedAt: now, windows: [])
        XCTAssertEqual(first.id, upgraded.id)
        let alternateCase = AccountReading(provider: "claude", email: " A@example.com ", plan: "Team", accountType: "TEAM",
                                           workspace: " alpha ", updatedAt: now, windows: [])
        XCTAssertEqual(first.id, alternateCase.id)
        let delimiter = AccountReading(provider: "claude", email: "a@example.com", plan: "Team", accountType: "team|Alpha",
                                       workspace: nil, updatedAt: now, windows: [])
        XCTAssertNotEqual(first.id, delimiter.id)
    }

    func testCapacityPlanCapsHoursByResetAndExcludesStaleAccounts() {
        let first = MeterSnapshot.WorkCapacity(hours: 2, quality: "early", observedHours: 4,
                                               observedDays: 2, through: "2026-09-28T13:00:00Z")
        let second = MeterSnapshot.WorkCapacity(hours: 2, quality: "ready", observedHours: 15,
                                                observedDays: 4, through: "2026-09-28T15:00:00Z")
        let start = MeterDate.parse("2026-09-28T12:00:00Z")!
        func account(_ workspace: String, capacity: MeterSnapshot.WorkCapacity?, age: TimeInterval = 0) -> AccountReading {
            AccountReading(provider: "claude", email: "same@example.com", plan: "Team", accountType: "team",
                           workspace: workspace, updatedAt: start.addingTimeInterval(-age), windows: [],
                           host: "mac.tailnet.ts.net", workCapacity: capacity,
                           accountUuid: "synthetic-capacity-account", organizationUuid: workspace)
        }
        let accounts = [account("Later", capacity: second), account("Sooner", capacity: first),
                        account("Stale", capacity: second, age: 601), account("Learning", capacity: nil)]
        let plan = CapacityPlan.make(accounts: accounts, unavailableHosts: [], now: start)
        XCTAssertEqual(plan.slots.map { $0.account.workspace }, ["Sooner", "Later"])
        XCTAssertEqual(plan.feasibleHours, 3, accuracy: 0.001)
        XCTAssertTrue(CapacityPlan.make(accounts: accounts, unavailableHosts: ["mac.tailnet.ts.net"],
                                        now: start).slots.isEmpty)
        let failedSource = AccountReading(provider: "claude", email: "same@example.com", plan: "Team",
                                          accountType: "team", workspace: "Failed", updatedAt: start,
                                          windows: [], host: "mac.tailnet.ts.net", workCapacity: second,
                                          sourceHealthy: false)
        XCTAssertTrue(CapacityPlan.make(accounts: [failedSource], unavailableHosts: [], now: start).slots.isEmpty)
    }

    func testRecentlyFetchedOldSourceIsHistorical() throws {
        let old = try snapshot(device: "mac", tokens: 100, accountUsed: 30, accountAt: "2026-09-28T10:00:00Z")
        XCTAssertTrue(SavedPeer(host: "device.tailnet.ts.net", fetchedAt: now, snapshot: old).isHistorical(now: now))
    }

    func testDeviceActivityIsNotDoubleCountedAndAccountsUseNewestReading() throws {
        let mac = try snapshot(device: "mac", tokens: 100, accountUsed: 30, accountAt: "2026-09-28T10:00:00Z", recordedDays: true)
        let duplicate = try snapshot(device: "mac", tokens: 100, accountUsed: 30, accountAt: "2026-09-28T10:00:00Z", recordedDays: true)
        let pc = try snapshot(device: "pc", tokens: 50, accountUsed: 60, accountAt: "2026-09-28T11:00:00Z", recordedDays: true)
        let overview = MeterOverview(peers: [
            SavedPeer(host: "100.100.0.1", fetchedAt: now, snapshot: mac),
            SavedPeer(host: "100.100.0.2", fetchedAt: now.addingTimeInterval(-60), snapshot: duplicate),
            SavedPeer(host: "100.100.0.3", fetchedAt: now, snapshot: pc),
        ], now: now, calendar: recordingCalendar)
        XCTAssertEqual(overview.deviceCount, 2)
        XCTAssertEqual(overview.burn.first?.tokens, 150)
        XCTAssertEqual(overview.accounts.count, 1)
        XCTAssertEqual(overview.accounts.first?.windows.first?.usedPercent, 60)
        XCTAssertEqual(overview.providerHosts["codex"], "")
        XCTAssertEqual(overview.accounts.first?.host, "100.100.0.3")
    }

    func testProviderSourceTracksTheSelectedReading() throws {
        let early = try JSONDecoder().decode(MeterSnapshot.self, from: Data("""
        {"schema":"ai-meter.snapshot/1","generated_at":"2026-09-28T11:00:00Z",
         "device":{"id":"mac","name":"Mac","platform":"macos"},
         "providers":[{"provider":"claude","status":"ok","updated_at":"2026-09-28T09:00:00Z","windows":[]}]}
        """.utf8))
        let later = try JSONDecoder().decode(MeterSnapshot.self, from: Data("""
        {"schema":"ai-meter.snapshot/1","generated_at":"2026-09-28T11:00:00Z",
         "device":{"id":"pc","name":"PC","platform":"windows"},
         "providers":[{"provider":"claude","status":"ok","updated_at":"2026-09-28T10:00:00Z","windows":[]}]}
        """.utf8))
        let overview = MeterOverview(peers: [
            SavedPeer(host: "mac.tailnet.ts.net", fetchedAt: now, snapshot: early),
            SavedPeer(host: "pc.tailnet.ts.net", fetchedAt: now, snapshot: later),
        ], now: now)
        XCTAssertEqual(overview.providerHosts["claude"], "pc.tailnet.ts.net")
    }

    func testOverviewKeepsModelsProjectsAndRunwaySeparateBySource() throws {
        let payload = """
        {"schema":"ai-meter.snapshot/1","generated_at":"2026-09-28T11:00:00Z",
         "device":{"id":"mac","name":"Mac","platform":"macos"},
         "providers":[{"provider":"codex","status":"ok","updated_at":"2026-09-28T11:00:00Z",
           "account":"one@example.com","windows":[],
           "work_capacity":{"hours":2.5,"quality":"early","observed_hours":4,
                            "observed_days":2,"through":"2026-09-28T14:00:00Z"},
           "runway":{"remaining_pct":62,"hours_to_reset":18,"hours_to_empty":10.5,"state":"tight"}}],
         "activity":{"device":{"2026-09-28":{"codex":{"gpt-a":{"input":100,"output":20},
           "gpt-b":{"input":30,"output":10}}}},
           "device_projects":{"2026-09-28":{"codex":{"Studio":130,"Console":30}}},
           "device_coverage":{"codex":{"status":"complete"},"claude":{"status":"complete"}}}}
        """
        let snapshot = try recordedSyntheticSnapshot(JSONDecoder().decode(MeterSnapshot.self, from: Data(payload.utf8)))
        let peer = SavedPeer(host: "mac.tailnet.ts.net", fetchedAt: now, snapshot: snapshot)
        let overview = MeterOverview(peers: [peer, peer], now: now, calendar: recordingCalendar)
        XCTAssertEqual(overview.burn.reduce(0) { $0 + $1.tokens }, 160)
        XCTAssertEqual(overview.models.count, 2)
        XCTAssertEqual(overview.projects.count, 2)
        XCTAssertEqual(overview.providers.first?.runway?.hoursToEmpty, 10.5)
        XCTAssertEqual(overview.accounts.first?.workCapacity?.hours, 2.5)
        XCTAssertEqual(overview.providerHosts["codex"], "mac.tailnet.ts.net")
    }

    func testFirstPendingAndErrorProvidersWithoutTimestampsRemainVisible() throws {
        let snapshot = try JSONDecoder().decode(MeterSnapshot.self, from: Data("""
        {"schema":"ai-meter.snapshot/1","generated_at":"2026-09-28T11:00:00Z",
         "device":{"id":"mac","name":"Mac","platform":"macos"},
         "providers":[{"provider":"codex","status":"pending","updated_at":null,"windows":[]},
                      {"provider":"claude","status":"error","updated_at":null,"windows":[]}]}
        """.utf8))
        let overview = MeterOverview(peers: [SavedPeer(host: "mac.tailnet.ts.net", fetchedAt: now, snapshot: snapshot)])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: overview.providers.map { ($0.provider, $0.status) }),
                       ["codex": "pending", "claude": "error"])
    }

    func testCachedAccountHasProviderCardWhenLiveProviderListIsEmpty() throws {
        let saved = try snapshot(device: "mac", tokens: 0, accountUsed: 30, accountAt: "2026-09-28T10:00:00Z")
        let overview = MeterOverview(peers: [SavedPeer(host: "mac.tailnet.ts.net", fetchedAt: now, snapshot: saved)])
        XCTAssertEqual(overview.providers.map(\.provider), ["codex"])
        XCTAssertEqual(overview.providers.first?.status, "cached")
        XCTAssertEqual(overview.accounts.first?.email, "same@example.com")
    }

    @MainActor
    func testRemovedPeerCannotReturnThroughDelayedRefreshOrPersistedCache() async throws {
        let started = expectation(description: "refresh request started")
        let delayed = DelayedSnapshot(started: started)
        let suite = "AIMeterPhoneTests.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let host = "mac.tailnet.ts.net"
        preferences.set([host], forKey: "ai-meter-phone-peers")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = directory.appendingPathComponent("last-readings.json")
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = PeerStore(preferences: preferences, cacheURL: cache,
                              fetchSnapshot: { _, _ in await delayed.fetch() },
                              readToken: { String(repeating: "a", count: 64) }, deleteToken: {})
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [started], timeout: 5)
        store.remove(host: host)
        let response = try snapshot(device: "mac", tokens: 10, accountUsed: 30, accountAt: "2026-09-28T10:00:00Z")
        await delayed.respond(response)
        await refresh.value

        XCTAssertTrue(store.hosts.isEmpty)
        XCTAssertTrue(store.saved.isEmpty)
        XCTAssertTrue(store.errors.isEmpty)
        XCTAssertEqual(preferences.stringArray(forKey: "ai-meter-phone-peers"), [])
        XCTAssertEqual(try JSONDecoder().decode([SavedPeer].self, from: Data(contentsOf: cache)).count, 0)
    }

    func testResetReadingIsUnknown() {
        let window = MeterSnapshot.LimitWindow(id: "codex/5h", label: "5 hours", usedPercent: 50,
                                               durationMinutes: 300, resetsAt: "2026-09-28T09:00:00Z")
        XCTAssertNil(WindowState(window: window, readAt: now, sourceHealthy: true, hostAvailable: true, now: now).remaining)
        let future = MeterSnapshot.LimitWindow(id: "codex/week", label: "Week", usedPercent: 25,
                                               durationMinutes: 10080, resetsAt: "2026-10-01T09:00:00Z")
        XCTAssertEqual(WindowState(window: future, readAt: now, sourceHealthy: true, hostAvailable: true, now: now).remaining, 75)
    }

    func testEveryQuotaWindowHasAUsableLabel() {
        let monthly = MeterSnapshot.LimitWindow(id: "cursor/billing", label: "Billing cycle", usedPercent: 42,
                                                durationMinutes: 43200, resetsAt: nil)
        let scoped = MeterSnapshot.LimitWindow(id: "claude/fable", label: "Fable · Week", usedPercent: 90,
                                               durationMinutes: 10080, resetsAt: nil)
        let unknown = MeterSnapshot.LimitWindow(id: "provider/other", label: nil, usedPercent: nil,
                                                durationMinutes: nil, resetsAt: nil)
        XCTAssertEqual([monthly, scoped, unknown].map(\.displayLabel),
                       ["Billing cycle", "Fable · Week", "provider/other"])
    }

    func testPartialAndMissingDeviceCoverageRemainExplicit() throws {
        let snapshot = try recordedSyntheticSnapshot(JSONDecoder().decode(MeterSnapshot.self, from: Data("""
        {"schema":"ai-meter.snapshot/1","generated_at":"2026-09-28T11:00:00Z",
         "device":{"id":"mac","name":"Mac","platform":"macos"},"providers":[],
         "activity":{"device":{},"device_coverage":{"claude":{"status":"partial","reason":"Unreadable log"},
                                                    "codex":{"status":"complete","daily":{"since":"2026-09-01T00:00:00Z","through":"2026-09-28T11:00:00Z"}}}}}
        """.utf8)))
        let at = try XCTUnwrap(MeterDate.parse("2026-09-28T11:00:00Z"))
        let peer = SavedPeer(host: "mac.tailnet.ts.net", fetchedAt: at, snapshot: snapshot)
        let overview = MeterOverview(peers: [peer], now: at, calendar: recordingCalendar)
        XCTAssertTrue(overview.burn.isEmpty)
        XCTAssertEqual(overview.burnCoverage.map(\.provider), ["claude"])
        XCTAssertEqual(overview.burnCoverage.first?.status, "partial")
        XCTAssertEqual(overview.burnCoverage.first?.reason, "Unreadable log")

        let legacy = try self.snapshot(device: "pc", tokens: 0, accountUsed: 30,
                                       accountAt: "2026-09-28T10:00:00Z")
        let withLegacy = MeterOverview(peers: [peer, SavedPeer(host: "pc.tailnet.ts.net",
                                                               fetchedAt: at, snapshot: legacy)], now: at)
        XCTAssertEqual(withLegacy.burnCoverage.filter { $0.device == "pc" }.count, 2)
        XCTAssertTrue(withLegacy.burnCoverage.filter { $0.device == "pc" }.allSatisfy { $0.status == "unknown" })
    }

    func testStackedBarsScaleToCombinedDailyPeak() {
        let day = Calendar.current.startOfDay(for: now)
        let points = [BurnPoint(day: day, provider: "codex", tokens: 8),
                      BurnPoint(day: day, provider: "claude", tokens: 6)]
        XCTAssertGreaterThan(BurnScale.maximum(points, stacked: true), 14)
        XCTAssertLessThan(BurnScale.maximum(points, stacked: false), 10)
    }

    func testRangeChangesChartDomainEvenWhenOlderDaysHaveNoData() {
        let week = BurnRange.domain(days: 7, now: now)
        let quarter = BurnRange.domain(days: 90, now: now)
        XCTAssertEqual(Calendar.current.dateComponents([.day], from: week.lowerBound, to: week.upperBound).day, 7)
        XCTAssertEqual(Calendar.current.dateComponents([.day], from: quarter.lowerBound, to: quarter.upperBound).day, 90)
        XCTAssertLessThan(quarter.lowerBound, week.lowerBound)
    }

    func testLineSeriesBreaksAcrossMissingDays() {
        let first = Calendar.current.startOfDay(for: now)
        let next = Calendar.current.date(byAdding: .day, value: 1, to: first)!
        let gap = Calendar.current.date(byAdding: .day, value: 3, to: first)!
        let points = [BurnPoint(day: first, provider: "codex", tokens: 8),
                      BurnPoint(day: next, provider: "codex", tokens: 6),
                      BurnPoint(day: gap, provider: "codex", tokens: 9),
                      BurnPoint(day: next, provider: "claude", tokens: 4)]
        let series = BurnLineSeries.identifiers(points)
        XCTAssertEqual(series[points[0].id], series[points[1].id])
        XCTAssertNotEqual(series[points[1].id], series[points[2].id])
        XCTAssertNotEqual(series[points[1].id], series[points[3].id])
    }

    func testContractFixturePreservesIdentityCoverageAndOriginInBothOrders() throws {
        let direct = try recordedSyntheticSnapshot(contractFixture())
        let relay = try contractFixture { document in
            document["device"] = ["id": "synthetic-relay", "name": "Studio PC", "platform": "windows"]
            document["providers"] = []
            document["activity"] = [:]
            document["claude_accounts"] = (document["claude_accounts"] as! [[String: Any]]).map { account in
                var copy = account
                copy["device"] = "Studio Mac"
                copy["work_capacity"] = NSNull()
                // Even a newer relayed record must not displace direct evidence.
                copy["updated_at"] = "2026-09-28T12:00:01Z"
                return copy
            }
        }
        let at = try XCTUnwrap(MeterDate.parse(direct.generatedAt))
        let mac = SavedPeer(host: "mac.example.ts.net", fetchedAt: at, snapshot: direct)
        let pc = SavedPeer(host: "pc.example.ts.net", fetchedAt: at, snapshot: relay)
        for peers in [[mac, pc], [pc, mac]] {
            let overview = MeterOverview(peers: peers, now: at, calendar: recordingCalendar)
            XCTAssertEqual(overview.accounts.count, 2)
            XCTAssertEqual(Set(overview.accounts.map(\.workspace)), ["North", "South"])
            XCTAssertTrue(overview.accounts.allSatisfy { $0.host == mac.host && $0.originDevice == nil })
            XCTAssertTrue(overview.accounts.allSatisfy { $0.workCapacity != nil })
            let plan = CapacityPlan.make(accounts: overview.accounts, unavailableHosts: [], now: at)
            XCTAssertEqual(plan.feasibleHours, 3.5, accuracy: 0.001)
            XCTAssertEqual(plan.slots.reduce(0) { $0 + $1.hours }, plan.feasibleHours, accuracy: 0.001)
            XCTAssertTrue(overview.burnCoverage.contains { $0.provider == "claude" && $0.status == "partial" })
            XCTAssertEqual(overview.burn.reduce(0) { $0 + $1.tokens }, 150)
        }
        let relayedOnly = MeterOverview(peers: [pc], now: at)
        XCTAssertTrue(relayedOnly.accounts.allSatisfy { $0.originDevice == "Studio Mac" && !$0.sourceHealthy })
        XCTAssertTrue(CapacityPlan.make(accounts: relayedOnly.accounts, unavailableHosts: [], now: at).slots.isEmpty)
    }

    func testAnonymousFreshMissingResetExpiresAtSharedFreshnessBoundary() throws {
        let snapshot = try contractFixture()
        let cursor = try XCTUnwrap(snapshot.providers.first { $0.provider == "cursor" })
        let window = try XCTUnwrap(cursor.windows.first)
        let read = try XCTUnwrap(MeterDate.parse(cursor.updatedAt))
        for age in [0.0, 599, 600] {
            let state = WindowState(window: window, readAt: read, sourceHealthy: true,
                                    hostAvailable: true, now: read.addingTimeInterval(age))
            XCTAssertEqual(state.valueLabel, "58% left")
            XCTAssertEqual(state.resetLabel, "Reset time unavailable")
            XCTAssertTrue(state.isCurrent)
        }
        for (age, healthy, available) in [(601.0, true, true), (0, false, true), (0, true, false)] {
            let state = WindowState(window: window, readAt: read, sourceHealthy: healthy,
                                    hostAvailable: available, now: read.addingTimeInterval(age))
            XCTAssertNil(state.remaining)
            XCTAssertFalse(state.isCurrent)
            XCTAssertEqual(state.valueLabel, "—")
        }
    }

    func testKnownResetErrorAndOfflineWindowsAreExplicitlyHistorical() throws {
        let snapshot = try contractFixture()
        let claude = snapshot.providers[0]
        let window = try XCTUnwrap(claude.windows.first)
        let read = try XCTUnwrap(MeterDate.parse(claude.updatedAt))
        for (healthy, available) in [(false, true), (true, false)] {
            let state = WindowState(window: window, readAt: read, sourceHealthy: healthy,
                                    hostAvailable: available, now: read)
            XCTAssertEqual(state.valueLabel, "70% then")
            XCTAssertFalse(state.isCurrent)
        }
        let afterReset = WindowState(window: window, readAt: read, sourceHealthy: true,
                                     hostAvailable: true, now: read.addingTimeInterval(14_400))
        XCTAssertNil(afterReset.remaining)
        XCTAssertTrue(afterReset.resetLabel.contains("not re-read"))
        XCTAssertEqual(sourceStatus(status: "error", readAt: read, available: true, now: read), "Source error · last known")
    }

    func testClockAdvancementWithdrawsCapacityWithoutAnotherSnapshot() throws {
        let snapshot = try contractFixture()
        let read = try XCTUnwrap(MeterDate.parse(snapshot.generatedAt))
        let peer = SavedPeer(host: "mac.example.ts.net", fetchedAt: read, snapshot: snapshot)
        let accounts = MeterOverview(peers: [peer], now: read).accounts
        XCTAssertFalse(CapacityPlan.make(accounts: accounts, unavailableHosts: [], now: read.addingTimeInterval(599)).slots.isEmpty)
        XCTAssertTrue(CapacityPlan.make(accounts: accounts, unavailableHosts: [], now: read.addingTimeInterval(601)).slots.isEmpty)
    }

    func testOverlappingCapacityRowsAddUpToFeasibleHeadline() {
        let capacity = MeterSnapshot.WorkCapacity(hours: 3, quality: "ready", observedHours: 8,
                                                observedDays: 3, through: "2026-09-28T15:00:00Z")
        let read = MeterDate.parse("2026-09-28T12:00:00Z")!
        let accounts = ["North", "South"].map {
            AccountReading(provider: "claude", email: "artist@example.com", plan: "Team", accountType: "team",
                           workspace: $0, updatedAt: read, windows: [], host: "mac.example.ts.net", workCapacity: capacity,
                           accountUuid: "synthetic-capacity-account", organizationUuid: $0)
        }
        let plan = CapacityPlan.make(accounts: accounts, unavailableHosts: [], now: read)
        XCTAssertEqual(plan.feasibleHours, 3)
        XCTAssertEqual(plan.slots.reduce(0) { $0 + $1.hours }, 3)
    }

    func testMeasuredZeroCapacityIsRetainedAsExhaustedEvidence() {
        let read = MeterDate.parse("2026-09-28T12:00:00Z")!
        let capacity = MeterSnapshot.WorkCapacity(hours: 0, quality: "ready", observedHours: 8,
                                                observedDays: 3, through: "2026-09-28T15:00:00Z")
        let account = AccountReading(provider: "claude", email: "artist@example.com", plan: "Team", accountType: "team",
                                     workspace: "North", updatedAt: read, windows: [], host: "mac.example.ts.net", workCapacity: capacity,
                                     accountUuid: "synthetic-capacity-account", organizationUuid: "north")
        let plan = CapacityPlan.make(accounts: [account], unavailableHosts: [], now: read)
        XCTAssertEqual(plan.measuredAccountCount, 1)
        XCTAssertEqual(plan.feasibleHours, 0)
        XCTAssertTrue(plan.slots.isEmpty)
    }

    @MainActor
    func testForegroundRefreshIsBoundedAndFailedRefreshKeepsHistoricalReadings() async throws {
        let suite = "AIMeterPhoneTests.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let snapshot = try contractFixture()
        let host = "mac.example.ts.net"
        preferences.set([host], forKey: "ai-meter-phone-peers")
        var instant = MeterDate.parse(snapshot.generatedAt)!
        var calls = 0
        let store = PeerStore(preferences: preferences, cacheURL: directory.appendingPathComponent("cache.json"),
                              fetchSnapshot: { _, _ in
                                  calls += 1
                                  if calls > 1 { throw PeerFailure.unauthorized }
                                  return snapshot
                              }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { instant })
        await store.refreshIfDue()
        XCTAssertEqual(calls, 1)
        instant = instant.addingTimeInterval(119)
        await store.refreshIfDue()
        XCTAssertEqual(calls, 1)
        instant = instant.addingTimeInterval(1)
        await store.refreshIfDue()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(store.saved.count, 1)
        XCTAssertEqual(store.errors[host], PeerFailure.unauthorized.localizedDescription)
        await store.refreshIfDue()
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testSyntheticOverviewRendersCompactAndAccessibilityLayouts() async throws {
        let snapshot = try recordedSyntheticSnapshot(contractFixture(), timeZone: .current)
        let now = try XCTUnwrap(MeterDate.parse(snapshot.generatedAt))
        let host = "mac.example.ts.net"
        let peer = SavedPeer(host: host, fetchedAt: now, snapshot: snapshot)
        let suite = "AIMeterPhoneTests.visual.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = directory.appendingPathComponent("fixture.json")
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([peer]).write(to: cache)
        preferences.set([host], forKey: "ai-meter-phone-peers")
        let store = PeerStore(preferences: preferences, cacheURL: cache, readToken: { nil })
        await store.waitForHistory()
        for (name, size, scheme) in [("compact-light", DynamicTypeSize.large, ColorScheme.light),
                                     ("compact-dark", .large, .dark), ("accessibility", .accessibility5, .light)] {
            let content = OverviewView(store: store, overview: store.overview(now: now), unavailableHosts: [], now: now,
                                       showSources: {}, showAccounts: {}).content
                .background(Palette.background)
                .environment(\.dynamicTypeSize, size).environment(\.colorScheme, scheme)
                .frame(width: 393).fixedSize(horizontal: false, vertical: true)
            try attachRendered(content, name: name)
        }
    }

    @MainActor
    func testUnresolvedDailyHistoryRendersBesideKnownWindowsUsage() async throws {
        let source = try contractFixture { document in
            document["device"] = ["id": "legacy", "name": "Legacy Mac", "platform": "macos"]
            document["activity"] = ["device": ["2026-09-28": ["codex": ["model": ["input": 100]]]]]
        }
        let windows = try recordedSyntheticSnapshot(contractFixture { document in
            document["device"] = ["id": "pc", "name": "Known PC", "platform": "windows"]
            document["activity"] = ["device": ["2026-09-28": ["codex": ["model": ["input": 70]]]]]
        })
        let at = try XCTUnwrap(MeterDate.parse(source.generatedAt))
        let peers = [SavedPeer(host: "mac.example.ts.net", fetchedAt: at, snapshot: source),
                     SavedPeer(host: "pc.example.ts.net", fetchedAt: at, snapshot: windows)]
        var receiver = Calendar(identifier: .buddhist)
        receiver.timeZone = TimeZone(secondsFromGMT: 0)!
        let overview = MeterOverview(peers: peers, now: at, calendar: receiver)
        XCTAssertEqual(overview.burn.reduce(0) { $0 + $1.tokens }, 70)
        XCTAssertTrue(overview.burnCoverage.contains {
            $0.device == "Legacy Mac" && $0.provider == "codex"
                && $0.reason?.contains("Date unknown: 100 retained tokens") == true
        })
        XCTAssertFalse(overview.dailyBurn(days: 7, now: at, calendar: receiver).contains { $0.tokens == 0 })
        let suite = "AIMeterPhoneTests.undated.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(peers.map(\.host), forKey: "ai-meter-phone-peers")
        let missingCache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fixture = try JSONEncoder().encode(peers)
        let store = PeerStore(preferences: preferences, cacheURL: missingCache, readToken: { nil },
                              readCache: { _ in fixture })
        await store.waitForHistory()
        XCTAssertEqual(store.saved.count, 2, "The rendered content must take the activity branch")
        for (name, size, scheme) in [("undated-light", DynamicTypeSize.large, ColorScheme.light),
                                     ("undated-dark", .large, .dark), ("undated-accessibility", .accessibility5, .light)] {
            let content = ActivityView(store: store, overview: overview, now: at).content
                .background(Palette.background)
                .environment(\.dynamicTypeSize, size).environment(\.colorScheme, scheme)
                .frame(width: 393).fixedSize(horizontal: false, vertical: true)
            try attachRendered(content, name: name)
        }
    }

    @MainActor
    private func attachRendered(_ content: some View, name: String) throws {
        // Render live scroll content; ImageRenderer cannot snapshot UIKit scrolling containers.
        let renderer = ImageRenderer(content: content)
        var rendered: CGContext?
        renderer.render(rasterizationScale: 2) { size, draw in
            guard let context = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.scaleBy(x: 2, y: 2)
            draw(context)
            rendered = context
        }
        let bitmap = try XCTUnwrap(rendered)
        let image = UIImage(cgImage: try XCTUnwrap(bitmap.makeImage()), scale: 2, orientation: .up)
        // Own the CPU pixel buffer; an IOSurface-backed UIImage can time out under load.
        let bytes = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        let colors = Set(stride(from: 0, to: bitmap.bytesPerRow * bitmap.height - 4, by: 256).map {
            UInt32(bytes[$0]) << 24 | UInt32(bytes[$0 + 1]) << 16 | UInt32(bytes[$0 + 2]) << 8 | UInt32(bytes[$0 + 3])
        })
        XCTAssertGreaterThan(colors.count, 4, "The screenshot must contain rendered content")
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDailyZerosRequireEverySourceToCoverThatWholeDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let at = MeterDate.parse("2026-09-28T12:00:00Z")!
        let confirmed = MeterDate.parse("2026-09-27T00:00:00Z")!
        let beforeScan = MeterDate.parse("2026-09-20T00:00:00Z")!
        let snapshot = try recordedSyntheticSnapshot(contractFixture())
        let peer = SavedPeer(host: "mac.example.ts.net", fetchedAt: at, snapshot: snapshot)
        let overview = MeterOverview(peers: [peer], now: at, calendar: calendar)
        XCTAssertTrue(overview.isBurnDayKnown(confirmed, provider: "codex", now: at, calendar: calendar))
        XCTAssertFalse(overview.isBurnDayKnown(beforeScan, provider: "codex", now: at, calendar: calendar))
        XCTAssertFalse(overview.isBurnDayKnown(confirmed, provider: "claude", now: at, calendar: calendar))
        let zeros = overview.dailyBurn(days: 30, now: at, calendar: calendar).filter { $0.tokens == 0 }
        XCTAssertEqual(zeros.count, 8)
        XCTAssertTrue(zeros.allSatisfy { $0.provider == "codex" && $0.day >= MeterDate.parse("2026-09-21T00:00:00Z")! })
        XCTAssertTrue(overview.coverageIssues(days: 30, now: at, calendar: calendar).contains { $0.provider == "codex" && $0.status == "partial" })

        let legacy = try contractFixture { document in
            document["device"] = ["id": "legacy-peer", "name": "Legacy PC", "platform": "windows"]
            document["activity"] = ["device": [:], "device_coverage": ["codex": ["status": "complete"], "claude": ["status": "complete"]]]
        }
        let oldPeer = SavedPeer(host: "pc.example.ts.net", fetchedAt: at, snapshot: legacy)
        let mixed = MeterOverview(peers: [peer, oldPeer], now: at, calendar: calendar)
        XCTAssertFalse(mixed.isBurnDayKnown(confirmed, provider: "codex", now: at, calendar: calendar))
        XCTAssertFalse(mixed.dailyBurn(days: 7, now: at, calendar: calendar).contains { $0.tokens == 0 })
        XCTAssertTrue(mixed.burnCoverage.contains { $0.device == "Legacy PC" && $0.status == "unknown" })
    }

    func testMalformedAndHourlyOnlyCoverageAreUnknownButHistoricalBoundsRemainUseful() throws {
        let at = MeterDate.parse("2026-09-28T12:00:00Z")!
        for bounds in [
            ["hourly": ["since": "2026-09-01T00:00:00Z", "through": "2026-09-29T00:00:00Z"]],
            ["daily": ["since": "2026-09-29T00:00:00Z", "through": "2026-09-01T00:00:00Z"]],
            ["daily": ["since": "invalid", "through": "2026-09-29T00:00:00Z"]]
        ] {
            let snapshot = try recordedSyntheticSnapshot(contractFixture { document in
                var coverage: [String: Any] = bounds
                coverage["status"] = "complete"
                document["activity"] = ["device": [:], "device_coverage": ["codex": coverage]]
            })
            let overview = MeterOverview(peers: [SavedPeer(host: "mac.example.ts.net", fetchedAt: at, snapshot: snapshot)], now: at, calendar: recordingCalendar)
            XCTAssertTrue(overview.dailyBurn(days: 7, now: at, calendar: recordingCalendar).isEmpty)
            XCTAssertTrue(overview.burnCoverage.contains { $0.provider == "codex" && $0.status == "unknown" })
        }
        let snapshot = try recordedSyntheticSnapshot(contractFixture())
        let stale = MeterOverview(peers: [SavedPeer(host: "mac.example.ts.net", fetchedAt: at, snapshot: snapshot)],
                                  now: at.addingTimeInterval(601), calendar: recordingCalendar)
        let later = at.addingTimeInterval(601)
        let zeros = stale.dailyBurn(days: 7, now: later, calendar: recordingCalendar).filter { $0.tokens == 0 }
        XCTAssertFalse(zeros.isEmpty, "A past certified day remains known even while the source is offline")
        XCTAssertFalse(zeros.contains { $0.day == recordingCalendar.startOfDay(for: later) },
                       "Old coverage cannot certify the current day beyond its through timestamp")
        XCTAssertTrue(stale.burnCoverage.contains { $0.status == "historical" })
    }

    func testReadingFetchedAfterTheTimelineTickRendersAsCurrent() throws {
        let tick = try XCTUnwrap(MeterDate.parse("2026-09-28T12:00:00Z"))
        let fetched = tick.addingTimeInterval(5)
        let peer = SavedPeer(host: "mac.example.ts.net", fetchedAt: fetched,
                             snapshot: try contractFixture { $0["generated_at"] = "2026-09-28T12:00:05Z" })
        XCTAssertTrue(peer.isHistorical(now: tick), "The stale tick is what made fresh readings look historical")
        let now = RenderClock.now(scheduled: tick, current: fetched.addingTimeInterval(1))
        XCTAssertFalse(peer.isHistorical(now: now))
        XCTAssertEqual(RenderClock.now(scheduled: tick, current: tick.addingTimeInterval(-1)), tick)
    }

    @MainActor
    func testDemoDataIsRebasedIsolatedAndCoversReviewCases() async throws {
        let anchor = try XCTUnwrap(MeterDate.parse("2027-03-14T15:00:00Z"))
        let peers = DemoData.seededPeers(anchor: anchor)
        // Every timestamp is derived from the anchor; none may trip the five-minute future guard.
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(peers.map(\.snapshot)), encoding: .utf8))
        let stamps = try NSRegularExpression(pattern: #"\d{4}-\d{2}-\d{2}T[0-9:.]+Z"#)
            .matches(in: json, range: NSRange(json.startIndex..., in: json))
            .compactMap { Range($0.range, in: json).flatMap { MeterDate.parse(String(json[$0])) } }
        XCTAssertGreaterThan(stamps.count, 20)
        for stamp in stamps { XCTAssertTrue(abs(stamp.timeIntervalSince(anchor)) < 125 * 86_400, "\(stamp)") }
        for peer in peers {
            XCTAssertLessThanOrEqual(try XCTUnwrap(MeterDate.parse(peer.snapshot.generatedAt)), peer.fetchedAt)
        }
        let overview = MeterOverview(peers: peers, now: anchor)
        XCTAssertEqual(overview.deviceCount, 3)
        XCTAssertFalse(overview.burn.isEmpty, "Owned synthetic observations must produce dated activity")
        XCTAssertFalse(overview.models.isEmpty)
        XCTAssertFalse(overview.projects.isEmpty)
        for peer in peers {
            let restored = try JSONDecoder().decode(MeterSnapshot.self, from: JSONEncoder().encode(peer.snapshot))
            XCTAssertEqual(restored.activity?.dayHistoryVersion, 1)
            let histories = try XCTUnwrap(restored.activity?.deviceDayHistory)
            XCTAssertTrue(histories.values.allSatisfy { $0.valid && !$0.hasUnresolved })
            for bucket in histories.values.flatMap({ $0.dayBuckets.values }) {
                XCTAssertEqual(Double(bucket.projects.values.reduce(0, +)), bucket.models.values.reduce(0) { $0 + $1.total })
            }
        }
        XCTAssertEqual(Set(peers.map(\.snapshot.device.platform)), ["macos", "windows"])
        XCTAssertEqual(overview.accounts.filter { $0.provider == "codex" }.count, 2)
        let claude = overview.accounts.filter { $0.provider == "claude" }
        XCTAssertEqual(claude.count, 4)
        XCTAssertEqual(claude.filter { $0.email == "artist@example.com" }.compactMap(\.workspace).count, 2)
        XCTAssertTrue(claude.contains { !$0.sourceHealthy }, "One failed source")
        XCTAssertTrue(peers.contains { $0.isHistorical(now: anchor) }, "One stale source")
        let windows = overview.accounts.flatMap(\.windows)
        let levels = overview.accounts.flatMap { account in account.windows.map {
            WindowState(window: $0, readAt: account.updatedAt, sourceHealthy: true, hostAvailable: true, now: anchor)
        } }
        XCTAssertTrue(levels.contains { $0.remaining == 0 }, "An exhausted limit")
        XCTAssertTrue(levels.contains { ($0.remaining ?? 100) > 0 && $0.level == .critical }, "A near-empty limit")
        XCTAssertTrue(windows.contains { $0.resetsAt == nil }, "An unknown reset")
        XCTAssertFalse(overview.coverageIssues(days: 7, now: anchor).isEmpty, "Partial activity coverage")

        // The synthetic Connect flow keeps its token in memory and never needs the network or Keychain.
        let suite = "AIMeterPhoneTests.demo.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = DemoData.makeStore(.empty, anchor: anchor, suite: suite, directory: directory,
                                       latency: .zero, clock: { anchor })
        XCTAssertFalse(store.hasToken)
        do { try await store.add(host: DemoData.mac, token: String(repeating: "e", count: 64)); XCTFail("Wrong token accepted") }
        catch PeerFailure.unauthorized {}
        XCTAssertFalse(store.hasToken)
        try await store.add(host: DemoData.mac, token: DemoData.token)
        XCTAssertTrue(store.hasToken)
        XCTAssertEqual(store.hosts, [DemoData.mac])
    }

    @MainActor
    func testDemoConnectUsesOneClockForPastAndFutureAnchorsWithoutAnExistingCache() async throws {
        for stamp in ["2020-02-29T15:00:00Z", "2030-03-10T15:00:00Z"] {
            let anchor = try XCTUnwrap(MeterDate.parse(stamp))
            let suite = "AIMeterPhoneTests.demo-clock.\(UUID().uuidString)"
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            let store = DemoData.makeStore(.empty, anchor: anchor, suite: suite, directory: directory,
                                           latency: .zero, clock: { anchor })
            XCTAssertFalse(store.hasToken)
            try await store.add(host: DemoData.mac, token: DemoData.token)
            let reading = try XCTUnwrap(store.saved.first)
            XCTAssertEqual(reading.fetchedAt, anchor)
            XCTAssertEqual(MeterDate.parse(reading.snapshot.generatedAt), anchor)
            XCTAssertTrue(reading.snapshot.hasValidCoverage(through: anchor))
            let cache = directory.appendingPathComponent("last-readings.json")
            let persisted = try JSONDecoder().decode([SavedPeer].self, from: Data(contentsOf: cache))
            XCTAssertEqual(persisted.count, 1)
            XCTAssertEqual(persisted.first?.fetchedAt, anchor)
            XCTAssertEqual(store.hosts, [DemoData.mac])
        }
    }

    private var recordingCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    /// Opt in only for observations owned by these synthetic tests. The raw contract
    /// fixture and unknown/legacy tests intentionally never receive guessed metadata.
    private func recordedSyntheticSnapshot(_ snapshot: MeterSnapshot, timeZone: TimeZone? = nil) throws -> MeterSnapshot {
        var calendar = recordingCalendar
        if let timeZone { calendar.timeZone = timeZone }
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        var activity = try XCTUnwrap(document["activity"] as? [String: Any])
        let raw = activity["device"] as? [String: [String: [String: [String: Any]]]] ?? [:]
        let rawProjects = activity["device_projects"] as? [String: [String: [String: Int64]]] ?? [:]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        var histories: [String: Any] = [:]
        for provider in ["claude", "codex"] {
            var days: [String: Any] = [:], projects: [String: Any] = [:], buckets: [String: Any] = [:]
            for label in Set(raw.keys).union(rawProjects.keys) {
                let models = (raw[label]?[provider] ?? [:]).mapValues { counts in
                    ["input": counts["input"] ?? 0, "output": counts["output"] ?? 0,
                     "cacheRead": counts["cache_read"] ?? 0, "cacheWrite": counts["cache_write"] ?? 0,
                     "requests": counts["requests"] ?? 0, "cents": counts["cents"] ?? 0]
                }
                let names = rawProjects[label]?[provider] ?? [:]
                guard !models.isEmpty || !names.isEmpty else { continue }
                let date = try XCTUnwrap(formatter.date(from: label))
                XCTAssertEqual(formatter.string(from: date), label)
                let interval = try XCTUnwrap(calendar.dateInterval(of: .day, for: date))
                let start = interval.start.timeIntervalSince1970
                let id = "gregorian/\(calendar.timeZone.identifier)/recorded/\(label)/\(start)"
                days[label] = models
                projects[label] = names
                buckets[id] = ["context": ["timeZone": calendar.timeZone.identifier, "reconstruction": false],
                               "label": label, "start": start, "end": interval.end.timeIntervalSince1970,
                               "models": models, "projects": names]
            }
            histories[provider] = ["daySchema": 1, "legacyDayLabels": [], "days": days, "projects": projects,
                                   "dailyTotalsOnly": [:], "dayBuckets": buckets]
        }
        activity["device"] = [:]
        activity["device_projects"] = [:]
        activity["day_history_version"] = 1
        activity["device_day_history"] = histories
        activity["device_day_coverage"] = activity["device_coverage"]
        document["activity"] = activity
        return try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
    }

    func testLegacyContractHistoryOnEitherPlatformIsPreservedWithoutCertifyingDates() throws {
        for platform in ["macos", "windows"] {
            let snapshot = try contractFixture { document in
                document["device"] = ["id": "legacy-device", "name": "Legacy device", "platform": platform]
            }
            let at = try XCTUnwrap(MeterDate.parse(snapshot.generatedAt))
            let overview = MeterOverview(peers: [SavedPeer(host: "device.example.ts.net", fetchedAt: at, snapshot: snapshot)],
                                         now: at, calendar: recordingCalendar)
            XCTAssertTrue(overview.burn.isEmpty)
            XCTAssertTrue(overview.models.isEmpty)
            XCTAssertTrue(overview.projects.isEmpty)
            XCTAssertTrue(overview.dailyBurn(days: 7, now: at, calendar: recordingCalendar).isEmpty)
            XCTAssertEqual(snapshot.activity?.device?["2026-09-28"]?["claude"]?["synthetic-model"]?.total, 150)
            XCTAssertEqual(snapshot.activity?.deviceProjects?["2026-09-28"]?["claude"]?["Example Project"], 150)
            let retained = MeterOverview.prepareRetainedDays([SavedPeer(host: "device.example.ts.net", fetchedAt: at, snapshot: snapshot)])
            XCTAssertTrue(retained.contains { $0.detail.contains("cache read 30") })
            XCTAssertTrue(retained.contains { $0.detail.contains("Example Project: 150") })
            XCTAssertTrue(overview.burnCoverage.contains { $0.provider == "claude" && $0.status == "unknown"
                && $0.reason?.contains("Date unknown: 150 retained tokens") == true })
        }
    }

    private func contractFixture(_ mutate: ((inout [String: Any]) -> Void)? = nil) throws -> MeterSnapshot {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "snapshot-contract", withExtension: "json"))
        let data = try Data(contentsOf: url)
        guard let mutate else { return try JSONDecoder().decode(MeterSnapshot.self, from: data) }
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        mutate(&document)
        return try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
    }

    private func snapshot(device: String, tokens: Int, accountUsed: Int, accountAt: String,
                          recordedDays: Bool = false) throws -> MeterSnapshot {
        let json = """
        {
          "schema":"ai-meter.snapshot/1", "generated_at":"2026-09-28T11:00:00Z",
          "device":{"id":"\(device)","name":"\(device)","platform":"macos"},
          "providers":[],
          "codex_accounts":[{"email":"same@example.com","plan":"Pro","updated_at":"\(accountAt)",
            "windows":[{"id":"codex/5h","label":"5 hours","used_pct":\(accountUsed),"duration_min":300,"resets_at":"2026-09-29T09:00:00Z"}]}],
          "activity":{"device":{"2026-09-28":{"codex":{"gpt-test":{"input":\(tokens),"output":0,"cache_read":0,"cache_write":0}}}}}
        }
        """
        let value = try JSONDecoder().decode(MeterSnapshot.self, from: Data(json.utf8))
        if recordedDays { return try recordedSyntheticSnapshot(value) }
        return value
    }
}

private actor DelayedSnapshot {
    let started: XCTestExpectation
    private var continuation: CheckedContinuation<MeterSnapshot, Never>?

    init(started: XCTestExpectation) { self.started = started }

    func fetch() async -> MeterSnapshot {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
    }

    func respond(_ snapshot: MeterSnapshot) {
        continuation?.resume(returning: snapshot)
        continuation = nil
    }
}
