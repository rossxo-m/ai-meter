import Foundation
#if os(iOS)
@testable import AIMeterPhone
#endif

/// The same wire/cache regressions run on the phone and in the offline Mac runner.
enum ClaudeIdentityCases {
    static let stamp = "2026-10-07T12:00:00Z"
    static let now = MeterDate.parse(stamp)!
    static let host = "identity.example.ts.net"

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    static func row(_ organization: String?, account: String? = "account-a", used: Double = 20,
                    email: String = "shared@example.test") -> [String: Any] {
        var result: [String: Any] = [
            "email": email, "plan": "Team", "account_type": "team", "workspace": "Shared label",
            "updated_at": stamp, "source_unavailable": false,
            "windows": [["id": "claude/week", "used_pct": used, "duration_min": 10080,
                         "resets_at": "2026-10-07T17:00:00Z"]],
            "work_capacity": ["hours": 1, "quality": "ready", "observed_hours": 4,
                              "observed_days": 3, "through": "2026-10-07T17:00:00Z"]]
        result["account_uuid"] = account
        result["organization_uuid"] = organization
        return result
    }

    static func live(_ saved: [String: Any], status: String = "ok") -> [String: Any] {
        var result = saved
        result["account"] = result.removeValue(forKey: "email")
        result["source_unavailable"] = nil
        result["provider"] = "claude"; result["status"] = status
        return result
    }

    static func snapshot(_ rows: [[String: Any]], live: [String: Any]? = nil) throws -> MeterSnapshot {
        let document: [String: Any] = ["schema": "ai-meter.snapshot/1", "generated_at": stamp,
            "device": ["id": "synthetic-owner-device", "name": "Synthetic device", "platform": "macos"],
            "providers": live.map { [$0] } ?? [], "claude_accounts": rows]
        return try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: document))
    }

    static func overview(_ snapshot: MeterSnapshot) -> MeterOverview {
        MeterOverview(peers: [.init(host: host, fetchedAt: now, snapshot: snapshot)], now: now)
    }

    static func distinctOwnersAndAliases() throws {
        let first = row("org-a"), second = row("org-b", used: 80)
        let original = try snapshot([first, second], live: live(first))
        let model = overview(original)
        try check(model.accounts.count == 2, "Two verified Claude organizations with identical labels must survive wire decoding")
        try check(Set(model.accounts.map(\.displayName)).count == 2, "Colliding labels show their organization identity")
        try check(Set(model.accounts.compactMap { $0.windows.first?.usedPercent }) == [20, 80],
                  "Each organization keeps its own quota")
        let plan = CapacityPlan.make(accounts: model.accounts, unavailableHosts: [], now: now)
        try check(plan.measuredAccountCount == 2 && plan.feasibleHours == 2, "Both verified organizations contribute capacity")
        var renamed = row(" ORG-A ", account: " ACCOUNT-A ", used: 30, email: "renamed@example.test")
        renamed["workspace"] = "Renamed workspace"; renamed["plan"] = "Enterprise"
        renamed["updated_at"] = "2026-10-07T12:00:01Z"
        let renamedModel = overview(try snapshot([first, second, renamed]))
        try check(renamedModel.accounts.count == 2 && Set(renamedModel.accounts.map(\.id)) == Set(model.accounts.map(\.id)),
                  "Display changes and UUID casing do not change stable ownership")
        try check(renamedModel.accounts.contains { $0.email == "renamed@example.test" }, "The latest same-owner display metadata wins")
        let anotherAccount = overview(try snapshot([first, row("org-a", account: "account-b")]))
        try check(anotherAccount.accounts.count == 2, "Organization ID alone cannot merge different accounts")
        try check(Set(anotherAccount.accounts.map(\.displayName)).count == 2, "Same organization with different accounts has distinct labels")
        let reordered = overview(try snapshot([second, first], live: live(first)))
        try check(reordered.accounts.map(\.id) == model.accounts.map(\.id), "Equal labels retain deterministic row ordering")
        let restored = try JSONDecoder().decode(MeterSnapshot.self, from: JSONEncoder().encode(original))
        try check(overview(restored).accounts.map(\.id) == model.accounts.map(\.id), "Verified owners survive a cache round trip")
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(restored)) as! [String: Any]
        let saved = encoded["claude_accounts"] as! [[String: Any]]
        try check(Set(saved.compactMap { $0["organization_uuid"] as? String }) == ["org-a", "org-b"],
                  "Cache encoding retains the wire organization IDs")
        let provider = (encoded["providers"] as! [[String: Any]])[0]
        try check(provider["account_uuid"] as? String == "account-a" && provider["organization_uuid"] as? String == "org-a",
                  "Live provider identity also survives persistence")
    }

    static func healthIsOwnerScoped() throws {
        var first = row("org-a"), second = row("org-b", used: 80)
        first["source_unavailable"] = nil; second["source_unavailable"] = nil
        let failed = overview(try snapshot([first, second], live: live(first, status: "error")))
        try check(failed.accounts.allSatisfy { !$0.sourceHealthy },
                  "A failed owner and an owner with no health evidence cannot borrow provider health")
        second["source_unavailable"] = false
        let isolated = overview(try snapshot([first, second], live: live(first, status: "error")))
        try check(isolated.accounts.filter(\.sourceHealthy).count == 1
                  && isolated.accounts.first(where: \.sourceHealthy)?.windows.first?.usedPercent == 80,
                  "One organization's failure cannot taint another's explicit healthy observation")
        try check(CapacityPlan.make(accounts: isolated.accounts, unavailableHosts: [], now: now).measuredAccountCount == 1,
                  "Only the healthy organization contributes capacity")
        second["source_unavailable"] = nil
        let unproven = overview(try snapshot([second], live: live(first)))
        try check(unproven.accounts.first { $0.windows.first?.usedPercent == 80 }?.sourceHealthy == false,
                  "Another organization's successful provider read cannot certify a saved row")
        var alias = first; alias["email"] = "old-alias@example.test"
        let aliasHealth = overview(try snapshot([alias], live: live(first, status: "error")))
        try check(aliasHealth.accounts.count == 1 && !aliasHealth.accounts[0].sourceHealthy,
                  "Same-owner alias rows inherit the matching failure")
        let relay = overview(try snapshot([first], live: live(first).merging(["source_device": "Synthetic origin"]) { _, new in new }))
        try check(!relay.accounts[0].sourceHealthy, "A relay cannot certify origin health")
    }

    static func legacyAndPartialIdentity() throws {
        let legacy = row(nil, account: nil, used: 45)
        let original = try snapshot([legacy], live: live(legacy))
        let model = overview(original)
        try check(model.accounts.count == 1 && model.accounts[0].windows.first?.usedPercent == 45,
                  "An old cache without UUIDs keeps its raw reading")
        try check(!model.accounts[0].sourceHealthy && !model.providers[0].sourceHealthy,
                  "Display-only Claude readings remain unverified")
        try check(model.providers[0].displayStatus != "ok" && model.accounts[0].displayName.contains("Unverified organization"),
                  "Unverified identity cannot show a Current badge")
        try check(CapacityPlan.make(accounts: model.accounts, unavailableHosts: [], now: now).measuredAccountCount == 0,
                  "An old cache cannot invent verified capacity")
        let mixed = overview(try snapshot([legacy, row("org-a"), row("org-b", used: 80)]))
        try check(mixed.accounts.count == 3 && mixed.accounts.filter(\.sourceHealthy).count == 2,
                  "Legacy evidence is neither discarded nor assigned to a matching organization")
        try check(CapacityPlan.make(accounts: mixed.accounts, unavailableHosts: [], now: now).measuredAccountCount == 2,
                  "A matching legacy row does not add duplicate capacity")
        for partial in [row(nil), row("org-a", account: nil), row("  "), row("org-a", account: "")] {
            let result = overview(try snapshot([partial], live: live(partial)))
            try check(!result.accounts[0].sourceHealthy, "Both nonempty identifiers are required")
        }
    }

    static func malformedIdentityIsPartialCoverage() throws {
        for malformed: Any in [42, ["unexpected": "object"], String(repeating: "x", count: 129), "org\u{0001}bad"] {
            var invalid = row("org-invalid", used: 45, email: "invalid@example.test")
            invalid["organization_uuid"] = malformed
            let model = overview(try snapshot([row("org-a"), row("org-b", used: 80), invalid], live: live(invalid)))
            try check(model.accounts.count == 3 && model.accounts.filter(\.sourceHealthy).count == 2,
                      "Malformed optional identity cannot discard other verified organizations or certify itself")
            try check(model.accounts.first { $0.email == "invalid@example.test" }?.windows.first?.usedPercent == 45,
                      "Malformed ownership preserves the raw historical quota")
        }
        let collision = overview(try snapshot([row("org-a-same-tail"), row("org-b-same-tail")]))
        try check(Set(collision.accounts.map(\.displayName)).count == 2, "Colliding shortened IDs expand until distinct")
        var anonymous = live(row(nil, account: nil)); anonymous["account"] = nil
        let model = overview(try snapshot([], live: anonymous))
        try check(model.accounts.isEmpty && model.providers[0].displayStatus != "ok",
                  "Anonymous fresh Claude provider rows cannot claim Current")
    }

    @MainActor static func oldCacheReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = directory.appendingPathComponent("old-cache.json")
        let old = SavedPeer(host: host, fetchedAt: now, snapshot: try snapshot([row(nil, account: nil, used: 45)]))
        let bytes = try JSONEncoder().encode([old])
        try bytes.write(to: cache)
        let suite = "synthetic-claude-identity-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set([host], forKey: "ai-meter-phone-peers")
        let store = PeerStore(preferences: preferences, cacheURL: cache, readToken: { nil }, clock: { now })
        await store.waitForHistory()
        try check(store.saved.count == 1 && store.overview(now: now).accounts[0].windows.first?.usedPercent == 45,
                  "PeerStore loads old UUID-free caches without losing raw quota")
        try check(!store.overview(now: now).accounts[0].sourceHealthy, "Old cache reload does not claim a verified owner")
        try check(try Data(contentsOf: cache) == bytes, "Loading an old cache does not rewrite its raw evidence")

        let legacyURL = directory.appendingPathComponent("legacy-cache.json")
        var oldDocument = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old.snapshot)) as! [String: Any]
        oldDocument["activity"] = ["device": ["2026-10-06": ["claude": ["synthetic": ["input": 7]]]]]
        let historical = try JSONDecoder().decode(MeterSnapshot.self, from: JSONSerialization.data(withJSONObject: oldDocument))
        let legacyBytes = try JSONEncoder().encode([SavedPeer(host: host, fetchedAt: now, snapshot: historical)])
        try legacyBytes.write(to: legacyURL)
        let current = SavedPeer(host: host, fetchedAt: now, snapshot: try snapshot([row("org-a"), row("org-b")]))
        try JSONEncoder().encode([current]).write(to: cache)
        let restarted = PeerStore(preferences: preferences, cacheURL: cache, legacyCacheURL: legacyURL,
                                  readToken: { nil }, clock: { now })
        await restarted.waitForHistory()
        let reloaded = restarted.overview(now: now)
        try check(reloaded.accounts.count == 2 && reloaded.accounts.allSatisfy(\.sourceHealthy),
                  "Current UUID-bearing cache wins an equal-generation legacy cache on restart")
        try check(restarted.saved[0].snapshot.activity?.device?["2026-10-06"]?["claude"]?["synthetic"]?.input == 7,
                  "Current-cache preference preserves legacy activity")
        try check(try Data(contentsOf: legacyURL) == legacyBytes, "Legacy cache remains unchanged")
    }

    @MainActor static func run() async throws {
        try distinctOwnersAndAliases()
        try healthIsOwnerScoped()
        try legacyAndPartialIdentity()
        try malformedIdentityIsPartialCoverage()
        try await oldCacheReload()
    }
}
