import Foundation
import Darwin

/// Every preference accessor used during construction is backed by this dictionary.
/// The inherited constructor registers a fresh synthetic suite; it never receives a real suite.
final class SnapshotClockPreferences: UserDefaults {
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

/// Minimal fixture: two synthetic models, one provider, empty activity, optional real recorder samples.
enum SnapshotClockData {
    static let now = Date(timeIntervalSince1970: 1_791_806_400)
    static let rules: [ProjectRule] = []
    static let capabilities = ModelCapabilities(version: 1, as_of: "2026-10-12",
        work_types: WorkType.allCases.map(\.rawValue), models: ["A", "B"].map { name in
            ModelCapabilities.Model(id: "synthetic-" + name.lowercased(), provider: "codex", display: "Synthetic " + name,
                scores: Dictionary(uniqueKeysWithValues: WorkType.allCases.map { ($0.rawValue, 80.0) }), confidence: "high", routable: true)
        })
    static var providerReads = 0
    static let credits = try! JSONDecoder().decode(CodexCredits.self, from: Data(#"{"hasCredits":true,"unlimited":false,"balance":"125.500000"}"#.utf8))
    static func report(account: String = "live@example.test", reset: Date? = nil, weekReset: Date? = nil,
                       modelReset: Date? = nil, expires: Date? = nil, session: Double = 40, week: Double = 20) -> UsageReport {
        var entries = [UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
            window: RateLimitWindow(usedPercent: session, windowDurationMins: 300,
                                    resetsAt: (reset ?? now.addingTimeInterval(3600)).timeIntervalSince1970)),
            UsageEntry(id: "main/week", bucketId: "main", bucketName: "Main",
            window: RateLimitWindow(usedPercent: week, windowDurationMins: 10080,
                                    resetsAt: (weekReset ?? now.addingTimeInterval(4 * 86400)).timeIntervalSince1970))]
        if let modelReset {
            entries.append(UsageEntry(id: "model/a", bucketId: "model", bucketName: "Synthetic A",
                window: RateLimitWindow(usedPercent: 30, windowDurationMins: 10080, resetsAt: modelReset.timeIntervalSince1970)))
        }
        return UsageReport(entries: entries, plan: "pro", availableResetCount: 3, account: account,
            promotions: [Promotion(id: "codex/usage-credits", provider: .codex, kind: .credit,
                title: "Usage credits", value: "Synthetic credits", expires: expires)],
            codexCredits: credits)
    }
    @MainActor static func store(report: UsageReport, observedAt: Date? = nil, cadence: Bool = false) -> MeterStore {
        let prefs = SnapshotClockPreferences(suiteName: "AIMeter.SnapshotClock.\(UUID().uuidString)")!
        prefs.set(["codex"], forKey: "enabledProviders")
        let cache = AccountCache(preferences: prefs)
        let source = ActivityStore(accounts: cache, preferences: prefs, cacheDirectory: nil,
            scanLocal: { _ in preconditionFailure("Forbidden scanner") },
            readCodexUsage: { preconditionFailure("Forbidden account-history request") },
            readCursor: { _ in preconditionFailure("Forbidden Cursor request") }, clock: { now })
        let forbidden: () async throws -> UsageReport = {
            providerReads += 1
            preconditionFailure("Forbidden provider request")
        }
        let readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, forbidden) })
        let burn = BurnHistory(url: nil, now: now)
        let store = MeterStore(preferences: prefs, readers: readers, activity: source,
            renewal: SignInRenewal(run: { _ in preconditionFailure("Forbidden renewal") }),
            promoFeed: PromoFeed(fetch: { preconditionFailure("Forbidden promotion request") }), burn: burn,
            officialUpdates: OfficialUpdates(cacheURL: nil, fetch: { _ in preconditionFailure("Forbidden news request") }),
            sync: SyncClient(ownID: "synthetic-device", cacheDirectory: nil, clock: { now }, overrides: UserOverrides()),
            overrides: UserOverrides())
        store.setCapabilitiesForTests(capabilities)
        store.now = now
        store.meter(.codex).report = report
        store.meter(.codex).updatedAt = observedAt ?? now
        store.meter(.codex).selectedID = report.entries.first!.id
        if cadence {
            for (day, weeklyStart) in [(-2, 10.0), (-1, 15.0)] {
                let start = now.addingTimeInterval(Double(day) * 86400 - 21600)
                let reset = start.addingTimeInterval(5 * 3600)
                for hour in 0...2 {
                    burn.record(.codex, report: self.report(account: report.account!, reset: reset,
                        session: 10 + Double(hour) * 10, week: weeklyStart + Double(hour) * 2),
                        at: start.addingTimeInterval(Double(hour) * 3600))
                }
            }
        }
        return store
    }
}

@main enum SnapshotClockTests {
    static let cases = ["passed-reset", "age-boundary", "future-observation", "expiry", "duplicate-credits",
                        "newer-cache", "alternative-cache", "model-reset", "runway",
                        "failed-read", "claude-cache", "other-binding-reset"]
    static let device: [String: Any] = ["id": "synthetic-device", "name": "Synthetic", "platform": "macos", "app_version": "synthetic"]
    @MainActor static var assertions: [(String, Bool)] = []
    @MainActor static func check(_ condition: @autoclosure () -> Bool, _ id: String) { assertions.append((id, condition())) }
    @MainActor static func provider(_ document: [String: Any]) -> [String: Any] {
        (document["providers"] as! [[String: Any]]).first { $0["provider"] as? String == "codex" }!
    }
    static func picks(_ document: [String: Any]) -> [[String: Any]] {
        let routing = document["routing"] as! [String: Any]
        return (routing["recommendations"] as! [String: [[String: Any]]])[WorkType.coding.rawValue]!
    }
    static func cached(_ document: [String: Any], email: String) -> [String: Any] {
        (document["codex_accounts"] as! [[String: Any]]).first { $0["email"] as? String == email }!
    }
    static func credits(_ entry: [String: Any]) -> [String: Any] { entry["codex_credits"] as! [String: Any] }
    @MainActor static func document(_ store: MeterStore, at date: Date, label: String) -> [String: Any] {
        let oldStoreNow = store.now, oldMeterTimes = store.meters.map(\.now)
        let report = store.meter(.codex).report!, updatedAt = store.meter(.codex).updatedAt
        let value = SnapshotWriter.document(store, now: date, device: device)
        check(value["generated_at"] as? String == SnapshotWriter.iso(date), label + ".requested-timestamp")
        check(store.now == oldStoreNow && store.meters.map(\.now) == oldMeterTimes, label + ".clock-immutable")
        check(store.meter(.codex).updatedAt == updatedAt && store.meter(.codex).report?.entries == report.entries &&
              store.meter(.codex).report?.codexCredits == report.codexCredits &&
              store.meter(.codex).report?.promotions == report.promotions &&
              store.meter(.codex).report?.availableResetCount == report.availableResetCount,
              label + ".reading-immutable")
        check(SnapshotClockData.providerReads == 0, label + ".zero-provider-reads")
        let entry = provider(value), windows = entry["windows"] as! [[String: Any]]
        check(windows.count == report.entries.count, label + ".raw-window-count")
        for (index, window) in windows.enumerated() {
            let expected = report.entries[index]
            check(window["id"] as? String == expected.id && window["duration_min"] as? Int == expected.window.windowDurationMins &&
                  window["used_pct"] as? Double == expected.window.usedPercent &&
                  window["resets_at"] as? String == expected.window.resetsAt.map { SnapshotWriter.iso(Date(timeIntervalSince1970: $0)) },
                  label + ".raw-window-\(index)")
        }
        check(entry["available_resets"] as? Int == 3 && credits(entry)["balance"] as? String == "125.500000",
              label + ".raw-resets-credit-amount")
        let rawPromotions = entry["promotions"] as! [[String: Any]]
        check(rawPromotions.count == 1 && rawPromotions[0]["id"] as? String == report.promotions[0].id &&
              rawPromotions[0]["actionable"] as? Bool == true &&
              rawPromotions[0]["title"] as? String == report.promotions[0].title &&
              rawPromotions[0]["value"] as? String == report.promotions[0].value &&
              rawPromotions[0]["expires"] as? String == report.promotions[0].expires.map(SnapshotWriter.iso),
              label + ".raw-promotion-preserved")
        return value
    }
    @MainActor static func run(_ name: String) {
        let t = SnapshotClockData.now
        switch name {
        case "passed-reset":
            let report = SnapshotClockData.report(reset: t.addingTimeInterval(1))
            let store = SnapshotClockData.store(report: report, cadence: true)
            let before = document(store, at: t, label: "before")
            check(provider(before)["work_capacity"] is [String: Any], "before.capacity-exercised")
            check(!picks(before).isEmpty && provider(before)["runway"] is [String: Any], "before.route-runway-exercised")
            let after = document(store, at: t.addingTimeInterval(2), label: "after")
            check(picks(after).isEmpty, "after.passed-reset-no-routing")
            check(provider(after)["runway"] is NSNull && provider(after)["work_capacity"] is NSNull,
                  "after.passed-reset-no-runway-capacity")
            check(provider(after)["status"] as? String == "ok" && credits(provider(after))["stale"] as? Bool == false,
                  "after.reset-does-not-stale-fresh-reading-or-credits")
        case "age-boundary":
            let store = SnapshotClockData.store(report: SnapshotClockData.report(), observedAt: t.addingTimeInterval(-599), cadence: true)
            let exact = document(store, at: t.addingTimeInterval(1), label: "age600")
            check(provider(exact)["status"] as? String == "ok" && credits(provider(exact))["stale"] as? Bool == false,
                  "age600.inclusive-fresh")
            check(provider(exact)["work_capacity"] is [String: Any], "age600.capacity-exercised")
            let after = document(store, at: t.addingTimeInterval(1.001), label: "age600001")
            check(provider(after)["status"] as? String == "stale" && credits(provider(after))["stale"] as? Bool == true,
                  "age600001.live-reading-credit-stale")
            check(provider(after)["runway"] is NSNull && provider(after)["work_capacity"] is NSNull,
                  "age600001.no-current-runway-capacity")
            check((after["promotions"] as! [[String: Any]]).isEmpty, "age600001.no-current-promotions")
            let route = picks(after)
            check(!route.isEmpty && route.allSatisfy { $0["stale"] as? Bool == true }, "age600001.identified-stale-route-retained")
            let freshFit = (picks(exact).first?["fit"] as? Int) ?? -1, staleFit = (route.first?["fit"] as? Int) ?? -1
            check(staleFit >= 0 && staleFit < freshFit, "age600001.routing-penalty")
        case "future-observation":
            let store = SnapshotClockData.store(report: SnapshotClockData.report(), observedAt: t.addingTimeInterval(1))
            let later = document(store, at: t.addingTimeInterval(2), label: "later")
            check(provider(later)["status"] as? String == "ok" && credits(provider(later))["stale"] as? Bool == false,
                  "later.new-reading-is-fresh-at-request-time")
            store.now = t.addingTimeInterval(10)
            let earlier = document(store, at: t, label: "earlier")
            check(provider(earlier)["status"] as? String == "stale" && credits(provider(earlier))["stale"] as? Bool == true,
                  "earlier.future-reading-is-stale-at-request-time")
            check(provider(earlier)["runway"] is NSNull && (earlier["promotions"] as! [[String: Any]]).isEmpty,
                  "earlier.no-current-derived-availability")
        case "expiry":
            let store = SnapshotClockData.store(report: SnapshotClockData.report(expires: t.addingTimeInterval(1)))
            let before = document(store, at: t, label: "before")
            check(!(before["promotions"] as! [[String: Any]]).isEmpty, "before.promotion-exercised")
            let after = document(store, at: t.addingTimeInterval(2), label: "after")
            check((after["promotions"] as! [[String: Any]]).isEmpty, "after.expired-top-level-promotion-removed")
            check(provider(after)["status"] as? String == "ok", "after.expiry-does-not-stale-reading")
        case "duplicate-credits":
            let report = SnapshotClockData.report(), observed = t.addingTimeInterval(-599)
            let store = SnapshotClockData.store(report: report, observedAt: observed)
            store.codexAccounts.record(report, at: observed)
            let after = document(store, at: t.addingTimeInterval(2), label: "after")
            let account = cached(after, email: report.account!)
            check(credits(provider(after))["stale"] as? Bool == true && credits(account)["stale"] as? Bool == true,
                  "after.live-and-exact-duplicate-credit-stale")
            check(account["source_unavailable"] as? Bool == true, "after.exact-duplicate-unavailable")
            check(credits(account)["balance"] as? String == "125.500000" && account["available_resets"] as? Int == 3,
                  "after.cached-raw-resets-credit-amount")
        case "newer-cache":
            let report = SnapshotClockData.report(), observed = t.addingTimeInterval(-599)
            let store = SnapshotClockData.store(report: report, observedAt: observed)
            store.codexAccounts.record(report, at: observed.addingTimeInterval(0.001))
            let other = SnapshotClockData.report(account: "other@example.test")
            store.codexAccounts.record(other, at: t)
            let after = document(store, at: t.addingTimeInterval(2), label: "after")
            check(credits(provider(after))["stale"] as? Bool == true, "after.live-credit-stale")
            let newer = cached(after, email: report.account!), independent = cached(after, email: other.account!)
            check(credits(newer)["stale"] as? Bool == false && newer["source_unavailable"] as? Bool == false,
                  "after.independent-newer-exact-time-preserved")
            check(credits(independent)["stale"] as? Bool == false && independent["source_unavailable"] as? Bool == false,
                  "after.other-account-not-suppressed")
            check(credits(newer)["balance"] as? String == "125.500000", "after.newer-credit-amount-preserved")
        case "alternative-cache":
            let store = SnapshotClockData.store(report: SnapshotClockData.report())
            let other = SnapshotClockData.report(account: "alternative@example.test")
            store.codexAccounts.record(other, at: t.addingTimeInterval(-599))
            let before = document(store, at: t.addingTimeInterval(1), label: "age600")
            check(picks(before).contains { $0["account"] as? String == other.account }, "age600.cached-route-exercised")
            let after = document(store, at: t.addingTimeInterval(1.001), label: "age600001")
            check(!picks(after).contains { $0["account"] as? String == other.account }, "age600001.old-alternative-cache-not-routed")
            let account = cached(after, email: other.account!)
            check(account["work_capacity"] is NSNull && (account["windows"] as! [[String: Any]]).count == 2,
                  "age600001.old-cache-remains-raw-unmeasured")
        case "model-reset":
            let store = SnapshotClockData.store(report: SnapshotClockData.report(modelReset: t.addingTimeInterval(1)))
            let before = document(store, at: t, label: "before")
            check(picks(before).contains { $0["model"] as? String == "synthetic-a" }, "before.matching-model-exercised")
            let after = document(store, at: t.addingTimeInterval(2), label: "after")
            check(!picks(after).contains { $0["model"] as? String == "synthetic-a" }, "after.passed-model-cap-excluded")
            check(picks(after).contains { $0["model"] as? String == "synthetic-b" }, "after.unaffected-model-remains")
        case "runway":
            let report = SnapshotClockData.report(), store = SnapshotClockData.store(report: SnapshotClockData.report(), cadence: true)
            let date = t.addingTimeInterval(360), after = document(store, at: date, label: "after")
            let expected = Runway(window: report.entries[0].window, now: date)!
            let actual = provider(after)["runway"] as! [String: Any]
            check(actual["hours_to_reset"] as? Double == (expected.hoursToReset * 10).rounded() / 10,
                  "after.runway-uses-request-time")
            check(provider(after)["work_capacity"] is [String: Any], "after.fresh-capacity-remains-measured")
        case "failed-read":
            let report = SnapshotClockData.report(), store = SnapshotClockData.store(report: SnapshotClockData.report())
            store.codexAccounts.record(report, at: t)
            store.meter(.codex).error = "Synthetic read failure"
            let after = document(store, at: t, label: "failed")
            check(provider(after)["status"] as? String == "error" && credits(provider(after))["stale"] as? Bool == true,
                  "failed.live-error-retains-stale-credit")
            check(credits(cached(after, email: report.account!))["stale"] as? Bool == true &&
                  cached(after, email: report.account!)["source_unavailable"] as? Bool == true,
                  "failed.exact-duplicate-invalidated")
            check(provider(after)["work_capacity"] is NSNull && provider(after)["runway"] is NSNull &&
                  (after["promotions"] as! [[String: Any]]).isEmpty, "failed.current-availability-unavailable")
        case "claude-cache":
            let store = SnapshotClockData.store(report: SnapshotClockData.report())
            let report = SnapshotClockData.report(account: "claude@example.test"), observed = t.addingTimeInterval(-599)
            store.setEnabled(.claude, true)
            store.meter(.claude).report = report
            store.meter(.claude).updatedAt = observed
            store.claudeAccounts.record(report, at: observed)
            let after = document(store, at: t.addingTimeInterval(2), label: "claude")
            let entries = after["claude_accounts"] as! [[String: Any]]
            check(entries.count == 1 && entries[0]["source_unavailable"] as? Bool == true,
                  "claude.cached-exact-duplicate-follows-request-time")
            check(entries[0]["work_capacity"] is NSNull && (entries[0]["windows"] as! [[String: Any]]).count == 2,
                  "claude.stale-history-preserved-without-current-capacity")
        case "other-binding-reset":
            let report = SnapshotClockData.report(weekReset: t.addingTimeInterval(1))
            let store = SnapshotClockData.store(report: report, cadence: true)
            let before = document(store, at: t, label: "before")
            check(!picks(before).isEmpty && provider(before)["work_capacity"] is [String: Any],
                  "before.other-binding-window-exercised")
            let after = document(store, at: t.addingTimeInterval(2), label: "after")
            check(picks(after).isEmpty && provider(after)["work_capacity"] is NSNull,
                  "after.other-binding-reset-excludes-routing-capacity")
            check(provider(after)["runway"] is [String: Any], "after.selected-unexpired-window-keeps-its-own-runway")
        default: preconditionFailure("Unknown bounded case")
        }
    }
    @MainActor static func main() throws {
        var checks = 0
        for name in cases {
            assertions = []
            run(name)
            let failures = assertions.filter { !$0.1 }.map(\.0)
            precondition(failures.isEmpty, "Snapshot clock case \(name): \(failures.joined(separator: ", "))")
            checks += assertions.count
        }
        print("Snapshot clock tests passed: \(checks) synthetic checks.")
    }
}
