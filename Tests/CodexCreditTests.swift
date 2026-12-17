import Foundation

@main enum CodexCreditTests {
    static var checks = 0
    static let now = Date(timeIntervalSince1970: 1_791_190_000)
    static let sample = #"{"hasCredits":true,"unlimited":false,"balance":"125.500000"}"#
    static let zero = #"{"hasCredits":false,"unlimited":false,"balance":"0"}"#

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }
    static func parsed(_ credits: String?, account: String = "sample@example.test") throws -> UsageSnapshot {
        let field = credits.map { ",\"credits\":\($0)" } ?? ""
        return try UsageSnapshot(data: Data("{\"rateLimits\":{\"primary\":{\"usedPercent\":15,\"windowDurationMins\":300,\"resetsAt\":1791200000}\(field)},\"rateLimitResetCredits\":{\"availableCount\":0},\"meterAccount\":{\"email\":\"\(account)\",\"planType\":\"pro\"}}".utf8))
    }
    @MainActor static func main() async throws {
        try parsing()
        try authoritativeMap()
        try cacheRoundtrip()
        try peerRoundtrip()
        try viewStates()
        try await failurePropagation()
        print("Codex credit tests passed: \(checks) synthetic checks.")
    }

    static func parsing() throws {
        let value = try parsed(sample)
        check(value.codexCredits?.balance == "125.500000", "retain exact provider balance string")
        check(value.codexCredits?.label == "125.5 credits", "format credit units without inferring dollars")
        check(value.availableResetCount == 0, "usage credits are independent of confirmed zero reset credits")
        check(value.report.promotions.count == 1 && value.report.promotions[0].kind == .credit,
              "known positive usage credits surface as credit promotion")
        check(value.report.details.first?.label == "Codex credits", "generic hover details always include credits")
        for (json, label, actionable) in [
            (zero, "0 credits", false),
            (#"{"hasCredits":false,"unlimited":false}"#, "No credits", false),
            (#"{"hasCredits":true,"unlimited":false}"#, "Available · balance unknown", false),
            (#"{"hasCredits":true,"unlimited":true,"balance":null}"#, "Unlimited", true),
            (#"{"hasCredits":true,"unlimited":false,"balance":"0.001"}"#, "<0.01 credits", true),
            (#"{"hasCredits":true,"unlimited":false,"balance":"125.5678"}"#, "125.57 credits", true)
        ] {
            let snapshot = try parsed(json)
            check(snapshot.codexCredits?.label == label, "known credit state is represented explicitly")
            check(snapshot.report.promotions.contains { $0.kind == .credit } == actionable,
                  "only known positive or unlimited amounts create actionable gifts")
        }
        for json: String? in [nil, "null", "[]", "false", "{}",
            #"{"hasCredits":1,"unlimited":false,"balance":"125.5"}"#,
            #"{"hasCredits":true,"unlimited":"false","balance":"125.5"}"#,
            #"{"hasCredits":true,"unlimited":false,"balance":125.5}"#,
            #"{"hasCredits":true,"unlimited":false,"balance":"NaN"}"#,
            #"{"hasCredits":true,"unlimited":false,"balance":"-1"}"#,
            #"{"hasCredits":true,"unlimited":false,"balance":"$125.5"}"#,
            #"{"hasCredits":false,"unlimited":false,"balance":"125.5"}"#] {
            let snapshot = try parsed(json)
            check(snapshot.codexCredits == nil && snapshot.windows.first?.window.usedPercent == 15,
                  "missing or invalid optional credit metadata never invalidates quotas")
            check(snapshot.report.details.first?.value == "Unavailable" && snapshot.report.promotions.isEmpty,
                  "unknown credits never become zero or an actionable gift")
        }
    }

    static func authoritativeMap() throws {
        func map(_ content: String) throws -> UsageSnapshot {
            try UsageSnapshot(data: Data("{\"rateLimitsByLimitId\":\(content),\"rateLimits\":{\"credits\":\(sample)}}".utf8))
        }
        let empty = try map("{}")
        check(empty.codexCredits == nil, "empty map cannot borrow legacy credits")
        let another = try map("{\"other\":{\"credits\":\(sample)}}")
        check(another.codexCredits == nil, "another model bucket cannot establish Codex balance")
        let zeroMap = try map("{\"codex\":{\"credits\":\(zero)},\"other\":{\"credits\":\(sample)}}")
        check(zeroMap.codexCredits?.balance == "0", "Codex map bucket is authoritative over legacy and other buckets")
        let omitted = try map("{\"codex\":{\"primary\":{\"usedPercent\":5}}}")
        check(omitted.codexCredits == nil, "omitted map balance stays unknown despite legacy value")
        let invalid = try map("{\"codex\":{\"credits\":false,\"primary\":{\"usedPercent\":5}}}")
        check(invalid.codexCredits == nil && invalid.windows.count == 1, "invalid map credits preserve quotas without legacy fallback")
    }

    @MainActor static func cacheRoundtrip() throws {
        let suite = "codex-credit-cache-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let cache = AccountCache(preferences: preferences)
        let report = try parsed(sample).report
        cache.record(report, at: now)
        cache.record(try parsed(zero, account: "other@example.test").report, at: now)
        let restored = AccountCache(preferences: preferences)
        check(restored.accounts.count == 2, "credits remain attached to separate account identities")
        check(restored.accounts.first { $0.email == "sample@example.test" }?.codexCredits?.balance == "125.500000",
              "credit balance roundtrips through account cache unchanged")
        check(restored.accounts.first { $0.email == "other@example.test" }?.codexCredits?.balance == "0",
              "zero balance belongs only to its account")
        restored.record(try parsed(zero).report, at: now.addingTimeInterval(-60), device: "Peer")
        check(restored.accounts.first { $0.email == "sample@example.test" }?.codexCredits?.balance == "125.500000",
              "older peer readings cannot overwrite newer credit balance")
        restored.record(try parsed(nil).report, at: now.addingTimeInterval(60))
        check(restored.accounts.first { $0.email == "sample@example.test" }?.codexCredits == nil,
              "newer omitted metadata remains unknown instead of borrowing old balance")
        var raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cache.accounts)) as! [[String: Any]]
        raw[0]["codexCredits"] = ["hasCredits": "invalid"]
        raw[1].removeValue(forKey: "codexCredits")
        let old = try JSONDecoder().decode([CachedAccount].self, from: JSONSerialization.data(withJSONObject: raw))
        check(old.count == 2 && old.allSatisfy { $0.codexCredits == nil && !$0.entries.isEmpty },
              "legacy and malformed optional cached credits do not discard saved quotas")
        let creditsOnly = UsageReport(entries: [], account: "credits-only@example.test", codexCredits: report.codexCredits)
        restored.record(creditsOnly, at: now)
        check(restored.others(than: nil, now: now).contains { $0.email == "credits-only@example.test" },
              "a credit-only account remains visible without quota windows")
    }

    @MainActor static func peerRoundtrip() throws {
        let suite = "codex-credit-snapshot-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(["codex"], forKey: "enabledProviders")
        let report = try parsed(sample).report
        let activity = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        let store = MeterStore(preferences: preferences, readers: [.codex: { report }], activity: activity,
                               promoFeed: PromoFeed(), burn: BurnHistory(url: nil))
        store.now = now
        store.meter(.codex).report = report
        store.meter(.codex).updatedAt = now
        store.codexAccounts.record(report, at: now)
        check(store.actionablePromotions.contains { $0.id == "codex/usage-credits" }, "fresh known credit benefit is actionable")
        store.now = now.addingTimeInterval(601)
        check(!store.actionablePromotions.contains { $0.id == "codex/usage-credits" }, "stale credit benefits never remain actionable")
        store.now = now
        let document = SnapshotWriter.document(store, now: now)
        let data = try JSONSerialization.data(withJSONObject: document)
        let peer = PeerDevice.parse(data, fetchedAt: now)!
        check(peer.accounts.count == 2 && peer.accounts.allSatisfy { $0.1.codexCredits == report.codexCredits },
              "live and saved snapshot entries roundtrip exact credits by account")
        check(peer.accounts.allSatisfy { $0.1.availableResetCount == 0 }, "peer reset credits remain distinct and confirmed zero")
        let remoteCache = AccountCache(preferences: preferences, key: "peer-credit-test")
        for (provider, report, date) in peer.accounts where provider == .codex {
            remoteCache.record(report, at: date, device: peer.name)
        }
        check(remoteCache.accounts.count == 1 && remoteCache.accounts[0].codexCredits?.balance == "125.500000",
              "repeated live and cached reports do not aggregate or duplicate credits")
        var broken = document
        var providers = broken["providers"] as! [[String: Any]]
        providers[0]["codex_credits"] = ["hasCredits": true, "unlimited": false, "balance": "invalid"]
        broken["providers"] = providers
        broken["codex_accounts"] = []
        let invalid = PeerDevice.parse(try JSONSerialization.data(withJSONObject: broken), fetchedAt: now)!
        check(invalid.accounts.count == 1 && invalid.accounts[0].1.codexCredits == nil && !invalid.accounts[0].1.entries.isEmpty,
              "bad optional peer credits cannot drop otherwise valid quota readings")
    }

    @MainActor static func failurePropagation() async throws {
        let suite = "codex-credit-failure-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(["codex"], forKey: "enabledProviders")
        let report = try parsed(sample).report
        var failRead = false
        let activity = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        let store = MeterStore(preferences: preferences, readers: [.codex: {
            if failRead { throw ProviderError.requestFailed("Synthetic Codex") }
            return report
        }], activity: activity, promoFeed: PromoFeed(), burn: BurnHistory(url: nil))
        let meter = store.meter(.codex)
        func refresh() async throws {
            meter.refresh()
            let deadline = Date().addingTimeInterval(5)
            while meter.refreshing && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
            check(!meter.refreshing, "synthetic provider read completes")
        }
        try await refresh()
        let goodRead = meter.updatedAt!
        let other = try parsed(sample, account: "other@example.test").report
        store.codexAccounts.record(other, at: goodRead)
        check(meter.report?.codexCredits?.actionable == true && meter.error == nil, "normal successful read starts with fresh credits")
        failRead = true
        try await refresh()
        check(meter.updatedAt == goodRead && meter.error != nil, "immediate failure retains actual last-good observation time")
        let failedDocument = SnapshotWriter.document(store, now: Date())
        func peer(_ document: [String: Any]) throws -> PeerDevice {
            PeerDevice.parse(try JSONSerialization.data(withJSONObject: document), fetchedAt: Date())!
        }
        let failedPeer = try peer(failedDocument)
        let failed = failedPeer.accounts.filter { $0.1.account == report.account }
        check(failed.count == 2 && failed.allSatisfy { $0.1.codexCredits?.stale == true },
              "live and duplicate cached reports both preserve an immediate read failure")
        check(failed.allSatisfy { CodexCredits.text($0.1.codexCredits, stale: false).contains("Out of date") && $0.1.codexCredits?.actionable == false },
              "remote recent timestamp cannot make failed-read credits current or actionable")
        check(failedPeer.accounts.filter { $0.1.account == other.account }.allSatisfy { $0.1.codexCredits?.stale == false },
              "a different account is not marked stale by the current account failure")
        let remote = AccountCache(preferences: preferences, key: "failed-peer-credit-cache")
        for (_, value, date) in failedPeer.accounts { remote.record(value, at: date, device: failedPeer.name) }
        let restored = AccountCache(preferences: preferences, key: "failed-peer-credit-cache")
        let restoredCredit = restored.accounts.first { $0.email == report.account }?.codexCredits
        check(restoredCredit?.stale == true && restoredCredit?.balance == "125.500000", "cache restart preserves stale flag and exact balance")

        var legacy = failedDocument
        var live = legacy["providers"] as! [[String: Any]]
        var liveCredit = live[0]["codex_credits"] as! [String: Any]
        liveCredit.removeValue(forKey: "stale")
        live[0]["codex_credits"] = liveCredit
        legacy["providers"] = live
        var saved = legacy["codex_accounts"] as! [[String: Any]]
        for index in saved.indices {
            var credit = saved[index]["codex_credits"] as! [String: Any]
            credit.removeValue(forKey: "stale")
            saved[index]["codex_credits"] = credit
        }
        legacy["codex_accounts"] = saved
        let inferred = try peer(legacy)
        check(inferred.accounts.filter { $0.1.account == report.account }.allSatisfy { $0.1.codexCredits?.stale == true },
              "legacy cached duplicate infers failure from matching provider identity and read time")
        check(inferred.accounts.filter { $0.1.account == other.account }.allSatisfy { $0.1.codexCredits?.stale == false },
              "legacy failure inference does not affect other accounts")

        // A newer independent cached observation must survive the failed headline report.
        store.codexAccounts.record(report, at: goodRead.addingTimeInterval(0.001))
        let newer = try peer(SnapshotWriter.document(store, now: Date()))
        let sameAccount = newer.accounts.filter { $0.1.account == report.account }
        check(sameAccount.count == 2 && sameAccount[0].1.codexCredits?.stale == true && sameAccount[1].1.codexCredits?.stale == false,
              "explicit cached freshness preserves a newer observation even within the same rendered second")
        failRead = false
        try await refresh()
        let recovered = try peer(SnapshotWriter.document(store, now: Date()))
        check(recovered.accounts.filter { $0.1.account == report.account }.allSatisfy { $0.1.codexCredits?.stale == false },
              "successful fresh read clears failure metadata in both current and cached snapshots")
        check(meter.report?.codexCredits?.actionable == true, "successful refresh restores known credit availability")
    }

    @MainActor static func viewStates() throws {
        let suite = "codex-credit-view-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let meter = ProviderMeter(provider: .codex, preferences: preferences)
        meter.now = now
        meter.report = try parsed(sample).report
        meter.updatedAt = now
        check(meter.creditAvailabilityText == "125.5 credits", "fresh card shows credit units")
        meter.now = now.addingTimeInterval(601)
        check(meter.creditAvailabilityText == "125.5 credits · Out of date", "stale card labels saved amount")
        meter.updatedAt = meter.now
        meter.error = "Synthetic unavailable"
        check(meter.creditAvailabilityText.contains("Out of date"), "provider failure cannot mark saved credits current")
        meter.report = try parsed(nil).report
        check(meter.creditAvailabilityText == "Unavailable", "unknown balance does not acquire a stale numeric value")
    }
}
