import Foundation

/// Claude Desktop's account without a Claude Code sign-in here: the headline uses another device's
/// synced reading of that account, keeping its own time and device. All data is synthetic.
@main enum DesktopPeerHeadlineTests {
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func window(_ used: Double) -> UsageEntry {
        UsageEntry(id: "claude/weekly", bucketId: "claude", bucketName: "Claude",
                   window: RateLimitWindow(usedPercent: used, windowDurationMins: 10080, resetsAt: 2_000_000_000))
    }

    @MainActor static func main() throws {
        let desktop = "AAAA-desktop-account"
        let observed = Date(timeIntervalSince1970: 1_791_000_000)

        // 1. A peer snapshot carries account UUIDs; a reading it relayed from elsewhere is skipped.
        let snapshot: [String: Any] = [
            "schema": "ai-meter.snapshot/1", "generated_at": "2026-10-06T06:00:00Z",
            "device": ["id": "pc-id", "name": "Synthetic PC", "platform": "windows"],
            "providers": [
                ["provider": "claude", "status": "ok", "account": "desktop@example.test", "account_uuid": "aaaa-DESKTOP-account", "organization_uuid": "desktop-org",
                 "updated_at": "2026-10-06T05:50:00Z", "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 40]]],
                ["provider": "claude", "status": "ok", "account": "echo@example.test", "account_uuid": "echo-uuid",
                 "source_device": "Synthetic Mac",
                 "updated_at": "2026-10-06T05:55:00Z", "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 5]]],
            ],
            "claude_accounts": [
                ["email": "other@example.test", "account_uuid": "other-uuid", "organization_uuid": "other-org", "updated_at": "2026-10-06T05:40:00Z",
                 "device": NSNull(), "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 70]]],
            ],
        ]
        let peer = try PeerDevice.parse(JSONSerialization.data(withJSONObject: snapshot))
        check(peer != nil, "synthetic snapshot parses")
        let accounts = peer?.accounts ?? []
        check(accounts.count == 2, "a relayed reading (source_device) is not taken as the peer's own")
        check(accounts.contains { $0.1.account == "desktop@example.test" && $0.1.accountUuid == "aaaa-DESKTOP-account"
            && $0.1.calibrationOrganizationID == "desktop-org" },
              "live readings keep their account and verified organization IDs")
        check(accounts.contains { $0.1.account == "other@example.test" && $0.1.accountUuid == "other-uuid"
            && $0.1.calibrationOrganizationID == "other-org" },
              "cached accounts keep their account and verified organization IDs")

        // 1b. A plan correction applies to the peer's Claude readings of that email, live or cached, never to Codex.
        var planned = snapshot
        planned["providers"] = [
            ["provider": "claude", "status": "ok", "account": "desktop@example.test", "plan": "Max 5x",
             "updated_at": "2026-10-06T05:50:00Z", "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 40]]],
        ]
        planned["claude_accounts"] = [
            ["email": "desktop@example.test", "plan": "Max 5x", "updated_at": "2026-10-06T05:30:00Z", "device": NSNull(),
             "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 30]]],
            ["email": "other@example.test", "plan": "Max 5x", "updated_at": "2026-10-06T05:40:00Z", "device": NSNull(),
             "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 70]]],
        ]
        planned["codex_accounts"] = [
            ["email": "desktop@example.test", "plan": "Pro", "updated_at": "2026-10-06T05:40:00Z", "device": NSNull(),
             "windows": [["id": "codex/weekly", "bucket": "codex", "used_pct": 10]]],
        ]
        let corrections = UserOverrides(planOverrides: ["Desktop@Example.test": "Max 20x"])
        let corrected = try PeerDevice.parse(JSONSerialization.data(withJSONObject: planned), overrides: corrections)?.accounts ?? []
        let correctedClaude = corrected.filter { $0.0 == .claude && $0.1.account == "desktop@example.test" }
        check(correctedClaude.count == 2 && correctedClaude.allSatisfy { $0.1.plan == "Max 20x (set manually)" },
              "live and cached Claude readings of the corrected email both get the plan correction")
        check(corrected.first { $0.0 == .claude && $0.1.account == "other@example.test" }?.1.plan == "Max 5x",
              "other Claude accounts keep the plan the peer reported")
        check(corrected.first { $0.0 == .codex }?.1.plan == "Pro", "Codex readings are never corrected")

        // 1c. A Claude cache corrects saved accounts when it restores them, not only on the next good reading.
        let planDefaults = UserDefaults(suiteName: "desktop-peer-plan-\(UUID().uuidString)")!
        AccountCache(preferences: planDefaults, key: "claudeAccountCache")
            .record(UsageReport(entries: [window(10)], plan: "Max 5x", account: "desktop@example.test"), at: observed)
        let correctedCache = AccountCache(preferences: planDefaults, key: "claudeAccountCache",
                                          correctPlan: { corrections.plan(reported: $0, email: $1) })
        check(correctedCache.accounts.first?.plan == "Max 20x (set manually)",
              "a saved stale tier is corrected on restore, before any new reading")
        correctedCache.record(UsageReport(entries: [window(12)], plan: "Max 5x", account: "desktop@example.test"),
                              at: observed.addingTimeInterval(60))
        check(correctedCache.accounts.first?.plan == "Max 20x (set manually)", "new readings are corrected as they are saved")
        check(AccountCache(preferences: planDefaults, key: "claudeAccountCache").accounts.first?.plan == "Max 5x",
              "once the correction is removed, a restored account shows the provider's own plan again, even offline")

        // A corrected report keeps the provider's plan; correcting is idempotent and reversible.
        var report = UsageReport(entries: [window(5)], plan: "Max 5x", account: "desktop@example.test")
        report.applyPlanCorrection(corrections.plan(reported:email:))
        check(report.plan == "Max 20x (set manually)" && report.planCorrected && report.providerPlan == "Max 5x",
              "a corrected report keeps the provider's plan")
        report.applyPlanCorrection(corrections.plan(reported:email:))
        check(report.plan == "Max 20x (set manually)" && report.providerPlan == "Max 5x", "correcting twice changes nothing")
        report.applyPlanCorrection { plan, _ in plan }
        check(report.plan == "Max 5x" && !report.planCorrected, "without a correction the provider's plan is shown")
        let peerCorrected = corrected.first { $0.0 == .claude && $0.1.account == "desktop@example.test" }?.1
        check(peerCorrected?.providerPlan == "Max 5x", "a peer reading keeps the plan the peer reported")

        // A marked plan saved before corrections were tracked has no known provider plan once the correction is gone.
        let legacyDefaults = UserDefaults(suiteName: "desktop-peer-legacy-\(UUID().uuidString)")!
        let legacy = [["email": "desktop@example.test", "plan": "Max 20x (set manually)", "entries": [[String: Any]](),
                       "updatedAt": observed.timeIntervalSinceReferenceDate] as [String: Any]]
        legacyDefaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "claudeAccountCache")
        check(AccountCache(preferences: legacyDefaults, key: "claudeAccountCache").accounts.first.map { $0.plan == nil } == true,
              "a legacy marked plan without a correction becomes unknown rather than a stale correction")
        check(AccountCache(preferences: legacyDefaults, key: "claudeAccountCache",
                           correctPlan: { corrections.plan(reported: $0, email: $1) }).accounts.first?.plan == "Max 20x (set manually)",
              "with the correction still set, a legacy entry shows it")

        // Correction provenance is saved only for a corrected plan, so Codex accounts keep their permitted fields.
        let schemaDefaults = UserDefaults(suiteName: "desktop-peer-schema-\(UUID().uuidString)")!
        AccountCache(preferences: schemaDefaults)
            .record(UsageReport(entries: [window(10)], plan: "Pro", account: "codex@example.test"), at: observed)
        let codexSaved = String(decoding: schemaDefaults.data(forKey: AccountCache.preferenceKey) ?? Data(), as: UTF8.self)
        check(codexSaved.contains("codex@example.test") && !codexSaved.contains("planCorrected") && !codexSaved.contains("reportedPlan"),
              "an uncorrected (Codex) account is saved without correction fields")
        let claudeSaved = String(decoding: planDefaults.data(forKey: "claudeAccountCache") ?? Data(), as: UTF8.self)
        check(claudeSaved.contains("planCorrected") && claudeSaved.contains("Max 5x"),
              "a corrected Claude account is saved with the provider's plan beside the correction")

        // A corrected read that reports no tier keeps the provider plan already known for the account.
        let keepDefaults = UserDefaults(suiteName: "desktop-peer-keep-\(UUID().uuidString)")!
        let keepFix: (String?, String) -> String? = { corrections.plan(reported: $0, email: $1) }
        let keepCache = AccountCache(preferences: keepDefaults, key: "claudeAccountCache", correctPlan: keepFix)
        keepCache.record(UsageReport(entries: [window(10)], plan: "Max 5x", account: "desktop@example.test"), at: observed)
        var tierless = UsageReport(entries: [window(11)], account: "desktop@example.test")
        tierless.applyPlanCorrection(corrections.plan(reported:email:))
        check(tierless.planCorrected && tierless.reportedPlan == nil, "a tierless read is still corrected")
        keepCache.record(tierless, at: observed.addingTimeInterval(60))
        check(keepCache.accounts.first?.providerPlan == "Max 5x", "the previous provider plan survives a tierless corrected read")
        check(AccountCache(preferences: keepDefaults, key: "claudeAccountCache").accounts.first?.plan == "Max 5x",
              "so removing the correction later restores that plan rather than an unknown one")

        // A peer's correction travels with the provider's plan; the receiver applies its own correction, or none.
        var provenance = snapshot
        provenance["providers"] = [
            ["provider": "claude", "status": "ok", "account": "desktop@example.test", "plan": "Max 20x (set manually)",
             "plan_corrected": true, "reported_plan": "Max 5x",
             "updated_at": "2026-10-06T05:50:00Z", "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 40]]],
        ]
        provenance["claude_accounts"] = [
            ["email": "other@example.test", "plan": "Pro (set manually)", "plan_corrected": true, "reported_plan": NSNull(),
             "updated_at": "2026-10-06T05:40:00Z", "device": NSNull(),
             "windows": [["id": "claude/weekly", "bucket": "claude", "used_pct": 70]]],
        ]
        let plainReceiver = try PeerDevice.parse(JSONSerialization.data(withJSONObject: provenance), overrides: UserOverrides())?.accounts ?? []
        check(plainReceiver.first { $0.1.account == "desktop@example.test" }?.1.plan == "Max 5x",
              "a receiver without a correction shows the provider's plan, not the sender's correction")
        check(plainReceiver.first { $0.1.account == "other@example.test" }.map { $0.1.plan == nil } == true,
              "a sender's correction of an unreported plan is unknown to a receiver without one")
        let correctingReceiver = try PeerDevice.parse(JSONSerialization.data(withJSONObject: provenance), overrides: corrections)?.accounts ?? []
        let received = correctingReceiver.first { $0.1.account == "desktop@example.test" }?.1
        check(received?.plan == "Max 20x (set manually)" && received?.providerPlan == "Max 5x",
              "a receiver with its own correction applies it to the provider's plan")

        // 2. The cache keeps the UUID; the lookup returns only synced readings, the newest one, with its time and device.
        let defaults = UserDefaults(suiteName: "desktop-peer-headline-\(UUID().uuidString)")!
        let cache = AccountCache(preferences: defaults, key: "claudeAccountCache")
        var older = UsageReport(entries: [window(10)], plan: "Max 5x", account: "desktop@example.test")
        older.accountUuid = desktop
        cache.record(older, at: observed.addingTimeInterval(-3600), device: "Old PC")
        var newer = UsageReport(entries: [window(40)], plan: "Max 5x", accountType: "claude_max", account: "desktop@example.test")
        newer.accountUuid = desktop
        newer.calibrationOrganizationID = "desktop-org"
        cache.record(newer, at: observed, device: "Synthetic PC")
        var legacyAlias = UsageReport(entries: [window(5)], plan: "Max 5x", account: "legacy-alias@example.test")
        legacyAlias.accountUuid = desktop
        cache.record(legacyAlias, at: observed.addingTimeInterval(120), device: "Legacy PC")
        var localAlias = newer
        localAlias.account = "local-alias@example.test"
        cache.record(localAlias, at: observed.addingTimeInterval(180))
        var local = UsageReport(entries: [window(90)], plan: "Max 20x", account: "local@example.test")
        local.accountUuid = "local-uuid"
        cache.record(local, at: observed.addingTimeInterval(60))
        check(cache.accounts.first { $0.email == "desktop@example.test" && $0.device == "Synthetic PC" }?.accountUuid == desktop,
              "recorded accounts keep their UUID")
        let reading = cache.peerReading(accountUuid: desktop.lowercased())
        check(reading?.account == "desktop@example.test" && reading?.entries.first?.window.usedPercent == 40,
              "the verified peer survives newer legacy and local aliases, matched case-insensitively")
        check(cache.currentAccounts.first { $0.email == legacyAlias.account }?.quotaUnconfirmed == true
            && cache.accounts.first { $0.email == legacyAlias.account }?.quotaUnconfirmed == false,
              "legacy peer evidence remains saved while its current quota is withheld")
        check(reading?.observedAt == observed && reading?.sourceDevice == "Synthetic PC",
              "the reading keeps its own time and device, so its age shows as staleness")
        check(cache.peerReading(accountUuid: "local-uuid") == nil, "a reading made here is never treated as synced")
        check(cache.peerReading(accountUuid: "unknown") == nil, "an unknown account has no reading")
        let restored = AccountCache(preferences: defaults, key: "claudeAccountCache")
        check(restored.peerReading(accountUuid: desktop)?.sourceDevice == "Synthetic PC", "the UUID survives saving")

        // 3. A sign-in here for Desktop's account always wins; otherwise the synced reading is used.
        let folder = URL(fileURLWithPath: "/synthetic/.claude-desktop")
        let matching = ClaudeLogin(directory: folder, configDir: folder.path,
                                   identity: ClaudeIdentity(email: "desktop@example.test", accountUuid: desktop.uppercased()))
        let other = ClaudeLogin(directory: URL(fileURLWithPath: "/synthetic/.claude"), configDir: nil,
                                identity: ClaudeIdentity(email: "local@example.test", accountUuid: "local-uuid"))
        let lookup: (String) -> UsageReport? = { cache.peerReading(accountUuid: $0) }
        check(ClaudeLogins.desktopPeerReading([other, matching], desktop: desktop, peerReading: lookup) == nil,
              "a local sign-in for Desktop's account is read directly")
        check(ClaudeLogins.desktopPeerReading([other], desktop: desktop, peerReading: lookup)?.sourceDevice == "Synthetic PC",
              "without one, Desktop's account is shown from the synced reading")
        check(ClaudeLogins.desktopPeerReading([other], desktop: nil, peerReading: lookup) == nil,
              "without a Desktop account nothing changes")
        check(ClaudeLogins.desktopPeerReading([other], desktop: "unknown", peerReading: lookup) == nil,
              "without a synced reading the existing fallback stays")
        try failedOriginHealth()
        print("Desktop peer headline tests passed: \(checks) synthetic checks.")
    }
}

extension DesktopPeerHeadlineTests {
    @MainActor static func failedOriginHealth() throws {
        let now = Date(timeIntervalSince1970: 1_791_000_000)
        let defaults = UserDefaults(suiteName: "peer-health-\(UUID().uuidString)")!
        for provider in [Provider.claude, .codex] {
            for status in ["error", "stale", "pending"] {
                let entry: [String: Any] = ["id": provider.rawValue + "/weekly", "bucket": provider.rawValue,
                    "used_pct": 70, "duration_min": 10080, "resets_at": now.addingTimeInterval(3600).timeIntervalSince1970]
                var live: [String: Any] = ["provider": provider.rawValue, "status": status,
                    "account": "health@example.test", "account_uuid": "health-uuid",
                    "updated_at": now.timeIntervalSince1970, "windows": [entry]]
                var cached: [String: Any] = ["email": "health@example.test", "account_uuid": "health-uuid",
                    "updated_at": now.timeIntervalSince1970, "windows": [entry]]
                if provider == .claude {
                    live["organization_uuid"] = "health-org"
                    cached["organization_uuid"] = "health-org"
                }
                var doc: [String: Any] = ["schema": "ai-meter.snapshot/1", "device": ["id": "origin", "name": "Origin"],
                    "providers": [live], provider.rawValue + "_accounts": [cached]]
                let peer = PeerDevice.parse(try JSONSerialization.data(withJSONObject: doc), fetchedAt: now)!
                check(peer.accounts.count == 2 && peer.accounts.allSatisfy { $0.1.sourceUnavailable },
                      "failed live reading and its matching cached row both retain unavailable health")
                if provider == .claude {
                    var sibling = cached
                    sibling["organization_uuid"] = "different-org"
                    doc["claude_accounts"] = [cached, sibling]
                    let distinct = PeerDevice.parse(try JSONSerialization.data(withJSONObject: doc), fetchedAt: now)!
                    check(distinct.accounts.first { $0.1.calibrationOrganizationID == "different-org" }?.1.sourceUnavailable == false,
                          "Failed origin health cannot transfer to a different organization with the same label and read time")
                }
                let key = provider.rawValue + status
                let cache = AccountCache(preferences: defaults, key: key)
                for (_, report, date) in peer.accounts { cache.record(report, at: date, device: peer.name) }
                let restored = AccountCache(preferences: defaults, key: key)
                let reading = provider == .claude ? restored.peerReading(accountUuid: "health-uuid")! : restored.accounts[0].usageReport
                check(reading.sourceUnavailable && reading.entries[0].window.usedPercent == 70,
                      "cache restart and desktop headline preserve failed health without discarding usable stale windows")
                let pool = AccountPoolSummary(accounts: restored.accounts, current: nil, currentFresh: false, now: now)
                check(pool.week.known == 1 && pool.week.recent == 0 && pool.week.lastKnown == 1,
                      "failed origin is last-known, never a recent account")
                var missingReset = restored.accounts[0]
                missingReset.entries = [UsageEntry(id: "missing", bucketId: "main", bucketName: "Main",
                    window: RateLimitWindow(usedPercent: 70, windowDurationMins: 10080, resetsAt: nil))]
                let unknown = AccountPoolSummary(accounts: [missingReset], current: nil, currentFresh: false, now: now)
                check(unknown.week.known == 0, "failed origin without future reset has unknown quota")
                var healthy = reading
                healthy.sourceUnavailable = false
                healthy.sourceDevice = nil
                healthy.observedAt = now.addingTimeInterval(1)
                cache.record(healthy, at: now.addingTimeInterval(1))
                let direct = cache.accounts.first { $0.device == nil && $0.matches(healthy) }
                let projected = cache.currentAccounts.first { $0.matches(healthy) }
                check(direct?.sourceUnavailable == false && projected?.device == nil && projected?.sourceUnavailable == false,
                      "a newer direct successful reading clears failure and supplies current quota")
                defaults.removeObject(forKey: key)
            }
        }
    }
}
