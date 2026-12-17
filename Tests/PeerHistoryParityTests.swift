import Foundation

@main
enum PeerHistoryParityTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let host = "100.64.0.2"

    static func document(at date: Date, id: String = "synthetic-pc", name: String = "PC",
                         activity: [String: Any] = [:]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schema": "ai-meter.snapshot/1", "generated_at": ISO8601DateFormatter().string(from: date),
            "device": ["id": id, "name": name, "platform": "windows"], "activity": activity,
            "providers": [["provider": "claude", "account": "test@example.com", "updated_at": ISO8601DateFormatter().string(from: date),
                "windows": [["id": "claude/weekly", "used_pct": 42, "duration_min": 10080]]]]
        ])
    }

    static func evidence(_ runs: [ActivityCoverageInterval], status: String = "partial") -> [String: Any] {
        ActivityCoverage(status: status, dailyIntervals: runs, hourlyIntervals: runs, fineIntervals: runs).snapshot
    }

    @MainActor static func main() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("peer-parity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let client = SyncClient(ownID: "synthetic-mac", cacheDirectory: cache)
        precondition(!client.isPolling && client.lastAttemptAt == nil)
        let oldTime = now.addingTimeInterval(-100 * 86400)
        let oldDay = dayKey(oldTime), oldHour = utcHourKey(oldTime), oldFine = fineKey(oldTime) + "Z"
        let day = dayKey(now), hour = utcHourKey(now), fine = fineKey(now) + "Z"
        let oldRun = ActivityCoverageInterval(since: oldTime, through: oldTime.addingTimeInterval(3600))
        let newRun = ActivityCoverageInterval(since: now.addingTimeInterval(-3600), through: now)
        let first = try document(at: now.addingTimeInterval(-7200), activity: [
            "device": [oldDay: ["claude": ["old-model": ["output": 100]]], day: ["claude": ["model": ["output": 90], "removed": ["output": 30]]]],
            "device_hours": [oldHour: ["claude": 100], hour: ["claude": 120]],
            "device_fine": [oldFine: ["claude": ["old-model": 100]], fine: ["claude": ["model": 90, "removed": 30]]],
            "device_projects": [oldDay: ["claude": ["Old project": 100]], day: ["claude": ["Project": 120]]],
            "device_coverage": ["claude": evidence([oldRun])]
        ])
        precondition(client.ingest(first, from: host, fetchedAt: now))
        precondition(client.peerIDByHost[host] == "synthetic-pc" && client.archiveError == nil)
        let corrected = try document(at: now, name: "Renamed PC", activity: [
            "device": [day: ["claude": ["model": ["output": 10]]]],
            "device_hours": [hour: ["claude": 10]],
            "device_fine": [fine: ["claude": ["model": 10]]],
            "device_projects": [day: ["claude": ["Project": 10]]],
            "device_coverage": ["claude": evidence([newRun])]
        ])
        precondition(client.ingest(corrected, from: host, fetchedAt: now))
        let once = client.peers["synthetic-pc"]!
        precondition(once.name == "Renamed PC" && client.peers.count == 1, "stable identity survives renaming")
        let ledger = once.ledgers[.claude]!
        precondition(ledger.days[oldDay]?["old-model"]?.output == 100 && ledger.days[day]?["model"]?.output == 10)
        precondition(ledger.days[day]?["removed"] == nil, "a provided model bucket replaces the complete old bucket")
        precondition(ledger.hours[hourKey(oldTime)] == 100 && ledger.hours[hourKey(now)] == 10)
        precondition(ledger.fine[fineKey(oldTime)]?["old-model"] == 100 && ledger.fine[fineKey(now)] == ["model": 10])
        precondition(ledger.projects[oldDay] == ["Old project": 100] && ledger.projects[day] == ["Project": 10])
        precondition(once.coverage[.claude]?.status == "partial")
        for minutes in [60, 5] {
            precondition(once.coverage[.claude]!.intervals(bucketMinutes: minutes) == [oldRun, newRun], "preserve explicit runs without filling the intervening gap")
        }
        precondition(client.ingest(corrected, from: host, fetchedAt: now))
        precondition(client.peers["synthetic-pc"] == once, "repeated snapshots are idempotent")
        precondition(!client.ingest(first, from: host, fetchedAt: now), "older snapshots cannot regress corrections")
        precondition(client.peers["synthetic-pc"] == once && client.lastErrors[host] == "Older snapshot ignored")
        precondition(client.peerIDByHost[host] == "synthetic-pc", "a failed contact retains identity but carries a visible error")
        let future = try document(at: PeerClock.horizon(after: now).addingTimeInterval(1))
        precondition(!client.ingest(future, from: host, fetchedAt: now))
        let futureRun = ActivityCoverageInterval(since: now, through: PeerClock.horizon(after: now).addingTimeInterval(60))
        let futureCoverage = try document(at: now, activity: ["device_coverage": ["claude": evidence([futureRun])]])
        precondition(!client.ingest(futureCoverage, from: host, fetchedAt: now))
        precondition(client.peers["synthetic-pc"] == once, "future claims never replace accepted metadata")
        precondition(client.ingest(corrected, from: host, fetchedAt: now))
        precondition(client.lastErrors[host] == nil, "successful retry clears the error")
        await client.waitForHistoryForTests()
        let restarted = SyncClient(ownID: "synthetic-mac", cacheDirectory: cache)
        await restarted.waitForHistoryForTests()
        let restored = restarted.peers["synthetic-pc"]!
        precondition(restarted.peerIDByHost.isEmpty && restarted.lastAttemptAt == nil, "an archive is never evidence of a contact in this process")
        precondition(restored.ledgers == once.ledgers && restored.coverage == once.coverage)
        precondition(!once.accounts.isEmpty && restored.accounts.isEmpty && restored.codexHistories.isEmpty, "restart restores usage metadata, never live quotas")
        let empty = try document(at: now, activity: [
            "device": [day: ["claude": [:]]], "device_hours": [hour: ["claude": 0]],
            "device_fine": [fine: ["claude": [:]]], "device_projects": [day: ["claude": [:]]]
        ])
        precondition(client.ingest(empty, from: host, fetchedAt: now))
        let cleared = client.peers["synthetic-pc"]!.ledgers[.claude]!
        precondition(cleared.days[day]?.isEmpty == true && cleared.hours[hourKey(now)] == 0)
        precondition(cleared.fine[fineKey(now)]?.isEmpty == true && cleared.projects[day]?.isEmpty == true)
        precondition(cleared.days[oldDay] == ledger.days[oldDay], "empty provided buckets clear only their own key")
        let other = try document(at: now, id: "other-pc", activity: ["device": [day: ["claude": ["model": ["output": 7]]]]])
        precondition(client.ingest(other, from: "100.64.0.3", fetchedAt: now) && client.peers.count == 2)
        let selfSnapshot = try document(at: now, id: "synthetic-mac")
        let invalidID = try document(at: now, id: "  ")
        precondition(!client.ingest(selfSnapshot, from: host, fetchedAt: now))
        precondition(!client.ingest(invalidID, from: host, fetchedAt: now))
        precondition(!client.ingest(Data("invalid".utf8), from: host, fetchedAt: now))
        let unstamped = Data(#"{"schema":"ai-meter.snapshot/1","device":{"id":"synthetic-pc"}}"#.utf8)
        precondition(!client.ingest(unstamped, from: host, fetchedAt: now), "a missing timestamp cannot bypass the monotonic snapshot check")
        try coverageCorrections()
        try omittedProjectCorrections()
        try unboundedCoverageRevocation()
        try await archiveFailures()
        try exporterCorrections()
        try await asyncLiveIngest()
        print("Peer history parity tests passed")
    }
}


extension PeerHistoryParityTests {
    @MainActor static func asyncLiveIngest() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("peer-async-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let client = SyncClient(ownID: "synthetic-mac", cacheDirectory: cache)
        let first = try document(at: now.addingTimeInterval(-60), activity: [
            "device": [dayKey(now): ["claude": ["Synthetic model": ["output": 100]]]],
            "device_projects": [dayKey(now): ["claude": ["Old project": 100]]]])
        let corrected = try document(at: now, activity: [
            "device": [dayKey(now): ["claude": ["Synthetic model": ["output": 10]]]]])
        let acceptedFirst = await client.ingestAsync(first, from: host, fetchedAt: now)
        let acceptedCorrection = await client.ingestAsync(corrected, from: host, fetchedAt: now)
        precondition(acceptedFirst && acceptedCorrection)
        let imported = try document(at: now.addingTimeInterval(1), activity: [
            "device": [dayKey(now): ["claude": ["Synthetic model": ["output": 7]]]]])
        precondition(client.ingest(imported, from: host, fetchedAt: now.addingTimeInterval(1)),
                     "Offline import can follow a pending live archive write")
        await client.waitForHistoryForTests()
        await client.waitForHistoryForTests()
        let restarted = SyncClient(ownID: "synthetic-mac", cacheDirectory: cache)
        await restarted.waitForHistoryForTests()
        let ledger = restarted.peers["synthetic-pc"]!.ledgers[.claude]!
        precondition(ledger.dailyTotals[dayKey(now)] == 7 && ledger.projects[dayKey(now)] == nil,
                     "background ingestion and offline import persist the newest correction in order")
        let olderAccepted = await client.ingestAsync(first, from: host, fetchedAt: now)
        precondition(!olderAccepted, "off-main parsing does not bypass monotonic snapshot checks")
    }

    @MainActor static func omittedProjectCorrections() throws {
        let client = SyncClient(ownID: "synthetic-mac", cacheDirectory: nil)
        let day = dayKey(now), oldDay = dayKey(daysAgo(1, from: now))
        let original = try document(at: now.addingTimeInterval(-1), activity: [
            "device": [day: ["claude": ["model": ["output": 100]]], oldDay: ["claude": ["model": ["output": 40]]]],
            "device_projects": [day: ["claude": ["Project": 100]], oldDay: ["claude": ["Retained project": 40]]]
        ])
        precondition(client.ingest(original, from: host, fetchedAt: now))
        let repeated = try document(at: now, activity: [
            "device": [day: ["claude": ["model": ["output": 100]]]]
        ])
        precondition(client.ingest(repeated, from: host, fetchedAt: now))
        precondition(client.peers["synthetic-pc"]!.ledgers[.claude]!.projects[day] == ["Project": 100],
                     "unchanged rolling daily observations preserve previously received project detail")
        let correction = try document(at: now, activity: [
            "device": [day: ["claude": ["model": ["output": 10]]]]
        ])
        precondition(client.ingest(correction, from: host, fetchedAt: now))
        let corrected = client.peers["synthetic-pc"]!.ledgers[.claude]!
        let split = corrected.breakdown(day: day, provider: .claude, projects: true)
        precondition(corrected.projects[day] == nil && split.values.reduce(0, +) == 10,
                     "aggregate daily corrections discard omitted stale project attribution")
        precondition(split[ActivityRemainder(provider: .claude, reason: .projectNotRecorded).key] == 10,
                     "corrected tokens without project detail remain explicitly unattributed")
        precondition(corrected.projects[oldDay] == ["Retained project": 40], "omitted old days preserve received detail")
        let deletion = try document(at: now, activity: ["device": [day: ["claude": [:]]]])
        precondition(client.ingest(deletion, from: host, fetchedAt: now))
        precondition(client.peers["synthetic-pc"]!.ledgers[.claude]!.breakdown(day: day, provider: .claude, projects: true).isEmpty,
                     "daily tombstones cannot retain project tokens")
    }

    @MainActor static func unboundedCoverageRevocation() throws {
        let client = SyncClient(ownID: "synthetic-mac", cacheDirectory: nil)
        let run = ActivityCoverageInterval(since: now.addingTimeInterval(-3600), through: now)
        let original = try document(at: now.addingTimeInterval(-1), activity: ["device_coverage": ["claude": evidence([run])]])
        precondition(client.ingest(original, from: host, fetchedAt: now))
        let legacy = try document(at: now, activity: ["device_coverage": ["claude": ["status": "unknown"]]])
        precondition(client.ingest(legacy, from: host, fetchedAt: now))
        for minutes in [60, 5] {
            precondition(client.peers["synthetic-pc"]!.coverage[.claude]!.intervals(bucketMinutes: minutes) == [run],
                         "an absent legacy coverage field preserves previously verified history")
        }
        let aged = ActivityCoverageInterval(since: now.addingTimeInterval(-100 * 86400), through: now.addingTimeInterval(-99 * 86400))
        let past = try document(at: now, activity: ["device_coverage": ["claude": evidence([aged, run])]])
        precondition(client.ingest(past, from: host, fetchedAt: now))
        let emptyWithoutHorizon = ActivityCoverage(status: "partial", hourlyIntervals: [], fineIntervals: [])
        let legacyEmpty = try document(at: now, activity: ["device_coverage": ["claude": emptyWithoutHorizon.snapshot]])
        precondition(client.ingest(legacyEmpty, from: host, fetchedAt: now))
        precondition(client.peers["synthetic-pc"]!.coverage[.claude]!.intervals(bucketMinutes: 5) == [aged, run],
                     "an unbounded empty report cannot revoke independently retained historical evidence")
        var revoked = ActivityCoverage(status: "complete", daily: run, hourly: run, fine: run)
        revoked.trimIntervals(at: now, dailyRetention: 400 * 86400, hourlyHoles: [run], fineHoles: [run])
        revoked.status = "partial"
        precondition(revoked.hourly == nil && revoked.fine == nil,
                     "scanner hole trimming clears singular bounds when no runs survive")
        let correction = try document(at: now, activity: ["device_coverage": ["claude": revoked.syncSnapshot(now: now)]])
        precondition(client.ingest(correction, from: host, fetchedAt: now))
        let current = client.peers["synthetic-pc"]!.coverage[.claude]!
        precondition(current.intervals(bucketMinutes: 1440).isEmpty, "Legacy source bounds never certify civil-day coverage")
        for minutes in [60, 5] {
            precondition(current.intervals(bucketMinutes: minutes) == [aged],
                         "scoped revocation clears recent holes while preserving older received coverage")
        }
    }

    @MainActor static func coverageCorrections() throws {
        let client = SyncClient(ownID: "synthetic-mac", cacheDirectory: nil)
        let start = now.addingTimeInterval(-8 * 3600)
        let full = ActivityCoverageInterval(since: start, through: now)
        let old = try document(at: now.addingTimeInterval(-1), activity: ["device_coverage": ["claude": evidence([full])]])
        precondition(client.ingest(old, from: host, fetchedAt: now))
        let left = ActivityCoverageInterval(since: start.addingTimeInterval(3600), through: start.addingTimeInterval(2 * 3600))
        let right = ActivityCoverageInterval(since: start.addingTimeInterval(4 * 3600), through: start.addingTimeInterval(5 * 3600))
        let correction = try document(at: now, activity: ["device_coverage": ["claude": evidence([left, right])]])
        precondition(client.ingest(correction, from: host, fetchedAt: now))
        let expected = [ActivityCoverageInterval(since: start, through: left.through),
                        ActivityCoverageInterval(since: right.since, through: now)]
        for minutes in [60, 5] {
            precondition(client.peers["synthetic-pc"]!.coverage[.claude]!.intervals(bucketMinutes: minutes) == expected,
                         "a newly discovered interior hole replaces old evidence while history outside the declared horizon survives")
        }
        let empty = ActivityCoverage(status: "partial", daily: full, hourly: full, fine: full,
                                     dailyIntervals: [], hourlyIntervals: [], fineIntervals: [])
        let revoked = try document(at: now, activity: ["device_coverage": ["claude": empty.snapshot]])
        precondition(client.ingest(revoked, from: host, fetchedAt: now))
        for minutes in [60, 5] {
            precondition(client.peers["synthetic-pc"]!.coverage[.claude]!.intervals(bucketMinutes: minutes).isEmpty,
                         "explicit empty runs retract coverage inside their declared horizon")
        }
    }

    @MainActor static func archiveFailures() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("peer-archive-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data("blocks directory creation".utf8).write(to: temporary)
        let client = SyncClient(ownID: "synthetic-mac", cacheDirectory: temporary)
        let data = try document(at: now)
        precondition(client.ingest(data, from: host, fetchedAt: now))
        await client.waitForHistoryForTests()
        precondition(client.archiveError != nil && client.archiveError?.contains(temporary.path) == false,
                     "live contact succeeds but archive failure remains visible without a raw path")
        precondition(client.lastErrors[host] == nil && client.peerIDByHost[host] == "synthetic-pc")
        try FileManager.default.removeItem(at: temporary)
        precondition(client.ingest(data, from: host, fetchedAt: now))
        await client.waitForHistoryForTests()
        precondition(client.archiveError == nil, "a successful save clears the persistence warning")
    }
}


extension PeerHistoryParityTests {
    @MainActor static func exporterCorrections() throws {
        let suite = "peer-export-corrections-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let activity = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        let store = MeterStore(preferences: preferences, activity: activity, burn: BurnHistory(url: nil))
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let snapshotTime = today.addingTimeInterval(12 * 3600)
        let firstDay = calendar.date(byAdding: .day, value: -2, to: today)!
        let secondDay = calendar.date(byAdding: .day, value: -1, to: today)!
        let from = firstDay.addingTimeInterval(18 * 3600 + 300)
        let to = secondDay.addingTimeInterval(18 * 3600 + 300)
        let full = ActivityCoverageInterval(since: firstDay, through: snapshotTime)
        let coverage = ActivityCoverage(status: "partial", dailyIntervals: [full], hourlyIntervals: [full], fineIntervals: [full])
        func exported(_ ledger: ActivityLedger, _ evidence: ActivityCoverage) throws -> Data {
            activity.load(local: [.claude: ledger], cursor: ActivityLedger(), at: snapshotTime, coverage: [.claude: evidence])
            return try JSONSerialization.data(withJSONObject: SnapshotWriter.document(store, now: snapshotTime))
        }
        func peer(_ client: SyncClient) -> PeerDevice { client.peers.values.first! }
        var original = ActivityLedger()
        original.add(from, model: "model", TokenCounts(output: 50), now: snapshotTime, project: "Project")
        let initial = try exported(original, coverage)
        let client = SyncClient(ownID: "synthetic-receiver", cacheDirectory: nil)
        precondition(client.ingest(initial, from: host, fetchedAt: snapshotTime))
        var moved = ActivityLedger()
        moved.add(to, model: "model", TokenCounts(output: 50), now: snapshotTime, project: "Project")
        let correction = try exported(moved, coverage)
        precondition(client.ingest(correction, from: host, fetchedAt: snapshotTime))
        let corrected = peer(client).ledgers[.claude]!
        precondition(corrected.dailyTotals[dayKey(from)] == nil && corrected.dailyTotals[dayKey(to)] == 50)
        precondition(corrected.hours[hourKey(from)] == 0 && corrected.hours[hourKey(to)] == 50)
        precondition(corrected.fine[fineKey(from)]?.isEmpty == true && corrected.fine[fineKey(to)] == ["model": 50])
        precondition(corrected.projects[dayKey(from)] == nil && corrected.projects[dayKey(to)] == ["Project": 50])
        precondition(corrected.dailyTotals.values.reduce(0, +) == 50, "moving the last observed event never adds its old and new buckets")
        let emptyExport = try exported(ActivityLedger(), coverage)
        precondition(client.ingest(emptyExport, from: host, fetchedAt: snapshotTime))
        let deleted = peer(client).ledgers[.claude]!
        precondition(deleted.dailyTotals.values.reduce(0, +) == 0 && deleted.hours.values.reduce(0, +) == 0)
        precondition(deleted.fine.values.flatMap { $0.values }.reduce(0, +) == 0 && deleted.projects.values.flatMap { $0.values }.reduce(0, +) == 0)

        // A legacy aggregate-only cache must also honor a provided empty day tombstone.
        var legacy = peer(client)
        var legacyLedger = legacy.ledgers[.claude]!
        legacyLedger.dailyTotalsOnly[dayKey(from)] = 999
        legacy = PeerDevice(id: legacy.id, name: legacy.name, platform: legacy.platform,
                            generatedAt: legacy.generatedAt, fetchedAt: legacy.fetchedAt,
                            ledgers: [.claude: legacyLedger], coverage: legacy.coverage)
        let tombstones = PeerDevice.parse(try exported(ActivityLedger(), coverage), fetchedAt: snapshotTime)!
        let reconciled = tombstones.retainingActivity(from: legacy).ledgers[.claude]!
        precondition(reconciled.dailyTotalsOnly[dayKey(from)] == nil && reconciled.dailyTotals[dayKey(from)] == nil)

        // Producer truncation and uncertainty deliberately cannot retract observed history.
        let uncertain = SyncClient(ownID: "synthetic-receiver", cacheDirectory: nil)
        precondition(uncertain.ingest(initial, from: host, fetchedAt: snapshotTime))
        let short = ActivityCoverageInterval(since: from.addingTimeInterval(120), through: from.addingTimeInterval(420))
        let partial = ActivityCoverage(status: "partial", dailyIntervals: [short], hourlyIntervals: [short], fineIntervals: [short])
        let partialExport = try exported(ActivityLedger(), partial)
        precondition(uncertain.ingest(partialExport, from: host, fetchedAt: snapshotTime))
        let held = peer(uncertain).ledgers[.claude]!
        precondition(held.dailyTotals[dayKey(from)] == nil && held.hours[hourKey(from)] == 50 && held.fine[fineKey(from)]?["model"] == 50)
        precondition(held.projects[dayKey(from)] == nil, "full day sets retract days independently of absolute-time coverage; UTC partial edges retain observations")
        let unknownExport = try exported(ActivityLedger(), ActivityCoverage())
        precondition(uncertain.ingest(unknownExport, from: host, fetchedAt: snapshotTime))
        precondition(peer(uncertain).ledgers[.claude] == held, "unknown intervals never imply deletion")

        let oldTime = snapshotTime.addingTimeInterval(-500 * 86400)
        var retained = ActivityLedger()
        retained.daySchema = 0
        retained.add(day: dayKey(oldTime), model: "old", TokenCounts(output: 7))
        retained.hours[hourKey(oldTime)] = 7
        retained.fine[fineKey(oldTime)] = ["old": 7]
        retained.projects[dayKey(oldTime)] = ["Old project": 7]
        let archived = PeerDevice(id: peer(uncertain).id, name: "PC", platform: "windows", generatedAt: snapshotTime,
                                  fetchedAt: snapshotTime, ledgers: [.claude: retained])
        let longCoverage = ActivityCoverageInterval(since: oldTime.addingTimeInterval(-86400), through: snapshotTime)
        let longEvidence = ActivityCoverage(status: "complete", daily: longCoverage, hourly: longCoverage, fine: longCoverage)
        let bounded = PeerDevice.parse(try exported(ActivityLedger(), longEvidence), fetchedAt: snapshotTime)!
        let preserved = bounded.retainingActivity(from: archived).ledgers[.claude]!
        precondition(preserved.priorPublisherDays[dayKey(oldTime)]?["old"]?.output == 7 && preserved.hours[hourKey(oldTime)] == 7)
        precondition(preserved.fine[fineKey(oldTime)]?["old"] == 7 && preserved.priorPublisherProjects[dayKey(oldTime)]?["Old project"] == 7,
                     "truncated history outside each export retention remains archived")
        precondition(bounded.ledgers[.claude]!.hours.count <= 2160 && bounded.ledgers[.claude]!.fine.count <= 576)
        precondition(bounded.ledgers[.claude]!.hours[hourKey(snapshotTime)] == nil && bounded.ledgers[.claude]!.fine[fineKey(snapshotTime)] == nil,
                     "the current incomplete bucket is never synthesized as zero")
        let futureBounds = ActivityCoverageInterval(since: snapshotTime, through: snapshotTime.addingTimeInterval(3600))
        let futureCoverage = ActivityCoverage(status: "complete", daily: futureBounds, hourly: futureBounds, fine: futureBounds)
        let future = PeerDevice.parse(try exported(ActivityLedger(), futureCoverage), fetchedAt: snapshotTime)
        precondition(future == nil, "Future coverage is rejected before it can create tombstones")
    }
}
