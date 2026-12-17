import AppKit

/// Synthetic readings only: no network, account data or real history.
@main
struct ChartResetsTests {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        let range = now.addingTimeInterval(-day)...now

        // Retained readings across one passed deadline and one drop become drawn events; the
        // current reading's next deadline is listed as upcoming, never drawn before it happens.
        let deadline = now.addingTimeInterval(-6 * 3_600)
        let window = RateLimitWindow(usedPercent: 20, windowDurationMins: 300, resetsAt: now.timeIntervalSince1970 + 2 * 3_600)
        let samples = [
            BurnHistory.Sample(time: now.addingTimeInterval(-10 * 3_600), used: 70, resetsAt: deadline.timeIntervalSince1970),
            BurnHistory.Sample(time: now.addingTimeInterval(-8 * 3_600), used: 85, resetsAt: deadline.timeIntervalSince1970),
            BurnHistory.Sample(time: now.addingTimeInterval(-5 * 3_600), used: 5, resetsAt: window.resetsAt),
            BurnHistory.Sample(time: now.addingTimeInterval(-3_600), used: 20, resetsAt: window.resetsAt),
        ]
        let history = BurnHistory.DisplayHistory(verified: samples, legacyAccount: [], providerReference: [])
        let markers = QuotaResetTimeline.markers(history: history, window: window, observedAt: now.addingTimeInterval(-60),
                                                 range: range, now: now)
        let events = ChartResets.events(provider: .codex, label: "5 hours", windowDurationMins: 300, markers: markers, range: range)
        precondition(events.contains { $0.kind == .reported(upcoming: false) && $0.time == deadline }, "The passed deadline is drawn: \(events)")
        precondition(events.contains { $0.kind == .usageDrop }, "The lower reading is drawn as a drop")
        precondition(!events.contains(where: \.isUpcoming), "Nothing after now is drawn")
        precondition(events == events.sorted { $0.time < $1.time }, "Drawn in time order")

        let upcoming = ChartResets.upcoming(provider: .codex, label: "5 hours", resetsAt: window.resetsAt, now: now)
        precondition(upcoming?.isUpcoming == true && upcoming?.time == Date(timeIntervalSince1970: window.resetsAt!))
        precondition(ChartResets.upcoming(provider: .codex, label: "Week", resetsAt: now.timeIntervalSince1970 - 1, now: now) == nil,
                     "A passed deadline is not upcoming")
        precondition(ChartResets.upcoming(provider: .codex, label: "Week", resetsAt: .infinity, now: now) == nil)

        // The summary names each provider's soonest reset, soonest first.
        let claudeWeek = ChartResets.upcoming(provider: .claude, label: "Week", resetsAt: now.timeIntervalSince1970 + 3 * day, now: now)!
        let codexWeek = ChartResets.upcoming(provider: .codex, label: "Week", resetsAt: now.timeIntervalSince1970 + 5 * day, now: now)!
        let summary = ChartResets.upcomingSummary([codexWeek, claudeWeek, upcoming!], now: now)!
        precondition(summary.hasPrefix("Next resets: Codex 5 hours "), summary)
        precondition(summary.contains("(in 2 h)") && summary.contains("Claude Week"), summary)
        precondition(!summary.contains("Codex Week"), "One entry per provider, the soonest: \(summary)")
        precondition(ChartResets.upcomingSummary(events, now: now) == nil, "No summary without an upcoming reset")

        // Universal resets draw for visible providers inside the range; a deadline at the same
        // moment collapses into one rule.
        let announced = UniversalReset(id: "x", provider: .codex, date: deadline, note: "", url: nil)
        let hidden = UniversalReset(id: "y", provider: .claude, date: now.addingTimeInterval(-3_600), note: "", url: nil)
        let old = UniversalReset(id: "z", provider: .codex, date: now.addingTimeInterval(-3 * day), note: "", url: nil)
        let universal = ChartResets.universal([announced, hidden, old], enabled: [.codex], range: range)
        precondition(universal.map(\.id) == [ChartResetEvent(provider: .codex, label: "", time: deadline, kind: .universal).id], "\(universal)")
        let drawn = ChartResets.drawn(events + universal + [upcoming!], now: now)
        precondition(drawn.filter { $0.time == deadline }.count == 1, "One rule per moment and provider")
        precondition(!drawn.contains(where: \.isUpcoming))

        // Long ranges leave short windows out; the Week and universal resets stay.
        let month = now.addingTimeInterval(-30 * day)...now
        precondition(ChartResets.events(provider: .codex, label: "5 hours", windowDurationMins: 300, markers: markers, range: month).isEmpty)
        precondition(ChartResets.showsWindow(10_080, range: month) && ChartResets.showsWindow(300, range: range))
        precondition(ChartResets.showsWindow(nil, range: range) && !ChartResets.showsWindow(nil, range: month))

        // The chart stays bounded however much history is retained.
        var many: [QuotaResetTimeline.Marker] = []
        var dense: [BurnHistory.Sample] = []
        for index in 0..<60 {
            let reset = now.addingTimeInterval(-Double(index) * 20 * 60)
            dense.append(BurnHistory.Sample(time: reset.addingTimeInterval(-600), used: 50, resetsAt: reset.timeIntervalSince1970))
        }
        many = QuotaResetTimeline.markers(history: .init(verified: dense.sorted { $0.time < $1.time }, legacyAccount: [], providerReference: []),
                                          window: RateLimitWindow(usedPercent: 50, windowDurationMins: 300, resetsAt: nil),
                                          observedAt: now, range: range, now: now)
        precondition(many.count > ChartResets.perWindowLimit, "Fixture produces more deadlines than the limit: \(many.count)")
        let bounded = ChartResets.events(provider: .codex, label: "5 hours", windowDurationMins: 300, markers: many, range: range)
        precondition(bounded.count == ChartResets.perWindowLimit && bounded.last!.time == many.map(\.time).max()!, "Newest marks survive")

        // Hover picks the nearest drawn event only within half a bucket.
        precondition(ChartResets.nearest(drawn, to: deadline.addingTimeInterval(100), bucketMinutes: 15)?.time == deadline)
        precondition(ChartResets.nearest(drawn, to: deadline.addingTimeInterval(1_000), bucketMinutes: 15) == nil)

        // Text forms stay short and name the provider.
        precondition(upcoming!.summary(now: now).hasPrefix("Codex 5 hours resets "), upcoming!.summary(now: now))
        precondition(universal[0].summary(now: now).hasPrefix("Codex reset for everyone "))
        precondition(ChartResetEvent.duration(90) == "2 min" && ChartResetEvent.duration(3_600) == "1 h")
        precondition(ChartResetEvent.duration(5 * 3_600 + 60) == "5 h 1 min" && ChartResetEvent.duration(2 * day + 3 * 3_600) == "2 d 3 h")
        // A failed live read keeps every provider charted from its newest saved reading, not only
        // Codex and Claude. A reading newer than now or without windows is never drawn.
        let saved = [UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main", window: window)]
        let older = now.addingTimeInterval(-2 * 3_600), newer = now.addingTimeInterval(-600)
        let codexSaved = [CachedAccount(email: "a@example.test", plan: "Plus", entries: saved, availableResetCount: nil, updatedAt: older),
                          CachedAccount(email: "b@example.test", plan: "Pro", entries: saved, availableResetCount: nil, updatedAt: newer),
                          CachedAccount(email: "c@example.test", plan: "Pro", entries: saved, availableResetCount: nil,
                                        updatedAt: now.addingTimeInterval(60))]
        let identity = ProviderAccountIdentity(cursorSubject: "synthetic-issuer|chart")!
        var cursorSaved = RetainedCursorAccount(identity: identity, plan: "Pro", entries: saved, updatedAt: newer)
        cursorSaved.sourceUnavailable = true
        let label = "Gemini Pro (High)"
        let allowance = UsageEntry(id: AntigravityUsage.modelID(label), bucketId: "antigravity", bucketName: "Antigravity",
            window: RateLimitWindow(usedPercent: 40, windowDurationMins: nil, resetsAt: window.resetsAt, periodName: label))
        let antigravitySaved = RetainedAntigravityAccount(report: UsageReport(entries: [allowance], plan: "Pro", account: "g@example.test"),
                                                          at: newer)!
        func source(_ provider: Provider) -> (report: UsageReport, observedAt: Date?)? {
            ChartSource.saved(provider, codex: codexSaved, claude: [], cursor: [cursorSaved],
                              antigravity: [antigravitySaved], now: now)
        }
        precondition(source(.codex)?.report.account == "b@example.test" && source(.codex)?.observedAt == newer,
                     "Codex charts its newest saved reading that is not in the future")
        precondition(source(.claude) == nil, "No saved Claude reading leaves nothing to chart")
        precondition(source(.cursor)?.report.accountIdentity == identity && source(.cursor)?.observedAt == newer &&
                     source(.cursor)?.report.sourceUnavailable == true, "Cursor stays charted after a failed read, marked out of date")
        precondition(source(.antigravity)?.report.account == "g@example.test" &&
                     source(.antigravity)?.report.entries.first?.window.resetsAt != nil, "Antigravity stays charted after a failed read")
        precondition(ChartSource.saved(.cursor, codex: [], claude: [], cursor: [cursorSaved], antigravity: [],
                                       now: older) == nil, "A saved reading newer than now is not charted")

        print("Chart resets: deadlines and drops draw bounded, upcoming resets are listed, universal resets mark visible providers, failed reads keep saved charts")
    }
}
