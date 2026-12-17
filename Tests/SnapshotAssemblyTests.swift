import Foundation

final class SnapshotAssemblyPreferences: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Int, forKey key: String) { values[key] = value }
    override func set(_ value: Float, forKey key: String) { values[key] = value }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
    override func set(_ value: URL?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func array(forKey key: String) -> [Any]? { values[key] as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func integer(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    override func float(forKey key: String) -> Float { values[key] as? Float ?? 0 }
    override func url(forKey key: String) -> URL? { values[key] as? URL }
    override func double(forKey key: String) -> Double { values[key] as? Double ?? 0 }
    override func dictionaryRepresentation() -> [String: Any] { values }
    override func synchronize() -> Bool { preconditionFailure("Forbidden preference persistence") }
}


/// Isolated metadata only. Synthetic reader functions never invoke a provider or scanner.
@main enum SnapshotAssemblyTests {
    static let now = Date(timeIntervalSince1970: 1_791_806_400)
    static let device: [String: Any] = ["id": "synthetic-device", "name": "Synthetic", "platform": "macos", "app_version": "synthetic"]
    static let token = String(repeating: "a", count: 64)
    static func report(_ name: String, at now: Date = now, resets: Int = 3) -> UsageReport {
        UsageReport(entries: [UsageEntry(id: "main/week", bucketId: "main", bucketName: "Main",
            window: RateLimitWindow(usedPercent: name == "A" ? 20 : 80, windowDurationMins: 10080,
                resetsAt: now.addingTimeInterval(4 * 86400).timeIntervalSince1970))],
            plan: "pro", availableResetCount: resets, account: name.lowercased() + "@example.test")
    }
    @MainActor static func fixture(now: Date = now, announcements: ResetAnnouncements? = nil,
                                   read: (() async throws -> UsageReport)? = nil, activityCacheDirectory: URL? = nil) -> MeterStore {
        let prefs = SnapshotAssemblyPreferences(suiteName: "AIMeter.SnapshotAssembly.\(UUID().uuidString)")!
        prefs.set(["codex", "claude", "cursor"], forKey: "enabledProviders")
        let cache = AccountCache(preferences: prefs)
        let activity = ActivityStore(accounts: cache, preferences: prefs, cacheDirectory: activityCacheDirectory,
            scanLocal: { _ in preconditionFailure("Forbidden scanner") },
            readCodexUsage: { preconditionFailure("Forbidden account-history request") },
            readCursor: { _ in preconditionFailure("Forbidden Cursor request") }, clock: { now })
        let forbidden: () async throws -> UsageReport = { preconditionFailure("Forbidden provider request") }
        var readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, forbidden) })
        if let read { readers[.codex] = read }
        let store = MeterStore(preferences: prefs, announcements: announcements, readers: readers, activity: activity,
            renewal: SignInRenewal(run: { _ in preconditionFailure("Forbidden renewal") }),
            promoFeed: PromoFeed(fetch: { preconditionFailure("Forbidden promotion request") }),
            burn: BurnHistory(url: nil, now: now),
            officialUpdates: OfficialUpdates(cacheURL: nil, fetch: { _ in preconditionFailure("Forbidden news request") }),
            sync: SyncClient(ownID: "synthetic-device", cacheDirectory: nil, clock: { now }, overrides: UserOverrides()),
            overrides: UserOverrides())
        store.setCapabilitiesForTests(ModelCapabilities(version: 1, as_of: "2026-10-12",
            work_types: WorkType.allCases.map(\.rawValue), models: [ModelCapabilities.Model(id: "synthetic-a", provider: "codex",
                display: "Synthetic A", scores: Dictionary(uniqueKeysWithValues: WorkType.allCases.map { ($0.rawValue, 80.0) }),
                confidence: "high", routable: true)]))
        return store
    }
    @MainActor static func populate(_ store: MeterStore, name: String, at time: Date = now) {
        let report = report(name, at: time)
        for meter in store.meters {
            meter.report = report
            meter.updatedAt = time
            meter.selectedID = report.entries.first!.id
            meter.error = name == "B" ? "Synthetic unavailable" : nil
        }
        store.codexAccounts.record(report, at: time)
        store.claudeAccounts.record(report, at: time)
        var usage = CodexTokenUsage()
        usage.daily[dayKey(time)] = name == "A" ? 17 : 99
        store.codexAccounts.mergePeerTokenUsage(usage, account: report.account!, at: time)
        let identity = ProviderAccountIdentity(cursorSubject: "synthetic/" + name)!
        var cursor = report
        cursor.accountIdentity = identity
        store.cursorAccounts.record(cursor, at: time)
        var ledger = ActivityLedger()
        ledger.add(day: dayKey(time), model: name, TokenCounts(input: name == "A" ? 11 : 22))
        ledger.hours[hourKey(time)] = name == "A" ? 11 : 22
        ledger.fine[fineKey(time)] = [name: name == "A" ? 11 : 22]
        ledger.projects[dayKey(time)] = [name: name == "A" ? 11 : 22]
        let interval = ActivityCoverageInterval(since: time.addingTimeInterval(-86400), through: time)
        store.activity.load(local: [.claude: ledger, .codex: ledger], cursor: ledger, at: time)
        store.activity.replaceSnapshotEvidenceForTests(local: [.claude: ledger, .codex: ledger], cursor: ledger,
            coverage: [.claude: ActivityCoverage(status: "complete", daily: interval, hourly: interval, fine: interval),
                       .codex: ActivityCoverage(status: "complete", daily: interval, hourly: interval, fine: interval)],
            issues: name == "B" ? [.codex: "Synthetic gap"] : [:])
        store.promoFeed.replaceItemsForTests([Promotion(id: name, provider: .codex, kind: .announcement,
            title: name, value: name, date: time, actionable: false)])
        store.burn.record(.codex, report: report, at: time)
        if name == "B" { store.setCapabilitiesForTests(nil); store.setEnabled(.claude, false) }
    }
    static func normalized(_ document: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
    }
    /// Derive expected raw observations from the unchanged, independent old exporter fixture.
    /// Only the intentionally versioned day transport differs; UTC fields retain exact parity.
    static func verifyDaySchema(_ actual: [String: Any], against old: [String: Any]) throws {
        let activity = actual["activity"] as! [String: Any]
        let prior = old["activity"] as! [String: Any]
        let additions: Set<String> = ["day_history_version", "device_day_history", "account_day_history",
                                     "account_day_read_at", "history_state", "device_day_coverage", "cursor_event_ownership", "cursor_reported_cost"]
        precondition(Set(activity.keys) == Set(prior.keys).union(additions))
        for key in ["device_hours", "device_fine", "device_hour_models", "device_hour_projects", "device_fine_projects"] {
            let matches = try normalized([key: activity[key]!]) == normalized([key: prior[key]!])
            precondition(matches, "Independent UTC observation and dimension parity")
        }
        precondition((activity["device"] as! [String: Any]).isEmpty && (activity["device_projects"] as! [String: Any]).isEmpty)
        precondition(((activity["account"] as! [String: Any])["cursor"] as! [String: Any]).isEmpty)
        precondition(activity["day_history_version"] as? Int == 1)
        let state = activity["history_state"] as! [String: String]
        precondition(state == ["claude": "ready", "codex": "ready", "cursor": "ready"])
        let readAt = activity["account_day_read_at"] as! [String: Double]
        precondition(readAt == ["cursor": now.timeIntervalSince1970])
        let histories = activity["device_day_history"] as! [String: Any]
        let cursor = activity["account_day_history"] as! [String: Any]
        precondition(Set(histories.keys) == ["claude", "codex"] && Set(cursor.keys) == ["cursor"])
        for provider in ["claude", "codex", "cursor"] {
            var raw = ActivityLedger()
            let rows = prior["device"] as! [String: [String: [String: [String: Any]]]]
            let cursorRows = (prior["account"] as! [String: Any])["cursor"] as! [String: [String: [String: Any]]]
            let counts = provider == "cursor" ? cursorRows : rows.mapValues { $0[provider] ?? [:] }
            for (label, models) in counts {
                for (model, fields) in models {
                    func integer(_ key: String) -> Int64 { (fields[key] as? NSNumber)?.int64Value ?? 0 }
                    raw.add(day: label, model: model, TokenCounts(input: integer("input"), output: integer("output"),
                        cacheRead: integer("cache_read"), cacheWrite: integer("cache_write"), requests: Int(integer("requests")),
                        cents: (fields["cents"] as? NSNumber)?.doubleValue ?? 0))
                }
            }
            // populate deliberately supplies the same synthetic ledger to Cursor and local sources.
            let projects = prior["device_projects"] as! [String: [String: [String: Int64]]]
            raw.projects = projects.mapValues { $0[provider == "cursor" ? "claude" : provider] ?? [:] }
            let object = (provider == "cursor" ? cursor[provider]! : histories[provider]!) as! [String: Any]
            let names = ["input": "input", "output": "output", "cacheRead": "cache_read",
                         "cacheWrite": "cache_write", "requests": "requests", "cents": "cents"]
            let wireDays = counts.mapValues { models in models.mapValues { fields in
                Dictionary(uniqueKeysWithValues: names.map { ($0.key, fields[$0.value]!) })
            } }
            let expectedProjections: [String: Any] = ["days": wireDays, "unresolvedDays": wireDays,
                "projects": raw.projects, "unresolvedProjects": raw.projects,
                "dailyTotalsOnly": [String: Any](), "unresolvedTotals": [String: Any](), "dayBuckets": [String: Any]()]
            for (key, value) in expectedProjections {
                let matches = try normalized([key: object[key]!]) == normalized([key: value])
                precondition(matches, "Wire projections preserve independent raw observations, including unresolved detail")
            }
            let received = ActivityLedger.decodeDayHistory(object)
            precondition(received == raw, "Versioned transport conserves every independent legacy field without inferred day ownership")
        }
        let fullCoverageMatches = try normalized(["coverage": activity["device_day_coverage"]!])
            == normalized(["coverage": prior["device_coverage"]!])
        precondition(fullCoverageMatches)
        let formatter = ISO8601DateFormatter()
        let expectedUTC = (prior["device_coverage"] as! [String: [String: Any]]).mapValues { proof in
            var result = proof
            result.removeValue(forKey: "daily")
            result["daily_intervals"] = [Any]()
            result["daily_horizon"] = ["since": formatter.string(from: now.addingTimeInterval(-400 * 86400)),
                                       "through": formatter.string(from: now)]
            return result
        }
        let utcCoverageMatches = try normalized(["coverage": activity["device_coverage"]!])
            == normalized(["coverage": expectedUTC])
        precondition(utcCoverageMatches, "Down-level coverage retains exact providers, status and UTC bounds with explicit daily revocation")
    }

    @MainActor static func nextTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
    @MainActor static func typedPeerQuota() throws {
        let fixture = TypedPeerQuotaFixtures.self
        let document = fixture.document()
        func parse(_ document: [String: Any]) throws -> PeerDevice {
            let bytes = try JSONSerialization.data(withJSONObject: document)
            return PeerDevice.parse(bytes, fetchedAt: fixture.now, requireTimestamp: true, overrides: UserOverrides())!
        }
        let first = try parse(document)
        fixture.assertReadings(first.typedQuotaAccounts)
        precondition(first.accounts.map { $0.0 } == [.codex], "Typed readings cannot enter the legacy adoption lane")
        precondition(PeerActivityArchive(first).peer.typedQuotaAccounts.isEmpty)
        var old = document
        old.removeValue(forKey: "cursor_accounts"); old.removeValue(forKey: "antigravity_accounts")
        old["providers"] = Array((document["providers"] as! [[String: Any]]).prefix(1))
        let omitted = try parse(old)
        precondition(omitted.retainingActivity(from: first).typedQuotaAccounts.isEmpty,
                     "A second poll retains history without carrying forward omitted quota")
        precondition(first.retainingActivity(from: omitted).typedQuotaAccounts == first.typedQuotaAccounts)
        precondition(first != omitted, "A same-generation correction publishes typed quota changes")
    }

    @MainActor static func typedPeerConnectionRequiresConfiguration() throws {
        let fixture = TypedPeerQuotaFixtures.self
        let client = SyncClient(ownID: "synthetic-local", cacheDirectory: nil, clock: { fixture.now }, overrides: UserOverrides())
        let host = "100.64.1.1"
        let bytes = try JSONSerialization.data(withJSONObject: fixture.document())
        precondition(client.ingest(bytes, from: host, fetchedAt: fixture.now))
        let available = MacPeerQuotaView.sources(sync: client, configuredHosts: [host], hasToken: true, now: fixture.now)
        precondition(available.first?.transportCurrent == true)
        let removed = MacPeerQuotaView.sources(sync: client, configuredHosts: [], hasToken: true, now: fixture.now)
        let noToken = MacPeerQuotaView.sources(sync: client, configuredHosts: [host], hasToken: false, now: fixture.now)
        for sources in [removed, noToken] {
            precondition(sources.first?.transportCurrent == false && sources.first?.readings == available.first?.readings,
                         "Removing a host or token leaves readings historical without reusing the earlier connection")
        }
    }

    @MainActor static func typedQuotaExport() throws {
        let store = fixture()
        store.setEnabled(.antigravity, true)
        let observed = now.addingTimeInterval(-0.25)
        let cursor = UsageReport(entries: [UsageEntry(id: "api/plan", bucketId: "api", bucketName: "API",
            window: RateLimitWindow(usedPercent: 12.5, windowDurationMins: 43200, resetsAt: nil))],
            plan: "Synthetic", accountIdentity: ProviderAccountIdentity(cursorSubject: "Example|Private"))
        store.cursorAccounts.record(cursor, at: observed)
        let labels = TypedPeerQuotaFixtures.models
        let antigravity = UsageReport(entries: labels.map { label in
            UsageEntry(id: AntigravityUsage.modelID(label), bucketId: "antigravity", bucketName: "Antigravity",
                       window: RateLimitWindow(usedPercent: 17, windowDurationMins: nil, resetsAt: nil, periodName: label))
        }, plan: "Synthetic", account: "Original@Example.Test")
        store.antigravityAccounts.record(antigravity, at: observed)
        for (provider, report) in [(Provider.cursor, cursor), (.antigravity, antigravity)] {
            store.meter(provider).report = report
            store.meter(provider).updatedAt = observed
        }
        store.meter(.antigravity).error = "Synthetic read failed"
        let document = SnapshotAssembler().document(SnapshotCapture(store, now: now), now: now, device: device)
        let providers = document["providers"] as! [[String: Any]]
        let direct = providers.first { $0["provider"] as? String == "antigravity" }!
        precondition((direct["account_identity"] as? [String: String])?["value"] == "original@example.test")
        precondition((direct["windows"] as? [[String: Any]])?.compactMap { $0["period_name"] as? String } == labels)
        let bytes = try JSONSerialization.data(withJSONObject: document)
        let readings = PeerDevice.parse(bytes, fetchedAt: now, requireTimestamp: true, overrides: UserOverrides())!.typedQuotaAccounts
        precondition(readings.count == 2 && readings.allSatisfy { $0.observedAt == observed })
        precondition(readings.first { $0.identity.provider == .antigravity }?.sourceUnavailable == true,
                     "A direct provider failure cannot be hidden by its healthy cached duplicate")
        precondition(readings.first { $0.identity.provider == .cursor }?.identity.value == "Example|Private")

        store.setEnabled(.antigravity, false)
        let disabled = SnapshotAssembler().document(SnapshotCapture(store, now: now), now: now, device: device)
        precondition(disabled["antigravity_accounts"] == nil && store.antigravityAccounts.accounts.count == 1,
                     "Disabling Antigravity stops sharing its retained quota without deleting local evidence")
        let disabledBytes = try JSONSerialization.data(withJSONObject: disabled)
        precondition(!String(decoding: disabledBytes, as: UTF8.self).lowercased().contains("original@example.test"))
        store.setEnabled(.antigravity, true)

        var relay = antigravity
        relay.sourceDevice = "Some other source"
        store.meter(.antigravity).report = relay
        let relayed = SnapshotAssembler().document(SnapshotCapture(store, now: now), now: now, device: device)
        let relayedProviders = relayed["providers"] as! [[String: Any]]
        precondition(relayedProviders.first { $0["provider"] as? String == "antigravity" }?["account_identity"] == nil)
    }

    @MainActor static func main() async throws {
        try typedPeerQuota()
        try typedPeerConnectionRequiresConfiguration()
        try typedQuotaExport()
        if CommandLine.arguments.contains("--typed-quota-only") {
            print("Desktop typed peer quota tests passed")
            return
        }
        try await cursorAccountAuthority()
        try await cursorEventPrivacy()
        try await frozenFileAndHTTP()
        try await frozenHTTPAssembly()
        try await publicationOrdering()
        await boundedBurstAndCancellation()
        print("Snapshot assembly tests passed: immutable capture, actor progress, HTTP authentication, publication order, bounded burst")
    }
    @MainActor static func cursorAccountAuthority() async throws {
        func accountHistory(_ store: MeterStore) -> [String: Any] {
            let document = SnapshotAssembler().document(SnapshotCapture(store, now: now), now: now, device: device)
            return (document["activity"] as! [String: Any])["account_day_history"] as! [String: Any]
        }
        let neverRead = fixture()
        precondition(accountHistory(neverRead).isEmpty, "Default empty event cache is not an authoritative read")
        neverRead.activity.load(local: [:], cursor: ActivityLedger(), at: now)
        for scope in ["all", "local", "peer:synthetic"] {
            neverRead.activity.deviceScope = scope
            precondition(ActivityLedger.decodeDayHistory(accountHistory(neverRead)["cursor"]!)?.isEmpty == true,
                         "Known successful empty read publishes independently of selected device scope")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-authority-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("unreadable synthetic cache".utf8).write(to: root.appendingPathComponent("activity-cursor.day-v1.plist"))
        let unavailable = fixture(activityCacheDirectory: root)
        precondition(unavailable.activity.cursorHistoryLoading && accountHistory(unavailable).isEmpty, "Loading withholds authority")
        await unavailable.activity.waitForCursorHistoryForTests()
        precondition(unavailable.activity.cursorHistoryAvailability == "unavailable" && accountHistory(unavailable).isEmpty,
                     "Unreadable source never publishes an empty full-set retraction")
    }
    @MainActor static func cursorEventPrivacy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cursor-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let subject = "private-issuer|synthetic-account"
        var row = CursorActivityAccount(subject:subject)
        row.ledger.add(now,model:"synthetic",TokenCounts(input:7),now:now)
        row.reportedCost.add(now,model:"reported",TokenCounts(requests:1,cents:0),now:now)
        row.fetchedThrough=now; row.coveredSince=now.addingTimeInterval(-86400)
        let owned=CursorActivityAccounts(accounts:[subject:row],lastSelectedSubject:subject)
        try PropertyListEncoder().encode(owned).write(to:root.appendingPathComponent("activity-cursor.accounts-v1.plist"))
        let store=fixture(activityCacheDirectory:root)
        await store.activity.waitForCursorHistoryForTests()
        let document=SnapshotAssembler().document(SnapshotCapture(store,now:now),now:now,device:device)
        let bytes=try JSONSerialization.data(withJSONObject:document)
        precondition(!String(decoding:bytes,as:UTF8.self).contains(subject),"Event owner identity has no peer export capability")
        let activity=document["activity"] as! [String:Any]
        let ownership=activity["cursor_event_ownership"] as! [String:Any]
        precondition(ownership["status"] as? String == "last-verified-account" && ownership["identity_exported"] as? Bool == false)
        let cost=activity["cursor_reported_cost"] as! [String:Any]
        precondition(cost["cents"] as? Double == 0 && cost["coverage"] as? String == "complete")
        let history=activity["account_day_history"] as! [String:Any]
        precondition(ActivityLedger.decodeDayHistory(history["cursor"]!)?.counts(since:"").total == 7)
    }
    @MainActor static func frozenFileAndHTTP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-assembly-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("snapshot.json")
        let store = fixture()
        populate(store, name: "A")
        let expected = SnapshotWriter.document(store, now: now, device: device)
        let goldenPath: String
        if let flag = CommandLine.arguments.firstIndex(of: "--golden"), CommandLine.arguments.indices.contains(flag + 1) {
            goldenPath = CommandLine.arguments[flag + 1]
        } else { goldenPath = "Tests/Fixtures/snapshot-assembly-golden.json" }
        let golden = try Data(contentsOf: URL(fileURLWithPath: goldenPath))
        let old = try JSONSerialization.jsonObject(with: golden) as! [String: Any]
        try verifyDaySchema(expected, against: old)
        // Compare every historical field against the independent pre-worker exporter, while
        // pinning the new additive estimate separately rather than regenerating the golden.
        var compatibility = expected
        let wire = try JSONSerialization.jsonObject(with: normalized(expected)) as! [String: Any]
        let providers = wire["providers"] as! [[String: Any]]
        compatibility["providers"] = providers.map { provider in
            var original = provider
            precondition(original.removeValue(forKey: "observed_at") as? Double == now.timeIntervalSince1970,
                         "Additive observation time preserves the exact original read clock")
            let yields = original.removeValue(forKey: "plan_yield") as! [[String: Any]]
            precondition(yields.count == 1 && yields[0]["window"] as? String == "main/week")
            precondition(yields[0]["state"] as? String == "unavailable")
            precondition(yields[0]["full_allowance"] is NSNull && yields[0]["remaining_allowance"] is NSNull,
                         "Unconfigured native usage never becomes a measured zero")
            return original
        }
        for key in ["codex_accounts", "claude_accounts", "cursor_accounts"] {
            compatibility[key] = (wire[key] as! [[String: Any]]).map { account in
                var original = account
                precondition(original.removeValue(forKey: "observed_at") as? Double == now.timeIntervalSince1970)
                return original
            }
        }
        var unaffected = compatibility, oldUnaffected = old
        unaffected.removeValue(forKey: "activity"); oldUnaffected.removeValue(forKey: "activity")
        // Pricing provenance is additive; this fixture deliberately has no published prices.
        var routing = wire["routing"] as! [String:Any]
        var catalog = routing["catalog"] as! [String:Any]
        precondition((catalog.removeValue(forKey:"pricing_sources") as? [Any])?.isEmpty == true)
        precondition(catalog.removeValue(forKey:"pricing_context") is NSNull)
        precondition(catalog.removeValue(forKey:"pricing_verified_at") is NSNull)
        routing["catalog"] = catalog; unaffected["routing"] = routing
        let matchesOld = try normalized(unaffected) == normalized(oldUnaffected)
        precondition(matchesOld, "Fields outside the versioned activity contract match the independent pre-worker golden")
        // Compare the extracted pure transforms against the existing live-store implementations.
        let routingMatches = try normalized(expected["routing"] as! [String: Any]) == normalized(store.routing(at: now)!)
        precondition(routingMatches)
        let promotionsMatch = try normalized(["promotions": expected["promotions"]!]) == normalized(["promotions": store.promotions(at: now).map { SnapshotAssembler().promotion($0) }])
        precondition(promotionsMatch)
        let worker = SnapshotWorker(deviceForTests: device)
        let writer = SnapshotWriter(url: url, worker: worker)
        var response: (String, Data)?
        var calls = 0
        let server = SyncServer(snapshot: { cancellation, completion in
            calls += 1
            return worker.snapshot(store, now: now, cancellation: cancellation, completion: completion)
        }, device: { completion in completion(device); return true }, readToken: { token })
        server.respondForTests("GET /v1/snapshot HTTP/1.1\r\n\r\n") { status, _ in precondition(status == "401 Unauthorized") }
        server.respondForTests("GET /v1/health HTTP/1.1\r\nAuthorization: Bearer \(token)\r\n\r\n") { status, _ in precondition(status == "200 OK") }
        precondition(calls == 0 && worker.jobsForTests == 0, "Auth and health never capture history")
        let gate = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            worker.beforeAssembly = {
                precondition(!Thread.isMainThread, "Full dictionary assembly runs off MainActor")
                started.resume()
                gate.wait()
            }
            writer.writeIfChanged(store, now: now)
        }
        worker.beforeAssembly = nil
        server.respondForTests("GET /v1/snapshot HTTP/1.1\r\nAuthorization: Bearer \(token)\r\n\r\n") { response = ($0, $1) }
        await nextTurn()
        // MainActor is reachable with file assembly paused and authenticated HTTP queued.
        populate(store, name: "B", at: now.addingTimeInterval(61))
        store.now = now.addingTimeInterval(86400)
        precondition(response == nil && !FileManager.default.fileExists(atPath: url.path))
        gate.signal()
        await worker.drainForTests()
        let file = try Data(contentsOf: url)
        let document = try JSONSerialization.jsonObject(with: file) as! [String: Any]
        let expectedData = try normalized(expected)
        let fileMatches = try normalized(document) == expectedData
        precondition(fileMatches, "Every file field remains frozen A, with one capture clock")
        precondition(response?.0 == "200 OK" && response?.1 == expectedData, "Authenticated HTTP retains full frozen A")
        let changed = try normalized(SnapshotWriter.document(store, now: now.addingTimeInterval(61), device: device))
        precondition(changed != expectedData)
    }
    @MainActor static func frozenHTTPAssembly() async throws {
        let store = fixture()
        populate(store, name: "A")
        let expected = try normalized(SnapshotWriter.document(store, now: now, device: device))
        let worker = SnapshotWorker(deviceForTests: device)
        let gate = DispatchSemaphore(value: 0)
        var response: Data?
        let server = SyncServer(snapshot: { cancellation, completion in
            worker.snapshot(store, now: now, cancellation: cancellation, completion: completion)
        }, device: { completion in completion(device); return true }, readToken: { token })
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            worker.beforeAssembly = { precondition(!Thread.isMainThread); started.resume(); gate.wait() }
            server.respondForTests("GET /v1/snapshot HTTP/1.1\r\nAuthorization: Bearer \(token)\r\n\r\n") { status, body in
                precondition(status == "200 OK")
                response = body
            }
        }
        worker.beforeAssembly = nil
        populate(store, name: "B", at: now.addingTimeInterval(61))
        precondition(response == nil, "MainActor advances while authenticated HTTP assembly itself is blocked")
        gate.signal()
        await worker.drainForTests()
        precondition(response == expected, "Active HTTP assembly uses only its frozen A capture")
    }
    @MainActor static func publicationOrdering() async throws {
        let wall = Date()
        let prefs = SnapshotAssemblyPreferences(suiteName: "AIMeter.Publication.\(UUID().uuidString)")!
        let announcements = ResetAnnouncements(preferences: prefs,
            latest: ResetAnnouncement(id: "123", text: "Synthetic reset", date: wall.addingTimeInterval(-60)))
        announcements.observeResetCount(1, at: wall.addingTimeInterval(-1))
        let incoming = report("A", at: wall, resets: 2)
        let store = fixture(now: wall, announcements: announcements, read: { incoming })
        precondition(store.codexAccounts.accounts.isEmpty)
        let worker = SnapshotWorker(deviceForTests: device)
        var captured: SnapshotCapture?
        let completed: Void = await withCheckedContinuation { continuation in
            announcements.onChange = {
                // Qualification updates the account cache before live publication. This real
                // onResult callback still precedes burn publication; snapshot capture must defer
                // until the next turn so it sees the complete qualified reading and its history.
                let meter = store.meter(.codex)
                let saved = store.codexAccounts.accounts
                precondition(saved.count == 1 && saved[0].entries == incoming.entries
                    && saved[0].availableResetCount == 2 && saved[0].updatedAt == meter.updatedAt,
                    "Pre-publication qualification makes the current raw account reading available to observers")
                precondition(meter.report?.entries == incoming.entries && meter.report?.availableResetCount == 2)
                precondition(store.burn.evidenceSnapshot().samples.isEmpty)
                worker.submit(store, consume: { _, value in captured = value; return true }, completion: { _, _ in continuation.resume() })
            }
            store.meter(.codex).refresh()
        }
        _ = completed
        precondition(captured?.meter(.codex).report?.availableResetCount == 2)
        precondition(captured?.codexAccounts.first?.availableResetCount == 2 && captured?.burn.samples.isEmpty == false,
                     "Next-turn capture follows cache and burn publication after reset acknowledgement")
        precondition(captured!.now >= captured!.meter(.codex).updatedAt!)
    }
    @MainActor static func boundedBurstAndCancellation() async {
        let store = fixture()
        populate(store, name: "A")
        let worker = SnapshotWorker(deviceForTests: device)
        let gate = DispatchSemaphore(value: 0)
        var finished = 0
        var entered = 0
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            worker.beforeAssembly = { started.resume(); gate.wait() }
            worker.submit(store, now: now, consume: { _, _ in entered += 1; return true }, completion: { _, _ in finished += 1 })
        }
        worker.beforeAssembly = nil
        let cancellation = SnapshotCancellation()
        for _ in 0..<8 {
            precondition(worker.submit(store, now: now, cancellation: cancellation,
                consume: { _, _ in entered += 1; return true }, completion: { _, _ in finished += 1 }))
        }
        precondition(worker.jobsForTests == 9)
        precondition(!worker.submit(store, consume: { _, _ in preconditionFailure("Unbounded queue") }, completion: { _, _ in }))
        await nextTurn()
        cancellation.cancel()
        gate.signal()
        await worker.drainForTests()
        precondition(worker.jobsForTests == 0 && finished == 9 && entered == 1,
                     "Disconnected queued clients are bounded and skip assembly")
    }
}
