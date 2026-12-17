import AppKit
import SwiftUI

@main
struct MeterPanelTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        var dateCalendar = Calendar(identifier: .gregorian)
        dateCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let dateNow = Date(timeIntervalSince1970: 1_800_000_000)
        precondition(postDateLabel(dateNow, now: dateNow, calendar: dateCalendar) == "Today")
        precondition(postDateLabel(dateNow.addingTimeInterval(-86400), now: dateNow, calendar: dateCalendar) == "Yesterday")
        precondition(postDateLabel(dateNow.addingTimeInterval(-172800), now: dateNow, calendar: dateCalendar) != "Yesterday")

        // Synthetic preferences and data only: no network, account data or real post text.
        let suite = "AIMeter.SyntheticPanel"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let feedNow = Date()
        var previewFeeds: [UpdateSource: UpdateFeedState] = [:]
        for source in UpdateSource.allCases {
            let path: String = switch source {
            case .claudeCode: "https://github.com/anthropics/claude-code/releases/tag/v2.0.0"
            case .codex: "https://github.com/openai/codex/releases/tag/rust-v0.1.0"
            case .cursor: "https://cursor.com/changelog/preview"
            case .antigravity: "https://antigravity.google/blog/preview"
            }
            var state = UpdateFeedState()
            state.accept((0..<4).map { index in
                ProductUpdate(id: "\(source.rawValue)-\(index)", source: source,
                              title: index == 0 ? "New model and workflow tools" : "Release \(index)",
                              summary: "A short official update summary for this provider.",
                              detail: "The full official entry explains the new behavior and details.",
                              date: feedNow.addingTimeInterval(-Double(index) * 86_400),
                              url: URL(string: path)!, category: index == 0 ? "Model" : nil)
            }, at: feedNow)
            if source == .claudeCode { state.lastSuccess = feedNow.addingTimeInterval(-2 * 86_400) }
            if source == .cursor { state.reject(at: feedNow) }
            if source == .antigravity { state.items = [] }
            previewFeeds[source] = state
        }
        let officialUpdates = OfficialUpdates(cacheURL: nil, initialStates: previewFeeds,
                                              fetch: { _ in throw URLError(.notConnectedToInternet) })
        let activity = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences,
                                     cacheDirectory: nil)
        let store = MeterStore(preferences: preferences, activity: activity, burn: BurnHistory(url: nil),
                               officialUpdates: officialUpdates)
        store.enabled = [.codex]
        let codex = store.meter(.codex)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        store.now = now
        codex.updatedAt = now
        store.enabled = [.codex, .antigravity]
        precondition(store.updatedAt == now, "An unread provider does not erase a successful refresh date")
        precondition(store.refreshHelp.contains("Waiting for Antigravity"), "Refresh help names the unread provider")
        store.enabled = [.codex]
        let quota = #""rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1800003600}}"#
        func snapshot(_ metadata: String, quotaFields: String? = nil) throws -> UsageReport {
            try UsageSnapshot(data: Data(("{" + (quotaFields ?? quota) + metadata + "}").utf8)).report
        }
        let positive = try snapshot(#", "rateLimitResetCredits":{"availableCount":3}"#)
        codex.report = positive
        let historyDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: historyDirectory) }
        let historyURL = historyDirectory.appendingPathComponent("burn-history.plist")
        let recordedBurn = BurnHistory(url: historyURL)
        defer { recordedBurn.flush() }
        recordedBurn.record(.codex, report: positive, at: now)
        let changed = try snapshot("", quotaFields:
            #""rateLimits":{"primary":{"usedPercent":30,"windowDurationMins":300,"resetsAt":1800003600}}"#)
        recordedBurn.record(.codex, report: changed, at: now.addingTimeInterval(30))
        recordedBurn.flush()
        precondition(BurnHistory(url: historyURL).current(.codex, window: changed.entries[0]).count == 2,
                     "A changed burn sample survives restart even within one minute")
        let snapshotURL = historyDirectory.appendingPathComponent("snapshot.json")
        try FileManager.default.createDirectory(at: snapshotURL, withIntermediateDirectories: true)
        let snapshotWriter = SnapshotWriter(url: snapshotURL)
        func waitForSnapshot() {
            var completed = false
            Task { @MainActor in
                await snapshotWriter.waitForWritesForTests()
                completed = true
            }
            while !completed { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        snapshotWriter.writeIfChanged(store, now: now)
        waitForSnapshot()
        try FileManager.default.removeItem(at: snapshotURL)
        snapshotWriter.writeIfChanged(store, now: now.addingTimeInterval(1))
        waitForSnapshot()
        precondition((try? Data(contentsOf: snapshotURL)) != nil, "Failed snapshot write retries unchanged data immediately")
        try FileManager.default.removeItem(at: snapshotURL)
        snapshotWriter.writeIfChanged(store, now: now.addingTimeInterval(2))
        waitForSnapshot()
        precondition((try? Data(contentsOf: snapshotURL)) != nil, "Deleted snapshot is restored immediately without data changes")
        precondition(store.seats[.codex]?.count == 1)
        codex.updatedAt = now.addingTimeInterval(-601)
        precondition(store.seats[.codex] == nil, "Stale live quota cannot be recommended")
        codex.updatedAt = now
        store.now = now.addingTimeInterval(3_601)
        codex.updatedAt = store.now
        precondition(store.seats[.codex] == nil, "Passed reset cannot be recommended before a new read")
        store.now = now
        codex.updatedAt = now
        precondition(codex.resetAvailabilityText == "3 available")
        precondition(codex.statusResetCount == 3)
        codex.error = "Could not read usage limits. Try again shortly."
        precondition(codex.resetAvailabilityText == "3 · Out of date")
        precondition(codex.statusResetCount == nil)
        codex.error = nil
        codex.updatedAt = now.addingTimeInterval(-601)
        precondition(codex.resetAvailabilityText == "3 · Out of date")
        precondition(codex.statusResetCount == nil)
        codex.updatedAt = now
        store.now = now.addingTimeInterval(3601)
        codex.updatedAt = store.now
        precondition(codex.resetPending)
        precondition(codex.resetAvailabilityText == "3 available", "Quota reset pending is not credit staleness")
        store.now = now
        codex.updatedAt = now

        let hoverState = HoverDetailsState()
        hoverState.hover(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.22))
        precondition(hoverState.presented && !hoverState.pinned, "Hover previews details without pinning")
        hoverState.hover(false)
        hoverState.hover(true, panel: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.36))
        precondition(hoverState.presented, "Moving into the preview keeps it open")
        hoverState.togglePin()
        hoverState.hover(false, panel: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.36))
        precondition(hoverState.presented && hoverState.pinned, "Pinned details survive pointer exit")
        hoverState.togglePin()
        precondition(!hoverState.presented && !hoverState.pinned, "Clicking a pinned trigger closes details")
        hoverState.hover(false, panel: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.36))
        precondition(!hoverState.presented, "A delayed panel exit cannot reopen explicitly closed details")

        let plotNow = Date(timeIntervalSince1970: 1_800_000_000)
        func point(_ seconds: Double, _ used: Double, _ reset: Double) -> BurnHistory.Sample {
            .init(time: plotNow.addingTimeInterval(seconds), used: used, resetsAt: reset)
        }
        let retainedPlot = BurnHistory.DisplayHistory(verified: [
            point(-9_000, 80, plotNow.timeIntervalSince1970 - 6_200), point(-8_700, 85, plotNow.timeIntervalSince1970 - 6_200),
            point(-6_000, 5, plotNow.timeIntervalSince1970 + 11_800),
            point(-5_700, 10, plotNow.timeIntervalSince1970 + 11_800), point(-1_000, 30, plotNow.timeIntervalSince1970 + 11_800)
        ], legacyAccount: [], providerReference: [])
        let plotPoints = quotaHistoryPoints(retainedPlot, windowDurationMins: 300)
        precondition(plotPoints.count == 5, "Prior reset observations must remain visible")
        let resetPlot = QuotaResetTimeline.markers(history: retainedPlot,
            window: RateLimitWindow(usedPercent: nil, windowDurationMins: 300, resetsAt: nil),
            observedAt: plotNow, range: plotNow.addingTimeInterval(-9_000)...plotNow, now: plotNow)
        precondition(resetPlot.count == 2 && Set(resetPlot.map(\.kind)) == [.reportedReset, .usageDrop],
                     "The graph must distinguish a reported deadline from the later observed usage drop")
        precondition(plotPoints[0].segment == plotPoints[1].segment, "Nearby readings connect")
        precondition(plotPoints[1].segment != plotPoints[2].segment, "A refill cannot be drawn as consumption")
        precondition(plotPoints[3].segment != plotPoints[4].segment, "Unobserved gaps stay disconnected")
        precondition(quotaHistoryPoints(retainedPlot, windowDurationMins: 300, accountIdentified: false).allSatisfy { $0.provenance == "Provider" },
                     "Unidentified provider readings must not be labeled account history")
        let slidingPlot = BurnHistory.DisplayHistory(verified: [point(-900, 10, 100), point(-600, 20, 200), point(-300, 30, 300)], legacyAccount: [], providerReference: [])
        precondition(Set(quotaHistoryPoints(slidingPlot, windowDurationMins: nil).map(\.segment)).count == 1,
                     "Unknown-duration sliding resets retain a connected observed trajectory")

        let resetHistory = BurnHistory(url: nil)
        func resetReport(_ used: Double) -> UsageReport {
            .init(entries: [.init(id: "main/session", bucketId: "main", bucketName: "Main",
                window: .init(usedPercent: used, windowDurationMins: 300, resetsAt: plotNow.addingTimeInterval(7_200).timeIntervalSince1970))],
                plan: "Team", account: "reset@example.test")
        }
        resetHistory.record(.codex, report: resetReport(70), at: plotNow.addingTimeInterval(-1_200))
        let lowerReport = resetReport(10)
        resetHistory.record(.codex, report: lowerReport, at: plotNow)
        let resetEntry = lowerReport.entries[0]
        let cycleHistory = resetHistory.displayHistory(.codex, window: resetEntry, report: lowerReport, observedAt: plotNow)
        let retainedResetHistory = resetHistory.retainedHistory(.codex, window: resetEntry, report: lowerReport, observedAt: plotNow, now: plotNow)
        precondition(cycleHistory.verified.count == 1 && retainedResetHistory.verified.count == 2,
                     "Current-run plotting intentionally removes the pre-drop point")
        let resetCycle = QuotaBurnChart(provider: .codex, label: "Session", entry: resetEntry,
            samples: cycleHistory.verified, resetHistory: retainedResetHistory, now: plotNow, observedAt: plotNow,
            forecast: CadenceForecast.make(window: resetEntry.window, hours: [], now: plotNow), compact: true)
        precondition(resetCycle.resetEvidence.contains { $0.kind == .usageDrop && $0.usedBefore == 70 && $0.usedAfter == 10 },
                     "Current-cycle reset markers must use retained evidence, not only the post-drop plotting run")
        precondition(resetCycle.resetEvidence.first { $0.kind == .usageDrop }!.accessibleEvidence.contains("Between"),
                     "Compact and full graph rules expose the observation interval to accessibility")

        let coverageStart = burnBucketStart(plotNow.addingTimeInterval(-3_600), minutes: 15)
        let supported = ActivityCoverageAssessment(knownThrough: nil, problems: ["Older detail missing"], intervals: [
            ActivityCoverageInterval(since: coverageStart, through: coverageStart.addingTimeInterval(1_800)),
            ActivityCoverageInterval(since: coverageStart.addingTimeInterval(2_700), through: coverageStart.addingTimeInterval(3_600))
        ])
        let runs = burnCoveredRuns(since: coverageStart, now: coverageStart.addingTimeInterval(3_600), minutes: 15, coverage: supported)
        precondition(runs[coverageStart] == runs[coverageStart.addingTimeInterval(900)], "Verified adjacent buckets share a line")
        precondition(runs[coverageStart.addingTimeInterval(1_800)] == nil, "Unknown buckets must not become zeros")
        precondition(runs[coverageStart.addingTimeInterval(2_700)] != runs[coverageStart], "Later verified intervals remain separate")

        for width in [260, 680] {
            let graph = NSHostingView(rootView: QuotaHistoryChart(provider: .claude, label: "Session", display: retainedPlot,
                now: plotNow, observedAt: plotNow, saved: false, windowDurationMins: 300)
                .frame(width: CGFloat(width)).padding(12).background(Color(white: 0.12)).environment(\.colorScheme, .dark))
            graph.appearance = NSAppearance(named: .darkAqua)
            graph.frame = NSRect(origin: .zero, size: graph.fittingSize)
            graph.layoutSubtreeIfNeeded()
            let bitmap = graph.bitmapImageRepForCachingDisplay(in: graph.bounds)!
            graph.cacheDisplay(in: graph.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/quota-history-\(width).png"))
        }

        func render(_ name: String, appearance: NSAppearance.Name = .aqua) throws {
            let view = NSHostingView(rootView: MeterPanel(store: store)
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                .background(Color(nsColor: .windowBackgroundColor)).defaultAppStorage(preferences))
            view.appearance = NSAppearance(named: appearance)
            view.sizingOptions = [.intrinsicContentSize]
            // Match StatusPanel's window-backed layout without presenting synthetic UI.
            // MeterPanel measures its scroll content through an asynchronous preference;
            // capturing the first fittingSize can center the taller result outside the bitmap.
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1, height: 1),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer { window.contentView = nil; window.close() }
            var previousSize = NSSize.zero
            var stablePasses = 0
            for _ in 0..<12 {
                view.layoutSubtreeIfNeeded()
                let fitting = view.fittingSize
                let size = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
                precondition(size.width > 0 && size.height > 0)
                window.setContentSize(size)
                view.frame = NSRect(origin: .zero, size: size)
                RunLoop.main.run(until: Date().addingTimeInterval(0.025))
                stablePasses = size == previousSize ? stablePasses + 1 : 0
                previousSize = size
                if stablePasses >= 2 { break }
            }
            view.layoutSubtreeIfNeeded()
            let finalSize = view.fittingSize
            precondition(abs(finalSize.width - view.bounds.width) < 1 && abs(finalSize.height - view.bounds.height) < 1,
                         "Panel capture must use its settled viewport size")
            view.displayIfNeeded()
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/\(name).png"))
        }
        let updateView = NSHostingView(rootView: OfficialUpdatesSection(updates: officialUpdates,
            enabled: [.claude, .cursor, .antigravity], width: 620)
            .padding(12).background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
        updateView.appearance = NSAppearance(named: .darkAqua)
        updateView.frame = NSRect(origin: .zero, size: updateView.fittingSize)
        updateView.layoutSubtreeIfNeeded()
        let updateBitmap = updateView.bitmapImageRepForCachingDisplay(in: updateView.bounds)!
        updateView.cacheDisplay(in: updateView.bounds, to: updateBitmap)
        try updateBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/official-updates.png"))
        let previewTip = GuidanceTip(id: "preview", title: "Reuse stable context",
            suggestion: "For repeated coding tasks, reuse reference material when your tool supports caching.",
            evidence: "80% of recorded tokens from Claude were cache reads over 7 days. This is token mix, not a savings estimate.",
            tradeoff: "Start fresh when the task changes. No prompt text was read.")
        let tipView = NSHostingView(rootView: GuidanceTipCard(tip: previewTip, dismiss: {})
            .background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
        tipView.appearance = NSAppearance(named: .darkAqua)
        tipView.frame = NSRect(origin: .zero, size: tipView.fittingSize)
        tipView.layoutSubtreeIfNeeded()
        let tipBitmap = tipView.bitmapImageRepForCachingDisplay(in: tipView.bounds)!
        tipView.cacheDisplay(in: tipView.bounds, to: tipBitmap)
        try tipBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/contextual-tip.png"))
        try render("reset-available")

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: appearanceName)!
            let placeholder = StatusIndicator.placeholder(appearance: appearance)
            precondition(placeholder.size == NSSize(width: 20, height: 20) && placeholder.tiffRepresentation != nil)
            for resetCount: Int? in [nil, 0, 1, 3] {
                for left: Double? in [nil, 0, 37, 100, .nan, .infinity] {
                    for current in [false, true] {
                        for mark in [StripState.Mark.none, .lastKnown, .relayed] {
                            let ring = StatusRing(provider: .codex, left: left, current: current, stop: left == 0, mark: mark,
                                                  resetCount: resetCount)
                            let icon = StatusIndicator.strip([ring], showPercentage: true, appearance: appearance)
                            let ringWidth: CGFloat = (resetCount ?? 0) > 0 || mark != .none ? 24 : 20
                            precondition(icon.size.width == StatusIndicator.glyphSize + StatusIndicator.glyphGap + ringWidth)
                            precondition(icon.size.height == 20)
                            precondition(icon.tiffRepresentation != nil)
                        }
                    }
                }
            }
            let rings = [
                StatusRing(provider: .codex, left: 63, resetCount: 2, unreadAnnouncement: true),
                StatusRing(provider: .claude, left: 36),
                StatusRing(provider: .cursor, left: nil, current: false)
            ]
            let strip = StatusIndicator.strip(rings, showPercentage: true, appearance: appearance)
            precondition(strip.size.width == 3 * (StatusIndicator.glyphSize + StatusIndicator.glyphGap) + 24 + 20 + 20 + 2 * StatusIndicator.ringSpacing)
            precondition(strip.size.height == 20)
            // Menu bar strips are shown at 2x on Retina displays; render at that scale for inspection.
            let scaled = NSImage(size: NSSize(width: strip.size.width * 4, height: 80), flipped: false) { rect in
                NSColor(white: appearanceName == .darkAqua ? 0.15 : 0.93, alpha: 1).setFill()
                rect.fill()
                strip.draw(in: rect)
                return true
            }
            let bitmap = NSBitmapImageRep(data: scaled.tiffRepresentation!)!
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath:
                ".build/strip-\(appearanceName.rawValue).png"))
        }

        // Multi-provider panel with synthetic values.
        store.enabled = [.codex, .claude, .cursor, .antigravity]
        let reset = now.timeIntervalSince1970
        codex.report = try UsageSnapshot(data: Data(#"""
        {"rateLimits":{"primary":{"usedPercent":37,"windowDurationMins":300,"resetsAt":\#(reset + 7_800)},
                       "secondary":{"usedPercent":52,"windowDurationMins":10080,"resetsAt":\#(reset + 300_000)}},
         "rateLimitResetCredits":{"availableCount":2},
         "meterAccount":{"email":"work@example.com","planType":"pro"}}
        """#.utf8)).report
        precondition(codex.report?.account == "work@example.com" && codex.report?.plan == "Pro")
        let claude = store.meter(.claude)
        claude.report = try ClaudeUsage.report(from: Data(#"""
        {"five_hour":{"utilization":64,"resets_at":"2027-01-15T10:40:00Z"},
         "seven_day":{"utilization":28,"resets_at":"2027-01-19T08:00:00Z"},
         "seven_day_opus":{"utilization":9,"resets_at":"2027-01-19T08:00:00Z"}}
        """#.utf8), plan: "Max 20x")
        claude.updatedAt = now
        let cursor = store.meter(.cursor)
        cursor.report = try CursorUsage.report(from: Data(#"""
        {"billingCycleStart":"2027-01-01T00:00:00Z","billingCycleEnd":"2027-02-01T00:00:00Z","membershipType":"pro_plus",
         "individualUsage":{"plan":{"used":7000,"limit":7000,"autoPercentUsed":100,"apiPercentUsed":100,"totalPercentUsed":100,
                                    "breakdown":{"included":7000,"bonus":52000,"total":59000}}}}
        """#.utf8))
        precondition(cursor.report?.details.first?.label == "Bonus beyond plan")
        let antigravity = store.meter(.antigravity)
        antigravity.report = try AntigravityUsage.report(from: Data(#"""
        {"userStatus":{"planStatus":{"planInfo":{"planName":"Pro"}},"cascadeModelConfigData":{"clientModelConfigs":[
          {"label":"Gemini 3.1 Pro (High)","quotaInfo":{"remainingFraction":0.62,"resetTime":"2027-01-15T11:20:00Z"}},
          {"label":"Gemini 3.8 Flash (High)","quotaInfo":{"remainingFraction":0.9,"resetTime":"2027-01-15T11:20:00Z"}},
          {"label":"Claude Opus 4.6 (Thinking)","quotaInfo":{"remainingFraction":1,"resetTime":"2027-01-15T11:20:00Z"}}]}}}
        """#.utf8))
        antigravity.updatedAt = now

        // Synthetic activity: deterministic pseudo-random history, no real usage.
        var seed: UInt64 = 42
        func random() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
        var claudeLedger = ActivityLedger(), codexLedger = ActivityLedger(), cursorLedger = ActivityLedger()
        for offset in 0..<150 {
            let key = dayKey(now.addingTimeInterval(-Double(offset) * 86_400))
            guard random() > 0.22 else { continue }
            let scale = offset < 30 ? 1.0 : 0.4
            claudeLedger.add(day: key, model: "claude-opus-5-5", TokenCounts(input: 900, output: Int64(2e5 * random() * scale), cacheRead: Int64(3e8 * random() * scale), cacheWrite: Int64(6e6 * random()), requests: 400))
            if random() > 0.5 { claudeLedger.add(day: key, model: "claude-fable-5-1", TokenCounts(output: 40_000, cacheRead: Int64(5e7 * random()), requests: 60)) }
            codexLedger.add(day: key, model: random() > 0.4 ? "gpt-6-astra" : "gpt-6-sol", TokenCounts(input: Int64(4e6 * random()), output: 300_000, cacheRead: Int64(1.2e8 * random() * scale), requests: 300))
            if random() > 0.6 { cursorLedger.add(day: key, model: "grok-bot-default", TokenCounts(input: 200_000, output: 20_000, cacheRead: Int64(4e6 * random()), requests: 40, cents: 900 * random())) }
        }
        for hour in 0..<24 {
            let key = hourKey(now.addingTimeInterval(-Double(hour) * 3_600))
            let busy = hour < 6 || (hour > 9 && hour < 15)
            claudeLedger.hours[key] = busy ? Int64(4e7 + 6e7 * random()) : Int64(3e6 * random())
            codexLedger.hours[key] = busy ? Int64(1e7 * random()) : 0
            if hour % 3 == 0 { cursorLedger.hours[key] = Int64(2e6 * random()) }
        }
        for step in 0..<(24 * 12) {
            let bucket = fineKey(now.addingTimeInterval(-Double(step) * 300))
            let burst = step < 30 || (step > 110 && step < 170)
            guard burst || random() > 0.7 else { continue }
            claudeLedger.fine[bucket, default: [:]]["claude-opus-5-5"] = Int64((burst ? 6e6 : 5e5) * random())
            if random() > 0.5 { claudeLedger.fine[bucket, default: [:]]["claude-fable-5-1"] = Int64(2e6 * random()) }
            if random() > 0.6 { codexLedger.fine[bucket, default: [:]][random() > 0.5 ? "gpt-6-astra" : "gpt-6-sol"] = Int64(2.5e6 * random()) }
        }
        store.activity.load(local: syntheticDayLedgers([.claude: claudeLedger, .codex: codexLedger]), cursor: syntheticDayLedger(cursorLedger), at: now)
        // Burn readings for Claude's 5-hour window: slow start, then a burst.
        let session = claude.report!.entries.first { $0.id.hasSuffix("five_hour") }!
        for (minutesAgo, used) in [(135, 4.0), (110, 9.0), (90, 15.0), (70, 26.0), (50, 38.0), (30, 49.0), (15, 57.0), (0, 64.0)] {
            var entries = claude.report!.entries
            entries[entries.firstIndex { $0.id == session.id }!] = UsageEntry(id: session.id, bucketId: session.bucketId, bucketName: session.bucketName,
                window: RateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: session.window.resetsAt))
            store.burn.record(.claude, report: UsageReport(entries: entries), at: now.addingTimeInterval(-Double(minutesAgo) * 60))
        }
        precondition(store.burn.current(.claude, window: session).count == 8)
        let cadenceFixture = (1...14).flatMap { day in (0..<24).map { hour in
            BurnHistory.CadenceHour(start: now.addingTimeInterval(-Double(day * 86_400) + Double(hour * 3_600)),
                                    points: 1, coveredSeconds: 3_600)
        } }
        let learnedForecast = CadenceForecast.make(window: session.window, hours: cadenceFixture, now: now)
        precondition(learnedForecast.quality == .ready && !learnedForecast.points.isEmpty,
                     "Synthetic covered history produces a separate forecast")
        for width in [260, 520, 620] {
            let forecastView = NSHostingView(rootView: QuotaBurnChart(provider: .claude, label: "5 hours",
                entry: session, samples: store.burn.current(.claude, window: session), now: now, observedAt: now,
                forecast: learnedForecast, compact: width == 260)
                .frame(width: CGFloat(width)).padding(12).background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
            forecastView.appearance = NSAppearance(named: .darkAqua)
            forecastView.frame = NSRect(origin: .zero, size: forecastView.fittingSize)
            forecastView.layoutSubtreeIfNeeded()
            let forecastBitmap = forecastView.bitmapImageRepForCachingDisplay(in: forecastView.bounds)!
            forecastView.cacheDisplay(in: forecastView.bounds, to: forecastBitmap)
            try forecastBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: width == 620 ? ".build/cadence-forecast.png" : ".build/cadence-forecast-\(width).png"))
        }
        var history = CodexTokenUsage()
        history.lifetimeTokens = 4_200_000_000
        history.longestTurnSeconds = 5_526
        store.codexAccounts.recordTokenUsage(history, account: "work@example.com", at: now)
        cursor.updatedAt = now
        cursor.error = nil
        store.now = now

        // Another Codex login seen earlier: its session window has since reset.
        store.codexAccounts.record(UsageReport(entries: [
            UsageEntry(id: "codex/primary", bucketId: "codex", bucketName: "Codex",
                       window: RateLimitWindow(usedPercent: 96, windowDurationMins: 300, resetsAt: reset - 1_800)),
            UsageEntry(id: "codex/secondary", bucketId: "codex", bucketName: "Codex",
                       window: RateLimitWindow(usedPercent: 71, windowDurationMins: 10080, resetsAt: reset + 200_000))
        ], plan: "Plus", account: "personal@example.com"), at: now.addingTimeInterval(-10_800))
        store.codexAccounts.record(codex.report!, at: now)
        // The live fixture includes the provider's personal/workspace class. An email-only
        // placeholder cannot identify that account and must not hide another class.
        precondition(store.codexAccounts.others(than: codex.report, now: now).map(\.email) == ["personal@example.com"])
        precondition(claude.entry?.window.label == "Week", "The default headline uses the main weekly limit")
        precondition(claude.label(for: claude.report!.entries[2]) == "Opus", "A model cap sharing the weekly headline does not repeat Week")
        claude.selectedID = session.id
        precondition(claude.label(for: claude.report!.entries[2]) == "Opus · Week", "A model cap keeps its period when the selected headline is the session")
        claude.selectedID = nil
        precondition(cursor.label(for: cursor.report!.entries[1]) == "Auto")

        // Promotions: a Claude credit, a banked reset from the feed, Cursor bonus (already in its report).
        claude.report = UsageReport(entries: claude.report!.entries, plan: "Max 20x", details: claude.report!.details,
            promotions: [Promotion(id: "claude/credit/demo", provider: .claude, kind: .credit, title: "Usage credit",
                                   value: "$250 unused", expires: now.addingTimeInterval(40 * 86_400), url: URL(string: "https://claude.ai/settings/usage"))])
        precondition(store.actionablePromotions.first?.actionable == true)
        claude.updatedAt = now.addingTimeInterval(-601)
        precondition(!store.actionablePromotions.contains { $0.provider == .claude }, "Stale benefits cannot appear actionable")
        claude.updatedAt = now
        try render("panel-aqua", appearance: .aqua)
        try render("panel-darkAqua", appearance: .darkAqua)
        store.density = .compact
        try render("panel-compact", appearance: .darkAqua)
        store.density = .expanded
        try render("panel-expanded", appearance: .aqua)
        store.density = .standard
        store.enabled = [.codex]
        try render("panel-one-provider", appearance: .aqua)
        let narrowActivity = NSHostingView(rootView: ActivitySection(activity: store.activity, accounts: store.codexAccounts,
            enabled: store.enabled, width: 236, now: now, compact: false)
            .padding(12).background(Color.white).environment(\.colorScheme, .light).defaultAppStorage(preferences))
        narrowActivity.appearance = NSAppearance(named: .aqua)
        narrowActivity.frame = NSRect(origin: .zero, size: narrowActivity.fittingSize)
        narrowActivity.layoutSubtreeIfNeeded()
        let activityBitmap = narrowActivity.bitmapImageRepForCachingDisplay(in: narrowActivity.bounds)!
        narrowActivity.cacheDisplay(in: narrowActivity.bounds, to: activityBitmap)
        try activityBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/activity-narrow.png"))
        store.enabled = [.codex, .claude]
        try render("panel-two-providers", appearance: .aqua)
        store.enabled = [.codex, .claude, .cursor, .antigravity]

        // Long token-burn ranges use daily history, with an independent detail slider.
        let allDaily = store.activity.daily(enabled: store.enabled)
        guard let earliestDay = allDaily.keys.min(),
              let allSince = hourDate(earliestDay + "T00", calendar: .current) else {
            preconditionFailure("Synthetic daily history has an oldest day")
        }
        let allBars = store.activity.burnBars(enabled: store.enabled, since: allSince, bucketMinutes: 1440, byModel: false)
        let thirtySince = Calendar.current.startOfDay(for: daysAgo(29, from: now))
        let ninetySince = Calendar.current.startOfDay(for: daysAgo(89, from: now))
        let thirtyTotal = store.activity.burnBars(enabled: store.enabled, since: thirtySince,
                                                  bucketMinutes: 1440, byModel: false).map(\.tokens).reduce(0, +)
        let ninetyTotal = store.activity.burnBars(enabled: store.enabled, since: ninetySince,
                                                  bucketMinutes: 1440, byModel: false).map(\.tokens).reduce(0, +)
        let allTotal = allBars.map(\.tokens).reduce(0, +)
        precondition(thirtyTotal < ninetyTotal && ninetyTotal < allTotal,
                     "30D, 90D and All select different retained history")
        let grouped = groupedDailyBurnBars(allBars, since: allSince, through: now)
        precondition(grouped.bars.map(\.tokens).reduce(0, +) == allTotal,
                     "All range grouping preserves exact totals")
        precondition(BurnModelSeries(grouped.bars).bars.map(\.tokens).reduce(0, +) == allTotal,
                     "All range model grouping preserves exact totals")
        precondition(grouped.bars.first?.start == allSince,
                     "All range starts at the oldest retained activity day")
        precondition(Set(grouped.bars.map(\.start)).count <= 120 && grouped.days > 1,
                     "All range bounds display points for retained history")
        let veryOld = Calendar.current.date(byAdding: .day, value: -5_999, to: Calendar.current.startOfDay(for: now))!
        let largeBars = (0..<6_000).map { offset in
            ActivityStore.BurnBar(start: Calendar.current.date(byAdding: .day, value: offset, to: veryOld)!,
                                  series: "Claude", provider: .claude, tokens: Int64(offset + 1))
        }
        let largeDisplay = groupedDailyBurnBars(largeBars, since: veryOld, through: now)
        precondition(largeDisplay.bars.count <= 120 &&
                     largeDisplay.bars.map(\.tokens).reduce(0, +) == largeBars.map(\.tokens).reduce(0, +),
                     "Large all-history chart remains bounded and exact")
        for style in ["Bars", "Lines"] {
        preferences.set(style, forKey: "burnChartStyle")
        for range in ["6H", "24H", "7D", "30D", "90D", "All"] {
            preferences.set(range, forKey: "burnRange")
            preferences.set(true, forKey: "burnByModel")
            preferences.set(0, forKey: "burnGranularityMinutes")
            if style == "Bars" {
                store.density = .expanded
                try render("panel-expanded-burn-\(range)", appearance: .darkAqua)
                store.density = .standard
            }
            for width in [620, 236] {
                let graph = NSHostingView(rootView: TokenBurnChart(activity: store.activity, enabled: store.enabled, now: now,
                                                                     compact: width < 600)
                    .frame(width: CGFloat(width)).padding(12).background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
                graph.appearance = NSAppearance(named: .darkAqua)
                graph.frame = NSRect(origin: .zero, size: graph.fittingSize)
                graph.layoutSubtreeIfNeeded()
                let bitmap = graph.bitmapImageRepForCachingDisplay(in: graph.bounds)!
                graph.cacheDisplay(in: graph.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/burn-\(range)-\(style)-\(width).png"))
            }
        }
        }
        let singletonActivity = ActivityStore(accounts: store.codexAccounts, preferences: preferences, cacheDirectory: nil)
        singletonActivity.scope = .claude
        singletonActivity.allDevices = false
        var singletonLedger = ActivityLedger()
        let singletonStart = burnBucketStart(now.addingTimeInterval(-3_600), minutes: 15)
        let singletonIntervals = [0.0, 1_800.0].map { offset in
            ActivityCoverageInterval(since: singletonStart.addingTimeInterval(offset), through: singletonStart.addingTimeInterval(offset + 900))
        }
        for (index, interval) in singletonIntervals.enumerated() {
            singletonLedger.add(interval.since.addingTimeInterval(60), model: "synthetic", TokenCounts(input: Int64((index + 1) * 1_000)), now: now)
        }
        singletonActivity.load(local: syntheticDayLedgers([.claude: singletonLedger]), cursor: ActivityLedger(), at: now,
            coverage: [.claude: ActivityCoverage(status: "partial", reason: "Synthetic gaps", fineIntervals: singletonIntervals)])
        preferences.set("Lines", forKey: "burnChartStyle")
        preferences.set("6H", forKey: "burnRange")
        preferences.set(false, forKey: "burnByModel")
        preferences.set(15, forKey: "burnGranularityMinutes")
        let singletonGraph = NSHostingView(rootView: TokenBurnChart(activity: singletonActivity, enabled: [.claude], now: now)
            .frame(width: 620).padding(12).background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
        singletonGraph.appearance = NSAppearance(named: .darkAqua)
        singletonGraph.frame = NSRect(origin: .zero, size: singletonGraph.fittingSize)
        singletonGraph.layoutSubtreeIfNeeded()
        let singletonBitmap = singletonGraph.bitmapImageRepForCachingDisplay(in: singletonGraph.bounds)!
        singletonGraph.cacheDisplay(in: singletonGraph.bounds, to: singletonBitmap)
        try singletonBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/burn-isolated-covered-points.png"))
        preferences.set("all", forKey: "activityScope")
        preferences.removeObject(forKey: "burnChartStyle")
        preferences.removeObject(forKey: "burnRange")
        preferences.removeObject(forKey: "burnByModel")
        preferences.removeObject(forKey: "burnGranularityMinutes")

        // Cover the reported September/October label collision and a panel wider than 53 fixed cells.
        let calendarNow = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 29, hour: 12))!
        let calendarDaily = Dictionary(uniqueKeysWithValues: (0..<365).map {
            (dayKey(daysAgo($0, from: calendarNow)), Int64(($0 % 7 + 1) * 100_000))
        })
        for calendarWidth: CGFloat in [236, 760, 1031] {
        // Hover card in place over the calendar, rendered inside a panel-sized frame to catch clipping.
        let hoverView = NSHostingView(rootView: VStack(alignment: .leading) {
            Text("Section above").font(.system(size: 11)).frame(height: 160, alignment: .top)
            CalendarHeatmap(daily: calendarDaily, now: calendarNow, width: calendarWidth,
                            detail: { store.activity.detail(for: $0, enabled: store.enabled) }, previewHoverDaysAgo: 3)
            Text("Legend and model spread below").font(.system(size: 11))
        }.padding(14).background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
        hoverView.appearance = NSAppearance(named: .darkAqua)
        hoverView.frame = NSRect(origin: .zero, size: hoverView.fittingSize)
        hoverView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        hoverView.layoutSubtreeIfNeeded()
        let hoverBitmap = hoverView.bitmapImageRepForCachingDisplay(in: hoverView.bounds)!
        hoverView.cacheDisplay(in: hoverView.bounds, to: hoverBitmap)
        try hoverBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/calendar-hover-\(Int(calendarWidth)).png"))
        precondition(abs(hoverView.frame.width - calendarWidth - 28) <= 1,
                     "Calendar width \(hoverView.frame.width) should fit \(calendarWidth + 28)")
        }

        // Same activity data rendered at each date range: distinct bar counts and totals.
        let rangeData: [DayKey: [String: Int64]] = [
            dayKey(now): ["Sonnet 4.5": 100_000, "gpt-6-sol": 50_000],
            dayKey(daysAgo(3, from: now)): ["Sonnet 4.5": 40_000, "gpt-6-sol": 60_000],
            dayKey(daysAgo(10, from: now)): ["Sonnet 4.5": 200_000],
            dayKey(daysAgo(60, from: now)): ["gpt-6-sol": 300_000]
        ]
        for style in ["Bars", "Lines"] {
        preferences.set(style, forKey: "activityChartStyle")
        for days in [7, 30, 90] {
            let graph = NSHostingView(rootView: ActivityDailyChart(breakdown: rangeData, now: now, days: days)
                .frame(width: 760).padding(12).background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
            graph.appearance = NSAppearance(named: .darkAqua)
            graph.frame = NSRect(origin: .zero, size: graph.fittingSize)
            graph.layoutSubtreeIfNeeded()
            let bitmap = graph.bitmapImageRepForCachingDisplay(in: graph.bounds)!
            graph.cacheDisplay(in: graph.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/activity-\(days)d-\(style).png"))
        }

        }
        preferences.removeObject(forKey: "activityChartStyle")

        // Token burn at 5-minute grain grouped by model.
        // Regression: aliases used to duplicate the legend key and crash this render.
        var aliasLedger = ActivityLedger()
        aliasLedger.add(now.addingTimeInterval(-4 * 3_600), model: "claude-sonnet-4-5",
                        TokenCounts(output: 100_000), now: now)
        aliasLedger.add(now.addingTimeInterval(-3_600), model: "claude-sonnet-4-5-20250929",
                        TokenCounts(output: 200_000), now: now)
        store.activity.load(local: syntheticDayLedgers([.claude: aliasLedger]), cursor: ActivityLedger(), at: now)
        preferences.set("6H", forKey: "burnRange")
        preferences.set(true, forKey: "burnByModel")
        defer { preferences.removeObject(forKey: "burnRange"); preferences.removeObject(forKey: "burnByModel") }
        let burnView = NSHostingView(rootView: TokenBurnChart(activity: store.activity, enabled: store.enabled, now: now)
            .frame(width: 520).padding(12).background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
        burnView.appearance = NSAppearance(named: .darkAqua)
        burnView.frame = NSRect(origin: .zero, size: burnView.fittingSize)
        burnView.layoutSubtreeIfNeeded()
        let burnBitmap = burnView.bitmapImageRepForCachingDisplay(in: burnView.bounds)!
        burnView.cacheDisplay(in: burnView.bounds, to: burnBitmap)
        try burnBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/burn-6h-model.png"))

        // Calendar hover card
        var dayDetail = DayDetail(day: dayKey(now))
        dayDetail.total = 1_600_000_000
        dayDetail.providers = [(.claude, 1_400_000_000), (.codex, 180_000_000), (.cursor, 20_000_000)]
        dayDetail.devices = ["This Mac": 600_000_000, "desktop": 980_000_000]
        dayDetail.models = [("claude-opus-5-5", 1_100_000_000), ("claude-fable-5-1", 300_000_000), ("gpt-6-astra", 180_000_000)]
        dayDetail.requests = 4_210
        dayDetail.cents = 312
        let card = NSHostingView(rootView: DayCard(date: now, detail: dayDetail).padding(12)
            .background(Color(white: 0.12)).environment(\.colorScheme, .dark).defaultAppStorage(preferences))
        card.appearance = NSAppearance(named: .darkAqua)
        card.frame = NSRect(origin: .zero, size: card.fittingSize)
        card.layoutSubtreeIfNeeded()
        let cardBitmap = card.bitmapImageRepForCachingDisplay(in: card.bounds)!
        card.cacheDisplay(in: card.bounds, to: cardBitmap)
        try cardBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/day-card.png"))

        // Dock content
        let dock = NSHostingView(rootView: DockView(store: store, onToggle: {}, onDrag: { _, _ in })
            .background(RoundedRectangle(cornerRadius: 17).fill(Color(white: 0.16)))
            .environment(\.colorScheme, .dark).defaultAppStorage(preferences))
        dock.appearance = NSAppearance(named: .darkAqua)
        dock.frame = NSRect(origin: .zero, size: dock.fittingSize)
        dock.layoutSubtreeIfNeeded()
        let dockBitmap = dock.bitmapImageRepForCachingDisplay(in: dock.bounds)!
        dock.cacheDisplay(in: dock.bounds, to: dockBitmap)
        try dockBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/dock.png"))

        // Snapshot document: contract keys present, no secrets.
        let document = SnapshotWriter.document(store, now: now)
        precondition(document["schema"] as? String == "ai-meter.snapshot/1")
        let providers = document["providers"] as! [[String: Any]]
        precondition(providers.map { $0["provider"] as! String } == ["codex", "claude", "cursor", "antigravity"])
        precondition((providers[1]["runway"] as? [String: Any])?["state"] != nil, "Claude runway present")
        let text = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
        precondition(!text.contains("accessToken") && !text.contains("csrf") && !text.contains("Bearer"), "No credentials in snapshots")

        let savedLocal = store.activity.local
        let savedCursor = store.activity.cursor
        let fallFirst = Date(timeIntervalSince1970: 1_793_511_600)
        let fallSecond = fallFirst.addingTimeInterval(3_600)
        var fallLedger = ActivityLedger()
        fallLedger.add(fallFirst, model: "fall-test", TokenCounts(output: 10), now: fallSecond.addingTimeInterval(60))
        fallLedger.add(fallSecond, model: "fall-test", TokenCounts(output: 20), now: fallSecond.addingTimeInterval(60))
        store.activity.load(local: syntheticDayLedgers([.claude: fallLedger]), cursor: ActivityLedger(), at: now)
        let fallBars = store.activity.burnBars(enabled: [.claude], since: fallFirst.addingTimeInterval(-2_400),
                                               bucketMinutes: 60, byModel: false)
        precondition(fallBars.count == 2 && fallBars.map(\.tokens) == [10, 20], "Fall-back hours remain distinct in burn chart")
        let fallActivity = SnapshotWriter.document(store, now: fallSecond.addingTimeInterval(60))["activity"] as! [String: Any]
        let fallHours = fallActivity["device_hours"] as! [String: [String: Int64]]
        let fallFine = fallActivity["device_fine"] as! [String: [String: [String: Int64]]]
        precondition(fallHours[utcHourKey(fallFirst)]?["claude"] == 10 &&
                     fallHours[utcHourKey(fallSecond)]?["claude"] == 20, "Snapshot exports both UTC hours exactly")
        precondition(fallFine[fineKey(fallFirst) + "Z"]?["claude"]?["fall-test"] == 10 &&
                     fallFine[fineKey(fallSecond) + "Z"]?["claude"]?["fall-test"] == 20,
                     "Snapshot exports both UTC fine buckets exactly")
        store.activity.load(local: savedLocal, cursor: savedCursor, at: now)

        let demoPreferences = UserDefaults(suiteName: "AIMeter.SyntheticPreview")!
        demoPreferences.removePersistentDomain(forName: "AIMeter.SyntheticPreview")
        defer { demoPreferences.removePersistentDomain(forName: "AIMeter.SyntheticPreview") }
        let demoPost = ResetAnnouncement(id: "1", text: "Demo announcement: we will reset usage limits tomorrow for everyone. More details soon.", date: now)
        let demoAnnouncements = ResetAnnouncements(preferences: demoPreferences, latest: demoPost)
        let demo = MeterPanel(store: store, announcements: demoAnnouncements, staticPreview: true)
            .environment(\.colorScheme, .dark)
            .background(Color(red: 0.12, green: 0.12, blue: 0.12))
        // Render SwiftUI directly at 3x instead of enlarging an offscreen view cache.
        let renderer = ImageRenderer(content: demo)
        renderer.scale = 3
        let demoBitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
        try demoBitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/readme-demo.png"))

        // Codex-only states.
        store.enabled = [.codex]
        codex.report = positive
        codex.error = "Could not read usage limits. Try again shortly."
        try render("reset-stale")
        codex.error = nil
        codex.report = try snapshot(#", "rateLimitResetCredits":{"availableCount":0}"#)
        precondition(codex.resetAvailabilityText == "0 available")
        precondition(codex.statusResetCount == 0)
        codex.report = try snapshot("")
        precondition(codex.resetAvailabilityText == "Unavailable", "A new snapshot must clear the previous count")
        precondition(codex.statusResetCount == nil)
        codex.report = try snapshot(#", "rateLimitResetCredits":{"availableCount":3}"#, quotaFields: #""rateLimits":null"#)
        precondition(codex.entry == nil && codex.resetAvailabilityText == "3 available")
        try render("reset-no-window")
        store.enabled = []
        try render("no-providers")
        let capacityWeekReset = now.addingTimeInterval(4 * 86_400)
        func capacityReport(_ session: Double, _ week: Double, reset: Date) -> UsageReport {
            UsageReport(entries: [
                UsageEntry(id: "codex/session", bucketId: "codex", bucketName: "Codex",
                           window: RateLimitWindow(usedPercent: session, windowDurationMins: 300,
                                                   resetsAt: reset.timeIntervalSince1970)),
                UsageEntry(id: "codex/week", bucketId: "codex", bucketName: "Codex",
                           window: RateLimitWindow(usedPercent: week, windowDurationMins: 10_080,
                                                   resetsAt: capacityWeekReset.timeIntervalSince1970))], plan: "pro", account: "capacity@example.com")
        }
        for day in [-2, -1] {
            let start = now.addingTimeInterval(Double(day) * 86_400 - 21_600)
            for hour in 0...2 {
                store.burn.record(.codex, report: capacityReport(10 + Double(hour) * 10,
                                  20 + Double(day + 2) * 5 + Double(hour) * 2,
                                  reset: start.addingTimeInterval(5 * 3_600)),
                                  at: start.addingTimeInterval(Double(hour) * 3_600))
            }
        }
        let measuredReport = capacityReport(50, 30, reset: now.addingTimeInterval(3 * 3_600))
        codex.report = measuredReport
        codex.updatedAt = now
        store.codexAccounts.record(measuredReport, at: now)
        store.enabled = [.codex]
        let measuredDocument = SnapshotWriter.document(store, now: now)
        let measuredProvider = (measuredDocument["providers"] as! [[String: Any]])[0]
        let measuredAccounts = measuredDocument["codex_accounts"] as! [[String: Any]]
        precondition((measuredProvider["work_capacity"] as? [String: Any])?["hours"] as? Double == 3,
                     "Identified live login exports its measured active-work capacity")
        let measuredAccount = measuredAccounts.first { $0["email"] as? String == "capacity@example.com" }
        precondition((measuredAccount?["work_capacity"] as? [String: Any])?["hours"] as? Double == 3,
                     "Saved login exports its own measured capacity")
        var relayedReport = measuredReport
        relayedReport.sourceDevice = "Synthetic PC"
        codex.report = relayedReport
        let relayedDocument = SnapshotWriter.document(store, now: now)
        let relayedProvider = (relayedDocument["providers"] as! [[String: Any]])[0]
        precondition(relayedProvider["work_capacity"] is NSNull,
                     "Relayed current readings cannot export local cadence as measured peer capacity")
        precondition(relayedProvider["source_device"] as? String == "Synthetic PC",
                     "The snapshot retains peer provenance while leaving capacity unmeasured")
        var unavailableReport = measuredReport
        unavailableReport.sourceUnavailable = true
        precondition(store.burn.workCapacity(.codex, report: unavailableReport, updatedAt: now, now: now) == nil,
                     "Origin failure also prevents reusing local cadence for capacity")
        codex.report = measuredReport
        let unresolved = UsageReport(entries: measuredReport.entries, account: "legacy-ui@example.test")
        let identified = UsageReport(entries: measuredReport.entries, accountType: "claude_max",
                                     workspace: "Synthetic workspace", account: "legacy-ui@example.test")
        store.claudeAccounts.record(unresolved, at: now.addingTimeInterval(-120))
        store.claudeAccounts.record(identified, at: now)
        let exportedAccounts = SnapshotWriter.document(store, now: now)["claude_accounts"] as! [[String: Any]]
        precondition(exportedAccounts.filter { $0["email"] as? String == "legacy-ui@example.test" }.count == 1,
                     "Phone and peers receive one identity instead of a superseded unidentified duplicate")
        precondition(store.claudeAccounts.accounts.filter { $0.email == "legacy-ui@example.test" }.count == 2,
                     "Presentation filtering preserves the original saved history")
        try claudeSwitchPreviews()
        print("Meter panel state and synthetic rendering tests passed")
    }

    @MainActor static func claudeSwitchPreviews() throws {
        let suite = "AIMeter.ClaudeSwitchPreview." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let login = ClaudeLogin(directory: URL(fileURLWithPath: "/synthetic/.claude-new"), configDir: "/synthetic/.claude-new",
                                identity: ClaudeIdentity(email: "new@example.test", accountUuid: "new"))
        let old = UsageReport(entries: [UsageEntry(id: "claude/weekly", bucketId: "claude", bucketName: "Claude",
            window: RateLimitWindow(usedPercent: 20, windowDurationMins: 10080, resetsAt: 2_000_000_000))],
            plan: "Pro", account: "saved@example.test", accountUuid: "old")
        let accounts = AccountCache(preferences: preferences, key: "claudePreview")
        accounts.record(old, at: Date())
        for unlinked in [true, false] {
            let tracker = ClaudeLogins(preferences: preferences,
                selection: { ClaudeSelection(desktop: unlinked ? "unlinked" : "new", pinned: nil, profiles: []) },
                discover: { [login] }, readAll: { _ in [.failure(ClaudeClientError.loginExpired("synthetic", folder: ".claude-new"))] })
            let meter = ProviderMeter(provider: .claude, preferences: preferences,
                publicationRead: { try await tracker.readForPublication() })
            meter.report = old; meter.updatedAt = Date(); meter.refresh()
            let deadline = Date().addingTimeInterval(3)
            while meter.refreshing && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            precondition(!meter.refreshing && meter.report == nil && meter.headlineEntry == nil,
                         "Unknown new-account quota must not render the saved account's limit")
            precondition(unlinked ? tracker.desktopSetup != nil : tracker.headline?.identity?.accountUuid == "new")
            for scheme in [ColorScheme.light, .dark] {
                let content = ProviderColumn(meter: meter, accounts: accounts, logins: tracker, density: .expanded, width: 280)
                    .frame(width: 280).padding(16).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: content); renderer.scale = 2
                let image = NSBitmapImageRep(cgImage: renderer.cgImage!)
                let name = "claude-desktop-" + (unlinked ? "unlinked" : "expired") + "-" + (scheme == .light ? "light" : "dark")
                try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/" + name + ".png"))
            }
        }
    }
}
