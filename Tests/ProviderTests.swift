import Foundation
import AppKit
import CryptoKit

/// Offline checks for Claude and Cursor parsing and the Codex account cache.
/// Synthetic payloads only; never reads credentials or contacts a service.
@main
enum ProviderTests {
    @MainActor static func main() async throws {
        try mainChecks()
    }

    @MainActor static func mainChecks() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }

        // Provider-owned product feeds are distinct from quota and reset announcements.
        let feedNow = ISO8601DateFormatter().date(from: "2026-09-28T00:00:00Z")!
        let claudeAtom = Data(#"""
        <feed><entry><id>claude-v2</id><title>Claude Code 2.0</title>
        <updated>2026-09-27T15:00:00Z</updated>
        <link href="https://github.com/anthropics/claude-code/releases/tag/v2.0"/>
        <content type="html">&lt;p&gt;Added a workflow tool.&lt;/p&gt;</content>
        </entry></feed>
        """#.utf8)
        let claudeUpdates = try OfficialUpdateParser.parse(claudeAtom, from: .claudeCode, now: feedNow)
        check(claudeUpdates.count == 1 && claudeUpdates[0].summary == "Added a workflow tool." &&
              claudeUpdates[0].isFeature, "Claude Atom entry has a short feature summary")
        // Codex ships through GitHub releases: the same Atom shape as Claude Code, scoped to its repo.
        let codexAtom = Data(#"""
        <feed><entry><id>tag:github.com,2008:Repository/codex/rust-v0.50.0</id><title>0.50.0</title>
        <updated>2026-09-27T16:00:00Z</updated>
        <link rel="alternate" type="text/html" href="https://github.com/openai/codex/releases/tag/rust-v0.50.0"/>
        <content type="html">&lt;p&gt;Introducing faster compaction.&lt;/p&gt;</content>
        </entry><entry><id>other</id><title>Elsewhere</title><updated>2026-09-27T16:00:00Z</updated>
        <link href="https://github.com/anthropics/claude-code/releases/tag/v2.0"/></entry></feed>
        """#.utf8)
        let codexUpdates = try OfficialUpdateParser.parse(codexAtom, from: .codex, now: feedNow)
        check(codexUpdates.count == 1 && codexUpdates[0].title == "0.50.0" && codexUpdates[0].isFeature &&
              codexUpdates[0].url.path.hasPrefix("/openai/codex/releases/"), "Codex release Atom entries stay scoped to the Codex repository")
        check(UpdateSource.codex.provider == .codex && !UpdateSource.codex.accepts(claudeUpdates[0].url),
              "Codex updates belong to the Codex provider and never accept another repository's links")
        let cursorRSS = Data(#"""
        <rss><channel><item><title>New Cursor release</title>
        <link>https://cursor.com/changelog/new-release</link><guid>cursor-1</guid>
        <pubDate>Sun, 27 Sep 2026 15:00:00 +0000</pubDate>
        <description><![CDATA[<p>Added model choices.</p>]]></description>
        <content:encoded><![CDATA[<p>Added model choices and more detail.</p>]]></content:encoded>
        </item></channel></rss>
        """#.utf8)
        let cursorUpdates = try OfficialUpdateParser.parse(cursorRSS, from: .cursor, now: feedNow)
        check(cursorUpdates.count == 1 && cursorUpdates[0].summary == "Added model choices." &&
              cursorUpdates[0].detail == "Added model choices and more detail.", "Cursor RSS retains short and detailed text")
        let antigravityRSS = Data(#"""
        <rss><channel><item><title>Antigravity improvements</title>
        <link>https://antigravity.google/blog/improvements</link>
        <pubDate>Sun, 27 Sep 2026 15:00:00 +0000</pubDate><category>Product</category>
        </item></channel></rss>
        """#.utf8)
        let antigravityUpdates = try OfficialUpdateParser.parse(antigravityRSS, from: .antigravity, now: feedNow)
        check(antigravityUpdates.count == 1 && antigravityUpdates[0].summary == nil &&
              antigravityUpdates[0].category == "Product", "Title-only Google feed remains honest")
        let duplicatedRSS = Data(String(decoding: cursorRSS, as: UTF8.self).replacingOccurrences(of: "</channel>", with:
            "<item><title>Duplicate</title><link>https://cursor.com/changelog/new-release</link><guid>cursor-1</guid><pubDate>Sun, 27 Sep 2026 15:00:00 +0000</pubDate></item></channel>").utf8)
        let deduplicated = try OfficialUpdateParser.parse(duplicatedRSS, from: .cursor, now: feedNow)
        check(deduplicated.count == 1,
              "Duplicate feed IDs collapse")
        let malicious = Data(String(decoding: cursorRSS, as: UTF8.self)
            .replacingOccurrences(of: "https://cursor.com/changelog/new-release", with: "https://evil.example/changelog/new-release").utf8)
        let rejectedLinks = try OfficialUpdateParser.parse(malicious, from: .cursor, now: feedNow)
        check(rejectedLinks.isEmpty,
              "Off-domain update links are rejected")
        check((try? OfficialUpdateParser.parse(Data("<!DOCTYPE rss><rss/>".utf8), from: .cursor, now: feedNow)) == nil,
              "DTD and entity payloads are rejected")
        var feedState = UpdateFeedState()
        feedState.accept(claudeUpdates, at: feedNow)
        check(!feedState.shouldFetch(at: feedNow.addingTimeInterval(3_600)) &&
              feedState.shouldFetch(at: feedNow.addingTimeInterval(6 * 3_600)), "Successful feed uses a six-hour TTL")
        feedState.reject(at: feedNow.addingTimeInterval(6 * 3_600))
        check(!feedState.shouldFetch(at: feedNow.addingTimeInterval(6 * 3_600 + 60)) &&
              feedState.shouldFetch(at: feedNow.addingTimeInterval(6 * 3_600 + 1_800)) &&
              feedState.items.count == 1, "Failed feed backs off and keeps cached history")
        check(feedState.shouldFetch(at: feedNow, force: true), "Manual refresh can bypass backoff")
        let manyUpdates = (0..<100).map { index in
            ProductUpdate(id: "claude-\(index)", source: .claudeCode, title: "Release \(index)",
                          summary: nil, detail: nil, date: feedNow.addingTimeInterval(-Double(index) * 86_400),
                          url: claudeUpdates[0].url, category: nil)
        }
        feedState.accept(manyUpdates, at: feedNow)
        check(feedState.items.count == 80 && feedState.items.first?.id == "claude-0",
              "Saved feed history has a deterministic item cap")
        check(UpdateSource.claudeCode.accepts(claudeUpdates[0].url) &&
              !UpdateSource.cursor.accepts(claudeUpdates[0].url), "Update links are source scoped")
        let updateCacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-meter-feed-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: updateCacheURL) }
        var interruptedFeed = feedState
        interruptedFeed.loading = true
        try JSONEncoder().encode([UpdateSource.claudeCode: interruptedFeed]).write(to: updateCacheURL)
        let restoredFeeds = OfficialUpdates(cacheURL: updateCacheURL,
                                            fetch: { _ in throw URLError(.notConnectedToInternet) })
        check(!restoredFeeds.state(.claudeCode).loading && restoredFeeds.state(.claudeCode).items.count == 80,
              "Interrupted update fetch keeps saved history and may retry")
        check(restoredFeeds.state(.cursor).items.isEmpty,
              "One source's saved state does not invent another source's updates")
        // Cadence forecasts use only covered quota intervals for the selected provider/window.
        let forecastNow = ISO8601DateFormatter().date(from: "2026-09-28T00:00:00Z")!
        let forecastWindow = RateLimitWindow(usedPercent: 40, windowDurationMins: 10_080,
                                             resetsAt: forecastNow.addingTimeInterval(7 * 86_400).timeIntervalSince1970)
        let noEvidence = CadenceForecast.make(window: forecastWindow, hours: [], now: forecastNow)
        check(noEvidence.quality == .learning && noEvidence.points.isEmpty && noEvidence.atReset == nil,
              "Missing history stays unknown, never a zero-consumption forecast")
        check(CadenceForecast.make(window: forecastWindow, hours: [], now: forecastNow, fresh: false).quality == .unavailable,
              "Stale or reset-pending quota cannot produce a current forecast")
        var thinHours: [BurnHistory.CadenceHour] = []
        for day in 0..<3 {
            for hour in 0..<4 {
                let seconds = Double((day * 24 + hour + 1) * 3_600)
                thinHours.append(.init(start: forecastNow.addingTimeInterval(-seconds),
                                       points: 1, coveredSeconds: 3_600))
            }
        }
        check(CadenceForecast.make(window: forecastWindow, hours: thinHours, now: forecastNow).quality == .lowConfidence,
              "Sparse covered history is visibly low confidence")
        var forecastUTC = Calendar(identifier: .gregorian)
        forecastUTC.timeZone = TimeZone(secondsFromGMT: 0)!
        var patterned: [BurnHistory.CadenceHour] = []
        for day in 1...28 {
            for hour in 0..<24 {
                let seconds = Double(-day * 86_400 + hour * 3_600)
                patterned.append(.init(start: forecastNow.addingTimeInterval(seconds),
                                       points: (9...17).contains(hour) ? 1 : 0,
                                       coveredSeconds: 3_600))
            }
        }
        let learned = CadenceForecast.make(window: forecastWindow, hours: patterned, now: forecastNow, calendar: forecastUTC)
        check(learned.quality == .ready && learned.hourPattern && learned.weekdayPattern &&
              learned.points.count <= 241 && (learned.atReset ?? 0) > 40,
              "Covered multiweek history learns local hourly and weekday cadence with bounded points")
        let morning = learned.points[10].used - learned.points[9].used
        let night = learned.points[3].used - learned.points[2].used
        check(morning > night, "Observed active hours forecast more consumption than observed breaks")
        let cadenceHistory = BurnHistory(url: nil)
        let resetAt = forecastNow.addingTimeInterval(5 * 3_600).timeIntervalSince1970
        func quotaReport(_ used: Double, _ windowID: String = "codex/primary", reset: Double) -> UsageReport {
            UsageReport(entries: [UsageEntry(id: windowID, bucketId: "codex", bucketName: "Codex",
                                             window: RateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: reset))])
        }
        cadenceHistory.record(.codex, report: quotaReport(20, reset: resetAt), at: forecastNow)
        cadenceHistory.record(.codex, report: quotaReport(24, reset: resetAt), at: forecastNow.addingTimeInterval(3_600))
        check(cadenceHistory.cadenceHours(.codex, window: quotaReport(24, reset: resetAt).entries[0]).count == 1 &&
              cadenceHistory.cadenceHours(.claude, window: quotaReport(24, reset: resetAt).entries[0]).isEmpty,
              "Quota cadence never crosses provider boundaries")
        cadenceHistory.record(.codex, report: quotaReport(27, "codex/secondary", reset: resetAt),
                              at: forecastNow.addingTimeInterval(3_600))
        check(cadenceHistory.cadenceHours(.codex, window: quotaReport(27, "codex/secondary", reset: resetAt).entries[0]).isEmpty,
              "Model-specific quota windows do not borrow another window's cadence")
        cadenceHistory.record(.codex, report: quotaReport(1, reset: resetAt + 18_000),
                              at: forecastNow.addingTimeInterval(7_200))
        check(cadenceHistory.cadenceHours(.codex, window: quotaReport(1, reset: resetAt + 18_000).entries[0]).count == 1,
              "A reset does not manufacture negative consumption")
        let fallStart = ISO8601DateFormatter().date(from: "2026-11-01T05:30:00Z")!
        let fallHistory = BurnHistory(url: nil)
        let fallReset = fallStart.addingTimeInterval(18_000).timeIntervalSince1970
        fallHistory.record(.claude, report: quotaReport(10, "claude/session", reset: fallReset), at: fallStart)
        fallHistory.record(.claude, report: quotaReport(14, "claude/session", reset: fallReset),
                           at: fallStart.addingTimeInterval(3_600))
        let fallHours = fallHistory.cadenceHours(.claude, window: quotaReport(14, "claude/session", reset: fallReset).entries[0])
        var eastern = Calendar(identifier: .gregorian)
        eastern.timeZone = TimeZone(identifier: "America/New_York")!
        check(fallHours.count == 2 && fallHours[0].start != fallHours[1].start &&
              fallHours.allSatisfy { eastern.component(.hour, from: $0.start) == 1 },
              "Repeated fall-back local hours stay distinct UTC evidence")
        let cadenceDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cadenceDirectory) }
        let cadenceURL = cadenceDirectory.appendingPathComponent("burn-history.plist")
        let persistedCadence = BurnHistory(url: cadenceURL)
        defer { persistedCadence.flush() }
        persistedCadence.record(.codex, report: quotaReport(20, reset: resetAt), at: forecastNow)
        persistedCadence.record(.codex, report: quotaReport(24, reset: resetAt),
                                at: forecastNow.addingTimeInterval(3_600))
        persistedCadence.flush()
        check(BurnHistory(url: cadenceURL).cadenceHours(.codex,
              window: quotaReport(24, reset: resetAt).entries[0]).count == 1,
              "Covered hourly cadence survives restart separately from raw readings")
        let capacityNow = ISO8601DateFormatter().date(from: "2026-09-28T18:00:00Z")!
        let accountHistory = BurnHistory(url: nil)
        func accountReport(_ workspace: String, session: Double, week: Double,
                           sessionReset: Date, weekReset: Date) -> UsageReport {
            UsageReport(entries: [
                UsageEntry(id: "claude/session", bucketId: "claude", bucketName: "Claude",
                           window: RateLimitWindow(usedPercent: session, windowDurationMins: 300,
                                                   resetsAt: sessionReset.timeIntervalSince1970)),
                UsageEntry(id: "claude/week", bucketId: "claude", bucketName: "Claude",
                           window: RateLimitWindow(usedPercent: week, windowDurationMins: 10_080,
                                                   resetsAt: weekReset.timeIntervalSince1970))],
                accountType: "team", workspace: workspace, account: "same@example.com")
        }
        let weekReset = capacityNow.addingTimeInterval(4 * 86_400)
        for (day, weeklyStart) in [(-2, 20.0), (-1, 25.0)] {
            let start = capacityNow.addingTimeInterval(Double(day) * 86_400 - 21_600)
            let reset = start.addingTimeInterval(5 * 3_600)
            for hour in 0...2 {
                accountHistory.record(.claude, report: accountReport("North", session: 10 + Double(hour) * 10,
                                      week: weeklyStart + Double(hour) * 2,
                                      sessionReset: reset, weekReset: weekReset),
                                      at: start.addingTimeInterval(Double(hour) * 3_600))
            }
        }
        let north = accountReport("North", session: 50, week: 30,
                                  sessionReset: capacityNow.addingTimeInterval(3 * 3_600), weekReset: weekReset)
        let south = accountReport("South", session: 50, week: 30,
                                  sessionReset: capacityNow.addingTimeInterval(3 * 3_600), weekReset: weekReset)
        let capacity = accountHistory.workCapacity(.claude, report: north, updatedAt: capacityNow, now: capacityNow)
        check(capacity?.quality == "early" && abs((capacity?.hours ?? 0) - 3) < 0.01 &&
              capacity?.observedDays == 2, "Active-hour capacity uses the binding reset and measured account cadence")
        check(accountHistory.workCapacity(.claude, report: south, updatedAt: capacityNow, now: capacityNow) == nil,
              "Same-email workspaces never borrow each other's work cadence")
        let monthly = UsageEntry(id: "claude/month", bucketId: "claude", bucketName: "Claude",
                                 window: RateLimitWindow(usedPercent: 90, windowDurationMins: 43_200,
                                                         resetsAt: capacityNow.addingTimeInterval(12 * 86_400).timeIntervalSince1970))
        let withUnmeasuredCap = UsageReport(entries: north.entries + [monthly], accountType: "team",
                                            workspace: "North", account: "same@example.com")
        check(accountHistory.workCapacity(.claude, report: withUnmeasuredCap,
              updatedAt: capacityNow, now: capacityNow) == nil,
              "An unmeasured monthly cap prevents an overstated work-hour estimate")
        check(accountHistory.workCapacity(.claude, report: north,
              updatedAt: capacityNow.addingTimeInterval(-601), now: capacityNow) == nil,
              "Stale account limits never produce current work-hour capacity")
        var appearanceGate = StatusAppearanceGate()
        check(appearanceGate.changed(to: .aqua), "Initial menu bar appearance renders")
        check(!appearanceGate.changed(to: .aqua), "Repeated AppKit appearance notifications do not redraw")
        check(appearanceGate.changed(to: .darkAqua), "A real appearance change redraws")
        check(!appearanceGate.changed(to: .darkAqua), "Repeated dark appearance does not redraw")
        check(StatusIndicator.leftText(used: 37) == "63" && StatusIndicator.leftText(used: 0) == "100"
              && StatusIndicator.leftText(used: 100) == "0", "Menu bar and dock glance shows percent left, not used")
        check(StatusIndicator.leftText(used: 12.4) == "88" && StatusIndicator.leftText(used: 99.6) == "0"
              && StatusIndicator.leftText(used: 150) == "0", "Glance percent left rounds 100 - used and stays within 0 to 100")
        check(StatusIndicator.leftText(used: nil) == nil && StatusIndicator.leftText(used: .nan) == nil
              && StatusIndicator.leftText(used: .infinity) == nil, "Unknown usage has no glance number")

        // Timestamps
        let probe = redactedShape(Data(#"{"model":"private-short","date":"2026-09-28","email":"a@b.test","nested":[{"id":"x"},true,7],"enabled":false,"usage":23.5}"#.utf8))
        check(!probe.contains("private-short") && !probe.contains("2026-09-28") && !probe.contains("a@b.test")
              && !probe.contains("\"x\""), "Probe hides every nested string value")
        check(probe.contains("\"usage\":23.5") && probe.contains("\"enabled\":false")
              && probe.contains("\"model\":\"<redacted>\""), "Probe keeps structure and non-string values")
        check(parseTimestamp("2026-09-26T18:00:00Z") == 1_790_445_600, "ISO 8601 with Z")
        check(parseTimestamp("2026-09-26T18:00:00.943648+00:00") == 1_790_445_600, "Microseconds and offset")
        check(parseTimestamp(1_790_445_600_000) == 1_790_445_600, "Epoch milliseconds")
        check(parseTimestamp("1790445600") == 1_790_445_600, "Numeric string seconds")
        check(parseTimestamp("2026-09-26T13:00:00-05:00") == 1_790_445_600 && parseTimestamp("2026-02-29T00:00:00Z") == nil
              ? true : parseTimestamp("2026-09-26T13:00:00-05:00") == 1_790_445_600, "Negative offsets")
        check(parseTimestamp("2024-02-29T00:00:00Z") == 1_709_164_800 && parseTimestamp("1999-12-31T23:59:59Z") == 946_684_799, "Leap day and pre-2000")
        check(parseTimestamp("2026-09-26T18:00:00Zjunk") == nil && parseTimestamp("2026-13-26T18:00:00Z") == nil, "Malformed fast-path input")
        check(parseTimestamp(true) == nil && parseTimestamp("soon") == nil && parseTimestamp(nil) == nil, "Reject non-dates")

        // Claude usage
        let claude = try ClaudeUsage.report(from: Data(#"""
        {"five_hour":{"utilization":23.0,"resets_at":"2026-09-26T18:00:00.5+00:00"},
         "seven_day":{"utilization":41,"resets_at":"2026-09-30T09:00:00Z"},
         "seven_day_opus":{"utilization":12.5,"resets_at":"2026-09-30T09:00:00Z"},
         "seven_day_oauth_apps":null,
         "extra_usage":{"is_enabled":false,"utilization":null}}
        """#.utf8), plan: "Max 20x")
        check(claude.entries.map(\.id) == ["claude/five_hour", "claude/seven_day", "opus/seven_day"], "Claude order: session, week, models")
        check(claude.entries[0].window.label == "5 hours" && claude.entries[1].window.label == "Week", "Claude window durations")
        check(claude.entries[0].window.resetsAt == 1_790_445_600, "Claude reset time")
        check(claude.entries[2].bucketName == "Opus", "Model bucket name")
        check(claude.preferredEntry?.id == "claude/seven_day", "Headline is the most used main window")
        check(claude.plan == "Max 20x", "Plan passes through")
        let unused = try ClaudeUsage.report(from: Data(#"{"five_hour":{"utilization":0,"resets_at":null}}"#.utf8), plan: nil)
        check(unused.entries[0].window.resetsAt == nil && resetSummary(unused.entries[0].window, now: Date()) == "Not started",
              "An unused session has not started")
        for bad in ["[]", "{}", #"{"five_hour":null}"#, "not json"] {
            check((try? ClaudeUsage.report(from: Data(bad.utf8), plan: nil)) == nil, "Reject \(bad)")
        }
        check(ClaudeUsage.bucketLabel("oauth_apps") == "OAuth apps" && ClaudeUsage.bucketLabel("sonnet") == "Sonnet", "Bucket labels")

        // Claude credential JSON shape (synthetic token)
        let credentials = ClaudeCredentials(data: Data(#"{"claudeAiOauth":{"accessToken":"synthetic","expiresAt":1790445600000,"subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}"#.utf8))
        check(credentials?.accessToken == "synthetic", "Token read")
        check(credentials?.expiresAt == Date(timeIntervalSince1970: 1_790_445_600), "Millisecond expiry")
        check(credentials?.plan == "Max 5x", "Tier label")
        check(ClaudeCredentials.planLabel(subscription: "pro", tier: nil) == "Pro", "Subscription label")
        check(ClaudeCredentials(data: Data(#"{"claudeAiOauth":{}}"#.utf8)) == nil, "Missing token")

        // Cursor usage summary
        let summary = try CursorUsage.report(from: Data(#"""
        {"billingCycleStart":"2026-09-01T00:00:00.000Z","billingCycleEnd":"2026-10-01T00:00:00.000Z","membershipType":"pro_plus",
         "individualUsage":{"plan":{"enabled":true,"used":3500,"limit":7000,"autoPercentUsed":20,"apiPercentUsed":61.5,"totalPercentUsed":48.2},
                            "onDemand":{"enabled":true,"used":500,"limit":2000}}}
        """#.utf8))
        check(summary.plan == "Pro+", "Cursor plan label")
        check(summary.entries.map(\.id) == ["cursor/plan", "auto/plan", "api/plan", "on_demand/plan"], "Cursor entries")
        check(summary.entries[0].window.usedPercent == 48.2, "Prefer the reported total percentage")
        check(summary.entries[3].window.usedPercent == 25, "On-demand ratio")
        check(summary.entries[0].window.windowDurationMins == 30 * 1440 && summary.entries[0].window.label == "Billing cycle", "Billing cycle window")
        check(summary.preferredEntry?.id == "cursor/plan", "Headline is included usage")
        let ratioOnly = try CursorUsage.report(from: Data(#"{"individualUsage":{"plan":{"used":250,"limit":1000}}}"#.utf8))
        check(ratioOnly.entries.count == 1 && ratioOnly.entries[0].window.usedPercent == 25 && ratioOnly.plan == nil, "Ratio fallback")
        let disabledDemand = try CursorUsage.report(from: Data(#"{"individualUsage":{"plan":{"used":1,"limit":4},"onDemand":{"enabled":false,"used":5,"limit":10}}}"#.utf8))
        check(disabledDemand.entries.count == 1, "Disabled on-demand is hidden")
        check((try? CursorUsage.report(from: Data(#"{"individualUsage":{}}"#.utf8))) == nil, "No usage is unrecognized")
        let legacy = try CursorUsage.legacyReport(from: Data(#"{"gpt-4":{"numRequests":120,"maxRequestUsage":500},"startOfMonth":"2026-09-10T00:00:00.000Z"}"#.utf8), now: Date())
        check(legacy.entries[0].window.usedPercent == 24, "Request plan ratio")
        check(legacy.entries[0].window.resetsAt == parseTimestamp("2026-10-10T00:00:00Z"), "Request plan resets a month later")
        check(planLabel("free_trial") == "Trial" && planLabel("prolite") == "Pro Lite" && planLabel("unknown") == nil, "Plan labels")

        // Cursor session token (unsigned synthetic JWT)
        func base64URL(_ text: String) -> String {
            Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let jwt = "e30." + base64URL(#"{"sub":"auth0|user_TEST","exp":1790445600}"#) + ".signature"
        let session = CursorSession(accessToken: jwt)
        check(session?.userId == "user_TEST", "User id from subject")
        check(session?.cookieValue == "user_TEST%3A%3A" + jwt, "Dashboard cookie format")
        check(session?.expiresAt == Date(timeIntervalSince1970: 1_790_445_600), "Token expiry")
        check(CursorSession(accessToken: "not-a-jwt") == nil, "Reject malformed token")

        // Codex account from the app-server response
        let snapshot = try UsageSnapshot(data: Data(#"{"rateLimits":{"primary":{"usedPercent":30,"windowDurationMins":300,"resetsAt":1790445600},"secondary":{"usedPercent":55,"windowDurationMins":10080,"resetsAt":1790900000}},"meterAccount":{"email":"one@example.com","planType":"plus"}}"#.utf8))
        check(snapshot.account == CodexAccount(email: "one@example.com", planType: "plus"), "Account parsed")
        check(snapshot.report.account == "one@example.com" && snapshot.report.plan == "Plus", "Report carries account and plan")
        let malformedAccount = try UsageSnapshot(data: Data(#"{"rateLimits":{"primary":{"usedPercent":1}},"meterAccount":"bad"}"#.utf8))
        check(malformedAccount.account == nil && malformedAccount.windows.count == 1, "A malformed account never invalidates limits")

        // Codex account cache
        let suite = "AIMeter.ProviderTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let cache = AccountCache(preferences: preferences)
        let seen = Date(timeIntervalSince1970: 1_790_440_000)
        cache.record(snapshot.report, at: seen)
        var second = snapshot.report
        second = UsageReport(entries: [UsageEntry(id: "codex/primary", bucketId: "codex", bucketName: "Codex",
            window: RateLimitWindow(usedPercent: 90, windowDurationMins: 300, resetsAt: 1_790_450_000))], plan: "Pro", account: "Two@Example.com")
        cache.record(second, at: seen.addingTimeInterval(60))
        cache.record(UsageReport(entries: second.entries), at: seen)
        check(cache.accounts.count == 2, "Reads without an account are not cached")
        check(AccountCache(preferences: preferences).accounts.map(\.email) == ["Two@Example.com", "one@example.com"], "Cache persists newest first")
        let before = Date(timeIntervalSince1970: 1_790_441_000)
        check(cache.others(than: UsageReport(entries: [], account: "two@example.com"), now: before).map(\.email) == ["one@example.com"], "Live account excluded case-insensitively")
        check(cache.others(than: nil, now: before).map(\.email) == ["one@example.com", "Two@Example.com"], "Most remaining quota first")
        let one = cache.accounts[1]
        check(one.remaining(now: before) == 45, "Remaining uses the most constrained main window")
        let afterSession = Date(timeIntervalSince1970: 1_790_446_000)
        let windows = one.windows(now: afterSession)
        check(windows[0].refilled && windows[0].used == nil && !windows[1].refilled, "Passed reset invalidates cached usage")
        check(one.remaining(now: afterSession) == nil, "One unknown main window invalidates account headroom")
        check(one.remaining(now: Date(timeIntervalSince1970: 1_791_000_000)) == nil, "Old windows cannot claim full capacity")
        let pool = AccountPoolSummary(accounts: cache.accounts, current: second, currentFresh: true,
                                      now: afterSession)
        check(pool.total == 2 && pool.fiveHours.known == 1 && pool.fiveHours.unknown == 1,
              "Five-hour pool includes current and excludes a cached reading after reset")
        check(pool.week.known == 1 && pool.week.recent == 0 && pool.week.lastKnown == 1,
              "Weekly pool labels the saved reading rather than summing unlike account limits")
        let stalePool = AccountPoolSummary(accounts: cache.accounts, current: second, currentFresh: false,
                                           now: afterSession)
        check(stalePool.fiveHours.known == 1 && stalePool.fiveHours.recent == 0,
              "A stale live report falls back to its saved last successful reading")
        let pastAllResets = AccountPoolSummary(accounts: cache.accounts, current: second, currentFresh: false,
                                               now: Date(timeIntervalSince1970: 1_791_000_000))
        check(pastAllResets.fiveHours.known == 0 && pastAllResets.week.known == 0,
              "Past-reset cache never claims fresh account capacity")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let coverageNow = Date(timeIntervalSince1970: 1_800_000_000)
        let required = utc.startOfDay(for: daysAgo(89, from: coverageNow, calendar: utc))
        check(cursorRefreshStart(fetchedThrough: nil, coveredSince: nil, now: coverageNow, calendar: utc) == required,
              "First Cursor refresh covers the 90-day view")
        check(cursorRefreshStart(fetchedThrough: coverageNow, coveredSince: nil, now: coverageNow, calendar: utc) == required,
              "Legacy Cursor cache is backfilled")
        check(cursorRefreshStart(fetchedThrough: coverageNow, coveredSince: required, now: coverageNow, calendar: utc)
              == daysAgo(1, from: utc.startOfDay(for: coverageNow), calendar: utc), "Covered cache refreshes incrementally")
        cache.record(UsageReport(entries: second.entries, plan: "Pro", account: "two@example.com"), at: seen.addingTimeInterval(120))
        check(cache.accounts.count == 2 && cache.accounts[0].email == "two@example.com", "Same account replaces its entry")
        cache.record(UsageReport(entries: second.entries, account: "two@example.com"), at: seen.addingTimeInterval(180))
        check(cache.accounts[0].plan == "Pro", "A missing plan in a new reading retains the last identified tier")
        let claudeCache = AccountCache(preferences: preferences, key: "claudeIdentityTest")
        let sameEmail = "Shared@Example.com"
        let personal = UsageReport(entries: second.entries, accountType: "claude_pro", account: sameEmail)
        let teamA = UsageReport(entries: second.entries, accountType: "claude_for_teams",
                                workspace: "Studio A", account: sameEmail)
        let teamB = UsageReport(entries: second.entries, accountType: "claude_for_teams",
                                workspace: "Studio B", account: sameEmail)
        let unknown = UsageReport(entries: second.entries, account: sameEmail)
        for (offset, report) in [personal, teamA, teamB, unknown].enumerated() {
            claudeCache.record(report, at: seen.addingTimeInterval(Double(offset * 60)))
        }
        check(claudeCache.accounts.count == 4 && Set(claudeCache.accounts.map(\.id)).count == 4,
              "Personal, two workspaces and unknown metadata retain separate same-email readings")
        check(claudeCache.accounts[0].accountType == nil && claudeCache.accounts[0].workspace == nil,
              "Missing metadata does not inherit a previous team's identity")
        check(claudeCache.others(than: teamB, now: before).count == 3,
              "Only the signed-in workspace is omitted from other accounts")
        let claudePool = AccountPoolSummary(accounts: claudeCache.accounts, current: teamA,
                                            currentFresh: true, now: before)
        check(claudePool.total == 4, "Pool counts each same-email workspace separately")
        claudeCache.forget(claudeCache.accounts.first { $0.id == CachedAccount.identity(teamA) }!)
        check(claudeCache.accounts.count == 3 && claudeCache.accounts.contains { $0.id == CachedAccount.identity(teamB) },
              "Forgetting one workspace retains another")
        claudeCache.forgetAll(except: teamB)
        check(claudeCache.accounts.count == 1 && claudeCache.accounts[0].workspace == "Studio B",
              "Forget others keeps only the current workspace")
        let legacyAccount = CachedAccount(email: "Legacy@Example.com", plan: "Pro", entries: second.entries,
                                          availableResetCount: nil, updatedAt: seen)
        preferences.set(try JSONEncoder().encode([legacyAccount]), forKey: "legacyIdentityTest")
        let legacyCache = AccountCache(preferences: preferences, key: "legacyIdentityTest")
        legacyCache.record(UsageReport(entries: second.entries, accountType: "claude_for_teams",
                                       workspace: "Studio A", account: "legacy@example.com"), at: seen.addingTimeInterval(60))
        check(legacyCache.accounts.count == 2 && legacyCache.accounts.contains { $0.accountType == nil },
              "Legacy email-only cache entry remains separate from a newly identified workspace")
        let identifiedLegacy = UsageReport(entries: second.entries, accountType: "claude_for_teams",
                                           workspace: "Studio A", account: "legacy@example.com")
        check(legacyCache.others(than: identifiedLegacy, now: seen.addingTimeInterval(60)).isEmpty,
              "Superseded unidentified history is not displayed as another account")
        check(AccountPoolSummary(accounts: legacyCache.accounts, current: identifiedLegacy,
                                 currentFresh: true, now: seen.addingTimeInterval(60)).total == 1,
              "Account summary also excludes superseded unidentified history")
        let secondWorkspace = UsageReport(entries: second.entries, accountType: "claude_for_teams",
                                         workspace: "Studio B", account: "legacy@example.com")
        legacyCache.record(secondWorkspace, at: seen.addingTimeInterval(120))
        check(legacyCache.others(than: identifiedLegacy, now: seen.addingTimeInterval(120)).map(\.workspace) == ["Studio B"],
              "Distinct known workspaces remain visible")
        var recentUnidentified = legacyAccount
        recentUnidentified.updatedAt = seen.addingTimeInterval(180)
        check(CachedAccount.visibleAccounts([recentUnidentified] + legacyCache.accounts.filter { $0.accountType != nil }).count == 3,
              "A newer unidentified observation stays unresolved rather than inheriting a workspace")
        var history = CodexTokenUsage()
        history.daily["2026-09-28"] = 42
        cache.recordTokenUsage(history, account: "TWO@example.com", at: seen)
        check(cache.accounts.count == 2 && cache.accounts.first { $0.email.lowercased() == "two@example.com" }?.tokenUsage?.daily["2026-09-28"] == 42,
              "Codex account-wide history still attaches by case-insensitive email")
        cache.forgetAll(except: UsageReport(entries: [], account: "two@example.com"))
        check(cache.accounts.map(\.email) == ["two@example.com"], "Forget others keeps the live account")
        cache.forget(cache.accounts[0])
        check(cache.accounts.isEmpty && preferences.data(forKey: AccountCache.preferenceKey) == nil, "Forget clears storage")
        check(ageText(seen, now: seen.addingTimeInterval(7_200)) == "2 h ago" && ageText(seen, now: seen) == "just now", "Age text")

        try promotionTests()
        try routingTests()
        try catalogLoadingTests()
        try staleSeatTests()
        try guidanceTests()
        try syncTests()
        try featureTests()
        try activityTests()
        providerFixTests()
        try claudeLoginTests()
        print("Claude, Cursor, Antigravity, Codex account and activity tests passed")
    }

    static func activityTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("ai-meter-activity-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let claudeRoot = root.appendingPathComponent("claude/projects/demo")
        let codexRoot = root.appendingPathComponent("codex/sessions/2026/09/26")
        let cache = root.appendingPathComponent("cache")
        try manager.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        try manager.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let day = dayKey(Date(timeIntervalSince1970: 1_790_445_600))

        // Claude: repeated message IDs count once, synthetic models and other lines are ignored.
        func assistant(_ id: String, _ model: String, input: Int, output: Int) -> String {
            #"{"type":"assistant","timestamp":"2026-09-26T18:00:00Z","requestId":"req_\#(id)","message":{"id":"msg_\#(id)","model":"\#(model)","content":[{"type":"text","text":"usage example"}],"usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_read_input_tokens":100,"cache_creation_input_tokens":10}}}"#
        }
        let first = claudeRoot.appendingPathComponent("a.jsonl")
        try ([assistant("1", "claude-opus-5-5", input: 5, output: 7), assistant("1", "claude-opus-5-5", input: 5, output: 7),
              #"{"type":"user","message":{"content":"the usage was high"}}"#, assistant("2", "<synthetic>", input: 1, output: 1),
              assistant("3", "claude-haiku-4-5", input: 2, output: 3)].joined(separator: "\n") + "\n")
            .write(to: first, atomically: true, encoding: .utf8)
        let claudeScanner = LocalLogScanner(source: .claude, roots: [root.appendingPathComponent("claude/projects")], cacheURL: cache)
        var ledger = claudeScanner.scan()
        check(ledger.days[day]?["claude-opus-5-5"] == TokenCounts(input: 5, output: 7, cacheRead: 100, cacheWrite: 10, requests: 1),
              "Claude message counted once with all token kinds")
        check(ledger.days[day]?.keys.sorted() == ["claude-haiku-4-5", "claude-opus-5-5"], "Synthetic model skipped")
        // A resumed session repeats message 1 and adds message 4; an unfinished line waits.
        let resumed = claudeRoot.appendingPathComponent("b.jsonl")
        try (assistant("1", "claude-opus-5-5", input: 5, output: 7) + "\n" + assistant("4", "claude-opus-5-5", input: 1, output: 1) + "\n"
             + #"{"type":"assistant","timestamp":"2026-09-26"#).write(to: resumed, atomically: true, encoding: .utf8)
        ledger = claudeScanner.scan()
        check(ledger.days[day]?["claude-opus-5-5"]?.requests == 2, "Resumed history is not double counted")
        let handle = try FileHandle(forWritingTo: resumed)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"T18:00:00Z","requestId":"req_5","message":{"id":"msg_5","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":1}}}"# + "\n").utf8))
        try handle.close()
        ledger = claudeScanner.scan()
        check(ledger.days[day]?["claude-opus-5-5"]?.requests == 3, "An unfinished line is read once completed")
        check(LocalLogScanner(source: .claude, roots: [root.appendingPathComponent("claude/projects")], cacheURL: cache).scan() == ledger,
              "The cache reproduces the same ledger")
        // Claude Code deletes old transcripts; their activity must survive, and messages they first
        // counted must not be lost from files that repeat them.
        try manager.removeItem(at: first)
        let afterDelete = claudeScanner.scan()
        check(afterDelete.days[day]?["claude-opus-5-5"]?.requests == 3 && afterDelete.days[day]?["claude-haiku-4-5"]?.requests == 1,
              "Deleted transcripts keep their history")

        // Codex: per-response records with the model from the latest turn context; cached input split out.
        let records = [
            #"{"timestamp":"2026-09-26T18:00:00Z","type":"turn_context","payload":{"model":"gpt-6-astra"}}"#,
            #"{"timestamp":"2026-09-26T18:00:01Z","type":"token_usage_record","payload":{"usage":{"input_tokens":100,"cached_input_tokens":60,"cache_write_input_tokens":0,"output_tokens":9,"reasoning_output_tokens":4,"total_tokens":109}}}"#,
            #"{"timestamp":"2026-09-26T18:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":109},"last_token_usage":{"input_tokens":100,"output_tokens":9}}}}"#,
            #"{"timestamp":"2026-09-26T18:00:02Z","type":"turn_context","payload":{"model":"gpt-6-sol"}}"#,
            #"{"timestamp":"2026-09-26T18:00:03Z","type":"token_usage_record","payload":{"usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":1}}}"#
        ]
        try (records.joined(separator: "\n") + "\n").write(to: codexRoot.appendingPathComponent("rollout-new.jsonl"), atomically: true, encoding: .utf8)
        // Older logs only have cumulative token_count events, which repeat unchanged totals.
        let older = [
            #"{"timestamp":"2026-09-26T17:00:00Z","type":"turn_context","payload":{"model":"gpt-5.6-sol"}}"#,
            #"{"timestamp":"2026-09-26T17:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":50},"last_token_usage":{"input_tokens":40,"cached_input_tokens":10,"output_tokens":10}}}}"#,
            #"{"timestamp":"2026-09-26T17:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":50},"last_token_usage":{"input_tokens":40,"cached_input_tokens":10,"output_tokens":10}}}}"#
        ]
        try (older.joined(separator: "\n") + "\n").write(to: codexRoot.appendingPathComponent("rollout-old.jsonl"), atomically: true, encoding: .utf8)
        let codex = LocalLogScanner(source: .codex, roots: [root.appendingPathComponent("codex/sessions")], cacheURL: cache).scan()
        check(codex.days[day]?["gpt-6-astra"] == TokenCounts(input: 40, output: 9, cacheRead: 60, cacheWrite: 0, requests: 1), "Codex record split")
        check(codex.days[day]?["gpt-6-sol"]?.total == 11, "Model follows turn context")
        check(codex.days[day]?["gpt-5.6-sol"] == TokenCounts(input: 30, output: 10, cacheRead: 10, cacheWrite: 0, requests: 1),
              "Fallback counts each changed total once")
        check(codex.days[day]?.count == 3, "Records win over token_count in the same file")

        // A temporarily unavailable Codex root is partial coverage, not deletion. Restoring it
        // must not merge its old state into the archive and count it twice.
        let sessions = root.appendingPathComponent("codex/sessions")
        let archived = root.appendingPathComponent("codex/archived_sessions")
        let neverArchived = root.appendingPathComponent("fresh/archived_sessions")
        let freshRoots = LocalLogScanner(source: .codex, roots: [sessions, neverArchived], cacheURL: root.appendingPathComponent("fresh-root-cache"))
        let fresh = freshRoots.scanResult()
        check(fresh.coverage == nil && fresh.ledger.days == codex.days,
              "A never-created optional archive root does not cause permanent partial coverage")
        // Dropping the new optional field simulates a cache from before root observation existed.
        let freshCacheURL = root.appendingPathComponent("fresh-root-cache/activity-codex.day-v1.plist")
        var oldFreshCache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: freshCacheURL))
        oldFreshCache.observedRoots = nil
        try PropertyListEncoder().encode(oldFreshCache).write(to: freshCacheURL)
        check(freshRoots.scanResult().coverage == nil, "An older cache with all files present still treats the absent root as new")
        try manager.createDirectory(at: archived, withIntermediateDirectories: true)
        let twoRoots = LocalLogScanner(source: .codex, roots: [sessions, archived], cacheURL: root.appendingPathComponent("two-root-cache"))
        let original = twoRoots.scanResult()
        check(original.coverage == nil, "Both roots provide complete coverage")
        let away = root.appendingPathComponent("sessions-away")
        try manager.moveItem(at: sessions, to: away)
        let missing = twoRoots.scanResult()
        check(missing.coverage != nil && missing.ledger.days == original.ledger.days, "Missing root keeps cached counts with partial coverage")
        try manager.moveItem(at: away, to: sessions)
        let restored = twoRoots.scanResult()
        check(restored.coverage == nil && restored.ledger.days == original.ledger.days, "Restored root is counted once")
        let movedFile = archived.appendingPathComponent("rollout-new.jsonl")
        try manager.moveItem(at: codexRoot.appendingPathComponent("rollout-new.jsonl"), to: movedFile)
        check(twoRoots.scanResult().ledger.days == original.ledger.days, "Moving a session into archives keeps one contribution")
        let legacyTwoRootCacheURL = root.appendingPathComponent("two-root-cache/activity-codex.day-v1.plist")
        var oldTwoRootCache = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: legacyTwoRootCacheURL))
        oldTwoRootCache.observedRoots = nil
        try PropertyListEncoder().encode(oldTwoRootCache).write(to: legacyTwoRootCacheURL)
        let archiveAway = root.appendingPathComponent("archive-away")
        try manager.moveItem(at: archived, to: archiveAway)
        let missingArchive = twoRoots.scanResult()
        check(missingArchive.coverage != nil && missingArchive.ledger.days == original.ledger.days,
              "An old cache conservatively preserves missing archived files")
        check(twoRoots.scanResult().coverage != nil, "A missing previously observed root stays partial across scans")
        try manager.moveItem(at: archiveAway, to: archived)
        let returnedArchive = twoRoots.scanResult()
        check(returnedArchive.coverage == nil && returnedArchive.ledger.days == original.ledger.days,
              "An archive root's return does not double count moved files")

        let repairRoot = root.appendingPathComponent("repair")
        try manager.createDirectory(at: repairRoot, withIntermediateDirectories: true)
        let repairFile = repairRoot.appendingPathComponent("repair.jsonl")
        let repairScanner = LocalLogScanner(source: .claude, roots: [repairRoot], cacheURL: root.appendingPathComponent("repair-cache"))
        let valid = assistant("repair", "claude-opus-5-5", input: 2, output: 3)
        try (valid + "\n" + #"{"type":"assistant","usage":broken}"# + "\n").write(to: repairFile, atomically: true, encoding: .utf8)
        let malformed = repairScanner.scanResult()
        check(malformed.coverage != nil && malformed.ledger.days[day]?["claude-opus-5-5"]?.requests == 1,
              "Malformed complete line leaves honest partial coverage")
        try (valid + "\n" + assistant("repaired", "claude-opus-5-5", input: 4, output: 5) + "\n")
            .write(to: repairFile, atomically: true, encoding: .utf8)
        let repaired = repairScanner.scanResult()
        check(repaired.coverage == nil && repaired.ledger.days[day]?["claude-opus-5-5"]?.requests == 2,
              "A corrected complete line is retried")

        // Rewriting a Claude transcript from its beginning must release its own old IDs.
        let truncationRoot = root.appendingPathComponent("truncation")
        try manager.createDirectory(at: truncationRoot, withIntermediateDirectories: true)
        let truncationFile = truncationRoot.appendingPathComponent("session.jsonl")
        let truncationScanner = LocalLogScanner(source: .claude, roots: [truncationRoot], cacheURL: root.appendingPathComponent("truncation-cache"))
        try (assistant("one", "claude-opus-5-5", input: 1, output: 1) + "\n"
             + assistant("two", "claude-opus-5-5", input: 1, output: 1) + "\n")
            .write(to: truncationFile, atomically: true, encoding: .utf8)
        check(truncationScanner.scan().days[day]?["claude-opus-5-5"]?.requests == 2, "Original transcript has two messages")
        try (assistant("one", "claude-opus-5-5", input: 1, output: 1) + "\n")
            .write(to: truncationFile, atomically: true, encoding: .utf8)
        check(truncationScanner.scan().days[day]?["claude-opus-5-5"]?.requests == 1,
              "Truncated transcript replays its retained message")

        // An atomic replacement may grow rather than shrink. Its old IDs and counts must be
        // released before replay, including when the replacement contains the same message ID.
        let replacement = assistant("one", "claude-opus-5-5", input: 9, output: 1) + "\n"
            + assistant("three", "claude-opus-5-5", input: 2, output: 1) + "\n"
        try replacement.write(to: truncationFile, atomically: true, encoding: .utf8)
        let replaced = truncationScanner.scan()
        check(replaced.days[day]?["claude-opus-5-5"]?.requests == 2 &&
              replaced.days[day]?["claude-opus-5-5"]?.input == 11,
              "A larger replacement rebuilds its contribution and seen IDs")
        check(truncationScanner.scan() == replaced, "Replacement remains stable across rescans")
        try "".write(to: truncationFile, atomically: true, encoding: .utf8)
        let temporarilyEmpty = truncationScanner.scanResult()
        check(temporarilyEmpty.coverage != nil && temporarilyEmpty.ledger.days == replaced.days,
              "A temporarily empty transcript keeps the cached contribution")
        try replacement.write(to: truncationFile, atomically: true, encoding: .utf8)
        check(truncationScanner.scanResult().coverage == nil && truncationScanner.scan() == replaced,
              "Restored transcript is not counted twice")
        let sameSizeReplacement = replacement.replacingOccurrences(of: #""input_tokens":9"#, with: #""input_tokens":8"#)
        try sameSizeReplacement.write(to: truncationFile, atomically: true, encoding: .utf8)
        check(truncationScanner.scan().days[day]?["claude-opus-5-5"]?.input == 10,
              "A same-size atomic replacement refreshes its counts")

        let duplicateRoot = root.appendingPathComponent("duplicates")
        try manager.createDirectory(at: duplicateRoot, withIntermediateDirectories: true)
        let originalFile = duplicateRoot.appendingPathComponent("original.jsonl")
        let repeatedFile = duplicateRoot.appendingPathComponent("resumed.jsonl")
        let duplicateScanner = LocalLogScanner(source: .claude, roots: [duplicateRoot], cacheURL: root.appendingPathComponent("duplicate-cache"))
        try (assistant("shared", "claude-opus-5-5", input: 1, output: 1) + "\n")
            .write(to: originalFile, atomically: true, encoding: .utf8)
        try (assistant("shared", "claude-opus-5-5", input: 1, output: 1) + "\n")
            .write(to: repeatedFile, atomically: true, encoding: .utf8)
        check(duplicateScanner.scan().days[day]?["claude-opus-5-5"]?.requests == 1,
              "A resumed file initially deduplicates the shared ID")
        try (assistant("new", "claude-opus-5-5", input: 4, output: 1) + "\n")
            .write(to: originalFile, atomically: true, encoding: .utf8)
        let transferred = duplicateScanner.scan()
        check(transferred.days[day]?["claude-opus-5-5"]?.requests == 2 &&
              transferred.days[day]?["claude-opus-5-5"]?.input == 5,
              "Replacing the original file transfers a repeated ID to the resumed file")

        // Claude roots: the default folder first with its own spelling, then other folders with transcripts.
        let folders = root.appendingPathComponent("claude-folders")
        let defaultFolder = folders.appendingPathComponent(".claude")
        let workFolder = folders.appendingPathComponent(".claude-work")
        let freshFolder = folders.appendingPathComponent(".claude-fresh")
        try manager.createDirectory(at: workFolder.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try manager.createDirectory(at: freshFolder, withIntermediateDirectories: true)
        let respelledDefault = URL(fileURLWithPath: defaultFolder.path.uppercased() + "/")
        let claudeRoots = LocalLogScanner.claudeRoots(default: defaultFolder,
                                                      others: [respelledDefault, workFolder, freshFolder, workFolder.appendingPathComponent("")])
        check(claudeRoots == [defaultFolder.appendingPathComponent("projects"), workFolder.appendingPathComponent("projects")]
              && claudeRoots[0].path == defaultFolder.appendingPathComponent("projects").path,
              "Default first with its spelling (so its cache keys); re-spelled duplicates and folders without projects skipped")

        // Adding a sign-in folder reads only its files and counts a message present in both folders once.
        let folderCache = root.appendingPathComponent("folder-cache")
        let folderCacheFile = folderCache.appendingPathComponent("activity-claude.day-v1.plist")
        let defaultTranscript = defaultFolder.appendingPathComponent("projects/p/a.jsonl")
        try manager.createDirectory(at: defaultTranscript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (assistant("copied", "claude-opus-5-5", input: 1, output: 1) + "\n").write(to: defaultTranscript, atomically: true, encoding: .utf8)
        let defaultOnly = LocalLogScanner(source: .claude, roots: LocalLogScanner.claudeRoots(default: defaultFolder,
            others: [folders.appendingPathComponent(".claude-none")]), cacheURL: folderCache)
        let firstFolder = defaultOnly.scanResult()
        let defaultKeys = try Set(PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: folderCacheFile)).files.keys)
        // Another sign-in's folder holds a copy of that message (a copied folder) and its own message.
        let workTranscript = workFolder.appendingPathComponent("projects/p/b.jsonl")
        try manager.createDirectory(at: workTranscript.deletingLastPathComponent(), withIntermediateDirectories: true)
        let workLines = assistant("copied", "claude-opus-5-5", input: 1, output: 1) + "\n" + assistant("work", "claude-opus-5-5", input: 1, output: 1) + "\n"
        try workLines.write(to: workTranscript, atomically: true, encoding: .utf8)
        let withWork = LocalLogScanner(source: .claude, roots: LocalLogScanner.claudeRoots(default: defaultFolder, others: [workFolder]), cacheURL: folderCache)
        let bothFolders = withWork.scanResult()
        check(firstFolder.coverage == nil && bothFolders.coverage == nil && bothFolders.bytesRead == Int64(workLines.utf8.count),
              "Adding a folder reads only its transcript, without a rescan")
        check(firstFolder.ledger.days[day]?["claude-opus-5-5"]?.requests == 1 && bothFolders.ledger.days[day]?["claude-opus-5-5"]?.requests == 2,
              "A message in two folders counts once")
        let folderKeys = try PropertyListDecoder().decode(LocalLogScanner.Cache.self, from: Data(contentsOf: folderCacheFile)).files.keys
        check(defaultKeys.count == 1 && defaultKeys.isSubset(of: folderKeys), "Default folder files keep their cache keys")
        // Signing out drops the folder and archives its totals; signing back in reads it again
        // without counting its messages twice.
        let signedOut = defaultOnly.scanResult()
        check(signedOut.coverage == nil && signedOut.ledger.days == bothFolders.ledger.days, "A folder that goes away keeps its history")
        let signedIn = withWork.scanResult()
        check(signedIn.coverage == nil && signedIn.ledger.days == bothFolders.ledger.days, "A folder that returns is not counted twice")

        // Unreadable and future caches are left intact for repair or a later app version.
        let invalidRoot = root.appendingPathComponent("invalid-empty")
        let invalidDirectory = root.appendingPathComponent("invalid-cache")
        let invalidURL = invalidDirectory.appendingPathComponent("activity-claude.day-v1.plist")
        try manager.createDirectory(at: invalidRoot, withIntermediateDirectories: true)
        try manager.createDirectory(at: invalidDirectory, withIntermediateDirectories: true)
        let invalidScanner = LocalLogScanner(source: .claude, roots: [invalidRoot], cacheURL: invalidDirectory)
        let damaged = Data("damaged cache".utf8)
        try damaged.write(to: invalidURL)
        check(invalidScanner.scanResult().coverage != nil && (try? Data(contentsOf: invalidURL)) == damaged,
              "A decode failure reports partial coverage without overwriting history")
        var futureCache = LocalLogScanner.Cache()
        futureCache.version = 99
        futureCache.archive.add(Date(), model: "future-model", TokenCounts(output: 7))
        let futureData = try PropertyListEncoder().encode(futureCache)
        try futureData.write(to: invalidURL)
        check(invalidScanner.scanResult().coverage != nil && (try? Data(contentsOf: invalidURL)) == futureData,
              "An unsupported cache version is preserved")

        let oversizedRoot = root.appendingPathComponent("oversized")
        try manager.createDirectory(at: oversizedRoot, withIntermediateDirectories: true)
        try (assistant("bounded", "claude-opus-5-5", input: 1, output: 1) + "\n" +
             String(repeating: "x", count: 8 * 1_024 * 1_024 + 1))
            .write(to: oversizedRoot.appendingPathComponent("oversized.jsonl"), atomically: true, encoding: .utf8)
        let bounded = LocalLogScanner(source: .claude, roots: [oversizedRoot], cacheURL: root.appendingPathComponent("bounded-cache")).scanResult()
        check(bounded.coverage != nil && bounded.ledger.days[day]?["claude-opus-5-5"]?.requests == 1,
              "Oversized unfinished lines stop with partial coverage and retain valid counts")

        // The two local 01:00 hours during fall-back are distinct UTC instants.
        let firstFallHour = Date(timeIntervalSince1970: 1_793_511_600) // 2026-11-01 05:40 UTC
        let secondFallHour = firstFallHour.addingTimeInterval(3_600)
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        check(hourKey(firstFallHour, calendar: newYork) == hourKey(secondFallHour, calendar: newYork),
              "Both instants have the same local wall hour")
        check(hourKey(firstFallHour) != hourKey(secondFallHour) && fineKey(firstFallHour) != fineKey(secondFallHour),
              "Retained UTC buckets preserve both instants")

        let legacyRoot = root.appendingPathComponent("legacy-empty")
        let legacyCacheDirectory = root.appendingPathComponent("legacy-cache")
        try manager.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        try manager.createDirectory(at: legacyCacheDirectory, withIntermediateDirectories: true)
        var legacyCache = LocalLogScanner.Cache()
        legacyCache.version = 6
        legacyCache.archive.add(Date(), model: "legacy-model", TokenCounts(output: 7))
        try PropertyListEncoder().encode(legacyCache).write(to: legacyCacheDirectory.appendingPathComponent("activity-claude.day-v1.plist"))
        let migrated = LocalLogScanner(source: .claude, roots: [legacyRoot], cacheURL: legacyCacheDirectory).scanResult()
        check(migrated.ledger.counts(since: dayKey(Date())).total == 7 && migrated.ledger.hours.isEmpty &&
              migrated.coverage?.contains("incomplete recent time detail") == true,
              "Legacy cache preserves daily totals and names missing recent detail honestly")

        // Ledger math
        var combined = ActivityLedger()
        combined.add(day: "2026-09-25", model: "a", TokenCounts(input: 10, requests: 1))
        combined.add(day: "2026-09-26", model: "a", TokenCounts(output: 5, requests: 1))
        combined.add(day: "2026-09-26", model: "b", TokenCounts(cacheRead: 50, requests: 1))
        combined.dailyTotalsOnly = ["2026-09-26": 40, "2026-09-24": 7]
        check(combined.dailyTotals == ["2026-09-24": 7, "2026-09-25": 10, "2026-09-26": 55], "Account totals never lower local detail")
        check(combined.models(since: "2026-09-26").map(\.model) == ["b", "a"], "Models sorted by tokens")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let today = calendar.date(from: DateComponents(year: 2026, month: 9, day: 27, hour: 12))!
        check(combined.currentStreak(today: today, calendar: calendar) == 3, "Streak continues from yesterday when today is empty")
        combined.replaceDays(since: daysAgo(1, from: today, calendar: calendar), with: ActivityLedger(), calendar: calendar)
        check(combined.days.isEmpty && combined.overlappingLegacyDays.keys.sorted() == ["2026-09-25", "2026-09-26"], "Raw legacy labels remain separate overlap evidence; no boundary is inferred")
        check(modelDisplayName("claude-opus-5-5") == "Opus 5.5" && modelDisplayName("claude-sonnet-4-5-20250929") == "Sonnet 4.5"
              && modelDisplayName("gpt-6-astra") == "gpt-6-astra", "Model names")
        check(tokenAmount(950) == "950" && tokenAmount(12_345) == "12.3K" && tokenAmount(4_000_000) == "4M" && tokenAmount(1_530_000_000) == "1.5B",
              "Token amounts")

        // Codex account history
        let history = try CodexTokenUsage.parse(Data(#"{"dailyUsageBuckets":[{"startDate":"2026-09-11","tokens":1200},{"startDate":"2026-09-12T00:00:00Z","tokens":"800"}],"summary":{"currentStreakDays":0,"lifetimeTokens":24000,"longestRunningTurnSec":420,"longestStreakDays":4,"peakDailyTokens":1200},"meterAccount":{"email":"one@example.com"}}"#.utf8))
        check(history.account == "one@example.com" && history.usage.daily == ["2026-09-11": 1_200, "2026-09-12": 800], "Daily buckets")
        check(history.usage.lifetimeTokens == 24_000 && history.usage.longestTurnSeconds == 420 && history.usage.longestStreakDays == 4, "Summary")

        // Cursor events and bonus usage
        let events = try CursorUsage.events(from: Data(#"{"totalUsageEventsCount":"1","usageEventsDisplay":[{"timestamp":"1790445600000","model":"grok-bot-default","chargedCents":5.5,"tokenUsage":{"cacheReadTokens":100,"inputTokens":10,"outputTokens":2}}]}"#.utf8))
        check(events.total == 1 && events.events.count == 1, "Events with totals as strings")
        check(events.events[0].counts == TokenCounts(input: 10, output: 2, cacheRead: 100, cacheWrite: 0, requests: 1, cents: 5.5), "Event tokens and value")
        let bonus = try CursorUsage.report(from: Data(#"{"individualUsage":{"plan":{"enabled":true,"limit":7000,"used":7000,"totalPercentUsed":100,"breakdown":{"bonus":121322,"included":7000,"total":128322}},"onDemand":{"enabled":false,"limit":null,"used":3295}}}"#.utf8))
        check(bonus.details.map(\.label) == ["Bonus beyond plan", "On-demand spend"], "Bonus and on-demand details")
        check(bonus.details[0].value == "$1213 · 18.3× included" && bonus.details[1].value == "$32.95", "Bonus value and multiple")
        check(bonus.details[0].help?.contains("not the subscription price") == true, "Cursor multiple explains the included allowance basis")

        // Antigravity
        let line = "  4407 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --csrf_token SYNTHETIC --app_data_dir antigravity"
        check(AntigravityServer.parse(processLine: line)?.1 == "SYNTHETIC" && AntigravityServer.parse(processLine: line)?.0 == 4407, "Process line")
        check(AntigravityServer.parse(processLine: "12 /usr/bin/language_server --csrf_token X") == nil, "Other language servers ignored")
        check(AntigravityServer.parse(processLine: "12 /Applications/Antigravity.app/bin/language_server --csrf_token=EQ")?.1 == "EQ", "Equals form")
        let spacedImage = "/Applications/AI Tools/Antigravity Preview.app/bin/language_server_macos_arm"
        check(AntigravityServer.parse(processLine: "12 \"" + spacedImage + "\" --csrf_token=SPACE", executablePath: spacedImage)?.1 == "SPACE", "OS executable path preserves spaces")
        check(AntigravityServer.parse(processLine: "12 /other --csrf_token=X --app_data_dir antigravity", executablePath: "/usr/bin/other") == nil, "Arguments cannot impersonate the executable")
        check(AntigravityServer.listeningPorts("p4407\nf12\nn127.0.0.1:62905\nn127.0.0.1:62906\n") == [62905, 62906], "lsof ports")
        let quota = try AntigravityUsage.report(from: Data(#"{"userStatus":{"planStatus":{"planInfo":{"planName":"Pro"}},"cascadeModelConfigData":{"clientModelConfigs":[{"label":"Gemini 3.1 Pro (High)","quotaInfo":{"remainingFraction":0.25,"resetTime":"2026-09-26T19:44:00Z"}},{"label":"Gemini 3.1 Pro (Low)","quotaInfo":{"remainingFraction":1,"resetTime":"2026-09-26T19:44:00Z"}},{"label":"Claude Opus 4.6 (Thinking)","quotaInfo":{"resetTime":"2026-09-26T19:44:00Z"}},{"label":"No quota"}]}}}"#.utf8))
        check(quota.plan == "Pro" && quota.entries.map(\.window.label) == ["Claude Opus 4.6 (Thinking)", "Gemini 3.1 Pro (High)", "Gemini 3.1 Pro (Low)"], "Full reported model labels stay separate and sorted")
        check(quota.entries.map(\.window.usedPercent) == [100, 75, 0], "Missing fraction means none left without assigning it to another model variant")
        check(quota.preferredEntry?.window.label == "Gemini 3.1 Pro (Low)", "Headline shows the most remaining reported model allowance")

        // Claude CLI discovery with Node version managers
        let home = root.appendingPathComponent("home")
        for version in ["v22.1.0", "v24.20.0"] {
            let binary = home.appendingPathComponent(".local/share/fnm/node-versions/\(version)/installation/bin/claude")
            try manager.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n".write(to: binary, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }
        check(ClaudeRenewal.findExecutable(home: home)?.path.contains("v24.20.0") == true, "Newest Node version first")
    }

    @MainActor static func providerFixTests() {
        precondition(ProviderFix.suggested(for: ClaudeClientError.loginExpired("x")) == .renewClaude, "Expired Claude sign-in offers a login")
        precondition(ProviderFix.suggested(for: ClaudeClientError.notSignedIn()) == .renewClaude, "A missing Claude sign-in also offers a login")
        precondition(ProviderFix.suggested(for: CursorClientError.loginExpired) == .openApp("Cursor"), "Cursor opens its app")
        precondition(ProviderFix.suggested(for: AntigravityClientError.notRunning) == .openApp("Antigravity"), "Antigravity opens its app")
        precondition(ProviderFix.suggested(for: ClaudeClientError.rateLimited) == nil, "No sign-in action for rate limits")
    }

    /// Claude Code sign-ins: Keychain item names, folder discovery, Claude Desktop's account and the
    /// headline choice. Synthetic folders and configs only; no Keychain or network access.
    static func claudeLoginTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("ai-meter-logins-\(ProcessInfo.processInfo.processIdentifier)")
        try? manager.removeItem(at: root)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        // Keychain item names: Claude Code suffixes its item with a hash of CLAUDE_CONFIG_DIR.
        check(ClaudeLogin(directory: root, configDir: nil).keychainService == "Claude Code-credentials", "The default folder uses the plain Keychain item")
        let workPath = "/Users/someone/.claude-work"
        let expected = SHA256.hash(data: Data(workPath.precomposedStringWithCanonicalMapping.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        check(expected == "18cc900a" && ClaudeLogin(directory: URL(fileURLWithPath: workPath), configDir: workPath).keychainService == "Claude Code-credentials-18cc900a",
              "A custom folder suffixes the first 8 hex digits of SHA-256(CLAUDE_CONFIG_DIR)")
        let composed = "/Users/x/.claude-caf\u{E9}", decomposed = "/Users/x/.claude-cafe\u{301}"
        check(ClaudeLogin(directory: URL(fileURLWithPath: decomposed), configDir: decomposed).keychainService == "Claude Code-credentials-b487dea8"
              && ClaudeLogin(directory: URL(fileURLWithPath: composed), configDir: composed).keychainService == "Claude Code-credentials-b487dea8",
              "The folder string is NFC-normalized before hashing")

        // Identity carries the account UUID Claude Desktop names.
        let identity = ClaudeCredentials.identity(from: Data(#"{"numStartups":3,"oauthAccount":{"emailAddress":"someone@example.com","organizationType":"claude_for_teams","organizationName":"Work team","accountUuid":"acct-1"}}"#.utf8))
        check(identity?.accountUuid == "acct-1"
              && identity?.accountId == CachedAccount.identity(email: "someone@example.com", accountType: "claude_for_teams", workspace: "Work team"),
              "Account UUID and identity from the config")
        check(ClaudeCredentials.identity(from: Data(#"{"oauthAccount":{"emailAddress":""}}"#.utf8)) == nil
              && ClaudeCredentials.identity(from: Data("{}".utf8)) == nil, "No identity without an email")

        // Claude Desktop's config: only the account key is read.
        check(ClaudeLogin.desktopAccount(from: Data(#"{"locale":"en-US","oauth:tokenCache":"opaque","lastKnownAccountUuid":" acct-1 "}"#.utf8)) == "acct-1",
              "Desktop's account UUID, trimmed")
        for text in [#"{"lastKnownAccountUuid":""}"#, "{}", "not json", #"{"lastKnownAccountUuid":7}"#] {
            check(ClaudeLogin.desktopAccount(from: Data(text.utf8)) == nil, "No Desktop account from \(text)")
        }
        check(ClaudeLogin.desktopAccount(home: root) == nil, "No Desktop config means no account")

        // Messages name a custom folder and how to renew it there.
        check(ClaudeClientError.notSignedIn(folder: ".claude-work").errorDescription
              == "Not signed in to Claude Code in .claude-work. Run `claude auth login` with CLAUDE_CONFIG_DIR set to that folder.", "Custom folder sign-in message")
        check(ClaudeClientError.loginExpired("x", folder: ".claude-work").errorDescription
              == "Claude sign-in in .claude-work expired (x). Sign in again, or run `claude auth login` with CLAUDE_CONFIG_DIR set to that folder.", "Custom folder expiry message")
        check(ClaudeClientError.loginExpired("x").errorDescription == "Claude sign-in expired (x). Run `claude auth login` in Terminal to sign in again."
              && ClaudeClientError.notSignedIn().errorDescription == "Sign in to Claude Code with your Claude account to read plan usage.",
              "Default folder messages are unchanged")

        // Headline: Desktop's account, else the pinned folder, else the default.
        func login(_ name: String, uuid: String?) -> ClaudeLogin {
            ClaudeLogin(directory: URL(fileURLWithPath: "/Users/x/\(name)"), configDir: name == ".claude" ? nil : "/Users/x/\(name)",
                        identity: ClaudeIdentity(email: "x@example.com", accountUuid: uuid))
        }
        let logins = [login(".claude", uuid: "one"), login(".claude-work", uuid: "two")]
        let desktop = ClaudeLogin.headline(logins, desktop: "TWO", pinned: nil)
        check(desktop.index == 1 && desktop.basis == "Follows Claude Desktop's account", "Desktop's account wins, case-insensitively")
        check(ClaudeLogin.headline(logins, desktop: "two", pinned: "/Users/x/.claude").index == 1, "Desktop wins over the pin")
        let pinned = ClaudeLogin.headline(logins, desktop: "other", pinned: " /Users/X/.claude-work/ ")
        check(pinned.index == nil && pinned.basis == "Follows Claude Desktop's account · Usage sign-in needed",
              "An unmatched Desktop account never selects an unrelated pinned account")
        check(ClaudeLogin.headline(logins, desktop: nil, pinned: " /Users/X/.claude-work/ ").index == 1,
              "Without Desktop metadata the pinned folder matches despite case, spaces and a trailing slash")
        let fallback = ClaudeLogin.headline(logins, desktop: nil, pinned: nil)
        check(fallback.index == 0 && fallback.basis == "Default Claude Code sign-in", "The default without Desktop or a pin")
        check(ClaudeLogin.headline(logins.map { ClaudeLogin(directory: $0.directory, configDir: $0.configDir) }, desktop: "two", pinned: "/elsewhere").index == nil,
              "Unknown identities cannot establish a match for Desktop")
        check(ClaudeLogin.folderURL("  ~/.claude-work/ ")?.path == manager.homeDirectoryForCurrentUser.appendingPathComponent(".claude-work").path
              && ClaudeLogin.folderURL("  ") == nil, "Settings folders are trimmed and tilde-expanded")

        // Sign-in state rows.
        let expired = ClaudeLoginStatus(login: logins[1], result: .failure(ClaudeClientError.loginExpired("x", folder: ".claude-work")), readAt: Date(), headline: true)
        check(expired.expired && expired.report == nil && expired.error?.contains(".claude-work") == true
              && expired.accountId == logins[1].identity?.accountId && expired.id == "/Users/x/.claude-work",
              "An expired sign-in keeps its message, account and folder")
        check(!ClaudeLoginStatus(login: logins[0], result: .failure(ClaudeClientError.rateLimited), readAt: Date(), headline: false).expired, "Rate limits are not expiry")

        // Renewal runs Claude Code against the folder's own saved sign-in.
        let base = ["PATH": "/usr/bin", "ANTHROPIC_API_KEY": "k", "CLAUDE_CODE_OAUTH_TOKEN": "t", "CLAUDECODE": "1",
                    "CLAUDE_CODE_SDK_HAS_HOST_AUTH_REFRESH": "1", "CLAUDE_CONFIG_DIR": "/elsewhere", "HOME": "/Users/x"]
        let claude = URL(fileURLWithPath: "/opt/homebrew/bin/claude")
        let custom = try ClaudeRenewal.environment(for: logins[1], from: base, executable: claude)
        check(custom["CLAUDE_CONFIG_DIR"] == "/Users/x/.claude-work" && custom["HOME"] == FileManager.default.homeDirectoryForCurrentUser.path && custom["PATH"] == "/opt/homebrew/bin:/usr/bin",
              "A custom folder is passed as CLAUDE_CONFIG_DIR")
        check(["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDECODE", "CLAUDE_CODE_SDK_HAS_HOST_AUTH_REFRESH"].allSatisfy { custom[$0] == nil },
              "Inherited keys and sessions are removed")
        let environment = try ClaudeRenewal.environment(for: logins[0], from: base, executable: claude)
        check(environment["CLAUDE_CONFIG_DIR"] == nil, "The default folder clears CLAUDE_CONFIG_DIR")

        // Discovery keeps same-account folders until credential reads establish which works.
        func folder(_ name: String, email: String?, org: String, credentials: Bool) throws -> URL {
            let dir = root.appendingPathComponent(name)
            try manager.createDirectory(at: dir, withIntermediateDirectories: true)
            if let email {
                let config = #"{"oauthAccount":{"emailAddress":"\#(email)","organizationType":"claude_max","organizationName":"\#(org)","accountUuid":"uuid-\#(email)"}}"#
                try config.write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
            }
            if credentials {
                try #"{"claudeAiOauth":{"accessToken":"x"}}"#.write(to: dir.appendingPathComponent(".credentials.json"), atomically: true, encoding: .utf8)
            }
            return dir
        }
        let main = try folder(".claude", email: "a@example.com", org: "A", credentials: true)
        let work = try folder(".claude-work", email: "b@example.com", org: "B", credentials: true)
        let backup = try folder(".claude-backup", email: "a@example.com", org: "A", credentials: true)
        let empty = try folder(".claude-empty", email: nil, org: "", credentials: false)
        let team = try folder(".claude-team", email: "a@example.com", org: "Team", credentials: true)
        let keychainOnly = try folder(".claude-keychain", email: "c@example.com", org: "C", credentials: false)
        let nowhere = root.appendingPathComponent("nowhere")
        let found = ClaudeLogin.candidates(defaultLogin: ClaudeLogin(directory: main, configDir: main.path),
                                           folders: [backup, empty, team, keychainOnly, work, main], homeDefault: nowhere)
        check(found.map(\.name) == [".claude", ".claude-backup", ".claude-team", ".claude-keychain", ".claude-work"],
              "Same-account candidates remain available; empty folders are excluded and Keychain metadata counts")
        check(found.allSatisfy(\.custom) && found[0].identity?.email == "a@example.com" && found[2].identity?.workspace == "Team"
              && found[3].configDir == keychainOnly.standardizedFileURL.path, "Each sign-in carries its folder, CLAUDE_CONFIG_DIR string and identity")
        check(found.contains(ClaudeLogin(directory: URL(fileURLWithPath: main.path + "/"), configDir: main.path)), "Sign-in equality ignores a trailing slash")
        let beside = ClaudeLogin.candidates(defaultLogin: ClaudeLogin(directory: work, configDir: work.path), folders: [main], homeDefault: main)
        check(beside.count == 2 && !beside[1].custom && beside[1].configDir == nil, "~/.claude beside a custom default is not custom")
    }

    static func promotionTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        try unknownClaudeBenefitsAndCaps()
        // Claude's newer response: a `limits` list, codenamed dollar credits, surface breakdown.
        let claude = try ClaudeUsage.report(from: Data(#"""
        {"five_hour":{"utilization":62,"resets_at":"2026-09-26T19:49:59.795044+00:00"},
         "seven_day":{"utilization":82,"resets_at":"2026-09-27T13:59:59Z"},
         "iguana_necktie":{"limit_dollars":250,"remaining_dollars":250,"used_dollars":0,"resets_at":"2026-11-05T07:59:00+00:00","utilization":0},
         "spent_credit":{"limit_dollars":100,"remaining_dollars":0,"used_dollars":100},
         "omelette_promotional":null,
         "limits":[{"group":"session","kind":"session","percent":62,"resets_at":"2026-09-26T19:49:59Z","scope":null},
                   {"group":"weekly","kind":"weekly_all","percent":82,"resets_at":"2026-09-27T13:59:59Z","scope":null},
                   {"group":"weekly","kind":"weekly_scoped","percent":100,"resets_at":"2026-09-27T13:59:59Z","scope":{"model":{"display_name":"Fable","id":null},"surface":null}}],
         "seven_day_breakdown":{"rows":[{"display_name":"Claude Code","key":"claude_code","percent":100},{"display_name":"Chats","key":"chat","percent":0}]}}
        """#.utf8), plan: "Max 20x")
        check(claude.entries.map(\.id) == ["claude/session", "claude/weekly_all", "fable/weekly_scoped"], "Limits list wins over legacy keys")
        check(claude.entries[2].bucketName == "Fable" && claude.entries[2].window.usedPercent == 100 && claude.entries[2].window.label == "Week",
              "Model-scoped weekly limit")
        check(claude.preferredEntry?.id == "claude/weekly_all", "Headline stays on the main limits")
        check(claude.promotions.map(\.value) == ["$250 unused"] && claude.promotions[0].kind == .credit
              && claude.promotions[0].expires == Date(timeIntervalSince1970: parseTimestamp("2026-11-05T07:59:00Z")!), "Unused credit with expiry; spent credits hidden")
        check(claude.details.first?.value == "Claude Code 100%", "Surface breakdown hides zero rows")

        // Reset feed
        let feed = Data(#"""
        {"providers":{"claude":{"account":"ClaudeDevs","events":[
            {"id":"1","date":"2026-09-22T16:44:06Z","kind":"reset","resetType":"banked","scope":"Pro, Max + Team","note":"Banked reset until October 22. https://t.co/x","url":"https://x.com/ClaudeDevs/status/1"},
            {"id":"2","date":"2026-09-01T18:35:27Z","kind":"reset","scope":"all","note":"Old reset"}]},
          "codex":{"account":"thsottiaux","events":[{"id":"3","date":"2026-09-26T18:17:54Z","kind":"reset","resetType":"regular","url":"https://x.com/thsottiaux/status/3","note":"Resets all propagated."}]}}}
        """#.utf8)
        let now = Date(timeIntervalSince1970: parseTimestamp("2026-09-26T20:00:00Z")!)
        let items = try PromoFeed.parse(feed, now: now)
        check(items.map(\.id) == ["codex/feed/3", "claude/feed/1"], "Recent items newest first; old news dropped")
        check(items[1].kind == .reset && !items[1].actionable && items[1].title == "Banked reset · Pro, Max + Team", "Public banked-reset announcements do not establish this account credit")
        check(items[1].value == "Banked reset until October 22.", "Links stripped from notes")
        check(items[0].kind == .announcement && !items[0].actionable && items[0].title == "Limits reset", "Regular reset is news")
        check((try? PromoFeed.parse(Data("{}".utf8), now: now)) == nil, "Malformed feed")

        // Runway: 60% used two days into a week empties before reset.
        let start = now.addingTimeInterval(-2 * 86_400)
        let week = RateLimitWindow(usedPercent: 60, windowDurationMins: 10080, resetsAt: start.addingTimeInterval(7 * 86_400).timeIntervalSince1970)
        let tight = Runway(window: week, now: now)!
        check(tight.state == .tight && abs((tight.hoursToEmpty ?? 0) - 32) < 0.1 && abs((tight.paceRatio ?? 0) - 2.1) < 0.01,
              "Tight runway, hours to empty and pace")
        check(tight.summary == "Avg pace: empties in 32 h · resets in 5 d", "Runway summary")
        let easy = Runway(window: RateLimitWindow(usedPercent: 10, windowDurationMins: 10080, resetsAt: week.resetsAt), now: now)!
        check(easy.state == .ok && easy.summary == "Avg pace: lasts to reset", "Comfortable runway")
        check(Runway(window: RateLimitWindow(usedPercent: 100, windowDurationMins: 300, resetsAt: now.addingTimeInterval(3_600).timeIntervalSince1970), now: now)?.state == .exhausted,
              "Exhausted window")
        check(Runway.hours(1.5) == "1 h 30 min" && Runway.hours(0.25) == "15 min" && Runway.hours(50) == "2 d", "Hour formatting")
    }

    static func unknownClaudeBenefitsAndCaps() throws {
        let reset = "2099-01-01T00:00:00Z"
        let table = try JSONDecoder().decode(ModelCapabilities.self, from: Data(#"{"version":1,"as_of":"2026-10-08","work_types":["coding"],"models":[{"id":"claude-sonnet","provider":"claude","display":"Sonnet","scores":{"coding":90}},{"id":"claude-opus","provider":"claude","display":"Opus","scores":{"coding":90}}]}"#.utf8))
        let seats: [Provider: [Seat]] = [.claude: [Seat(provider: .claude, account: nil, remaining: 80, state: .ok, live: true)]]
        for invalid in ["null", "\"unknown\"", "true", "-1"] {
            for payload in [
                "{\"limits\":[{\"group\":\"weekly\",\"kind\":\"weekly_all\",\"percent\":20,\"resets_at\":\"\(reset)\"},{\"group\":\"weekly\",\"kind\":\"weekly_scoped\",\"percent\":\(invalid),\"resets_at\":\"\(reset)\",\"scope\":{\"model\":{\"display_name\":\"Sonnet\"}}}]}",
                "{\"seven_day\":{\"utilization\":20,\"resets_at\":\"\(reset)\"},\"seven_day_sonnet\":{\"utilization\":\(invalid),\"resets_at\":\"\(reset)\"}}"
            ] {
                let report = try ClaudeUsage.report(from: Data(payload.utf8), plan: nil)
                precondition(report.entries.count == 2 && report.entries[1].window.usedPercent == nil,
                             "A recognized malformed cap must remain unknown")
                let limits = Router.modelLimits(table: table, reports: [.claude: report], now: Date())
                let picks = Router.recommend(.coding, table: table, seats: seats, modelLimits: limits, limit: 10)
                precondition(picks.map(\.model) == ["claude-opus"], "Unknown Sonnet usage blocks only Sonnet")
            }
        }
        for cap in ["", ",\"seven_day_sonnet\":null"] {
            let report = try ClaudeUsage.report(from: Data("{\"seven_day\":{\"utilization\":20}\(cap)}".utf8), plan: nil)
            precondition(report.entries.count == 1, "Absent or wholly null optional caps stay absent")
        }
        for malformed in [#"{"limits":[{"group":"weekly","percent":20},false],"seven_day":{"utilization":20}}"#,
                          #"{"limits":{},"seven_day":{"utilization":20}}"#] {
            precondition((try? ClaudeUsage.report(from: Data(malformed.utf8), plan: nil)) == nil,
                         "A malformed modern list must not silently fall back to uncapped legacy usage")
        }
        // A scope without a recognized name is a separate cap; the week stays the main limit.
        for (scope, bucket) in [(#"{"surface":{"id":"office"}}"#, "office"), (#"{"region":"eu"}"#, "scoped_limit"),
                                (#"{"model":{"tier":"x"}}"#, "scoped_limit"), ("{}", "claude"), (#"{"model":null,"surface":null}"#, "claude"),
                                (#"{"model":{"id":null,"display_name":null},"surface":null}"#, "claude"), (#"{"model":{},"surface":{}}"#, "claude")] {
            let payload = "{\"limits\":[{\"group\":\"weekly\",\"kind\":\"weekly_all\",\"percent\":5,\"scope\":null},{\"group\":\"weekly\",\"kind\":\"weekly_scoped\",\"percent\":100,\"scope\":\(scope)}]}"
            let report = try ClaudeUsage.report(from: Data(payload.utf8), plan: nil)
            precondition(report.entries.map(\.bucketId) == ["claude", bucket] && report.preferredEntry?.window.usedPercent == 5,
                         "Unnamed scope \(scope) must not become the main limit")
        }
        // Without the main limit it is unknown, and the login does not route.
        let capOnly = try ClaudeUsage.report(from: Data(#"{"seven_day_opus":{"utilization":3}}"#.utf8), plan: nil)
        precondition(capOnly.entries.map(\.bucketId) == ["claude", "opus"] && capOnly.preferredEntry?.window.usedPercent == nil)
        precondition(Router.liveSeat(.claude, report: capOnly, now: Date()) == nil)
        let demandOnly = try CursorUsage.report(from: Data(#"{"individualUsage":{"onDemand":{"enabled":true,"used":5,"limit":10}}}"#.utf8))
        precondition(demandOnly.entries.map(\.id) == ["cursor/plan", "on_demand/plan"] && demandOnly.preferredEntry?.window.usedPercent == nil)
        let identified = try ClaudeUsage.report(from: Data(#"{"limits":[{"group":"weekly","percent":20},{"group":"weekly","scope":{"model":{"id":"sonnet"}}}]}"#.utf8), plan: nil)
        precondition(identified.entries.last?.bucketId == "sonnet" && identified.entries.last?.window.usedPercent == nil)
        for object: [String: Any] in [["limit_dollars": 250], ["limit_dollars": 250, "used_dollars": NSNull()],
                                      ["limit_dollars": 250, "used_dollars": "unknown"],
                                      ["limit_dollars": 250, "remaining_dollars": true],
                                      ["limit_dollars": 250, "used_dollars": -1]] {
            let promos = ClaudeUsage.promotions(["promo": object])
            precondition(promos.count == 1 && !promos[0].actionable && promos[0].value.contains("Balance unavailable"),
                         "Incomplete credit usage remains visible without asserting an unused balance")
        }
        for (object, expected): ([String: Any], String) in [
            (["limit_dollars": 250, "used_dollars": 0], "$250 unused"),
            (["limit_dollars": 250, "used_dollars": 50], "$200 of $250 left"),
            (["limit_dollars": 250, "remaining_dollars": 100], "$100 of $250 left")
        ] {
            let promos = ClaudeUsage.promotions(["promo": object])
            precondition(promos.count == 1 && promos[0].actionable && promos[0].value == expected)
        }
        precondition(ClaudeUsage.promotions(["promo": ["limit_dollars": 250, "remaining_dollars": 0]]).isEmpty)
    }

    static func catalogLoadingTests() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AIMeter-Catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundled = try Data(contentsOf: URL(fileURLWithPath: "docs/model-capabilities.json"))
        let seeds = try ["2026-09-26", "2026-09-28", "2026-10-04", "2026-10-18", "2026-10-24", "2026-11-04"].map {
            try Data(contentsOf: URL(fileURLWithPath: "docs/catalog-baselines/\($0).json"))
        }
        let legacy = directory.appendingPathComponent("model-capabilities.json")
        let explicit = directory.appendingPathComponent("model-capabilities.override.json")
        let initial = ModelCapabilities.load(directory: directory, bundled: bundled, seeds: seeds)!
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        precondition(files.isEmpty)
        for seed in seeds + [bundled] {
            try seed.write(to: legacy)
            let selected = ModelCapabilities.load(directory: directory, bundled: bundled, seeds: seeds)!
            precondition(selected.source == "bundled" && selected.as_of == initial.as_of)
            let persisted = try Data(contentsOf: legacy)
            precondition(persisted == seed)
        }
        var custom = try JSONSerialization.jsonObject(with: seeds[0]) as! [String: Any]
        custom["custom_note"] = ["keep": true]
        let bytes = try JSONSerialization.data(withJSONObject: custom)
        try bytes.write(to: legacy)
        precondition(ModelCapabilities.load(directory: directory, bundled: bundled, seeds: seeds)?.source == "legacy_override")
        try seeds[0].write(to: explicit)
        let pinned = ModelCapabilities.load(directory: directory, bundled: bundled, seeds: seeds)!
        precondition(pinned.source == "override" && pinned.as_of == "2026-09-26")
        try Data("{".utf8).write(to: explicit)
        let kept = ModelCapabilities.load(directory: directory, bundled: bundled, seeds: seeds, previous: pinned)!
        precondition(kept.source == "override" && kept.as_of == pinned.as_of && kept.warning != nil)
        precondition(ModelCapabilities.load(directory: directory, bundled: bundled, seeds: seeds)?.source == "bundled")
        try FileManager.default.removeItem(at: explicit)
        precondition(ModelCapabilities.load(directory: directory, bundled: bundled, seeds: seeds, previous: pinned)?.source == "legacy_override")
        let persisted = try Data(contentsOf: legacy)
        precondition(persisted == bytes)
        precondition(initial.unrankedModels.contains { $0.id == "claude-opus-5-5-antigravity" })
        precondition(!initial.unrankedModels.contains { $0.id == "gpt-6.1-sol" })
        custom["as_of"] = "2026-02-30"
        let malformed = try JSONSerialization.data(withJSONObject: custom)
        precondition(ModelCapabilities.validated(malformed) == nil)
    }

    static func routingTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        let table = try JSONDecoder().decode(ModelCapabilities.self, from: Data(#"""
        {"version":1,"as_of":"2026-09-26","work_types":["coding","writing"],"models":[
          {"id":"claude-opus-5-5","provider":"claude","display":"Opus 5.5","scores":{"coding":95,"writing":92}},
          {"id":"claude-fable-5-1","provider":"claude","display":"Fable 5.1","scores":{"coding":97,"writing":80}},
          {"id":"gpt-6-sol","provider":"codex","display":"GPT-6 Sol","scores":{"coding":93,"writing":70}},
          {"id":"grok-bot-default","provider":"cursor","display":"Cursor Auto","scores":{"coding":70,"writing":60}},
          {"id":"gemini-3-1-pro","provider":"antigravity","display":"Gemini 3.1 Pro","aliases":["Gemini 3.1 Pro (High)"],"scores":{"coding":85}}]}
        """#.utf8))
        let now = Date(timeIntervalSince1970: 1_790_445_600)
        let seats: [Provider: [Seat]] = [
            .claude: [Seat(provider: .claude, account: nil, remaining: 20, state: .ok, live: true)],
            .codex: [Seat(provider: .codex, account: "live@example.com", remaining: 5, state: .tight, live: true),
                     Seat(provider: .codex, account: "spare@example.com", remaining: 100, state: .ok, live: false)],
            .cursor: [Seat(provider: .cursor, account: nil, remaining: 0, state: .exhausted, live: true, bonus: true)],
            .antigravity: [Seat(provider: .antigravity, account: nil, remaining: 100, state: .ok, live: true)]
        ]
        // Claude reports Fable's own weekly cap as used up.
        let claudeReport = UsageReport(entries: [
            UsageEntry(id: "claude/weekly_all", bucketId: "claude", bucketName: "Claude", window: RateLimitWindow(usedPercent: 80, windowDurationMins: 10080, resetsAt: nil)),
            UsageEntry(id: "fable/weekly_scoped", bucketId: "fable", bucketName: "Fable", window: RateLimitWindow(usedPercent: 100, windowDurationMins: 10080, resetsAt: nil))])
        let antigravity = try AntigravityUsage.report(from: Data(#"{"m":[{"label":"Gemini 3.1 Pro (High)","quotaInfo":{"remainingFraction":0.5}}]}"#.utf8))
        let limits = Router.modelLimits(table: table, reports: [.claude: claudeReport, .antigravity: antigravity], now: now)
        check(limits["claude-fable-5-1"]?.state == .exhausted, "Model-scoped cap applies to that model")
        check(limits["gemini-3-1-pro"]?.remaining == 50, "Antigravity per-model quota applies through aliases")
        let coding = Router.recommend(.coding, table: table, seats: seats, modelLimits: limits, limit: 10)
        check(!coding.contains { $0.model == "claude-fable-5-1" }, "Exhausted model is not recommended")
        check(coding.first?.model == "gpt-6-sol" && coding.first?.seat.account == "spare@example.com",
              "A strong model on a fresh spare login beats a nearly empty live one")
        check(coding.first?.reason.contains("switch login") == true, "Switching logins is called out")
        check(coding.contains { $0.model == "grok-bot-default" }, "Bonus usage keeps Cursor available")
        let codexLive = coding.first { $0.seat.account == "live@example.com" }
        check(codexLive.map { $0.fit < coding[0].fit } ?? true, "Tight live seat ranks lower")
        check(Router.availability(Seat(provider: .claude, account: nil, remaining: 0, state: .exhausted, live: true)) == 0, "Exhausted is zero")
        let opus = Router.recommend(.coding, table: table, seats: seats, modelLimits: ["claude-opus-5-5":
            Seat(provider: .claude, account: nil, remaining: 90, state: .ok, live: true)], limit: 10).first { $0.model == "claude-opus-5-5" }
        check(opus?.seat.remaining == 20, "A roomy model cap never hides a tighter account limit")
        let writing = Router.recommend(.writing, table: table, seats: seats, modelLimits: limits)
        check(writing.first?.model == "claude-opus-5-5", "Writing goes to the best available writer")
        let sameEmail: [Provider: [Seat]] = [.claude: [
            Seat(provider: .claude, account: "a@example.com", remaining: 70, state: .ok,
                 live: false, workspace: "Studio A"),
            Seat(provider: .claude, account: "a@example.com", remaining: 40, state: .ok,
                 live: false, workspace: "Studio B")]]
        let workspacePicks = Router.recommend(.writing, table: table, seats: sameEmail, limit: 10)
            .filter { $0.model == "claude-opus-5-5" }
        check(Set(workspacePicks.compactMap { $0.seat.workspace }) == ["Studio A", "Studio B"],
              "Same-email workspaces stay distinguishable in recommendations")
        check(workspacePicks.allSatisfy { $0.reason.contains($0.seat.workspace ?? "missing workspace") },
              "Recommendation reason names the matching workspace")
    }

    /// A failed or old read keeps routing on its last good windows, marked stale, until a window resets.
    @MainActor static func staleSeatTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        let table = try JSONDecoder().decode(ModelCapabilities.self, from: Data(#"""
        {"version":1,"as_of":"2026-09-28","work_types":["coding"],"models":[
          {"id":"gpt-6-sol","provider":"codex","display":"GPT-6 Sol","scores":{"coding":90}}]}
        """#.utf8))
        let suite = "AIMeter.StaleSeatTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_790_445_600)
        let reset = now.timeIntervalSince1970 + 3_600
        let failure = "The connection to Codex closed before a response arrived."
        func report(account: String?, resetsAt: Double? = reset) -> UsageReport {
            UsageReport(entries: [UsageEntry(id: "codex/weekly", bucketId: "codex", bucketName: "Codex",
                window: RateLimitWindow(usedPercent: 32, windowDurationMins: 10080, resetsAt: resetsAt))], account: account)
        }
        func meter(_ report: UsageReport?, error: String? = failure, age: TimeInterval = 60) -> ProviderMeter {
            let meter = ProviderMeter(provider: .codex, preferences: preferences)
            meter.now = now
            meter.report = report
            meter.updatedAt = report == nil ? nil : now.addingTimeInterval(-age)
            meter.error = error
            return meter
        }

        // (a) The fetch failed but the week has not reset: the last good read routes, marked stale.
        let fresh = meter(report(account: "live@example.com"), error: nil).seat(now: now)
        check(fresh?.stale == false && fresh?.remaining == 68, "A current read gives a fresh seat")
        guard let stale = meter(report(account: "live@example.com")).seat(now: now) else {
            preconditionFailure("A failed read keeps its last good seat while its window is current")
        }
        check(stale.stale && stale.live && stale.remaining == 68 && stale.account == "live@example.com", "Last good windows, marked stale")
        check(abs(Router.availability(stale) - Router.availability(fresh!) * 0.85) < 1e-9, "Stale seats lose 15% availability")
        check(meter(report(account: "live@example.com"), error: nil, age: 3_600).seat(now: now)?.stale == true, "An old read is stale too")
        let picks = Router.recommend(.coding, table: table, seats: [.codex: [stale]])
        check(picks.count == 1 && picks[0].seat.stale && picks[0].reason.hasSuffix(" · stale"), "Recommendation says it is stale")
        check(abs(picks[0].fit - Router.fit(score: 90, availability: (0.6 + 0.4 * 0.68) * 0.85)) < 1e-9, "Penalty applies to fit")
        check(picks[0].headroomText == "68% last known" && !picks[0].highlighted(at: 0), "A stale first pick is last known and not highlighted")
        let current = Router.recommend(.coding, table: table, seats: [.codex: [fresh!]])
        check(current[0].headroomText == "68% left" && current[0].highlighted(at: 0) && !current[0].highlighted(at: 1),
              "Only a current first pick is highlighted")
        let other = Seat(provider: .codex, account: "spare@example.com", remaining: 68, state: .ok, live: false, stale: true)
        check(abs(Router.availability(other) - (0.6 + 0.4 * 0.68) * 0.9 * 0.85) < 1e-9, "Stale and switch-login penalties stack")

        // (b) The last good read predates a reset (or cannot show it does not): excluded.
        check(meter(report(account: "live@example.com")).seat(now: Date(timeIntervalSince1970: reset)) == nil,
              "A stale read past its reset has no seat")
        check(meter(report(account: "live@example.com", resetsAt: nil)).seat(now: now) == nil,
              "A stale read with no reset time has no seat")

        // (c) Account ownership is not established: excluded when stale, as with forecasts.
        check(meter(report(account: nil)).seat(now: now) == nil, "An unidentified stale read has no seat")
        check(meter(report(account: "  ")).seat(now: now) == nil, "A blank account is unidentified")
        check(meter(report(account: nil), error: nil).seat(now: now)?.stale == false, "A fresh unidentified read still routes")

        // (d) No successful read yet: no seat and no recommendations.
        let unread = meter(nil)
        check(unread.seat(now: now) == nil, "No history, no seat")
        check(Router.recommend(.coding, table: table, seats: [.codex: [unread.seat(now: now)].compactMap { $0 }]).isEmpty,
              "No history, no recommendations")
    }

    @MainActor static func guidanceTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let suite = "AIMeter.Guidance.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let settings = GuidanceSettings(preferences: preferences)
        check(!settings.enabled && !settings.useHistory, "Optional tips and local-history personalization start off")
        let seat = Seat(provider: .claude, account: nil, remaining: 62, state: .ok, live: true)
        let pick = Recommendation(model: "claude-opus", display: "Opus", seat: seat, score: 91, fit: 70, reason: "")
        let route = GuidanceEngine.suggest(work: .research, pick: pick, counts: nil, historyLabel: "enabled sources")!
        check(route.evidence.contains("91/100") && route.evidence.contains("62%") && route.tradeoff.contains("broad"),
              "Work-type tip names its current evidence and tradeoff")
        let mix = TokenCounts(input: 200_000, cacheRead: 800_000)
        let cache = GuidanceEngine.suggest(work: .coding, pick: pick, counts: mix,
                                           historyLabel: "Claude")!
        check(cache.id.hasPrefix("cache-") && cache.evidence.contains("80%") &&
              cache.evidence.contains("not a savings estimate"), "History tip uses measured cache-read share")
        check(GuidanceEngine.suggest(work: .research, pick: nil, counts: mix,
                                     historyLabel: "Claude") == nil,
              "No benchmark-backed or applicable measured tip means no advice")
        settings.enabled = true
        check(settings.canShow(cache, now: now), "Opted-in tip may appear")
        settings.markShown(cache, now: now)
        check(!settings.canShow(route, now: now.addingTimeInterval(3_600)) &&
              settings.canShow(route, now: now.addingTimeInterval(24 * 3_600)),
              "Shown tips are rate limited across suggestions")
        settings.dismiss(cache, now: now)
        check(!settings.canShow(cache, now: now.addingTimeInterval(2 * 86_400)) &&
              settings.canShow(cache, now: now.addingTimeInterval(8 * 86_400)),
              "Dismissed tip is deduplicated for seven days")
        let store = MeterStore(preferences: preferences, burn: BurnHistory(url: nil))
        store.enabled = [.claude]
        store.now = now
        var ledger = ActivityLedger()
        ledger.add(day: dayKey(now), model: "claude-opus", mix)
        store.activity.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now)
        settings.useHistory = true
        store.guidance.enabled = true
        store.guidance.useHistory = true
        check(store.guidanceCandidate?.id.hasPrefix("cache-") != true,
              "Fresh observed totals without scan coverage cannot certify personalized history")
        let historyStart = Calendar.current.startOfDay(for: daysAgo(6, from: now))
        store.activity.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now,
            coverage: [.claude: ActivityCoverage(status: "complete", daily: .init(since: historyStart, through: now))])
        check(store.guidanceCandidate?.id.hasPrefix("cache-") == true,
              "Continuously verified local history can support an opted-in contextual tip")
        store.guidance.useHistory = false
        check(store.guidanceCandidate?.id.hasPrefix("cache-") != true,
              "Independent history opt-out removes history-derived advice")
        store.guidance.useHistory = true
        store.now = now.addingTimeInterval(1_801)
        check(store.guidanceCandidate?.id.hasPrefix("cache-") != true,
              "Stale activity cannot support personalized advice")
    }

    @MainActor static func syncTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        let valid = String(repeating: "0123456789abcdef", count: 4)
        check(SyncConfig.validToken("\n\(valid)\n") == valid, "Accept a 32-byte hex token with a trailing newline")
        for invalid in ["abc123", String(repeating: "a", count: 63), String(repeating: "a", count: 65),
                        String(repeating: "g", count: 64), String(repeating: "é", count: 64)] {
            check(SyncConfig.validToken(invalid) == nil, "Reject malformed sync tokens")
        }
        check(SyncConfig.matches("Bearer abc123", token: "abc123"), "Correct token")
        check(!SyncConfig.matches("Bearer abc124", token: "abc123") && !SyncConfig.matches("abc123", token: "abc123")
              && !SyncConfig.matches(nil, token: "abc123") && !SyncConfig.matches("Bearer abc", token: "abc123"), "Wrong tokens rejected")
        check(SyncConfig.tailnetPeer("100.64.1.2") == "100.64.1.2"
              && SyncConfig.tailnetPeer("192.168.1.2") == nil
              && SyncConfig.tailnetPeer("100.128.1.2") == nil
              && SyncConfig.tailnetPeer("example.com") == nil,
              "Configured peers cannot send the bearer token outside the tailnet")
        let peerData = Data(#"""
        {"schema":"ai-meter.snapshot/1","generated_at":"2026-09-26T19:00:00Z",
         "device":{"id":"PC-1","name":"desktop","platform":"windows"},
         "activity":{"device":{"2026-09-26":{"claude":{"claude-opus-5":{"input":1,"output":2,"cache_read":300,"cache_write":4,"requests":5,"cents":0}},
                                              "codex":{"gpt-6-sol":{"input":10,"output":1,"cache_read":0,"cache_write":0,"requests":1}}}},
                     "account":{"cursor":{"2026-09-26":{"grok-bot-default":{"input":999,"output":0,"cache_read":0,"cache_write":0,"requests":1}}}}}}
        """#.utf8)
        let peer = PeerDevice.parse(peerData)
        check(peer?.id == "PC-1" && peer?.platform == "windows", "Peer identity")
        check(peer?.ledgers[.claude]?.days["2026-09-26"]?["claude-opus-5"]?.total == 307, "Peer Claude tokens")
        check(peer?.ledgers[.cursor] == nil, "Account-wide Cursor data is not taken from peers")
        check(PeerDevice.parse(Data(#"{"schema":"other/1","device":{"id":"x"}}"#.utf8)) == nil, "Wrong schema rejected")

        let suite = "AIMeter.SyncTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        var mine = ActivityLedger()
        mine.add(day: "2026-09-26", model: "claude-opus-5", TokenCounts(output: 100, requests: 1))
        store.load(local: syntheticDayLedgers([.claude: mine]), cursor: ActivityLedger())
        store.peers = [peer!]
        check(store.allDevices, "All devices by default")
        check(store.daily(enabled: [.claude])["2026-09-26"] == 100, "Unknown peer day basis is excluded from dated totals")
        check(store.retainedDayRows(enabled: [.claude]).contains { $0.label == "2026-09-26" && $0.total == 307 }, "Legacy peer counts remain viewable")
        let day = store.detail(for: "2026-09-26", enabled: [.claude])
        check(day.total == 100 && day.providers.first?.1 == 100 && day.devices == ["This Mac": 100]
              && day.models.first?.0 == "claude-opus-5" && day.requests == 1, "Day breakdown by provider, device and model")

        // Logins read on a peer become cached accounts here, tagged with the device; older readings never win.
        let withAccounts = Data(#"""
        {"schema":"ai-meter.snapshot/1","generated_at":"2026-09-26T19:00:00Z","device":{"id":"PC-2","name":"desktop"},
         "providers":[{"provider":"claude","account":"pc@example.com","plan":"Max 5x","account_type":"claude_for_teams","workspace":"Work team","updated_at":"2026-09-26T18:59:00Z",
                       "windows":[{"id":"claude/weekly_all","bucket":"claude","label":"Week","used_pct":94,"duration_min":10080,"resets_at":"2026-09-27T13:59:59Z"}]},
                      {"provider":"cursor","account":null,"updated_at":"2026-09-26T18:59:00Z","windows":[]}],
         "codex_accounts":[{"email":"spare@example.com","updated_at":"2026-09-25T10:00:00Z","device":null,
                            "history":{"lifetime_tokens":250,"daily":{"2026-09-24":100,"2026-09-25":150}},
                            "windows":[{"id":"codex/primary","bucket":"codex","used_pct":10,"duration_min":300,"resets_at":null}]},
                           {"email":"relayed@example.com","updated_at":"2026-09-25T10:00:00Z","device":"third-device","windows":[{"id":"codex/primary","used_pct":1}]}]}
        """#.utf8)
        let accountsPeer = PeerDevice.parse(withAccounts)!
        check(PeerDevice.parse(Data(#"{"schema":"ai-meter.snapshot/10","device":{"id":"x"}}"#.utf8)) == nil,
              "Unknown snapshot major versions are rejected")
        let oversizedPeer = PeerDevice.parse(Data(#"{"schema":"ai-meter.snapshot/1","device":{"id":"x"},"activity":{"device_hours":{"2026-09-26T14Z":{"codex":1e20}}}}"#.utf8))
        check(oversizedPeer?.ledgers[.codex]?.hours.isEmpty ?? true, "Oversized peer token counts are ignored without trapping")
        let ambiguousPeer = PeerDevice.parse(Data(#"{"schema":"ai-meter.snapshot/1","device":{"id":"x"},"activity":{"device_hours":{"2026-11-01T01":{"codex":500}}}}"#.utf8))
        check(ambiguousPeer?.ledgers[.codex]?.hours.isEmpty ?? true, "Peer hours without a UTC suffix cannot merge into a repeated local hour")
        check(accountsPeer.accounts.map { "\($0.0.rawValue):\($0.1.account!)" } == ["claude:pc@example.com", "codex:spare@example.com"],
              "Live and own cached logins; relayed ones skipped")
        check(accountsPeer.codexHistories.count == 1 && accountsPeer.codexHistories[0].2.daily["2026-09-25"] == 150,
              "Peer Codex account history is parsed")
        let peerCodexCache = AccountCache(preferences: preferences, key: "peerCodexTest")
        let (peerEmail, peerAccountType, peerUsage, peerDate) = accountsPeer.codexHistories[0]
        peerCodexCache.mergePeerTokenUsage(peerUsage, account: peerEmail, accountType: peerAccountType, at: peerDate)
        peerCodexCache.mergePeerTokenUsage(peerUsage, account: peerEmail, accountType: peerAccountType, at: peerDate)
        check(peerCodexCache.accounts.first?.tokenUsage?.daily["2026-09-25"] == 150,
              "Repeated peer snapshots never double count account-wide history")
        let claudeCache = AccountCache(preferences: preferences, key: "claudeTest")
        let (_, report, date) = accountsPeer.accounts[0]
        claudeCache.record(report, at: date, device: "desktop")
        check(claudeCache.accounts.first?.device == "desktop" && claudeCache.accounts.first?.entries.first?.window.usedPercent == 94
              && claudeCache.accounts.first?.accountType == "claude_for_teams" && claudeCache.accounts.first?.workspace == "Work team",
              "Claude peer login retains authoritative account type and workspace")
        claudeCache.record(UsageReport(entries: report.entries, account: "pc@example.com"), at: date.addingTimeInterval(-60), device: "desktop")
        check(claudeCache.accounts.count == 2
              && claudeCache.accounts.contains { $0.updatedAt == date && $0.workspace == "Work team" }
              && claudeCache.accounts.contains { $0.workspace == nil },
              "An older unidentified peer reading cannot overwrite the known workspace")
        check(ClaudeCredentials.accountEmail() == nil || ClaudeCredentials.accountEmail()?.contains("@") == true, "Account email is optional")
        let identity = ClaudeCredentials.identity(from: Data(#"{"oauthAccount":{"emailAddress":"work@example.com","organizationType":"claude_for_teams","organizationName":"Work team"}}"#.utf8))
        check(identity?.email == "work@example.com" && identity?.accountType == "claude_for_teams"
              && identity?.workspace == "Work team", "Claude account metadata is preserved without inferring a tier from email")
        store.allDevices = false
        check(store.daily(enabled: [.claude])["2026-09-26"] == 100, "This Mac only")

        // Fine burn buckets: 5-minute keys, aggregated to 15 minutes, by model or provider.
        let base = Date()
        let aligned = Date(timeIntervalSince1970: (base.timeIntervalSince1970 / 900).rounded(.down) * 900 - 3_600)
        var fineLedger = ActivityLedger()
        fineLedger.add(aligned.addingTimeInterval(60), model: "claude-opus-5-5", TokenCounts(output: 10), now: base)
        fineLedger.add(aligned.addingTimeInterval(400), model: "claude-opus-5-5", TokenCounts(output: 5), now: base)
        fineLedger.add(aligned.addingTimeInterval(700), model: "claude-haiku-4-5", TokenCounts(output: 7), now: base)
        fineLedger.add(base.addingTimeInterval(-50 * 3_600), model: "claude-opus-5-5", TokenCounts(output: 99), now: base)
        check(fineLedger.fine.count == 3 && fineLedger.fine[fineKey(aligned)]?["claude-opus-5-5"] == 10, "5-minute buckets within 48 h only")
        store.load(local: syntheticDayLedgers([.claude: fineLedger]), cursor: ActivityLedger())
        let byModel = store.burnBars(enabled: [.claude], since: aligned.addingTimeInterval(-60), bucketMinutes: 15, byModel: true)
        check(byModel.count == 2 && byModel.first { $0.series == "claude-opus-5-5" }?.tokens == 15 && byModel.allSatisfy { $0.start == aligned },
              "15-minute buckets by model")
        let byProvider = store.burnBars(enabled: [.claude], since: aligned.addingTimeInterval(-60), bucketMinutes: 15, byModel: false)
        check(byProvider.count == 1 && byProvider[0].tokens == 22 && byProvider[0].series == "Claude", "By provider")
    }

    @MainActor static func featureTests() throws {
        func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
        let partial = localCoverageSummary([.codex: "Unreadable log directory", .claude: "Unreadable log metadata"],
                                           providers: [.codex, .claude, .cursor])
        check(partial == "Codex: Unreadable log directory; Claude: Unreadable log metadata",
              "One coverage notice preserves each affected source and reason")
        check(localCoverageSummary([:], providers: [.codex]) == nil, "No false partial coverage notice")
        let read = Date(timeIntervalSince1970: 1_790_445_600)
        let observed = [read.addingTimeInterval(-900): Int64(80)]
        let unknownTotals = burnKnownTotals(observed, since: read.addingTimeInterval(-900),
                                             now: read.addingTimeInterval(900), seconds: 300, knownThrough: nil)
        let knownTotals = burnKnownTotals(observed, since: read.addingTimeInterval(-900),
                                           now: read.addingTimeInterval(900), seconds: 300, knownThrough: read)
        check(unknownTotals.count == 1 && unknownTotals.values.first == 80,
              "Unknown interval retains measured bars without manufacturing idle zeros")
        check(knownTotals[read] == 0 && knownTotals[read.addingTimeInterval(300)] == nil,
              "Complete read fills only through its own timestamp")
        // Dated and undated model aliases must share one legend key and stack.
        let bucket = Date(timeIntervalSince1970: 1_790_445_600)
        let aliases = BurnModelSeries([
            .init(start: bucket, series: "claude-sonnet-4-5", provider: .claude, tokens: 100),
            .init(start: bucket, series: "claude-sonnet-4-5-20250929", provider: .claude, tokens: 200)
        ])
        check(aliases.names == ["Sonnet 4.5"], "Aliases have one unique legend identity")
        check(aliases.bars.count == 1 && aliases.bars[0].tokens == 300, "Alias tokens combine without loss")
        let ranked = BurnModelSeries([
            .init(start: bucket, series: "claude-sonnet-4-5", provider: .claude, tokens: 100),
            .init(start: bucket, series: "claude-sonnet-4-5-20250929", provider: .claude, tokens: 200),
            .init(start: bucket, series: "gpt-6-sol", provider: .codex, tokens: 250)
        ])
        check(ranked.names == ["Sonnet 4.5", "gpt-6-sol"], "Rank uses combined alias totals")
        let remainderSeries = BurnModelSeries([
            .init(start: bucket, series: "Codex unattributed", provider: .codex, tokens: 900),
            .init(start: bucket, series: "gpt-6-sol", provider: .codex, tokens: 10)
        ])
        check(remainderSeries.names == ["gpt-6-sol", ActivityRemainder(provider: .codex, reason: .accountTotalOnly).key] && remainderSeries.bars.map(\.tokens).reduce(0, +) == 910,
              "Accounting remainder stays separate from model ranks without losing tokens")
        // Old bursts cannot masquerade as current use or smooth across hours of inactivity.
        let end = bucket.addingTimeInterval(5 * 3_600)
        let timeline = burnBucketTotals([bucket: 100, end.addingTimeInterval(-3_600): 200],
                                       since: bucket, now: end, seconds: 300)
        check(timeline.count == 61 && timeline[end] == 0, "Idle current bucket is zero, not last burst")
        check(timeline.values.reduce(0, +) == 300, "Filling idle buckets preserves total tokens")
        let gap = bucket.addingTimeInterval(2 * 3_600)
        check([-300.0, 0, 300].allSatisfy { timeline[gap.addingTimeInterval($0)] == 0 },
              "Three-bucket smoothing remains zero between distant bursts")

        let morning = Calendar.current.startOfDay(for: read).addingTimeInterval(6 * 3_600)
        let midnight = Calendar.current.startOfDay(for: morning)
        check(burnPlotTime(midnight, minutes: 1440, now: morning) == midnight.addingTimeInterval(3 * 3_600),
              "Current daily marks stay inside elapsed morning time")
        check(burnPlotTime(read, minutes: 15, now: read.addingTimeInterval(60), fraction: 0.92) < read.addingTimeInterval(60),
              "Current bar ends before now even in the first half of a fine bucket")
        check(burnPlotTime(read, minutes: 15, now: read.addingTimeInterval(3_600)) == read.addingTimeInterval(450),
              "Completed bucket midpoint is unchanged")

        check(!quotaPaceKnown(RateLimitWindow(usedPercent: 0, windowDurationMins: 300, resetsAt: nil)),
              "An unstarted session without a reset cannot create an even-pace reference")

        // Long burn ranges use retained daily history and independent valid resolutions.
        check(TokenBurnChart.Range.month.resolution(0) == 1440 && TokenBurnChart.Range.quarter.resolution(60) == 60,
              "Long ranges default daily and allow retained hourly observations with separate coverage")
        check(TokenBurnChart.Range.sixHours.resolution(1440) == 5,
              "A six-hour view cannot silently expand to a whole calendar day")
        check(TokenBurnChart.Range.day.resolution(60) == 60 && TokenBurnChart.Range.week.resolution(1440) == 1440,
              "Granularity can be selected independently of range")
        var eastern = Calendar(identifier: .gregorian)
        eastern.timeZone = TimeZone(identifier: "America/New_York")!
        let dstStart = eastern.date(from: DateComponents(year: 2026, month: 10, day: 31))!
        let dstEnd = eastern.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 12))!
        let dstDays = burnBucketTotals([dstStart: 10], since: dstStart, now: dstEnd, seconds: 86_400, calendar: eastern).keys.sorted()
        check(dstDays.count == 3 && dstDays[2].timeIntervalSince(dstDays[1]) == 25 * 3_600,
              "Daily burn buckets follow local calendar days through DST")

        // Activity range selects calendar days; stack splits preserve day totals and colors.
        let activityNow = Date(timeIntervalSince1970: 1_790_445_600)
        let dailySplit: [DayKey: [String: Int64]] = [
            dayKey(activityNow): ["Sonnet 4.5": 100, "gpt-6-sol": 50],
            dayKey(daysAgo(10, from: activityNow)): ["Sonnet 4.5": 200],
            dayKey(daysAgo(60, from: activityNow)): ["gpt-6-sol": 300],
            dayKey(daysAgo(95, from: activityNow)): ["old": 900],
        ]
        let weekBars = ActivityBarData(breakdown: dailySplit, now: activityNow, days: 7)
        let monthBars = ActivityBarData(breakdown: dailySplit, now: activityNow, days: 30)
        let quarterBars = ActivityBarData(breakdown: dailySplit, now: activityNow, days: 90)
        check(weekBars.rows.count == 7 && monthBars.rows.count == 30 && quarterBars.rows.count == 90,
              "Activity graph changes its day count with each range")
        check(weekBars.total == 150 && monthBars.total == 350 && quarterBars.total == 650,
              "Activity graph changes its data with each range")
        check(weekBars.slots == monthBars.slots && monthBars.slots == quarterBars.slots,
              "Model colors survive range changes")
        check(weekBars.rows.last?.values.count == 2, "Daily bars retain both colored segments")
        check(ActivityBarData(breakdown: [:], now: activityNow, days: 7).summary == "No report",
              "Unknown empty intervals never show zero totals")
        check(weekBars.summary.contains("observed"), "Partial daily totals are labeled observed")

        // Projects
        check(projectName(cwd: "/Users/me/Developer/ExampleProject") == "ExampleProject", "Folder name")
        check(projectName(cwd: "/Users/me/Developer/codex-meter/.claude/worktrees/agent-a08c6") == "codex-meter", "Worktree folds to repo")
        check(projectName(cwd: "C:\\Users\\Person\\ExampleProject") == "ExampleProject", "Windows path")
        check(projectName(cwd: "/Users/me") == "Home folder" && projectName(cwd: "C:\\Users\\Person") == "Home folder", "Home folder")
        check(projectName(cwd: "/tmp/scratch-2026-09-26-b199a4") == "Scratch sessions" && projectName(cwd: "") == nil, "Scratch and empty")
        var ledger = ActivityLedger()
        let now = Date()
        ledger.add(now, model: "m", TokenCounts(output: 10), now: now, project: "A")
        ledger.add(now, model: "m", TokenCounts(output: 30), now: now, project: "B")
        ledger.add(now, model: "m", TokenCounts(output: 5), now: now, project: "A")
        check(ledger.projectTotals(since: dayKey(now)).map(\.name) == ["B", "A"] && ledger.projectTotals(since: dayKey(now))[1].tokens == 15, "Project totals")

        // Plan value
        let table = try JSONDecoder().decode(ModelCapabilities.self, from: Data(#"""
        {"version":1,"as_of":"x","work_types":[],"models":[
          {"id":"claude-opus-5-5","provider":"claude","display":"Opus 5.5","aliases":["opus-5.5"],"scores":{},
           "benchmarks":{"price_usd_per_mtok_input":{"value":4,"source":"s"},"price_usd_per_mtok_output":{"value":20,"source":"s"}}},
          {"id":"no-price","provider":"codex","display":"X","scores":{}}]}
        """#.utf8))
        let price = table.price(for: "claude-opus-5-5")
        check(price == ModelPrice(input: 4, output: 20) && table.price(for: "Opus-5.5") == price && table.price(for: "claude-opus-5-5-20260922") == price,
              "Price by id, alias and dated id")
        check(table.price(for: "no-price") == nil && table.price(for: "unknown") == nil, "Unpriced models")
        let cost = price!.cost(TokenCounts(input: 1_000_000, output: 1_000_000, cacheRead: 10_000_000, cacheWrite: 1_000_000))
        check(abs(cost - 24) < 1e-9, "Cache categories without catalog rates remain unpriced")
        check(PlanPricing.monthlyUSD(.claude, plan: "Max 20x") == 200 && PlanPricing.monthlyUSD(.cursor, plan: "Pro+") == 60
              && PlanPricing.monthlyUSD(.codex, plan: "Pro Lite") == 100
              && PlanPricing.monthlyUSD(.claude, plan: "Pro (set manually)") == 20, "Plan prices, including corrected plans")
        let suite = "AIMeter.FeatureTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        var attributed = ActivityLedger()
        attributed.add(activityNow, model: "claude-sonnet-4-5", TokenCounts(output: 100), now: activityNow, project: "Repo A")
        attributed.add(activityNow, model: "claude-sonnet-4-5-20250929", TokenCounts(output: 50), now: activityNow)
        store.load(local: syntheticDayLedgers([.claude: attributed]), cursor: ActivityLedger())
        let modelSplit = store.dailyBreakdown(enabled: [.claude], split: .models)
        check(modelSplit[dayKey(activityNow)]?["Sonnet 4.5"] == 150, "Activity aliases share a segment")
        let projectSplit = store.dailyBreakdown(enabled: [.claude], split: .projects)
        check(projectSplit[dayKey(activityNow)]?["Repo A"] == 100 && projectSplit[dayKey(activityNow)]?[ActivityRemainder(provider: .claude, reason: .projectNotRecorded).key] == 50,
              "Missing project attribution remains visible without inventing a project")
        attributed.add(daysAgo(60, from: activityNow), model: "claude-sonnet-4-5", TokenCounts(output: 250), now: activityNow)
        store.load(local: syntheticDayLedgers([.claude: attributed]), cursor: ActivityLedger())
        let monthBurn = store.burnBars(enabled: [.claude], since: Calendar.current.startOfDay(for: daysAgo(29, from: activityNow)),
                                      bucketMinutes: 1440, byModel: false)
        let quarterBurn = store.burnBars(enabled: [.claude], since: Calendar.current.startOfDay(for: daysAgo(89, from: activityNow)),
                                        bucketMinutes: 1440, byModel: true)
        check(monthBurn.reduce(0) { $0 + $1.tokens } == 150 && quarterBurn.reduce(0) { $0 + $1.tokens } == 400,
              "Monthly and quarterly burn use daily history older than hourly retention")

        var claude = ActivityLedger()
        claude.add(day: dayKey(now), model: "claude-opus-5-5", TokenCounts(output: 1_000_000))
        claude.add(day: dayKey(now), model: "mystery", TokenCounts(output: 7))
        var cursor = ActivityLedger()
        cursor.add(day: dayKey(now), model: "grok-bot-default", TokenCounts(output: 1, cents: 250))
        store.load(local: syntheticDayLedgers([.claude: claude]), cursor: syntheticDayLedger(cursor))
        let value = store.value(enabled: [.claude, .cursor], since: dayKey(now), days: 30, capabilities: table,
                                plans: [.claude: "Max 20x", .cursor: "Pro+"])
        check(abs((value.byProvider[.claude] ?? 0) - 20) < 1e-9 && value.byProvider[.cursor] == nil, "Unpriced Cursor identifiers cannot use charged cents as API value")
        check(value.unpricedTokens == 8 && Set(value.unpricedModels) == ["mystery", "grok-bot-default"], "Unpriced tracked separately from reported charges")
        check(value.planCost.isEmpty && value.multiple == nil, "Combined logs do not identify subscription spend")
        store.scope = .cursor
        let cursorValue = store.value(enabled: [.cursor], since: dayKey(now), days: 30, capabilities: table,
                                      plans: [.cursor: "Pro+"])
        check(cursorValue.planCost.isEmpty && cursorValue.multiple == nil,
              "Cursor event ownership does not establish a historical paying plan or subscription ratio")

        // Disabled alert kinds must not consume their once-only delivery keys.
        var disabledEngine = AlertEngine()
        let exhaustedAt = Date(timeIntervalSince1970: 1_790_000_000)
        let exhaustedReset = exhaustedAt.addingTimeInterval(3_600).timeIntervalSince1970
        let exhaustedWindow = RateLimitWindow(usedPercent: 100, windowDurationMins: 300, resetsAt: exhaustedReset)
        let exhaustedInput = AlertInput(windows: [
            .init(provider: .claude, id: "claude/session", label: "5 hours", used: 100, resetsAt: exhaustedReset,
                  runway: Runway(window: exhaustedWindow, now: exhaustedAt), bonus: false)
        ])
        check(disabledEngine.evaluate(exhaustedInput, now: exhaustedAt, enabled: []).isEmpty && disabledEngine.sent.isEmpty,
              "Disabled exhausted-runway alerts do not record a sent key")
        check(disabledEngine.primed && !disabledEngine.lastWindows.isEmpty,
              "Disabled alerts still learn the latest window state")
        let enabledAlerts = disabledEngine.evaluate(exhaustedInput, now: exhaustedAt.addingTimeInterval(60), enabled: [.runway])
        check(enabledAlerts.map(\.kind) == [.runway] && disabledEngine.sent.count == 1,
              "Enabling runway alerts delivers an existing exhausted window once")
        check(disabledEngine.evaluate(exhaustedInput, now: exhaustedAt.addingTimeInterval(120), enabled: [.runway]).isEmpty,
              "The enabled exhausted-runway alert remains deduplicated")

        // Alerts
        var engine = AlertEngine()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        func window(used: Double, resets: Double, runwayUsed: Double? = nil) -> AlertInput.Window {
            let w = RateLimitWindow(usedPercent: runwayUsed ?? used, windowDurationMins: 300, resetsAt: resets)
            return .init(provider: .claude, id: "claude/session", label: "5 hours", used: used, resetsAt: resets,
                         runway: Runway(window: w, now: start), bonus: false)
        }
        let reset1 = start.timeIntervalSince1970 + 3 * 3_600
        var input = AlertInput(windows: [window(used: 80, resets: reset1)])
        input.promotions = [Promotion(id: "p1", provider: .claude, kind: .credit, title: "Usage credit", value: "$250 unused")]
        var alerts = engine.evaluate(input, now: start)
        check(alerts.isEmpty, "Window-average arithmetic does not trigger predictive alerts")
        check(engine.evaluate(input, now: start.addingTimeInterval(60)).isEmpty, "Each alert fires once")
        input.promotions.append(Promotion(id: "p2", provider: .claude, kind: .reset, title: "Banked reset", value: "Apply in settings",
                                          expires: start.addingTimeInterval(24 * 3_600)))
        alerts = engine.evaluate(input, now: start.addingTimeInterval(120))
        check(alerts.map(\.key) == ["promo|p2", "expiring|p2"], "New promotion and its expiry")
        input.windows = [window(used: 3, resets: reset1 + 5 * 3_600)]
        alerts = engine.evaluate(input, now: start.addingTimeInterval(180))
        check(alerts.map(\.kind) == [.resets] && alerts[0].body == "97% available again.", "Reset after heavy use")
        input.windows = [.init(provider: .cursor, id: "cursor/plan", label: "Billing cycle", used: 100, resetsAt: reset1,
                               runway: Runway(window: RateLimitWindow(usedPercent: 100, windowDurationMins: 300, resetsAt: reset1), now: start), bonus: true)]
        input.claudeSignInNeeded = true
        alerts = engine.evaluate(input, now: start.addingTimeInterval(240))
        check(alerts.map(\.kind) == [.signIn], "Bonus usage is never 'used up'; sign-in alert once a day")
    }
}
