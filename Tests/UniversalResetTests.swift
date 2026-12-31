import AppKit

/// Synthetic feed rows and readings only: no network, account data or real post text.
@main
struct UniversalResetTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
        let feed = Data("""
        {"providers":{
          "claude":{"account":"SyntheticDevs","events":[
            {"id":"c-all","date":"\(iso(now.addingTimeInterval(-3_600)))","kind":"reset","scope":"all","note":"Reset limits for all users https://example.com/x"},
            {"id":"c-paid","date":"\(iso(now.addingTimeInterval(-1_800)))","kind":"reset","scope":"paid plans","note":"Partial"},
            {"id":"c-policy","date":"\(iso(now.addingTimeInterval(-600)))","kind":"policy","note":"Raised limits"},
            {"id":"c-old","date":"\(iso(now.addingTimeInterval(-15 * 86_400)))","kind":"reset","scope":"all","note":"Old"},
            {"id":"c-future","date":"\(iso(now.addingTimeInterval(3_600)))","kind":"reset","scope":"all","note":"Future"}]},
          "codex":{"account":"synthetic","events":[
            {"id":"x-regular","date":"\(iso(now.addingTimeInterval(-7_200)))","kind":"reset","resetType":"regular","note":"Reset everyone"},
            {"id":"x-banked","date":"\(iso(now.addingTimeInterval(-60)))","kind":"reset","resetType":"banked","note":"Banked"}]}}}
        """.utf8)

        // Only resets for everyone count: kind reset, scope all or absent, not banked, within 14 days.
        let resets = UniversalReset.parse(feed, now: now)
        precondition(resets.map(\.id) == ["c-all", "x-regular"], "Universal resets, newest first: \(resets.map(\.id))")
        precondition(resets[0].provider == .claude && resets[1].provider == .codex)
        precondition(resets[0].note == "Reset limits for all users", "Links are stripped from the note")
        precondition(UniversalReset.parse(Data("not json".utf8), now: now).isEmpty)
        precondition(resets.allSatisfy { UniversalReset(stored: $0.stored) == $0 }, "Saved resets round-trip")

        // Untrusted feed and cached links cannot open local files or other app schemes.
        let linkCases: [(String, Bool)] = [
            ("file:///tmp/synthetic-reset", false),
            ("http://example.test/reset", false),
            ("vscode://example.test/reset", false),
            ("https:///reset", false),
            ("https://example.test/reset", true),
            ("HTTPS://example.test/reset", true)
        ]
        for (link, accepted) in linkCases {
            let event: [String: Any] = ["id": "synthetic-link", "date": iso(now), "kind": "reset", "url": link]
            let data = try JSONSerialization.data(withJSONObject: ["providers": ["claude": ["events": [event]]]])
            let promotions = try PromoFeed.parse(data, now: now)
            let announcements = UniversalReset.parse(data, now: now)
            precondition(promotions.count == 1 && announcements.count == 1, "Invalid links keep the event")
            precondition((promotions[0].url != nil) == accepted, "Promotion link must be HTTPS with a host")
            precondition((announcements[0].url != nil) == accepted, "Reset link must be HTTPS with a host")
            var stored = announcements[0].stored
            stored["url"] = link
            let restored = UniversalReset(stored: stored)
            precondition(restored != nil && (restored?.url != nil) == accepted, "Cache applies the same link policy")
        }

        // Regression: after a window's reset time passes without a read, the meter shows it reset
        // instead of the last reading held as "Reset unconfirmed".
        let week = UsageEntry(id: "week", bucketId: "codex", bucketName: "Codex",
                              window: RateLimitWindow(usedPercent: 80, windowDurationMins: 10_080, resetsAt: now.timeIntervalSince1970 - 60))
        let session = UsageEntry(id: "session", bucketId: "codex", bucketName: "Codex",
                                 window: RateLimitWindow(usedPercent: 30, windowDurationMins: 300, resetsAt: now.timeIntervalSince1970 + 3_600))
        let report = UsageReport(entries: [week, session], availableResetCount: 2)
        let scheduled = ResetProjection.apply(report, observedAt: now.addingTimeInterval(-7_200), announced: nil, now: now)
        precondition(scheduled.report.entries[0].window.usedPercent == 0 && scheduled.report.entries[0].window.resetsAt == nil)
        precondition(scheduled.report.entries[0].window.windowDurationMins == 10_080, "The window keeps its length")
        precondition(scheduled.assumed["week"] == .scheduled(Date(timeIntervalSince1970: now.timeIntervalSince1970 - 60)))
        precondition(scheduled.report.entries[1] == session && scheduled.assumed["session"] == nil, "A future reset is untouched")
        precondition(scheduled.report.availableResetCount == 2, "Other report facts are kept")

        // A reading taken at or after its own reset time (the provider still sent the old window, or
        // this clock runs ahead) stays as read, and an unknown percentage stays unknown.
        for observedAt in [now.addingTimeInterval(-1), now.addingTimeInterval(-60), nil] {
            let late = ResetProjection.apply(report, observedAt: observedAt, announced: nil, now: now)
            precondition(late.assumed.isEmpty && late.report.entries == report.entries, "Nothing is assumed from a late reading")
        }
        let unreadWeek = UsageEntry(id: "week", bucketId: "codex", bucketName: "Codex",
                                    window: RateLimitWindow(usedPercent: nil, windowDurationMins: 10_080, resetsAt: now.timeIntervalSince1970 - 60))
        for feed in [nil, resets[1]] {
            let unknown = ResetProjection.apply(UsageReport(entries: [unreadWeek]), observedAt: now.addingTimeInterval(-14_400), announced: feed, now: now)
            precondition(unknown.assumed.isEmpty && unknown.report.entries[0].window.usedPercent == nil, "Unknown usage never shows as full")
        }

        // A universal reset announced after the last read resets every window; one before it, or not yet posted, does not.
        let announced = resets[1]
        let rolled = ResetProjection.apply(report, observedAt: announced.date.addingTimeInterval(-60), announced: announced, now: now)
        precondition(rolled.report.entries.allSatisfy { $0.window.usedPercent == 0 && $0.window.resetsAt == nil })
        precondition(rolled.assumed.values.allSatisfy { $0 == .announced(announced) })
        precondition(rolled.assumed["week"]!.summary.hasPrefix("Codex reset for everyone"))
        let readAfter = ResetProjection.apply(report, observedAt: announced.date.addingTimeInterval(60), announced: announced, now: now)
        precondition(readAfter.assumed["session"] == nil && readAfter.report.entries[1] == session, "A later read wins")
        let notYet = ResetProjection.apply(report, observedAt: now.addingTimeInterval(-60), announced: resets[0],
                                           now: resets[0].date.addingTimeInterval(-1))
        precondition(notYet.assumed["session"] == nil)

        // The meter shows the reset even when its read failed (no connection); the reading itself is kept.
        let suite = "AIMeter.SyntheticUniversalReset"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = MeterStore(preferences: preferences, promoFeed: PromoFeed(fetch: { throw URLError(.notConnectedToInternet) }),
                               burn: BurnHistory(url: nil))
        store.now = now
        let codex = store.meter(.codex)
        codex.report = report
        codex.updatedAt = announced.date.addingTimeInterval(-60)
        codex.error = "Could not read usage limits. Try again shortly."
        precondition(codex.entry?.id == "week" && codex.entry?.window.usedPercent == 0)
        precondition(codex.headlineAssumedReset == .scheduled(Date(timeIntervalSince1970: now.timeIntervalSince1970 - 60)))
        precondition(!codex.uncertain, "A reset meter is not shown as last-known usage")
        precondition(codex.report?.entries[0].window.usedPercent == 80, "The provider's reading is unchanged")
        precondition(codex.resetPending, "The read itself still awaits confirmation")
        precondition(store.alertInput.windows.isEmpty, "Alerts never use a failed read or a local reset")

        store.applyUniversalResets(resets)
        precondition(codex.universalReset == announced && store.meter(.claude).universalReset == resets[0])
        precondition(codex.awaitsUniversalReset)
        precondition(codex.assumedResets["session"] == .announced(announced) && codex.shownReport?.entries[1].window.usedPercent == 0)
        precondition(codex.headlineAssumedReset == .announced(announced))
        codex.error = nil
        codex.report = UsageReport(entries: [session])
        precondition(codex.seat(now: now) == nil, "A meter announcement alone prevents raw future windows from routing")
        codex.updatedAt = now
        precondition(!codex.awaitsUniversalReset && codex.headlineAssumedReset == nil && codex.entry?.window.usedPercent == 30,
                     "A read after the reset shows real usage again")

        // Announcement invalidation is independent of raw provider reset deadlines. Both survive
        // cache reloads and wire transfer, while every current-capacity consumer remains unknown.
        let accountSuite = "AIMeter.SyntheticUniversalResetAccounts"
        let accountPreferences = UserDefaults(suiteName: accountSuite)!
        accountPreferences.removePersistentDomain(forName: accountSuite)
        defer { accountPreferences.removePersistentDomain(forName: accountSuite) }
        let saved = AccountCache(preferences: accountPreferences, key: "syntheticCodexAccounts")
        func login(_ email: String) -> UsageReport {
            UsageReport(entries: [UsageEntry(id: "codex/week", bucketId: "codex", bucketName: "Codex",
                                             window: RateLimitWindow(usedPercent: 100, windowDurationMins: 10_080,
                                                                     resetsAt: now.timeIntervalSince1970 + 86_400)),
                                  UsageEntry(id: "codex/session", bucketId: "codex", bucketName: "Codex",
                                             window: RateLimitWindow(usedPercent: 100, windowDurationMins: 300, resetsAt: now.timeIntervalSince1970 + 3_600))],
                        account: email)
        }
        saved.record(login("before@example.test"), at: announced.date.addingTimeInterval(-600))
        saved.record(login("after@example.test"), at: announced.date.addingTimeInterval(600))
        precondition(saved.accounts.allSatisfy { $0.remaining(now: now) == 0 }, "Both saved logins start used up")
        saved.applyAnnouncedReset(UniversalReset(id: "future", provider: .codex, date: now.addingTimeInterval(60), note: "", url: nil), now: now)
        precondition(saved.accounts.allSatisfy { $0.remaining(now: now) == 0 }, "An announcement not yet due rolls nothing")
        saved.applyAnnouncedReset(announced, now: now)
        let before = saved.accounts.first { $0.email == "before@example.test" }!
        precondition(before.entries == login("before@example.test").entries, "Provider percentages and original reset deadlines are untouched")
        precondition(before.announcedResetAt == announced.date)
        precondition(Router.liveSeat(.codex, report: before.usageReport, now: now) == nil)
        let presentation = RetainedResetPresentation(window: before.entries[0].window, observedAt: before.updatedAt,
            sourceHealthy: true, now: now, announcedResetAt: before.announcedResetAt)
        precondition(presentation.state == .unconfirmed && !presentation.currentUsageKnown && presentation.status.contains("announced"))
        precondition(presentation.reportedDate == RetainedResetPresentation.calendarLabel(now.timeIntervalSince1970 + 86_400))
        precondition(before.windows(now: now).allSatisfy { $0.refilled && $0.used == nil }, "Refilled, usage unknown until read")
        precondition(before.updatedAt == announced.date.addingTimeInterval(-600), "The read time is kept")
        precondition(saved.accounts.first { $0.email == "after@example.test" }!.remaining(now: now) == 0,
                     "A login read after the announcement already reflects it")
        saved.record(login("late@example.test"), at: announced.date.addingTimeInterval(-300), device: "Peer")
        precondition(saved.accounts.first { $0.email == "late@example.test" }!.windows(now: now).allSatisfy(\.refilled),
                     "A reading from before the announcement recorded later rolls too")
        let reloaded = AccountCache(preferences: accountPreferences, key: "syntheticCodexAccounts")
        precondition(reloaded.accounts.first { $0.email == "before@example.test" }!.windows(now: now).allSatisfy(\.refilled),
                     "Separate invalidation survives reload")
        precondition(reloaded.accounts.first { $0.email == "before@example.test" }!.entries == before.entries)
        saved.record(login("before@example.test"), at: now)
        precondition(saved.accounts.first { $0.email == "before@example.test" }!.announcedResetAt == nil,
                     "A real post-reset read clears invalidation")

        // A staggered rollout sends unknown windows to legacy readers and preserves the raw
        // evidence in a separate field that only invalidation-aware readers may restore.
        store.codexAccounts.record(login("wire@example.test"), at: announced.date.addingTimeInterval(-600))
        let wire = SnapshotWriter.document(store, now: now, device: ["id": "synthetic-device", "name": "Synthetic Mac", "platform": "macOS"])
        let exported = (wire["codex_accounts"] as! [[String: Any]]).first { $0["email"] as? String == "wire@example.test" }!
        let unknown = exported["windows"] as! [[String: Any]]
        let reported = exported["reported_windows"] as! [[String: Any]]
        precondition(unknown.allSatisfy { $0["used_pct"] is NSNull }, "Legacy consumers see unknown quota")
        precondition(reported.allSatisfy { $0["used_pct"] as? Double == 100 })
        precondition(unknown[0]["resets_at"] as? String == reported[0]["resets_at"] as? String)
        precondition(exported["announced_reset_at"] as? Double == announced.date.timeIntervalSince1970)
        let data = try JSONSerialization.data(withJSONObject: wire)
        let peer = PeerDevice.parse(data, fetchedAt: now)!
        let peerReport = peer.accounts.first { $0.1.account == "wire@example.test" }!.1
        precondition(peerReport.entries == login("wire@example.test").entries && peerReport.awaitsAnnouncedReset)
        let peerCache = AccountCache(preferences: accountPreferences, key: "syntheticPeerAccounts")
        peerCache.record(peerReport, at: now, device: "Synthetic peer")
        let peerAccount = peerCache.accounts[0]
        precondition(peerAccount.updatedAt == announced.date.addingTimeInterval(-600))
        precondition(peerAccount.remaining(now: now) == nil && peerAccount.entries == before.entries)
        let newerCache = AccountCache(preferences: accountPreferences, key: "newerSyntheticPeerAccounts")
        newerCache.record(login("wire@example.test"), at: announced.date.addingTimeInterval(-100))
        newerCache.record(peerReport, at: now, device: "Synthetic peer")
        precondition(newerCache.accounts[0].updatedAt == announced.date.addingTimeInterval(-100))
        precondition(newerCache.accounts[0].awaitsAnnouncedReset, "An older peer report still carries newer invalidation knowledge")
        precondition(CapacityOverviewModel.make([.init(provider: .codex, report: peerAccount.usageReport,
            observedAt: peerAccount.updatedAt, source: .saved, healthy: true)], now: now).rows[0].remaining == nil)
        var malformed = wire
        var invalid = exported
        invalid["announced_reset_at"] = now.addingTimeInterval(60).timeIntervalSince1970
        malformed["codex_accounts"] = [invalid]
        let ignored = PeerDevice.parse(try JSONSerialization.data(withJSONObject: malformed), fetchedAt: now)!
        let ignoredReport = ignored.accounts.first { $0.1.account == "wire@example.test" }!.1
        precondition(ignoredReport.entries.allSatisfy { $0.window.usedPercent == nil }, "Invalid metadata cannot restore raw percentages")

        // Conflict masking uses a separate boolean; raw evidence restoration requires both
        // producer health and invalidation metadata, so legacy readers still see unknown quota.
        var conflictWire = wire
        var conflictEntry = exported
        conflictEntry.removeValue(forKey: "announced_reset_at")
        conflictEntry["quota_unconfirmed"] = true
        conflictEntry["quota_unconfirmed_at"] = now.addingTimeInterval(-60).timeIntervalSince1970
        conflictEntry["source_unavailable"] = true
        conflictWire["codex_accounts"] = [conflictEntry]
        let conflictPeer = PeerDevice.parse(try JSONSerialization.data(withJSONObject: conflictWire), fetchedAt: now)!
        let conflictedReport = conflictPeer.accounts.first { $0.1.account == "wire@example.test" }!.1
        precondition(conflictedReport.quotaUnconfirmed && conflictedReport.entries == before.entries)
        precondition(Router.liveSeat(.codex, report: conflictedReport, now: now) == nil)
        conflictEntry["windows"] = reported
        conflictEntry["source_unavailable"] = false
        conflictWire["codex_accounts"] = [conflictEntry]
        let inconsistent = PeerDevice.parse(try JSONSerialization.data(withJSONObject: conflictWire), fetchedAt: now)!
        precondition(inconsistent.accounts.first { $0.1.account == "wire@example.test" }!.1.entries.allSatisfy { $0.window.usedPercent == nil })

        conflictEntry["source_unavailable"] = true
        conflictEntry.removeValue(forKey: "quota_unconfirmed_at")
        conflictWire["codex_accounts"] = [conflictEntry]
        let missingCutoff = PeerDevice.parse(try JSONSerialization.data(withJSONObject: conflictWire), fetchedAt: now)!
        let withoutCutoff = missingCutoff.accounts.first { $0.1.account == "wire@example.test" }!.1
        precondition(withoutCutoff.entries.allSatisfy { $0.window.usedPercent == nil } && withoutCutoff.quotaUnconfirmedAt == nil)
        let recoveredCache = AccountCache(preferences: accountPreferences, key: "recoveredAfterConflict")
        recoveredCache.record(login("wire@example.test"), at: now)
        recoveredCache.record(withoutCutoff, at: now, device: "Synthetic peer")
        precondition(!recoveredCache.accounts[0].quotaUnconfirmed, "Missing-cutoff replay cannot poison newer good API evidence")
        conflictEntry["quota_unconfirmed_at"] = now.addingTimeInterval(-60).timeIntervalSince1970
        conflictEntry["quota_unconfirmed"] = 1
        conflictEntry["source_unavailable"] = true
        conflictWire["codex_accounts"] = [conflictEntry]
        let nonBoolean = PeerDevice.parse(try JSONSerialization.data(withJSONObject: conflictWire), fetchedAt: now)!
        let nonBooleanReport = nonBoolean.accounts.first { $0.1.account == "wire@example.test" }!.1
        precondition(nonBooleanReport.quotaUnconfirmed && nonBooleanReport.entries.allSatisfy { $0.window.usedPercent == nil })

        // The store hands each saved-account cache its provider's newest reset.
        store.applyUniversalResets(resets)
        precondition(store.codexAccounts.announcedReset == announced && store.claudeAccounts.announcedReset == resets[0])

        // A universal reset notifies once while recent, including one announced while the app was closed.
        var engine = AlertEngine()
        var input = AlertInput()
        input.universalResets = resets
        let alerts = engine.evaluate(input, now: now)
        precondition(alerts.count == 2 && alerts.allSatisfy { $0.kind == .resets }, "\(alerts)")
        precondition(alerts.contains { $0.title == "Codex limits reset for everyone" && $0.body == "Reset everyone" })
        precondition(engine.evaluate(input, now: now.addingTimeInterval(60)).isEmpty, "Each reset notifies once")
        var late = AlertEngine()
        precondition(late.evaluate(input, now: now.addingTimeInterval(7 * 3_600)).isEmpty, "Old announcements do not notify")

        // Saved resets survive a relaunch without a connection, and a failed fetch keeps them.
        let online = PromoFeed(fetch: { feed }, cache: preferences)
        await online.load(now: now)
        precondition(online.universalResets == resets && !online.unavailable)
        let offline = PromoFeed(fetch: { throw URLError(.notConnectedToInternet) }, cache: preferences, now: now)
        precondition(offline.universalResets == resets, "A relaunch restores saved resets")
        var delivered: [UniversalReset]?
        offline.onUniversalResets = { delivered = $0 }
        await offline.load(now: now)
        precondition(offline.universalResets == resets && offline.unavailable && delivered == nil)
        await offline.load(now: now.addingTimeInterval(UniversalReset.horizon + 7_200))
        precondition(offline.universalResets.isEmpty && delivered == [], "Saved resets age out")
        print("UniversalResetTests passed")
    }
}
