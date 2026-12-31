import Foundation

/// Synthetic phone parser/store regressions runnable on macOS without a simulator or Keychain access.
@main enum PhoneSyncTests {
    static let now = MeterDate.parse("2026-10-07T12:00:00Z")!
    static let host = "origin.example.ts.net"

    /// Legacy labels remain raw retained observations, never certified dated points.
    static func retainedTotal(_ peers: [SavedPeer]) -> Double {
        let unique = Dictionary(grouping: peers, by: { $0.snapshot.device.id }).compactMap { group in
            group.value.max {
                (MeterDate.parse($0.snapshot.generatedAt) ?? .distantPast, $0.fetchedAt, $0.host)
                    < (MeterDate.parse($1.snapshot.generatedAt) ?? .distantPast, $1.fetchedAt, $1.host)
            }
        }
        return unique.reduce(0) { total, peer in total + (peer.snapshot.activity?.device ?? [:]).values.reduce(0) { sum, providers in
            sum + providers.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.total } }
        } }
    }

    static func snapshot(id: String = "origin", generated: String = "2026-10-07T12:00:00Z",
                         status: String = "ok", relay: String? = nil,
                         days: [String: Any] = [:], projects: [String: Any] = [:],
                         hours: [String: Any] = [:], fine: [String: Any] = [:], coverage: [String: Any] = [:]) throws -> MeterSnapshot {
        var reading: [String: Any] = ["provider": "claude", "status": status, "account": "synthetic@example.test",
            "account_uuid": "synthetic-account", "organization_uuid": "synthetic-org",
            "updated_at": "2026-10-07T11:59:00Z", "windows": [["id": "claude/session", "used_pct": 70,
            "duration_min": 300, "resets_at": "2026-10-07T17:00:00Z"]],
            "work_capacity": ["hours": 2, "quality": "ready", "observed_hours": 3, "observed_days": 2,
                              "through": "2026-10-07T17:00:00Z"]]
        if let relay { reading["source_device"] = relay }
        let doc: [String: Any] = ["schema": "ai-meter.snapshot/1", "generated_at": generated,
            "device": ["id": id, "name": id, "platform": "macos"], "providers": [reading],
            "activity": ["device": days, "device_projects": projects, "device_hours": hours, "device_fine": fine, "device_coverage": coverage]]
        return try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: doc))
    }

    static func overviewLimits() throws {
        func window(_ id: String, _ used: Double?, _ minutes: Int?, _ reset: String = "2026-10-09T12:00:00Z") -> MeterSnapshot.LimitWindow {
            .init(id: id, label: nil, usedPercent: used, durationMinutes: minutes, resetsAt: reset)
        }
        func shown(_ windows: [MeterSnapshot.LimitWindow], _ provider: String = "claude") -> [String] {
            OverviewLimits.shown(windows, provider: provider, now: now).map(\.id)
        }
        let passed = "2026-10-07T11:00:00Z"
        let session = window("claude/session", 60, 300), week = window("claude/weekly_all", 10, 10_080)
        precondition(shown([session, week, window("fable/weekly_scoped", 90, 10_080)]) == ["claude/weekly_all"],
                     "The week leads, as on the desktops, whatever is fuller")
        precondition(shown([session, week, window("fable/weekly_scoped", 100, 10_080)]) == ["claude/weekly_all", "fable/weekly_scoped"],
                     "A limit that is used up stays visible beside the main one")
        precondition(shown([window("claude/session", 100, 300, passed), week]) == ["claude/weekly_all"], "A limit past its reset is not shown as used up")
        precondition(shown([session, window("claude/weekly_all", 95, 10_080, passed)]) == ["claude/session"], "A limit past its reset never leads")
        precondition(shown([window("claude/weekly_all", 95, 10_080, passed)]) == ["claude/weekly_all"], "The only reading stays, marked as not re-read")
        precondition(shown([session, window("claude/weekly_all", nil, 10_080)]) == ["claude/session"], "An unknown week does not lead")
        precondition(shown([window("cursor/plan", 10, nil), window("cursor/other", 40, nil)], "cursor") == ["cursor/other"])
        precondition(shown([window("antigravity/model-v2/a", 70, nil), window("antigravity/model-v2/b", 20, nil)], "antigravity") == ["antigravity/model-v2/b"])
        precondition(shown([]).isEmpty)
    }

    static func provenance() throws {
        let direct = SavedPeer(host: host, fetchedAt: now, snapshot: try snapshot(status: "error"))
        let relay = SavedPeer(host: "relay.example.ts.net", fetchedAt: now,
                              snapshot: try snapshot(id: "relay", relay: "origin"))
        for peers in [[direct, relay], [relay, direct]] {
            let overview = MeterOverview(peers: peers, now: now)
            let account = overview.accounts[0]
            precondition(account.host == host && account.originDevice == nil && !account.sourceHealthy,
                         "A relay cannot replace the original device's failed reading")
            precondition(overview.providerHosts["claude"] == host && overview.providers[0].status == "error")
            let state = WindowState(window: account.windows[0], readAt: account.updatedAt,
                                    sourceHealthy: account.sourceHealthy, hostAvailable: true, now: now)
            precondition(!state.isCurrent && state.valueLabel == "30% then")
            precondition(CapacityPlan.make(accounts: overview.accounts, unavailableHosts: [], now: now).slots.isEmpty)
        }
        let alone = MeterOverview(peers: [relay], now: now)
        precondition(alone.accounts[0].originDevice == "origin" && !alone.accounts[0].sourceHealthy)
        precondition(alone.accounts[0].workCapacity == nil && !alone.providers[0].sourceHealthy)
        precondition(CapacityPlan.make(accounts: alone.accounts, unavailableHosts: [], now: now).slots.isEmpty)
        let restored = try JSONDecoder().decode(MeterSnapshot.self, from: JSONEncoder().encode(relay.snapshot))
        precondition(restored.providers[0].sourceDevice == "origin", "Saved provenance survives restart")
    }

    @MainActor static func retention() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = directory.appendingPathComponent("cache.json")
        let initial = try snapshot(generated: "2026-10-07T11:59:00Z",
            days: ["2026-10-05": ["claude": ["old": ["input": 100]], "codex": ["retained": ["input": 20]]]],
            projects: ["2026-10-05": ["claude": ["old-project": 100]]],
            hours: ["2026-10-05T10Z": ["claude": 100]],
            fine: ["2026-10-05T10:00Z": ["claude": ["old": 100]]])
        let oldHost = "old.example.ts.net"
        try JSONEncoder().encode([SavedPeer(host: oldHost, fetchedAt: now, snapshot: initial)]).write(to: cache)
        var incoming = try snapshot(days: ["2026-10-06": ["claude": ["new": ["input": 50]]]])
        let preferences = MemoryPreferences(hosts: [host, oldHost])
        // The second paired address is unavailable, but its stable device ID supplies retained history.
        let store = PeerStore(preferences: preferences, cacheURL: cache, fetchSnapshot: { name, _ in
            if name == oldHost { throw PeerFailure.unavailable }
            return incoming
        }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { now })
        await store.refresh()
        precondition(retainedTotal(store.saved) == 170)
        await store.refresh()
        precondition(retainedTotal(store.saved) == 170, "Repeated polls do not add counts")
        let archived = store.saved.first { $0.host == host }!.snapshot.activity!
        precondition(archived.deviceProjects?["2026-10-05"]?["claude"]?["old-project"] == 100)
        precondition(archived.deviceHours?["2026-10-05T10Z"]?["claude"] == 100)
        precondition(archived.deviceFine?["2026-10-05T10:00Z"]?["claude"]?["old"] == 100)

        incoming = try snapshot(generated: "2026-10-07T12:01:00Z", status: "error",
            days: ["2026-10-05": ["claude": [:]], "2026-10-06": ["claude": ["corrected": ["input": 5]]]],
            projects: ["2026-10-05": ["claude": [:]]], hours: ["2026-10-05T10Z": ["claude": 0]],
            fine: ["2026-10-05T10:00Z": ["claude": [:]]])
        await store.refresh()
        let corrected = store.saved.first { $0.host == host }!
        precondition(retainedTotal(store.saved) == 25,
                     "Empty buckets retract only their provider; corrected model buckets replace whole model sets")
        precondition(corrected.snapshot.activity?.deviceProjects?["2026-10-05"]?["claude"]?.isEmpty == true)
        precondition(corrected.snapshot.activity?.deviceHours?["2026-10-05T10Z"]?["claude"] == 0)
        precondition(corrected.snapshot.activity?.deviceFine?["2026-10-05T10:00Z"]?["claude"]?.isEmpty == true)
        precondition(!store.overview(now: now).accounts[0].sourceHealthy, "Retained history never refreshes failed quota health")
        let durable = try JSONDecoder().decode([SavedPeer].self, from: Data(contentsOf: cache))
        precondition(durable.allSatisfy { $0.snapshot.hasValidDayHistory },
                     "Retaining legacy reports cannot invent unversioned qualified history fields")
        precondition(retainedTotal(durable) == 25,
                     "Assert the corrected archive is durable before testing restart")
        precondition(store.errors[host] == nil, "A successful-looking refresh must not hide a cache failure")
        let restarted = PeerStore(preferences: preferences, cacheURL: cache, fetchSnapshot: { _, _ in
            try snapshot(generated: "2026-10-07T11:00:00Z", days: ["2026-10-06": ["claude": ["bad": ["input": 999]]]])
        }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { now.addingTimeInterval(60) })
        await restarted.refresh()
        precondition(retainedTotal(restarted.saved) == 25)
        precondition(restarted.errors[host] == PeerFailure.olderSnapshot.localizedDescription)
        precondition(restarted.saved.first { $0.host == host }!.fetchedAt == corrected.fetchedAt,
                     "An older generation cannot refresh quota freshness")
        incoming = try snapshot(id: "replacement-device", generated: "2026-10-07T12:02:00Z",
                                days: ["2026-10-06": ["claude": ["new": ["input": 7]]]])
        await store.refresh()
        precondition(store.saved.first { $0.host == host }!.snapshot.activity?.device?.count == 1,
                     "A different stable device at the same host cannot inherit another device's buckets")
    }

    @MainActor static func futureRejection() async throws {
        let fixture = try CacheFixture(hosts: [host])
        defer { fixture.remove() }
        var incoming = try snapshot(generated: "2026-10-08T12:00:00Z")
        let store = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
                              fetchSnapshot: { _, _ in incoming }, readToken: { String(repeating: "a", count: 64) },
                              deleteToken: {}, clock: { now })
        await store.refresh()
        precondition(store.saved.isEmpty && !FileManager.default.fileExists(atPath: fixture.cache.path))
        precondition(store.errors[host] == PeerFailure.futureSnapshot.localizedDescription)

        incoming = try snapshot(generated: "2026-10-07T12:05:00Z")
        await store.refresh()
        precondition(store.errors[host] == nil && store.saved.count == 1, "The five-minute boundary is accepted")
        let durable = try Data(contentsOf: fixture.cache)
        incoming = try snapshot(generated: "2026-10-07T12:05:01Z")
        await store.refresh()
        precondition(store.errors[host] == PeerFailure.futureSnapshot.localizedDescription)
        let unchanged = try Data(contentsOf: fixture.cache)
        precondition(unchanged == durable, "Rejected generations cannot replace disk history")
        incoming = try snapshot(generated: "2026-10-07T12:04:59Z")
        await store.refresh()
        precondition(store.errors[host] == PeerFailure.olderSnapshot.localizedDescription,
                     "Plausible generations still reject older polls within the skew allowance")
    }

    @MainActor static func clockCorrection() async throws {
        let alias = "old.example.ts.net"
        // Cover a bad source clock and both devices having had the same bad clock before correction.
        for receivedAt in [now, now.addingTimeInterval(86400)] {
            let fixture = try CacheFixture(hosts: [host, alias])
            defer { fixture.remove() }
            let impossible = try snapshot(generated: "2026-10-08T12:00:00Z",
                days: ["2026-10-05": ["claude": ["old": ["input": 100]]],
                       "2026-10-06": ["claude": ["wrong": ["input": 999]]]],
                projects: ["2026-10-05": ["claude": ["retained-project": 100]]],
                hours: ["2026-10-05T10Z": ["claude": 100]],
                fine: ["2026-10-05T10:00Z": ["claude": ["old": 100]]])
            try JSONEncoder().encode([SavedPeer(host: alias, fetchedAt: receivedAt, snapshot: impossible)])
                .write(to: fixture.cache)
            let corrected = try snapshot(status: "error", days: ["2026-10-06": ["claude": ["corrected": ["input": 10]]]])
            let store = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache, fetchSnapshot: { name, _ in
                if name == alias { throw PeerFailure.unavailable }
                return corrected
            }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { now })
            await store.refresh()
            precondition(store.errors[host] == nil)
            precondition(store.saved.count == 1 && store.saved[0].host == host,
                         "A future-dated alias must not win device deduplication after recovery")
            let activity = store.saved[0].snapshot.activity!
            precondition(activity.deviceProjects?["2026-10-05"]?["claude"]?["retained-project"] == 100)
            precondition(activity.deviceHours?["2026-10-05T10Z"]?["claude"] == 100)
            precondition(activity.deviceFine?["2026-10-05T10:00Z"]?["claude"]?["old"] == 100)
            precondition(retainedTotal(store.saved) == 110)
            precondition(!store.overview(now: now).accounts[0].sourceHealthy,
                         "Recovering activity cannot restore the old successful quota reading")
            precondition(store.overview(now: now).accounts[0].updatedAt == MeterDate.parse("2026-10-07T11:59:00Z"))
            let durable = try JSONDecoder().decode([SavedPeer].self, from: Data(contentsOf: fixture.cache))
            precondition(durable[0].snapshot.generatedAt == corrected.generatedAt)
            let restarted = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
                                      readToken: { nil }, deleteToken: {}, clock: { now })
            await restarted.waitForHistory()
            precondition(retainedTotal(restarted.saved) == 110)
            precondition(!restarted.overview(now: now).accounts[0].sourceHealthy)
        }
    }

    @MainActor static func persistenceFailures() async throws {
        // Inject either directory or staged-file backup metadata failure while a prior cache exists.
        for failedStep in [1, 2] {
            let fixture = try CacheFixture(hosts: [host])
            defer { fixture.remove() }
            let initial = try snapshot(generated: "2026-10-07T11:59:00Z",
                                       days: ["2026-10-05": ["claude": ["old": ["input": 100]]]])
            let original = try JSONEncoder().encode([SavedPeer(host: host, fetchedAt: now.addingTimeInterval(-60), snapshot: initial)])
            try original.write(to: fixture.cache)
            var fail = true
            let store = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
                fetchSnapshot: { _, _ in try snapshot(days: ["2026-10-06": ["claude": ["new": ["input": 10]]]]) },
                readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { now },
                writeCache: { data, url in
                    var step = 0
                    try PeerCache.write(data, to: url) { target in
                        step += 1
                        if fail && step == failedStep { throw CocoaError(.fileWriteNoPermission) }
                        try PeerCache.excludeFromBackup(target)
                    }
                })
            await store.refresh()
            precondition(store.errors[host] == PeerFailure.cacheWrite.localizedDescription)
            let unchanged = try Data(contentsOf: fixture.cache)
            precondition(unchanged == original, "Failure must leave the prior cache intact")
            precondition(store.saved[0].fetchedAt == now.addingTimeInterval(-60), "Unsaved reads cannot appear successfully refreshed")
            precondition(retainedTotal(store.saved) == 100)
            let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            precondition(files == ["cache.json"],
                         "Failed private staging data is removed")
            let restarted = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache, readToken: { nil })
            await restarted.waitForHistory()
            precondition(retainedTotal(restarted.saved) == 100)
            fail = false
            await store.refresh()
            precondition(store.errors[host] == nil)
            let durable = try JSONDecoder().decode([SavedPeer].self, from: Data(contentsOf: fixture.cache))
            precondition(retainedTotal(durable) == 110)
            let attributes = try fixture.cache.resourceValues(forKeys: [.isExcludedFromBackupKey])
            precondition(attributes.isExcludedFromBackup == true, "Atomic replacement retains backup exclusion")
            let mode = try FileManager.default.attributesOfItem(atPath: fixture.cache.path)[.posixPermissions] as? NSNumber
            precondition(mode?.intValue == 0o600, "Mac host staging and atomic replacement retain owner-only permissions")
        }
    }

    @MainActor static func clockRollbackRefresh() async throws {
        let fixture = try CacheFixture(hosts: [host])
        defer { fixture.remove() }
        var time = now.addingTimeInterval(86400)
        var incoming = try snapshot(generated: "2026-10-08T12:00:00Z",
                                    days: ["2026-10-05": ["claude": ["old": ["input": 100]]]])
        var fetches = 0
        let store = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
            fetchSnapshot: { _, _ in fetches += 1; return incoming }, readToken: { String(repeating: "a", count: 64) },
            deleteToken: {}, clock: { time })
        await store.refreshIfDue()
        precondition(fetches == 1)
        time = now
        incoming = try snapshot(days: ["2026-10-06": ["claude": ["new": ["input": 10]]]])
        await store.refreshIfDue()
        precondition(fetches == 2 && store.errors[host] == nil, "A backward phone clock cannot suspend automatic recovery")
        precondition(retainedTotal(store.saved) == 110)
        let account = store.overview(now: now).accounts[0]
        let stale = WindowState(window: account.windows[0], readAt: account.updatedAt, sourceHealthy: account.sourceHealthy,
                                hostAvailable: true, now: now.addingTimeInterval(601))
        precondition(!stale.isCurrent, "Recovery never restamps old provider quota evidence")
        await store.refreshIfDue()
        precondition(fetches == 2, "The ordinary polling interval resumes after correction")
    }

    @MainActor static func reloadFailures() async throws {
        let fixture = try CacheFixture(hosts: [host])
        defer { fixture.remove() }
        let initial = try snapshot(generated: "2026-10-07T11:59:00Z",
                                   days: ["2026-10-05": ["claude": ["old": ["input": 100]]]])
        let original = try JSONEncoder().encode([SavedPeer(host: host, fetchedAt: now, snapshot: initial)])
        try original.write(to: fixture.cache)
        var locked = true
        var fetches = 0
        let store = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
            fetchSnapshot: { _, _ in
                fetches += 1
                return try snapshot(days: ["2026-10-06": ["claude": ["new": ["input": 10]]]])
            }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { now },
            readCache: { url in
                if locked { throw CocoaError(.fileReadNoPermission) }
                return try Data(contentsOf: url)
            })
        await store.waitForHistory()
        precondition(store.saved.isEmpty && store.errors[host] == PeerFailure.cacheRead.localizedDescription)
        await store.refresh()
        let unchanged = try Data(contentsOf: fixture.cache)
        precondition(fetches == 0 && unchanged == original,
                     "A transient load failure must not overwrite unread retained history")
        locked = false
        await store.refresh()
        precondition(fetches == 1 && store.errors[host] == nil)
        precondition(retainedTotal(store.saved) == 110)
        let corrupted = Data("invalid snapshot cache".utf8)
        try corrupted.write(to: fixture.cache)
        let corruptStore = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
            fetchSnapshot: { _, _ in fetches += 1; return initial }, readToken: { String(repeating: "a", count: 64) })
        await corruptStore.refresh()
        precondition(fetches == 1 && corruptStore.errors[host] == PeerFailure.cacheRead.localizedDescription)
        let preserved = try Data(contentsOf: fixture.cache)
        precondition(preserved == corrupted, "Unreadable cache remains recoverable")
    }

    static func cachedHealth() throws {
        let base = try snapshot(status: "error")
        var doc = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
        let live = (doc["providers"] as! [[String: Any]])[0]
        var cached = live
        cached["email"] = live["account"]
        doc["claude_accounts"] = [cached]
        func overview() throws -> MeterOverview {
            let decoded = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: doc))
            return MeterOverview(peers: [SavedPeer(host: host, fetchedAt: now, snapshot: decoded)], now: now)
        }
        let legacy = try overview()
        precondition(!legacy.accounts[0].sourceHealthy, "A failed origin cannot be healed by its legacy cache row")
        cached["source_unavailable"] = true
        doc["providers"] = []
        doc["claude_accounts"] = [cached]
        let failed = try overview()
        precondition(!failed.accounts[0].sourceHealthy, "Persisted failure survives without a live provider row")
        cached["source_unavailable"] = false
        doc["claude_accounts"] = [cached]
        let healthy = try overview()
        precondition(healthy.accounts[0].sourceHealthy,
                     "Explicit cached health is independent of another account's headline health")
    }

    static func coverageRetention() throws {
        func range(_ since: String, _ through: String) -> [String: String] {
            ["since": "2026-10-" + since + "T00:00:00Z", "through": "2026-10-" + through + "T00:00:00Z"]
        }
        func covers(_ snapshot: MeterSnapshot, _ since: String, _ through: String) -> Bool {
            let bounds = range(since, through)
            return BurnSourceCoverage(device: "Origin", provider: "claude",
                                      coverage: snapshot.activity?.deviceCoverage?["claude"], historical: false)
                .covers(since: MeterDate.parse(bounds["since"])!, through: MeterDate.parse(bounds["through"])!)
        }
        let original = try snapshot(coverage: ["claude": ["status": "complete", "daily": range("01", "05")]])
        let rolling = try snapshot(coverage: ["claude": ["status": "complete", "daily": range("06", "07")]])
            .retainingActivity(from: original)
        precondition(covers(rolling, "01", "05") && covers(rolling, "06", "07"))
        precondition(!covers(rolling, "04", "07"), "Retaining separate verified intervals cannot fill unknown gaps")
        let correction = try snapshot(coverage: ["claude": ["status": "partial", "daily": range("02", "04"),
            "daily_intervals": [range("02", "03")]]]).retainingActivity(from: rolling)
        precondition(covers(correction, "01", "03") && covers(correction, "04", "05") && covers(correction, "06", "07"))
        precondition(!covers(correction, "03", "04"), "An inspected partial horizon retracts the newly found hole")
        let empty = try snapshot(coverage: ["claude": ["status": "partial", "daily": range("02", "04"),
            "daily_intervals": []]]).retainingActivity(from: correction)
        precondition(covers(empty, "01", "02") && covers(empty, "04", "05") && !covers(empty, "02", "03"))
        let restarted = try JSONDecoder().decode(MeterSnapshot.self, from: JSONEncoder().encode(empty))
        precondition(covers(restarted, "01", "02") && !covers(restarted, "02", "04"),
                     "Retained coverage and explicit empty corrections survive restart")
    }

    static func coverageCorrectionHorizons() throws {
        func range(_ date: String) -> String { "2026-" + date + "T00:00:00Z" }
        func interval(_ since: String, _ through: String) -> [String: String] {
            ["since": range(since), "through": range(through)]
        }
        func decode(_ object: [String: Any]) throws -> MeterSnapshot.DeviceCoverage {
            try JSONDecoder().decode(MeterSnapshot.DeviceCoverage.self, from: JSONSerialization.data(withJSONObject: object))
        }
        for resolution in ["daily", "hourly", "fine"] {
            let old = try decode(["status": "complete", resolution: interval("01-01", "03-01")])
            let update = try decode(["status": "partial", resolution: interval("01-20", "01-21"),
                resolution + "_intervals": [interval("01-20", "01-21")],
                resolution + "_horizon": interval("01-10", "01-31")])
            let retained = update.retaining(from: old)
            func runs(_ coverage: MeterSnapshot.DeviceCoverage) -> [ClosedRange<Date>] {
                let values = resolution == "daily" ? coverage.dailyIntervals
                    : resolution == "hourly" ? coverage.hourlyIntervals : coverage.fineIntervals
                return (values ?? []).compactMap(\.dateRange)
            }
            func bounds(_ since: String, _ through: String) -> ClosedRange<Date> {
                MeterDate.parse(range(since))!...MeterDate.parse(range(through))!
            }
            precondition(runs(retained) == [bounds("01-01", "01-10"), bounds("01-20", "01-21"), bounds("01-31", "03-01")],
                         "Both bound and horizon revoke inspected gaps at every resolution")
            let revoke = try decode(["status": "unknown", resolution + "_intervals": [],
                                     resolution + "_horizon": interval("01-10", "01-31")])
            let revoked = revoke.retaining(from: retained)
            precondition(runs(revoked) == [bounds("01-01", "01-10"), bounds("01-31", "03-01")],
                         "Horizon-only revocation preserves valid evidence outside the horizon")
            let restarted = try JSONDecoder().decode(MeterSnapshot.DeviceCoverage.self, from: JSONEncoder().encode(revoked))
            precondition(runs(restarted) == runs(revoked))
        }
    }

    @MainActor static func coverageReceiptValidation() async throws {
        let fixture = try CacheFixture(hosts: [host])
        defer { fixture.remove() }
        let valid = ["since": "2026-10-01T00:00:00Z", "through": "2026-10-07T12:00:00Z"]
        let invalid = [
            ["since": "2026-10-06T00:00:00Z", "through": "2026-11-01T00:00:00Z"],
            ["since": "2026-10-06T00:00:00Z", "through": "2026-10-07T12:00:01Z"],
            ["since": "unknown", "through": "2026-10-07T12:00:00Z"],
            ["since": "2026-10-06T00:00:00Z", "through": "unknown"],
            ["since": "2026-10-07T12:00:00Z", "through": "2026-10-01T00:00:00Z"]
        ]
        func qualified(_ evidence: [String: Any], lane: String = "device_day_coverage") throws -> MeterSnapshot {
            var doc = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as! [String: Any]
            var activity = doc["activity"] as! [String: Any]
            activity["day_history_version"] = 1
            activity["device_day_history"] = ["claude": ["daySchema": 1, "days": [:], "projects": [:],
                "dailyTotalsOnly": [:], "dayBuckets": [:]]]
            activity[lane] = ["claude": evidence]
            doc["activity"] = activity
            return try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: doc))
        }
        var incoming = try qualified(["status": "complete", "daily": valid])
        let store = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
            fetchSnapshot: { _, _ in incoming }, readToken: { String(repeating: "a", count: 64) },
            deleteToken: {}, clock: { now })
        await store.refresh()
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        precondition(store.saved.count == 1 && store.errors[host] == nil)
        precondition(store.overview(now: now).dailyBurn(days: 3, now: now, calendar: calendar).count == 3,
                     "A successfully received empty full set can certify past idle days")
        let durable = try Data(contentsOf: fixture.cache)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let accepted = try encoder.encode(store.saved[0].snapshot)
        for lane in ["device_coverage", "device_day_coverage"] {
            for resolution in ["daily", "hourly", "fine"] {
                for suffix in ["", "_intervals", "_horizon"] {
                    for bad in invalid {
                        var evidence: [String: Any] = ["status": "complete", "daily": valid]
                        evidence[resolution + suffix] = suffix == "_intervals" ? [bad] as Any : bad as Any
                        incoming = try qualified(evidence, lane: lane)
                        precondition(!incoming.hasValidCoverage(through: now))
                        await store.refresh()
                        let bytes = try Data(contentsOf: fixture.cache)
                        let saved = try encoder.encode(store.saved[0].snapshot)
                        precondition(store.errors[host] == PeerFailure.invalidSnapshot.localizedDescription)
                        precondition(bytes == durable && saved == accepted && store.saved[0].fetchedAt == now,
                                     "Rejected coverage cannot replace last-good history, receipt, or durable bytes")
                    }
                }
            }
        }
        incoming = try qualified(["status": "unsupported", "daily": valid, "daily_intervals": [valid]])
        await store.refresh()
        precondition(store.errors[host] == PeerFailure.invalidSnapshot.localizedDescription)
        let unknown = try qualified(["status": "unknown", "daily": valid])
        precondition(unknown.hasValidCoverage(through: now))
        precondition(MeterOverview(peers: [SavedPeer(host: host, fetchedAt: now, snapshot: unknown)], now: now)
            .dailyBurn(days: 3, now: now, calendar: calendar).isEmpty,
                     "Unknown status with a bound alone cannot certify idle days")

        // Even after wall time passes the bad bound, cache evidence is checked at
        // its original receipt; failed hydration must preserve the original bytes.
        for bad in invalid {
            let cachedFixture = try CacheFixture(hosts: [host])
            defer { cachedFixture.remove() }
            let badSnapshot = try qualified(["status": "complete", "daily": bad])
            let bytes = try JSONEncoder().encode([SavedPeer(host: host, fetchedAt: now, snapshot: badSnapshot)])
            try bytes.write(to: cachedFixture.cache)
            var fetches = 0
            let restored = PeerStore(preferences: cachedFixture.preferences, cacheURL: cachedFixture.cache,
                fetchSnapshot: { _, _ in fetches += 1; return unknown }, readToken: { String(repeating: "a", count: 64) },
                deleteToken: {}, clock: { now.addingTimeInterval(90 * 86400) })
            await restored.waitForHistory()
            await restored.refresh()
            let preserved = try Data(contentsOf: cachedFixture.cache)
            precondition(restored.saved.isEmpty && restored.errors[host] == PeerFailure.cacheRead.localizedDescription)
            precondition(fetches == 0 && preserved == bytes)
            precondition(restored.overview(now: now).dailyBurn(days: 3, now: now, calendar: calendar).isEmpty)
        }
    }

    @MainActor static func retainedCoverageClockCorrection() async throws {
        let futureReceipt = MeterDate.parse("2026-11-01T12:00:00Z")!
        func interval(_ since: String, _ through: String) -> [String: String] { ["since": since, "through": through] }
        let past = interval("2026-10-01T00:00:00Z", "2026-10-02T00:00:00Z")
        let current = interval("2026-10-06T00:00:00Z", "2026-10-07T12:00:00Z")
        for (lane, enclosing) in ["device_coverage", "device_day_coverage"].flatMap({ lane in
            [false, true].map { (lane, $0) }
        }) {
            let future = interval(enclosing ? "2026-10-01T00:00:00Z" : "2026-10-30T00:00:00Z", "2026-10-31T12:00:00Z")
            let fixture = try CacheFixture(hosts: [host]); defer { fixture.remove() }
            func reading(futureClock: Bool) throws -> MeterSnapshot {
                let base = try snapshot(generated: futureClock ? "2026-10-31T12:00:00Z" : "2026-10-07T12:00:00Z",
                    days: futureClock ? ["raw-observation": ["claude": ["synthetic": ["input": 17]]]] : [:])
                var doc = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
                var activity = doc["activity"] as! [String: Any]
                activity["day_history_version"] = 1
                activity["device_day_history"] = ["claude": ["daySchema": 1, "days": [:], "projects": [:], "dailyTotalsOnly": [:], "dayBuckets": [:]]]
                var coverage: [String: Any] = ["status": "complete"]
                for resolution in ["daily", "hourly", "fine"] {
                    coverage[resolution] = futureClock ? future : current
                    coverage[resolution + "_intervals"] = futureClock ? [past, future] : [current]
                    coverage[resolution + "_horizon"] = futureClock ? future : current
                }
                activity[lane] = ["claude": coverage]; doc["activity"] = activity
                return try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: doc))
            }
            var receipt = futureReceipt, incoming = try reading(futureClock: true)
            let store = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
                fetchSnapshot: { _, _ in incoming }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { receipt })
            await store.refresh()
            precondition(store.saved.count == 1 && store.errors[host] == nil)
            receipt = now; incoming = try reading(futureClock: false)
            await store.refresh()
            precondition(store.errors[host] == nil && store.saved[0].fetchedAt == now,
                         "A valid reading after clock correction replaces the impossible generation")
            func verify(_ peer: SavedPeer) {
                precondition(peer.snapshot.hasValidCoverage(through: now))
                precondition(retainedTotal([peer]) == 17, "Quarantining coverage retains raw observed history")
                let activity = peer.snapshot.activity!
                let evidence = (lane == "device_coverage" ? activity.deviceCoverage : activity.deviceDayCoverage)!["claude"]!
                for runs in [evidence.dailyIntervals, evidence.hourlyIntervals, evidence.fineIntervals] {
                    let ranges = (runs ?? []).compactMap(\.dateRange)
                    let currentRange = MeterDate.parse(current["since"])!...MeterDate.parse(current["through"])!
                    let pastRange = MeterDate.parse(past["since"])!...MeterDate.parse(past["through"])!
                    precondition(ranges == [pastRange, currentRange],
                                 "Quarantine precedes coalescing so enclosing old runs cannot erase newly validated proof")
                }
                precondition(evidence.isValid(through: now))
                precondition(!BurnSourceCoverage(device: "Synthetic", provider: "claude", coverage: evidence, historical: false)
                    .covers(since: MeterDate.parse(future["since"])!, through: MeterDate.parse(future["through"])!),
                             "Future retained evidence cannot certify idle time after clock correction")
            }
            verify(store.saved[0])
            let restarted = PeerStore(preferences: fixture.preferences, cacheURL: fixture.cache,
                fetchSnapshot: { _, _ in incoming }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { now })
            await restarted.waitForHistory()
            precondition(restarted.saved.count == 1 && restarted.errors[host] == nil,
                         "The corrected cache passes its own receipt validation after restart")
            verify(restarted.saved[0])

            // Restoration can merge two independently valid receipts with an
            // earlier clock on the newer generation. Sanitize the prior first.
            let alias = "alias.example.ts.net"
            let mergedFixture = try CacheFixture(hosts: [host, alias]); defer { mergedFixture.remove() }
            var oldDocument = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reading(futureClock: true))) as! [String: Any]
            oldDocument["generated_at"] = "2026-10-07T11:00:00Z"
            let old = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: oldDocument))
            let receipts = [SavedPeer(host: alias, fetchedAt: futureReceipt, snapshot: old),
                            SavedPeer(host: host, fetchedAt: now, snapshot: incoming)]
            try JSONEncoder().encode(receipts).write(to: mergedFixture.cache)
            let merged = PeerStore(preferences: mergedFixture.preferences, cacheURL: mergedFixture.cache,
                fetchSnapshot: { _, _ in incoming }, readToken: { String(repeating: "a", count: 64) }, deleteToken: {}, clock: { now })
            await merged.waitForHistory()
            precondition(merged.saved.count == 1 && merged.errors.isEmpty)
            verify(merged.saved[0])
        }
    }

    /// Pairing writes the token only through the injected secret store, and only after a valid reading.
    @MainActor static func injectedSecret() async throws {
        var saved: [String] = []
        let reading = try snapshot()
        let store = PeerStore(preferences: MemoryPreferences(hosts: []), cacheURL: URL(fileURLWithPath: "/dev/null"),
                              fetchSnapshot: { _, _ in reading }, readToken: { nil },
                              saveToken: { saved.append($0) }, deleteToken: {}, clock: { now },
                              readCache: { _ in throw CocoaError(.fileReadNoSuchFile) }, writeCache: { _, _ in })
        let token = String(repeating: "a", count: 64)
        do { try await store.add(host: "not a tailnet name", token: token); preconditionFailure("Invalid host accepted") }
        catch PeerFailure.invalidHost {}
        precondition(saved.isEmpty, "A rejected pairing must not write a secret")
        try await store.add(host: host, token: token)
        precondition(saved == [token] && store.hosts == [host], "Pairing saves through the injected secret store")
    }

    static func meterLevels() {
        func level(_ used: Double?) -> WindowState.Level? {
            WindowState(window: .init(id: "codex/5h", label: nil, usedPercent: used, durationMinutes: 300,
                                      resetsAt: "2026-10-07T17:00:00Z"),
                        readAt: now, sourceHealthy: true, hostAvailable: true, now: now).level
        }
        precondition(level(100) == .critical && level(95) == .critical, "Exhausted and near-empty meters are critical")
        precondition(level(94) == .low && level(80) == .low && level(79) == .normal && level(nil) == nil)
    }

    static func additiveCursorIdentityCompatibility() throws {
        let identity: [String: String] = ["provider": "cursor", "kind": "cursor_jwt_subject", "value": "synthetic-issuer|account-A"]
        var document = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as! [String: Any]
        var providers = document["providers"] as! [[String: Any]]
        providers.append(["provider": "cursor", "status": "ok", "account_identity": identity,
                          "updated_at": "2026-10-07T11:59:00Z", "windows": []])
        document["providers"] = providers
        document["cursor_accounts"] = [["account_identity": identity, "windows": []]]
        let decoded = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
        precondition(decoded.providers.map(\.provider) == ["claude"],
                     "An invalid additive typed row leaves the legacy provider available")
        precondition(decoded.typedQuotaAccounts(fetchedAt: now, now: now).isEmpty)
        let peer = SavedPeer(host: host, fetchedAt: now, snapshot: decoded)
        let overview = MeterOverview(peers: [peer], now: now)
        precondition(overview.accounts.allSatisfy { $0.provider != "cursor" },
                     "Invalid typed rows do not become legacy accounts")
    }

    static func typedDirectReadingsStayOutOfLegacyCards() throws {
        let fixture = TypedPeerQuotaFixtures.self
        let window = fixture.cursorWindow
        let base: [String: Any] = ["provider": "cursor", "status": "ok", "account": "fallback@example.test"]
        let malformed = fixture.row("cursor", "invalid|", [window], extra: base)
        let failed = fixture.row("cursor", "issuer|failed", [window],
                                 extra: base.merging(["source_unavailable": true]) { _, new in new })
        let reset = fixture.row("cursor", "issuer|reset",
            [window.merging(["resets_at": fixture.generation]) { _, new in new }], extra: base)
        let current = fixture.row("cursor", "issuer|current", [window], extra: base)

        func parse(_ row: [String: Any]) throws -> MeterSnapshot {
            var document = fixture.document()
            document.removeValue(forKey: "cursor_accounts")
            document.removeValue(forKey: "antigravity_accounts")
            document["providers"] = [row]
            return try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
        }

        let cases: [([String: Any], Bool, Double?)] = [
            (malformed, false, nil), (failed, true, nil), (reset, true, nil), (current, true, 74.5)
        ]
        for (row, accepted, remaining) in cases {
            let snapshot = try parse(row)
            let peer = SavedPeer(host: host, fetchedAt: fixture.now, snapshot: snapshot)
            let overview = MeterOverview(peers: [peer], now: fixture.now)
            precondition(overview.providers.isEmpty && overview.accounts.isEmpty,
                         "A typed provider cannot produce a generic meter or account card")
            let readings = snapshot.typedQuotaAccounts(fetchedAt: fixture.now, now: fixture.now)
            precondition(readings.count == (accepted ? 1 : 0))
            if let reading = readings.first {
                precondition(reading.currentRemaining(reading.windows[0], transportCurrent: true, at: fixture.now) == remaining)
            }
        }

        var untyped = current
        untyped.removeValue(forKey: "account_identity")
        let absent = try parse(untyped)
        untyped["account_identity"] = NSNull()
        let explicitNull = try parse(untyped)
        for legacy in [absent, explicitNull] {
            precondition(legacy.providers.first?.sourceHealthy == true && legacy.providers.first?.account == "fallback@example.test",
                         "Older producers without a typed identity keep their generic cards")
            precondition(legacy.typedQuotaAccounts(fetchedAt: fixture.now, now: fixture.now).isEmpty)
        }
    }

    static func typedFutureGenerationDoesNotBecomeCurrent() throws {
        let fixture = TypedPeerQuotaFixtures.self
        func peer(generatedAhead seconds: TimeInterval) throws -> SavedPeer {
            var document = fixture.document()
            document["generated_at"] = ISO8601DateFormatter().string(from: fixture.now.addingTimeInterval(seconds))
            let snapshot = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
            return SavedPeer(host: host, fetchedAt: fixture.now,
                             snapshot: snapshot.quarantiningFutureCoverage(through: fixture.now))
        }
        let later = fixture.now.addingTimeInterval(10)
        // A peer clock a couple of seconds fast is within the skew tolerance and is shifted back.
        let nearby = try peer(generatedAhead: 2)
        let accepted = SavedPeer.typedQuotaSources([nearby], failedHosts: [], now: fixture.now)
        precondition(accepted.count == 1 && accepted[0].transportCurrent
                     && accepted[0].readings.allSatisfy { $0.observedAt <= fixture.now },
                     "A peer clock within the skew tolerance keeps its typed rows on this device's clock")
        let distant = try peer(generatedAhead: PeerClock.skewTolerance + 1)
        precondition(!distant.snapshot.providers.isEmpty, "The legacy clock skew policy remains available")
        precondition(SavedPeer.typedQuotaSources([distant], failedHosts: [], now: fixture.now).isEmpty)
        precondition(SavedPeer.typedQuotaSources([distant], failedHosts: [], now: later).isEmpty,
                     "A future generation beyond the tolerance cannot become eligible without a new authenticated receipt")
    }

    static func typedPeerReadings() throws {
        let fixture = TypedPeerQuotaFixtures.self
        let decoder = JSONDecoder()
        func decode(_ document: [String: Any]) throws -> MeterSnapshot {
            try decoder.decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
        }
        let document = fixture.document()
        let incoming = try decode(document)
        fixture.assertReadings(incoming.typedQuotaAccounts(fetchedAt: fixture.now, now: fixture.now))
        // A publisher clock two minutes fast keeps its rows, shifted back into this device's clock.
        let behind = fixture.now.addingTimeInterval(-120)
        let skewed = incoming.typedQuotaAccounts(fetchedAt: behind, now: behind)
        precondition(skewed.count == 5 && skewed.contains { $0.observedAt == fixture.observed.addingTimeInterval(-120) },
                     "Typed rows from a peer clock within the skew tolerance survive with corrected times")
        let farBehind = fixture.now.addingTimeInterval(-(PeerClock.skewTolerance + 1))
        precondition(incoming.typedQuotaAccounts(fetchedAt: farBehind, now: farBehind).isEmpty,
                     "A peer clock beyond the skew tolerance is still refused")
        precondition(incoming.providers.contains { $0.provider == "codex" }, "Malformed typed rows preserve legacy lanes")
        precondition(incoming.providers.map(\.provider) == ["codex", "antigravity"],
                     "Only legacy untyped providers contribute generic cards")

        let endpoint = SavedPeer(host: host, fetchedAt: fixture.now, snapshot: incoming)
        let duplicate = SavedPeer(host: "alias.example.ts.net", fetchedAt: fixture.now.addingTimeInterval(-1), snapshot: incoming)
        let sameName = SavedPeer(host: "second.example.ts.net", fetchedAt: fixture.now,
                                 snapshot: try decode(fixture.document(id: "second-id")))
        let sources = SavedPeer.typedQuotaSources([duplicate, endpoint, sameName], failedHosts: [host], now: fixture.now)
        precondition(sources.count == 2 && sources.first { $0.id == incoming.device.id }?.transportCurrent == false)
        precondition(sources.first { $0.id == "second-id" }?.transportCurrent == true,
                     "Duplicate endpoints collapse by device ID; equal device names do not collapse")
        let overview = MeterOverview(peers: [endpoint], now: fixture.now)
        precondition(!overview.accounts.contains { $0.provider == "cursor" || $0.email == "models@example.test" })

        var legacy = document
        legacy.removeValue(forKey: "cursor_accounts"); legacy.removeValue(forKey: "antigravity_accounts")
        legacy["providers"] = Array((document["providers"] as! [[String: Any]]).prefix(1))
        let older = try decode(legacy)
        let retained = incoming.retainingActivity(from: older).quarantiningFutureCoverage(through: fixture.now)
        fixture.assertReadings(retained.typedQuotaAccounts(fetchedAt: fixture.now, now: fixture.now))
        precondition(older.retainingActivity(from: incoming).typedQuotaAccounts(fetchedAt: fixture.now, now: fixture.now).isEmpty)
        let restored = try decoder.decode(MeterSnapshot.self, from: JSONEncoder().encode(incoming))
        precondition(restored.typedQuotaAccounts(fetchedAt: fixture.now, now: fixture.now).isEmpty,
                     "Phone history persistence does not store typed quota evidence")
    }

    @MainActor static func main() async throws {
        if CommandLine.arguments.contains("--claude-identity-only") {
            do { try await ClaudeIdentityCases.run() }
            catch { print("Phone Claude identity regression: \(error)"); exit(1) }
            print("Phone Claude identity and old-cache tests passed")
            return
        }
        try await ClaudeIdentityCases.run()
        try provenance()
        try overviewLimits()
        try additiveCursorIdentityCompatibility()
        try typedDirectReadingsStayOutOfLegacyCards()
        try typedFutureGenerationDoesNotBecomeCurrent()
        try typedPeerReadings()
        if CommandLine.arguments.contains("--typed-quota-only") {
            print("Phone typed peer quota tests passed")
            return
        }
        try await injectedSecret()
        meterLevels()
        try cachedHealth()
        try coverageRetention()
        try coverageCorrectionHorizons()
        try await coverageReceiptValidation()
        try await retainedCoverageClockCorrection()
        try await retention()
        try await futureRejection()
        try await clockCorrection()
        try await clockRollbackRefresh()
        try await persistenceFailures()
        try await reloadFailures()
        print("Phone sync provenance, retention, clock recovery, and persistence failure tests passed")
    }
}

private struct CacheFixture {
    let directory: URL
    let cache: URL
    let preferences: MemoryPreferences
    init(hosts: [String]) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        cache = directory.appendingPathComponent("cache.json")
        preferences = MemoryPreferences(hosts: hosts)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private final class MemoryPreferences: UserDefaults {
    let hosts: [String]
    init(hosts: [String]) { self.hosts = hosts; super.init(suiteName: nil)! }
    override func stringArray(forKey defaultName: String) -> [String]? { hosts }
    override func set(_ value: Any?, forKey defaultName: String) {}
}
