import AppKit
import Foundation

/// A redeemed Claude reset reached Claude Desktop's own usage samples while the OAuth usage endpoint
/// kept reporting the old week at 100%. Shapes follow the live responses of 29 Oct 2026; all values
/// are synthetic.
@main enum DesktopPlanUsageTests {
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static let organization = "org-synthetic-a"
    // 2026-10-29T22:53:00Z; the old week started 25 Oct 13:00 and resets 1 Nov 13:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_793_314_380)
    static let weekReset = 1_793_538_000.0
    static let sessionReset = 1_793_316_000.0

    static let api = #"""
    {"five_hour":{"utilization":35,"resets_at":"2026-10-29T23:20:00Z"},
     "seven_day":{"utilization":100,"resets_at":"2026-11-01T13:00:00Z"},
     "iguana_necktie":{"limit_dollars":250,"remaining_dollars":0,"used_dollars":250.88,"utilization":100,"resets_at":"2026-11-01T13:00:00Z"},
     "limits":[
      {"group":"session","kind":"session","is_active":false,"percent":35,"resets_at":"2026-10-29T23:20:00Z","scope":null,"severity":"normal"},
      {"group":"weekly","kind":"weekly_all","is_active":true,"percent":100,"resets_at":"2026-11-01T13:00:00Z","scope":null,"severity":"critical"},
      {"group":"weekly","kind":"weekly_scoped","is_active":false,"percent":5,"resets_at":"2026-11-01T13:00:00Z","scope":{"model":{"display_name":"Fable","id":null},"surface":null},"severity":"normal"}]}
    """#

    static func history(_ samples: [(Double, String, String)]) -> Data {
        let rows = samples.map { #"{"t":\#(Int64($0.0 * 1000)),"org":"\#($0.1)","u":\#($0.2)}"# }
        return Data(#"{"version":2,"samples":[\#(rows.joined(separator: ","))]}"#.utf8)
    }

    static func entry(_ report: UsageReport, _ id: String) -> UsageEntry? { report.entries.first { $0.id == id } }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let report = try ClaudeUsage.report(from: Data(api.utf8), plan: "Max 20x")
        check(entry(report, "claude/weekly_all")?.window.usedPercent == 100, "the API still reports the old week")

        // 1. Desktop's newest sample for this organization wins; other organizations and older samples do not.
        let data = history([
            (1_792_942_786.533, organization, #"{"fh":0,"sd":100,"xu":100}"#),
            (1_793_306_196.922, organization.uppercased(), #"{"fh":2,"sd":0,"xu":100}"#),
            (1_793_310_000, "org-other", #"{"fh":86,"sd":3}"#),
            (1_792_000_000, organization, #"{"fh":50,"sd":60}"#),
        ])
        let sample = DesktopPlanUsage.latest(from: data, organization: organization)
        check(sample?.time == Date(timeIntervalSince1970: 1_793_306_196.922) && sample?.session == 2 && sample?.week == 0,
              "newest sample for the organization, matched case-insensitively")
        check(sample?.earlier == [DesktopPlanUsage.Sample(time: Date(timeIntervalSince1970: 1_792_942_786.533), session: 0, week: 100)],
              "earlier samples of the same organization from the last 8 days are kept as evidence")
        check(DesktopPlanUsage.latest(from: data, organization: "org-missing") == nil, "no sample for an unknown organization")
        check(DesktopPlanUsage.latest(from: Data("[]".utf8), organization: organization) == nil, "malformed history is ignored")
        check(DesktopPlanUsage.latest(from: history([(1_793_306_196, organization, #"{"fh":120,"sd":"x"}"#)]),
                                      organization: organization) == nil, "out-of-range or non-numeric percents are ignored")

        // 2. Desktop's own week falling from 100% to 0% inside the API's current window proves the
        //    reset: the week shows Desktop's figure, the stale reset time is dropped, and the panel
        //    says where it came from.
        let fixed = DesktopPlanUsage.reconcile(report, with: sample, now: now)
        check(fixed.observedAt == sample?.time && fixed.quotaSource == "claude_desktop", "Desktop evidence keeps its true observation timestamp")
        let repeated = DesktopPlanUsage.reconcile(report, with: sample, now: now.addingTimeInterval(600))
        check(repeated.observedAt == fixed.observedAt, "Repeated polls cannot freshen Desktop evidence")
        check(Router.liveSeat(.claude, report: fixed, now: now) == nil, "Old reset-less Desktop evidence is unavailable to routing")
        let oldInput = CapacityOverviewModel.Input(provider: .claude, report: fixed, observedAt: now, source: .current, healthy: true)
        check(oldInput.observedAt == sample?.time && CapacityOverviewModel.make([oldInput], now: now).rows[0].remaining == nil,
              "Planning prefers actual evidence time over a newer callback clock")
        let week = entry(fixed, "claude/weekly_all")?.window
        check(week?.usedPercent == 0 && week?.resetsAt == nil && week?.windowDurationMins == 10080, "week follows Desktop after the reset")
        let session = entry(fixed, "claude/session")?.window
        check(session == entry(report, "claude/session")?.window,
              "the 5-hour window grew from Desktop's 2% to the API's 35% with no drop, so it stays as read")
        check(entry(fixed, "fable/weekly_scoped") == entry(report, "fable/weekly_scoped"), "model limits Desktop does not sample stay as read")
        check(fixed.details.first?.label == "From Claude Desktop" && fixed.details.first?.value.contains("Week 0% (API 100%)") == true,
              "the correction is labelled with its source")
        check(fixed.preferredEntry?.window.usedPercent != 100, "the headline no longer shows the exhausted old week")

        // 3. Ordinary reads are untouched: a sample from before the API window started (a reset since),
        //    a Desktop figure at or above the API's, a future-dated sample, or no sample at all.
        let beforeWindow = DesktopPlanUsage.Sample(time: Date(timeIntervalSince1970: weekReset - 7 * 86_400 - 60), session: nil, week: 0)
        check(DesktopPlanUsage.reconcile(report, with: beforeWindow, now: now).entries == report.entries, "older window is not a reset")
        let behind = DesktopPlanUsage.Sample(time: Date(timeIntervalSince1970: sessionReset - 3_600), session: 34.5, week: 99.5)
        check(DesktopPlanUsage.reconcile(report, with: behind, now: now).entries == report.entries, "rounding and lag are not a reset")
        let future = DesktopPlanUsage.Sample(time: now.addingTimeInterval(3_600), session: 0, week: 0)
        check(DesktopPlanUsage.reconcile(report, with: future, now: now).entries == report.entries, "a future sample is ignored")
        check(DesktopPlanUsage.reconcile(report, with: nil, now: now).details == report.details, "no Desktop history changes nothing")

        // 4. A Desktop sample from earlier in the same window is lower simply because usage grew
        //    since: without a drop in Desktop's own samples it never replaces the API's figure.
        let earlyInWeek = DesktopPlanUsage.Sample(time: Date(timeIntervalSince1970: weekReset - 5 * 86_400), session: 2, week: 20,
                                                  earlier: [DesktopPlanUsage.Sample(time: Date(timeIntervalSince1970: weekReset - 6 * 86_400),
                                                                                    session: 0, week: 10)])
        check(DesktopPlanUsage.reconcile(report, with: earlyInWeek, now: now).entries == report.entries, "ordinary growth is not a reset")
        let lone = DesktopPlanUsage.Sample(time: Date(timeIntervalSince1970: sessionReset - 3_600), session: 2, week: 0)
        check(DesktopPlanUsage.reconcile(report, with: lone, now: now).entries == report.entries,
              "one lower sample with no earlier evidence is not a reset")
        let dropBeforeWindow = DesktopPlanUsage.Sample(time: sample!.time, session: 2, week: 0,
                                                       earlier: [DesktopPlanUsage.Sample(time: Date(timeIntervalSince1970: weekReset - 7 * 86_400 - 60),
                                                                                         session: 0, week: 100)])
        check(DesktopPlanUsage.reconcile(report, with: dropBeforeWindow, now: now).entries == report.entries,
              "a high sample from before the API's window is the previous week, not evidence")

        // 5. The read path applies it only for the sign-in's own organization.
        var asked: [String] = []
        var profileRequests = 0
        // An isolated profile cache keeps the test hermetic: it never reads or writes the user's real cache.
        let client = ClaudeClient(cooldown: ClaudeUsageCooldown(directory: nil), profileCache: ClaudeVerifiedProfiles(),
                                  loadCredentials: { _ in
            ClaudeCredentials(data: Data(#"{"claudeAiOauth":{"accessToken":"synthetic-only"}}"#.utf8))!
        }, identityRevision: { _ in
            ClaudeIdentityRevision(identity: ClaudeIdentity(email: "synthetic@example.test", accountUuid: "account-a",
                                                            organizationUuid: organization), modified: nil, size: nil, file: nil)
        }, clock: { now }, request: { _ in ProviderHTTP.Response(data: Data(api.utf8), status: 200) },
            requestProfile: { _ in
                profileRequests += 1
                let profile = #"{"account":{"uuid":"account-a","email":"synthetic@example.test"},"organization":{"uuid":"\#(organization)"}}"#
                return ProviderHTTP.Response(data: Data(profile.utf8), status: 200)
            }, desktopUsage: { asked.append($0); return sample })
        let read = try await client.readUsage(ClaudeLogin(directory: URL(fileURLWithPath: "/synthetic/a"), configDir: "a"), now: now)
        check(asked == [organization], "Desktop history is looked up by the sign-in's organization")
        check(profileRequests == 1, "The read verifies the profile itself instead of reusing persisted state")
        check(entry(read, "claude/weekly_all")?.window.usedPercent == 0, "a live read shows the reset week")

        check(read.observedAt == sample?.time && read.quotaSource == "claude_desktop", "The client preserves fallback provenance")
        let status = ClaudeLoginStatus(login: .defaultLogin, result: .success(read), readAt: now, headline: false)
        check(status.readAt == sample?.time, "readAll account status preserves the observation time")
        let suite = "AIMeter.SyntheticDesktopProvenance"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let cache = AccountCache(preferences: preferences, key: "accounts")
        cache.record(read, at: now)
        check(cache.accounts[0].updatedAt == sample?.time, "Saved account cannot acquire the API callback clock")
        check(cache.accounts[0].remaining(now: now) == nil, "Stale reset-less saved Desktop quota is unavailable")
        let restored = AccountCache(preferences: preferences, key: "accounts").accounts[0]
        check(restored.quotaSource == "claude_desktop" && restored.updatedAt == sample?.time,
              "Cache reload preserves Desktop source and observation time")
        let burn = BurnHistory(url: nil)
        burn.record(.claude, report: read, at: now)
        check(burn.current(.claude, window: read.entries[0], report: read).isEmpty, "Desktop fallback never trains API burn history")
        let freshSample = DesktopPlanUsage.Sample(time: now, session: sample?.session, week: 0, earlier: sample!.earlier)
        let fresh = DesktopPlanUsage.reconcile(report, with: freshSample, now: now)
        check(Router.liveSeat(.claude, report: fresh, now: now) != nil, "A recent genuine Desktop drop remains eligible for routing")
        burn.record(.claude, report: fresh, at: now)
        check(burn.current(.claude, window: fresh.entries[0], report: fresh).isEmpty, "Even recent fallback evidence is excluded from API burn")
        var callback: Date?
        var sampled = false
        var calibrationReads = 0
        let meter = ProviderMeter(provider: .claude, preferences: preferences, read: { read })
        meter.onResult = { _, date in callback = date }
        meter.onSample = { _, _ in sampled = true }
        meter.planYieldRead = { _, _ in calibrationReads += 1; return PlanYieldReading() }
        meter.refresh()
        for _ in 0..<100 where meter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        check(meter.updatedAt == sample?.time && callback == sample?.time, "Publication and account callbacks keep Desktop time")
        check(!sampled && calibrationReads == 0, "Fallback publication skips burn and telemetry calibration callbacks")
        meter.universalReset = UniversalReset(id: "synthetic-reset", provider: .claude,
            date: now.addingTimeInterval(-60), note: "", url: nil)
        meter.refresh()
        for _ in 0..<100 where meter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        check(meter.report?.awaitsAnnouncedReset == true && meter.seat(now: now) == nil,
              "A successful request returning pre-announcement Desktop evidence cannot clear invalidation")
        // A newer cached API response can still be the old cycle. Keep its raw numbers
        // and timestamp, but reject capacity when an older Desktop reset proves the conflict.
        func forVerifiedSignIn(_ parsed: UsageReport) -> UsageReport {
            var report = parsed
            report.account = read.account
            report.accountType = read.accountType
            report.workspace = read.workspace
            report.accountUuid = read.accountUuid
            report.calibrationOrganizationID = read.calibrationOrganizationID
            return report
        }
        func current(_ cache: AccountCache) -> CachedAccount {
            cache.currentAccounts.first { $0.matches(read) }!
        }
        var rawAPI = forVerifiedSignIn(report)
        rawAPI.observedAt = now.addingTimeInterval(-10)
        let conflicting = AccountCache(preferences: preferences, key: "conflicting")
        conflicting.record(rawAPI, at: now)
        conflicting.record(read, at: now.addingTimeInterval(-5))
        let disputed = current(conflicting)
        check(disputed.entries == rawAPI.entries && disputed.updatedAt == rawAPI.observedAt,
              "A newer raw API cache observation is retained when older Desktop evidence conflicts")
        check(disputed.quotaUnconfirmed && disputed.remaining(now: now) == nil,
              "Conflicting newer API cache cannot revive current quota")
        check(Router.liveSeat(.claude, report: disputed.usageReport, now: now) == nil,
              "Conflicting newer API cache cannot enter routing")
        let conflictReload = current(AccountCache(preferences: preferences, key: "conflicting"))
        check(conflictReload.quotaUnconfirmed && conflictReload.entries == rawAPI.entries, "Conflict invalidation survives reload")
        let peerConflict = AccountCache(preferences: preferences, key: "peerConflict")
        peerConflict.record(rawAPI, at: now)
        let peerInvalidation = disputed.usageReport
        peerConflict.record(peerInvalidation, at: now, device: "Synthetic peer")
        let direct = peerConflict.accounts.first { $0.device == nil && $0.matches(rawAPI) }
        check(direct?.quotaUnconfirmed == true && direct?.entries == rawAPI.entries && current(peerConflict).quotaUnconfirmed,
              "A newer peer invalidation cutoff disables older direct API capacity and preserves the original windows")
        conflicting.record(read, at: now.addingTimeInterval(-3))
        check(current(conflicting).quotaUnconfirmed, "Repeated fallback cannot clear the conflict")
        // Once the API catches up, ordinary API provenance and sampling resume.
        let recoveryAPI = api.replacingOccurrences(of: "\"percent\":100", with: "\"percent\":0")
        var recovered = client
        recovered.cooldown = ClaudeUsageCooldown(directory: nil)
        recovered.request = { _ in ProviderHTTP.Response(data: Data(recoveryAPI.utf8), status: 200) }
        let recovery = try await recovered.readUsage(now: now)
        check(recovery.quotaSource == nil && recovery.observedAt == now, "API recovery clears fallback provenance")
        conflicting.record(recovery, at: now)
        check(!current(conflicting).quotaUnconfirmed && !current(conflicting).sourceUnavailable,
              "A strictly newer actual API observation clears the saved conflict")
        conflicting.record(peerInvalidation, at: now.addingTimeInterval(1), device: "Synthetic peer")
        check(!current(conflicting).quotaUnconfirmed && current(conflicting).updatedAt == now,
              "Replaying an older conflict cannot undo a newer API recovery")
        var laterConflict = peerInvalidation
        laterConflict.quotaUnconfirmedAt = now.addingTimeInterval(10)
        conflicting.record(laterConflict, at: now.addingTimeInterval(20), device: "Synthetic peer")
        check(current(conflicting).quotaUnconfirmed && current(conflicting).updatedAt == now,
              "A genuinely newer discovery invalidates capacity while preserving the API observation")
        conflicting.record(recovery, at: now.addingTimeInterval(20))
        check(current(conflicting).quotaUnconfirmed, "Replaying API evidence from before the discovery cannot clear invalidation")
        var newerDesktop = forVerifiedSignIn(fresh)
        newerDesktop.observedAt = now.addingTimeInterval(30)
        conflicting.record(newerDesktop, at: now.addingTimeInterval(50))
        check(current(conflicting).updatedAt == now && current(conflicting).quotaUnconfirmedAt == now.addingTimeInterval(50),
              "A newer local Desktop sample preserves raw API evidence and advances the discovery cutoff")
        var earlierAPI = recovery
        earlierAPI.observedAt = now.addingTimeInterval(40)
        conflicting.record(earlierAPI, at: now.addingTimeInterval(60))
        check(current(conflicting).quotaUnconfirmed, "API read before the latest Desktop conflict discovery cannot clear it")
        var delayedSampled = false
        var delayedTelemetry = 0
        let delayedMeter = ProviderMeter(provider: .claude, preferences: preferences, read: { earlierAPI })
        delayedMeter.qualifyReport = { value, _ in conflicting.qualify(value, receivedAt: now.addingTimeInterval(60)) }
        delayedMeter.onSample = { _, _ in delayedSampled = true }
        delayedMeter.planYieldRead = { _, _ in delayedTelemetry += 1; return PlanYieldReading() }
        delayedMeter.refresh()
        for _ in 0..<100 where delayedMeter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        check(delayedMeter.report?.quotaUnconfirmed == true && delayedMeter.updatedAt == earlierAPI.observedAt,
              "Live publication retains a later conflict cutoff without changing the delayed API observation time")
        check(delayedMeter.seat(now: now.addingTimeInterval(60)) == nil && !delayedSampled && delayedTelemetry == 0,
              "Delayed clean API response cannot bypass cutoff through live routing, burn or calibration")
        var finalAPI = recovery
        finalAPI.observedAt = now.addingTimeInterval(51)
        let qualifiedRecovery = conflicting.qualify(finalAPI, receivedAt: now.addingTimeInterval(70))
        check(!qualifiedRecovery.quotaUnconfirmed && !current(conflicting).quotaUnconfirmed,
              "API observation after the newest cutoff restores live and retained availability")
        let recoveryMeter = ProviderMeter(provider: .claude, preferences: preferences, read: { recovery })
        recoveryMeter.onSample = { value, date in sampled = value.quotaSource == nil && date == now }
        recoveryMeter.refresh()
        for _ in 0..<100 where recoveryMeter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        check(sampled, "A successful API recovery resumes burn sampling")

        quotaObservationTimes(report)
        try await peerPublicationInvalidation(report)
        desktopConflictWithPeerObservation(report)
        print("Desktop plan usage tests passed (\(checks) checks).")
    }
    static func quotaObservationTimes(_ report: UsageReport) {
        for date in [Date.distantPast, now] {
            let historyOnly = CachedAccount(email: "history-only@example.test", entries: [], availableResetCount: nil,
                updatedAt: date, tokenUsage: CodexTokenUsage())
            check(historyOnly.quotaObservedAt == nil && historyOnly.usageReport.observedAt == nil,
                  "Token history never supplies a successful quota-read timestamp")
            let input = CapacityOverviewModel.Input(provider: .codex, report: historyOnly.usageReport,
                observedAt: nil, source: .saved, healthy: false)
            check(input.observedAt == nil, "Reconstructed token history preserves an explicitly unknown quota clock")
        }
        let resetCountOnly = CachedAccount(email: "resets@example.test", entries: [], availableResetCount: 0, updatedAt: now)
        check(resetCountOnly.usageReport.observedAt == now, "A genuine reset-count read retains its observation time")
        let quota = CachedAccount(email: "quota@example.test", entries: report.entries, availableResetCount: nil, updatedAt: now)
        check(quota.usageReport.observedAt == now, "A genuine quota-window read retains its observation time")
        var sentinel = quota
        sentinel.updatedAt = .distantPast
        check(sentinel.usageReport.observedAt == nil, "An unknown sentinel cannot become provider observation provenance")
    }

    @MainActor static func peerPublicationInvalidation(_ api: UsageReport) async throws {
        let suite = "AIMeter.SyntheticPeerPublication.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        // A synthetic reader supplies data, but the snapshot only exports enabled providers.
        preferences.set([Provider.claude.rawValue], forKey: "enabledProviders")
        var response = api
        response.account = "peer-publication@example.test"
        response.accountUuid = "synthetic-account"
        response.calibrationOrganizationID = "synthetic-org"
        response.observedAt = now
        let raw = response
        let store = MeterStore(preferences: preferences, readers: [.claude: { response }],
            promoFeed: PromoFeed(fetch: { throw URLError(.notConnectedToInternet) }), burn: BurnHistory(url: nil))
        let meter = store.meter(.claude)
        var samples = 0
        var telemetry = 0
        meter.onSample = { _, _ in samples += 1 }
        meter.planYieldRead = { _, _ in telemetry += 1; return PlanYieldReading() }
        meter.refresh()
        for _ in 0..<100 where meter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        check(meter.seat(now: now) != nil && samples == 1, "Synthetic live API reading begins usable")
        var peerReport = raw
        peerReport.observedAt = now.addingTimeInterval(-300)
        peerReport.quotaUnconfirmed = true
        peerReport.quotaUnconfirmedAt = now.addingTimeInterval(50)
        peerReport.sourceUnavailable = true
        var peer = PeerDevice(id: "synthetic-peer", name: "Synthetic PC", platform: "Windows",
            generatedAt: now.addingTimeInterval(60), fetchedAt: now.addingTimeInterval(60), ledgers: [:])
        peer.accounts = [(.claude, peerReport, peerReport.observedAt!)]
        var sibling = raw
        sibling.calibrationOrganizationID = "other-organization"
        store.claudeAccounts.record(sibling, at: now)
        let previousTelemetry = telemetry
        store.adoptPeerAccounts([peer], receivedAt: now.addingTimeInterval(60))
        check(meter.report?.quotaUnconfirmed == true && meter.report?.quotaUnconfirmedAt == peerReport.quotaUnconfirmedAt,
              "Actual peer adoption immediately invalidates an already-published matching API reading")
        check(store.claudeAccounts.currentAccounts.first { $0.claudeOwnerKey == raw.claudeOwnerKey }?.quotaUnconfirmed == true
              && store.claudeAccounts.currentAccounts.first { $0.claudeOwnerKey == sibling.claudeOwnerKey }?.quotaUnconfirmed == false,
              "The projected saved quota withholds only the exact affected account and organization")
        check(meter.report?.entries == raw.entries && meter.updatedAt == now && meter.report?.sourceDevice == nil,
              "Peer invalidation never replaces local raw windows, clock or origin")
        check(meter.seat(now: now.addingTimeInterval(60)) == nil && samples == 1 && telemetry == previousTelemetry,
              "Metadata-only peer adoption changes routing without recording quota or telemetry")
        let document = SnapshotWriter.document(store, now: now.addingTimeInterval(60),
            device: ["id": "synthetic-mac", "name": "Synthetic Mac", "platform": "macOS"])
        guard let providers = document["providers"] as? [[String: Any]], providers.count == 1,
              let exported = providers.first, exported["provider"] as? String == Provider.claude.rawValue else {
            preconditionFailure("The snapshot must contain exactly the enabled synthetic Claude provider")
        }
        check(exported["quota_unconfirmed"] as? Bool == true && exported["observed_at"] as? Double == now.timeIntervalSince1970,
              "Peer-only invalidation immediately reaches the provider snapshot")
        guard let windows = exported["windows"] as? [[String: Any]], windows.count == raw.entries.count else {
            preconditionFailure("Peer invalidation must preserve all reported quota windows")
        }
        check(windows.allSatisfy { $0["used_pct"] is NSNull },
              "Legacy consumers cannot route the already-published API quota after peer invalidation")
        var recoveredPeer = peer
        var cleanPeerReading = raw
        cleanPeerReading.observedAt = now.addingTimeInterval(51)
        recoveredPeer.accounts = [(.claude, cleanPeerReading, cleanPeerReading.observedAt!)]
        store.adoptPeerAccounts([recoveredPeer], receivedAt: now.addingTimeInterval(60))
        check(store.claudeAccounts.accountsForPeerExport.first { $0.claudeOwnerKey == raw.claudeOwnerKey }?.quotaUnconfirmed == true,
              "The peer's recovery cannot re-export an older local observation as confirmed")
        response.observedAt = now.addingTimeInterval(40)
        meter.refresh()
        for _ in 0..<100 where meter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        check(meter.report?.quotaUnconfirmed == true && samples == 1 && telemetry == previousTelemetry,
              "A delayed API observation before the peer cutoff remains suppressed")
        response.observedAt = now.addingTimeInterval(51)
        meter.refresh()
        for _ in 0..<100 where meter.refreshing { try await Task.sleep(nanoseconds: 10_000_000) }
        check(meter.report?.quotaUnconfirmed == false && samples == 2 && meter.seat(now: now.addingTimeInterval(60)) != nil,
              "An API observation after the peer cutoff restores live quota and sampling")
        store.adoptPeerAccounts([peer], receivedAt: now.addingTimeInterval(70))
        check(meter.report?.quotaUnconfirmed == false && meter.seat(now: now.addingTimeInterval(70)) != nil,
              "Old peer replay cannot undo a newer API recovery")
        var other = peer
        other.accounts[0].1.calibrationOrganizationID = "other-organization"
        other.accounts[0].1.quotaUnconfirmedAt = now.addingTimeInterval(80)
        store.adoptPeerAccounts([other], receivedAt: now.addingTimeInterval(90))
        check(meter.report?.quotaUnconfirmed == false, "A different known organization on the same account UUID cannot invalidate the local quota")
    }

    @MainActor static func desktopConflictWithPeerObservation(_ api: UsageReport) {
        let suite = "desktop-peer-conflict-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let cache = AccountCache(preferences: preferences, key: "claudeAccountCache")
        var peer = api
        peer.account = "desktop-conflict@example.test"
        peer.accountUuid = "synthetic-account"
        peer.calibrationOrganizationID = organization
        peer.observedAt = now
        var sibling = peer
        sibling.calibrationOrganizationID = "other-org"
        cache.record(peer, at: now, device: "Synthetic PC")
        cache.record(sibling, at: now, device: "Synthetic PC")
        var desktop = peer
        desktop.observedAt = now.addingTimeInterval(-60)
        desktop.quotaSource = "claude_desktop"
        desktop.entries[0] = .init(id: peer.entries[0].id, bucketId: peer.entries[0].bucketId,
            bucketName: peer.entries[0].bucketName, window: .init(usedPercent: 0, windowDurationMins: 300, resetsAt: nil))
        let receivedAt = now.addingTimeInterval(60)
        let qualified = cache.qualify(desktop, receivedAt: receivedAt)
        let retained = cache.accounts.first { $0.claudeOwnerKey == peer.claudeOwnerKey && $0.device != nil }
        check(qualified.quotaUnconfirmed && retained?.quotaUnconfirmedAt == receivedAt
              && retained?.entries == peer.entries && retained?.updatedAt == now,
              "A proven Desktop reset on the first local observation invalidates the newer exact peer API evidence")
        check(cache.currentAccounts.first { $0.claudeOwnerKey == sibling.claudeOwnerKey }?.quotaUnconfirmed == false,
              "The Desktop reset does not invalidate another organization of the same account")
        var recovered = peer
        recovered.observedAt = receivedAt.addingTimeInterval(1)
        recovered.entries[0] = .init(id: peer.entries[0].id, bucketId: peer.entries[0].bucketId,
            bucketName: peer.entries[0].bucketName, window: .init(usedPercent: 0, windowDurationMins: 300,
                                                                resetsAt: now.addingTimeInterval(3_600).timeIntervalSince1970))
        let clean = cache.qualify(recovered, receivedAt: receivedAt.addingTimeInterval(2))
        _ = cache.qualify(desktop, receivedAt: receivedAt.addingTimeInterval(3))
        check(!clean.quotaUnconfirmed && cache.applyingInvalidation(to: clean, observedAt: clean.observedAt).quotaUnconfirmed == false,
              "A previously invalidated peer observation cannot advance the cutoff after local API recovery")
    }

}
