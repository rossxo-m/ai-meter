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
enum SnapshotAssemblyBaselineFixture {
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
                                   read: (() async throws -> UsageReport)? = nil) -> MeterStore {
        let prefs = SnapshotAssemblyPreferences(suiteName: "AIMeter.SnapshotAssembly.\(UUID().uuidString)")!
        prefs.set(["codex", "claude", "cursor"], forKey: "enabledProviders")
        let cache = AccountCache(preferences: prefs)
        let activity = ActivityStore(accounts: cache, preferences: prefs, cacheDirectory: nil,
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
        store.activity.replaceSnapshotEvidenceForTests(local: [.claude: ledger, .codex: ledger], cursor: ledger,
            coverage: [.claude: ActivityCoverage(status: "complete", daily: interval, hourly: interval, fine: interval),
                       .codex: ActivityCoverage(status: "complete", daily: interval, hourly: interval, fine: interval)],
            issues: name == "B" ? [.codex: "Synthetic gap"] : [:])
        store.promoFeed.replaceItemsForTests([Promotion(id: name, provider: .codex, kind: .announcement,
            title: name, value: name, date: time, actionable: false)])
        store.burn.record(.codex, report: report, at: time)
        if name == "B" { store.setCapabilitiesForTests(nil); store.setEnabled(.claude, false) }
    }
    @MainActor static func export(to path: String) throws {
        let store = fixture()
        populate(store, name: "A")
        let document = SnapshotWriter.document(store, now: now, device: device)
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: URL(fileURLWithPath: path))
        print("Synthetic pre-worker snapshot baseline exported")
    }
}

@main enum SnapshotAssemblyBaselineExporter {
    @MainActor static func main() throws {
        precondition(CommandLine.arguments.count == 2, "Pass a synthetic JSON output path")
        try SnapshotAssemblyBaselineFixture.export(to: CommandLine.arguments[1])
    }
}
