import AppKit
import SwiftUI

@main struct TopDockHoverTests {
    @MainActor static func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared
        let suite = "AIMeter.TopDockHover.Synthetic"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func entry(_ id: String, used: Double?, minutes: Int, reset: TimeInterval = 3600) -> UsageEntry {
            UsageEntry(id: id, bucketId: "main", bucketName: "Main",
                       window: RateLimitWindow(usedPercent: used, windowDurationMins: minutes,
                                               resetsAt: now.timeIntervalSince1970 + reset))
        }
        let meters = Provider.allCases.map { provider -> ProviderMeter in
            let meter = ProviderMeter(provider: provider, preferences: preferences, read: { fatalError("Hover must not read a provider") })
            meter.now = now
            meter.updatedAt = now
            meter.report = UsageReport(entries: [entry("session", used: 38, minutes: 300), entry("week", used: 71, minutes: 10080)],
                                       plan: "Synthetic Pro", workspace: "Example workspace", account: "sample@example.test",
                                       details: [UsageDetail(label: "Credits", value: "0 remaining")],
                                       promotions: [Promotion(id: "credit", provider: provider, kind: .credit, title: "Bonus credit", value: "$5")])
            meter.selectedID = "session"
            return meter
        }
        for meter in meters {
            let summary = DockHoverSummary(meter)
            let text = summary.lines.map(\.text).joined(separator: "\n")
            precondition(summary.title == meter.provider.name && summary.identity.contains("Example workspace"))
            precondition(text.contains("62% left") && text.contains("38% used") && text.contains("Week"))
            precondition(text.contains("Credits: 0 remaining") && text.contains("Bonus credit: $5"))
        }
        let codex = meters[0]
        codex.report?.availableResetCount = 0
        precondition(DockHoverSummary(codex).lines.contains { $0.text == "Usage-limit resets: 0 available" })
        codex.report?.details.append(UsageDetail(label: "Codex credits", value: "10 remaining", highlight: true))
        codex.report?.promotions.append(Promotion(id: "same-credit", provider: .codex, kind: .credit, title: "Codex credits", value: "10 remaining"))
        precondition(DockHoverSummary(codex).lines.filter { $0.text == "Codex credits: 10 remaining" }.count == 1)
        precondition(!DockHoverSummary(codex).lines.contains { $0.text == "Codex credits: 10 remaining" && $0.warning })
        codex.error = "Synthetic read failed"
        precondition(DockHoverSummary(codex).lines.contains { $0.text == "Last known · read just now · current usage unknown" && $0.warning })
        precondition(DockHoverSummary(codex).lines.contains { $0.text.contains("last known 62% left") })
        codex.error = nil
        // Read a minute ago, so before the reset: only then is the window assumed reset.
        codex.updatedAt = now.addingTimeInterval(-60)
        codex.report = UsageReport(entries: [entry("session", used: 100, minutes: 300, reset: -1)])
        precondition(DockHoverSummary(codex).lines.contains { $0.text.contains("not read since") },
                     "the current glance follows the same unconfirmed reset projection as the panel")
        codex.updatedAt = now
        codex.report = nil
        precondition(DockHoverSummary(codex).lines.contains { $0.text == "Usage unavailable" })
        codex.report = UsageReport(entries: [entry("session", used: nil, minutes: 300)])
        precondition(!DockHoverSummary(codex).lines.contains { $0.text.contains("100% left") })
        // The Week first, then the 5 hours, then when an at-limit login is back, then where the reading came from.
        codex.selectedID = nil
        codex.report = UsageReport(entries: [entry("session", used: 100, minutes: 300, reset: 4_800),
                                             entry("week", used: 45, minutes: 10080, reset: 3 * 86_400)])
        let blocked = DockHoverSummary(codex).lines
        precondition(blocked[0].text == "Week · 55% left · 45% used" && blocked[2].text.hasPrefix("5 hours · 0% left")
                     && blocked[3].text.hasPrefix("5 hours: at limit · back") && blocked[3].text.hasSuffix("(in 1 h 20 min)")
                     && blocked[3].critical, "an exhausted 5 hours under a healthy Week says when the login is back")
        codex.report?.sourceDevice = "Studio"
        precondition(DockHoverSummary(codex).lines.contains { $0.text == "Via Studio · read just now" })

        for provider in [Provider.cursor, .antigravity] {
            let saved = ProviderMeter(provider: provider, preferences: preferences,
                read: { fatalError("Saved quota views must not read a provider") })
            saved.now = now
            saved.loadSavedQuota = { _ in
                (UsageReport(entries: [entry("session", used: 38, minutes: 300, reset: -1)],
                             account: "saved@example.test", sourceUnavailable: true), now.addingTimeInterval(-600))
            }
            let summary = DockHoverSummary(saved)
            precondition(summary.identity == "Saved account · saved@example.test")
            precondition(summary.lines.contains { $0.text.contains("last known 62% left") })
            precondition(summary.lines.contains { $0.text == "Last known · read 10 min ago · current usage unknown" && $0.warning })
            precondition(summary.lines.contains { $0.text == "Reset unconfirmed · current usage unknown" })
            let column = NSHostingView(rootView: ProviderColumn(meter: saved, width: 236))
            precondition(column.fittingSize.width == 236 && column.fittingSize.height > 50,
                         "The native provider card lays out the saved quota and its status")
        }

        // The pill's ring fills by what is left; a used-up Week is the track and a red stop mark, never a closed ring.
        func ring(week used: Double) -> NSBitmapImageRep {
            let state = StripState(provider: .claude, entries: [
                UsageEntry(id: "claude/five_hour", bucketId: "claude", bucketName: "Claude",
                           window: RateLimitWindow(usedPercent: 10, windowDurationMins: 300, resetsAt: now.timeIntervalSince1970 + 3_600)),
                UsageEntry(id: "claude/seven_day", bucketId: "claude", bucketName: "Claude",
                           window: RateLimitWindow(usedPercent: used, windowDurationMins: 10080, resetsAt: now.timeIntervalSince1970 + 86_400))],
                readAt: now, stale: false, now: now)
            let host = NSHostingView(rootView: DockRing(state: state, showPercentage: false).padding(4))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
            host.layoutSubtreeIfNeeded()
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }
        // The strongest pixel near a point on the ring (radius 10 around the centre), clockwise from 12 o'clock.
        func sample(_ bitmap: NSBitmapImageRep, clockwise degrees: CGFloat) -> NSColor {
            let scale = CGFloat(bitmap.pixelsWide) / 28
            let radians = (90 - degrees) * .pi / 180
            let x = Int(((14 + cos(radians) * 10) * scale).rounded()), y = Int(((14 - sin(radians) * 10) * scale).rounded())
            return (-1...1).flatMap { dx in (-1...1).map { dy in bitmap.colorAt(x: x + dx, y: y + dy)! } }
                .max { $0.alphaComponent < $1.alphaComponent }!
        }
        let exhaustedRing = ring(week: 100)
        precondition(stride(from: CGFloat(30), through: 330, by: 15).allSatisfy { sample(exhaustedRing, clockwise: $0).alphaComponent < 0.5 },
                     "a used-up Week draws only the track in the pill, never a closed ring")
        let stopMark = sample(exhaustedRing, clockwise: 0)
        precondition(stopMark.alphaComponent > 0.8 && stopMark.redComponent > 0.6 && stopMark.greenComponent < 0.35,
                     "a red stop mark at 12 o'clock")
        let healthyRing = ring(week: 38)
        precondition(stride(from: CGFloat(25), through: 200, by: 15).allSatisfy { sample(healthyRing, clockwise: $0).alphaComponent > 0.8 }
                     && stride(from: CGFloat(245), through: 340, by: 15).allSatisfy { sample(healthyRing, clockwise: $0).alphaComponent < 0.5 },
                     "62% left fills the first 62% clockwise from 12 o'clock")

        preferences.set([Provider.codex.rawValue, Provider.claude.rawValue], forKey: "enabledProviders")
        let activity = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences,
            cacheDirectory: nil, scanLocal: { _ in fatalError("Hover must not scan logs") },
            readCodexUsage: { fatalError("Hover must not read token usage") },
            readCursor: { _ in fatalError("Hover must not read Cursor") })
        let giftStore = MeterStore(preferences: preferences,
            readers: Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, { () async throws -> UsageReport in fatalError("Gift hover must not read providers") }) }),
            activity: activity, renewal: SignInRenewal(run: { _ in fatalError("Hover must not renew sign-in") }),
            promoFeed: PromoFeed(fetch: { fatalError("Hover must not fetch promotions") }), burn: BurnHistory(url: nil),
            officialUpdates: OfficialUpdates(cacheURL: nil, fetch: { _ in fatalError("Hover must not fetch updates") }))
        giftStore.now = now
        giftStore.enabled = [.codex, .claude]
        try verifyAccountHover(store: giftStore, preferences: preferences, now: now)
        let giftCodex = giftStore.meters.first { $0.provider == .codex }!
        let giftClaude = giftStore.meters.first { $0.provider == .claude }!
        for meter in [giftCodex, giftClaude] { meter.now = now; meter.updatedAt = now }
        giftCodex.report = UsageReport(entries: [], plan: "Synthetic Pro", account: "sample@example.test", promotions: [
            Promotion(id: "codex-credit", provider: .codex, kind: .credit, title: "Codex credits", value: "125.5 credits"),
            Promotion(id: "codex-reset", provider: .codex, kind: .reset, title: "Usage-limit resets", value: "2 available")])
        giftClaude.report = UsageReport(entries: [], plan: "Synthetic Max", workspace: "Example workspace", account: "other@example.test", promotions: [
            Promotion(id: "claude-credit", provider: .claude, kind: .credit, title: "Usage credit", value: "$5", expires: now.addingTimeInterval(86400)),
            Promotion(id: "expired-credit", provider: .claude, kind: .credit, title: "Expired credit", value: "$10", expires: now.addingTimeInterval(-1))])
        let gifts = DockPromotionsSummary(giftStore)
        precondition(gifts.items.count == 3 && gifts.items.count == giftStore.actionablePromotions.count,
                     "gift detail uses exactly the badge's fresh benefit selection")
        precondition(gifts.items.contains { $0.title == "Usage-limit resets" && $0.value == "2 available" })
        precondition(gifts.items.contains { $0.title == "Usage credit" && $0.source.contains("Example workspace") && $0.expiry != nil })
        precondition(gifts.items.allSatisfy { $0.status.hasPrefix("Provider reading") } && gifts.unavailableSources.isEmpty)
        giftClaude.error = "Synthetic failed read"
        let staleGifts = DockPromotionsSummary(giftStore)
        precondition(staleGifts.items.count == 2 && staleGifts.items.count == giftStore.actionablePromotions.count)
        precondition(staleGifts.unavailableSources == ["Claude: saved reading · availability unknown"],
                     "stale benefits cannot be counted as current and their uncertainty remains explicit")
        giftStore.enabled = []
        precondition(DockPromotionsSummary(giftStore).items.isEmpty, "disabled provider benefits are excluded")
        giftStore.enabled = [.codex, .claude]

        for visible in [NSRect(x: 0, y: 0, width: 1200, height: 800), NSRect(x: -1600, y: 200, width: 900, height: 700)] {
            for x in [visible.minX, visible.midX, visible.maxX] {
                let anchor = NSRect(x: x - 30, y: visible.maxY - 40, width: 60, height: 30)
                let frame = DockHoverPanel.placement(anchor: anchor, size: NSSize(width: 320, height: 240), visible: visible)
                precondition(visible.contains(frame) && frame.maxY == anchor.minY - 7)
            }
        }
        let bottom = NSRect(x: 500, y: 10, width: 180, height: 34)
        let bottomTip = DockHoverPanel.placement(anchor: bottom, size: NSSize(width: 320, height: 240),
                                               visible: NSRect(x: 0, y: 0, width: 1200, height: 800))
        precondition(bottomTip.minY == bottom.maxY + 7 && bottomTip.height == 240,
                     "A bottom-positioned pill opens its hover above without covering the anchor")
        let tiny = NSRect(x: 0, y: 0, width: 250, height: 180)
        precondition(tiny.contains(DockHoverPanel.placement(anchor: tiny, size: NSSize(width: 320, height: 800), visible: tiny)))

        let anchorWindow = NSWindow(contentRect: NSRect(x: 100, y: 300, width: 200, height: 35),
                                    styleMask: [.borderless], backing: .buffered, defer: false)
        anchorWindow.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 10, y: 0, width: 70, height: 35))
        anchorWindow.contentView!.addSubview(anchor)
        anchorWindow.orderFrontRegardless()
        let hover = DockHoverPanel()
        let originalKey = NSApp.keyWindow
        hover.enter(meters[1], anchor: anchor)
        precondition(!hover.isVisible)
        pump(0.1)
        hover.leave(meters[1].id)
        pump(0.35)
        precondition(!hover.isVisible && hover.providerID == nil, "leaving cancels delayed presentation")
        hover.enter(meters[1], anchor: anchor)
        pump(0.2)
        hover.enter(meters[1], anchor: anchor)
        pump(0.2)
        precondition(hover.isVisible && hover.providerID == "claude")
        let firstFrame = hover.window.frame
        hover.enter(meters[1], anchor: anchor)
        precondition(hover.isVisible && hover.window.frame == firstFrame,
                     "duplicate tracking entry must not hide or restart the visible tip")
        precondition(!hover.window.canBecomeKey && !hover.window.canBecomeMain && hover.window.ignoresMouseEvents)
        precondition(NSApp.keyWindow === originalKey, "showing details never takes keyboard focus")
        precondition(anchorWindow.screen!.visibleFrame.contains(hover.window.frame))
        hover.enter(meters[2], anchor: anchor)
        precondition(!hover.isVisible, "switching providers immediately hides the previous tip")
        hover.leave(meters[1].id)
        pump(0.4)
        precondition(hover.isVisible && hover.providerID == "cursor", "old tracking exit cannot cancel new provider")
        hover.enterPromotions(giftStore, anchor: anchor)
        precondition(!hover.isVisible && hover.providerID == "promotions", "gift replaces provider detail immediately")
        hover.leave("cursor")
        pump(0.4)
        precondition(hover.isVisible && hover.providerID == "promotions", "gift uses the same delayed native panel")
        precondition(NSApp.keyWindow === originalKey && hover.window.ignoresMouseEvents, "gift never takes focus or intercepts clicks")
        hover.leave("promotions")
        precondition(!hover.isVisible && hover.providerID == nil)
        hover.enterPromotions(giftStore, anchor: anchor)
        pump(0.1)
        hover.leave("promotions")
        pump(0.35)
        precondition(!hover.isVisible, "leaving the gift cancels its pending presentation")
        hover.enterPromotions(giftStore, anchor: anchor)
        hover.enter(meters[2], anchor: anchor)
        hover.leave("promotions")
        pump(0.4)
        precondition(hover.isVisible && hover.providerID == "cursor", "gift exit does not cancel a newly hovered provider")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: anchorWindow)
        precondition(!hover.isVisible && hover.providerID == nil, "opening the app panel dismisses details")
        hover.enter(meters[1], anchor: anchor)
        anchorWindow.orderOut(nil)
        pump(0.4)
        precondition(!hover.isVisible && hover.providerID == nil,
                     "a hidden anchor must cancel delayed presentation and clear its identity")

        codex.report = UsageReport(entries: [entry("session", used: 100, minutes: 300)],
            plan: "Synthetic Pro", availableResetCount: 0, account: "sample@example.test",
            details: [UsageDetail(label: "Codex credits", value: "125.5 credits")],
            codexCredits: CodexCredits(hasCredits: true, unlimited: false, balance: "125.5"))
        let root = VStack(alignment: .leading, spacing: 12) {
            ForEach(meters) { meter in DockHoverContent(meter: meter) }
            DockPromotionsHoverContent(store: giftStore)
        }.padding(16).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark)
        let view = NSHostingView(rootView: root)
        view.appearance = NSAppearance(named: .darkAqua)
        anchorWindow.contentView = view
        for _ in 0..<4 {
            view.layoutSubtreeIfNeeded(); anchorWindow.setContentSize(view.fittingSize)
            view.frame = NSRect(origin: .zero, size: view.fittingSize); pump(0.03)
        }
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: ".build", withIntermediateDirectories: true)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/top-dock-hover.png"))
        hover.hide(); anchorWindow.contentView = nil; anchorWindow.close()
        let dock = TopDock(store: giftStore, preferences: preferences, onToggle: {})
        let dockHost = dock.dockWindow.contentView!.subviews.compactMap { $0 as? NSHostingView<AnyView> }.first!
        let emptySize = NSHostingView(rootView: AnyView(EmptyView())).fittingSize
        precondition(dockHost.fittingSize == emptySize,
                     "an unopened dock must keep its content unmounted: \(dockHost.fittingSize), expected \(emptySize)")
        dock.show()
        pump(0.1)
        precondition(dock.isVisible && dockHost.fittingSize.height > 0, "show must mount and size the dock")
        dock.hide()
        pump(0.1)
        precondition(!dock.isVisible && dockHost.fittingSize == emptySize,
                     "hide must unmount the dock's observers: \(dockHost.fittingSize), expected \(emptySize)")
        dock.show()
        pump(0.1)
        precondition(dock.isVisible && dockHost.fittingSize.height > 0, "the dock must remount after hiding")
        dock.hide()
        verifyDockRelayout(store: giftStore, preferences: preferences, now: now)
        if CommandLine.arguments.contains("--interactive") {
            preferences.set(Provider.allCases.map(\.rawValue), forKey: "enabledProviders")
            let store = giftStore
            let dock = TopDock(store: store, preferences: preferences, onToggle: {})
            dock.show()
            print("Synthetic hover preview ready")
            withExtendedLifetime(dock) { NSApp.run() }
        }
        print("Top dock hover tests passed: provider facts, stale/unknown/reset states, credits, delay/cancellation/switching, focus, display placement, gift benefits/provenance/lifecycle, live countdown relayout; the pill ring fills by what is left; screenshot rendered.")
    }

    @MainActor static func verifyAccountHover(store: MeterStore, preferences: UserDefaults, now: Date) throws {
        let meter = store.meter(.codex), claude = store.meter(.claude)
        let oldReport = meter.report, oldRead = meter.updatedAt, oldError = meter.error, oldNow = meter.now
        let oldSelection = meter.selectedID, oldAccounts = store.codexAccounts.accounts
        let oldClaudeReport = claude.report, oldClaudeAccounts = store.claudeAccounts.accounts
        let oldClaudeRead = claude.updatedAt, oldClaudeNow = claude.now
        let oldClaudeSelection = claude.selectedID
        defer {
            meter.report = oldReport; meter.updatedAt = oldRead; meter.error = oldError; meter.now = oldNow
            meter.selectedID = oldSelection; store.codexAccounts.replaceAccountsForTests(oldAccounts)
            claude.report = oldClaudeReport; store.claudeAccounts.replaceAccountsForTests(oldClaudeAccounts)
            claude.updatedAt = oldClaudeRead; claude.now = oldClaudeNow
            claude.selectedID = oldClaudeSelection
        }
        func report(_ email: String, used: Double?, reset: TimeInterval, workspace: String? = nil) -> UsageReport {
            UsageReport(entries: [
                UsageEntry(id: "session", bucketId: "main", bucketName: "Main", window:
                    RateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: now.timeIntervalSince1970 + reset)),
                UsageEntry(id: "week", bucketId: "main", bucketName: "Main", window:
                    RateLimitWindow(usedPercent: 71, windowDurationMins: 10080, resetsAt: now.timeIntervalSince1970 + 86400))
            ], plan: "Synthetic Pro", workspace: workspace, availableResetCount: 2, account: email,
               details: [UsageDetail(label: "Codex credits", value: "125.5 credits"), UsageDetail(label: "Bonus", value: "$5")],
               promotions: [Promotion(id: "duplicate", provider: .codex, kind: .credit, title: "Bonus", value: "$5")],
               codexCredits: CodexCredits(hasCredits: true, unlimited: false, balance: "125.5"))
        }
        store.codexAccounts.replaceAccountsForTests([])
        let current = report("current@example.test", used: 38, reset: 3601)
        let saved = report("saved@example.test", used: 100, reset: -1)
        store.codexAccounts.record(current, at: now)
        store.codexAccounts.record(saved, at: now.addingTimeInterval(-7200))
        meter.now = now; meter.updatedAt = now; meter.report = current; meter.error = nil; meter.selectedID = "session"
        let classifications = AccountClassificationStore(preferences: preferences)
        classifications.set(.personal, provider: .codex, report: current)
        classifications.set(.work, provider: .codex, report: saved)
        let snapshot = DockAccountsHoverSnapshot(meter: meter, store: store, classifications: classifications)
        precondition(snapshot.accounts.count == 2 && snapshot.accountCount == 2 && snapshot.omittedAccounts == 0)
        precondition(snapshot.accounts.first?.identity == "current@example.test" && snapshot.accounts.first?.category == .personal)
        precondition(snapshot.accounts.last?.identity == "saved@example.test" && snapshot.accounts.last?.category == .work)
        precondition(snapshot.details.filter { $0 == "Bonus: $5" }.count == 1 && !snapshot.details.contains { $0.hasPrefix("Codex credits:") })
        let retained = snapshot.accounts.last!
        let expired = RetainedResetPresentation(window: retained.windows[0].window, observedAt: retained.input.observedAt,
            sourceHealthy: retained.input.sourceHealthy, now: now)
        precondition(expired.state == .unconfirmed && !expired.currentUsageKnown && expired.amount.contains("0% left at last read"))
        precondition(expired.reportedDate != nil && !retained.input.sourceHealthy)
        precondition(retained.input.report.availableResetCount == 2 && retained.input.report.codexCredits?.balance == "125.5")

        let priorReadings = store.codexAccounts.accounts
        let newerRead = now.addingTimeInterval(30)
        let newerReport = report("current@example.test", used: 75, reset: 7200)
        store.codexAccounts.record(newerReport, at: newerRead)
        let newerSnapshot = DockAccountsHoverSnapshot(meter: meter, store: store, classifications: classifications)
        let chosen = newerSnapshot.accounts.first!
        precondition(chosen.windows.first?.id == "session" && chosen.windows.first?.window.usedPercent == 75 &&
                     chosen.windows.first?.window.resetsAt == now.timeIntervalSince1970 + 7200 &&
                     chosen.input.observedAt == newerRead && chosen.input.source == .saved,
                     "Selection must reorder the newer chosen observation without splicing the older live quota into it")
        store.codexAccounts.replaceAccountsForTests(priorReadings)

        let controller = DockAccountsHoverController(meter: meter, store: store, preferences: preferences)
        pump(0.05) // Drain the initial published subscriptions before measuring clock-only updates.
        let captures = controller.captureCount
        let view = NSHostingView(rootView: DockAccountsHoverContent(meter: meter, store: store, preferences: preferences))
        view.layoutSubtreeIfNeeded(); pump(0.05)
        let initialSize = view.fittingSize
        for seconds in [62.0, 122.0, 3602.0] {
            meter.now = now.addingTimeInterval(seconds); view.layoutSubtreeIfNeeded(); pump(0.05)
            precondition(controller.captureCount == captures, "Countdowns must not recapture or sort account metadata")
            precondition(abs(view.fittingSize.height - initialSize.height) <= 1, "Minute/reset transitions must preserve the tooltip footprint")
        }
        meter.selectedID = "week"; pump(0.05)
        precondition(controller.snapshot.accounts.first?.windows.first?.id == "week", "Selection updates while hovered")
        classifications.set(.work, provider: .codex, report: current)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: preferences)
        pump(0.05)
        precondition(controller.snapshot.accounts.first?.category == .work, "Exact account category updates while hovered")
        meter.report = nil; meter.error = "Synthetic signed-out read"; pump(0.05)
        precondition(controller.snapshot.accounts.count == 2 && controller.snapshot.accounts.allSatisfy { $0.input.source == .saved },
                     "Sign-out keeps retained identities and removes the unverified empty current placeholder")
        precondition(controller.snapshot.accounts.allSatisfy { !$0.input.sourceHealthy })
        store.codexAccounts.record(report("a-unknown@example.test", used: nil, reset: 3600), at: now)
        store.codexAccounts.record(report("overflow@example.test", used: 20, reset: 3600), at: now)
        pump(0.05)
        precondition(controller.snapshot.accounts.count == 3 && controller.snapshot.omittedAccounts == 1 && controller.snapshot.accountCount == 4)
        precondition(controller.snapshot.accounts.map(\.identity) == ["a-unknown@example.test", "current@example.test", "overflow@example.test"],
                     "Saved accounts use readable labels rather than encoded key lengths")
        precondition(controller.snapshot.accounts.contains { $0.identity == "a-unknown@example.test" && $0.windows[0].window.usedPercent == nil })
        let originalDensity = store.density
        store.density = .compact; pump(0.05)
        precondition(controller.snapshot.detailPath == "Standard → Quota history → All plans" &&
            controller.snapshot.overflowText?.contains(controller.snapshot.detailPath) == true,
            "Compact has no planning chart; guidance must expose the density and chart-section steps")
        store.density = .expanded; pump(0.05)
        precondition(controller.snapshot.detailPath == "All plans")
        store.density = originalDensity; pump(0.05)
        view.layoutSubtreeIfNeeded(); pump(0.05)
        precondition(view.fittingSize.height <= 680 && view.fittingSize.width == 380, "Many accounts must keep a bounded native tooltip")
        let bitmap = view.bitmapImageRepForCachingDisplay(in: NSRect(origin: .zero, size: view.fittingSize))!
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try FileManager.default.createDirectory(atPath: ".build", withIntermediateDirectories: true)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/top-dock-all-accounts.png"))
        for screenHeight: CGFloat in [480, 600] {
            let bounds = NSRect(x: 0, y: 0, width: 900, height: screenHeight)
            let anchor = NSRect(x: 300, y: bounds.maxY - 36, width: 80, height: 30)
            let available = DockHoverPanel.heightBudget(anchor: anchor, visible: bounds)
            let bounded = DockAccountsHoverSnapshot(meter: meter, store: store, classifications: classifications, availableHeight: available)
            let expectedVisible = screenHeight == 480 ? 2 : 3
            let expectedOmitted = 4 - expectedVisible
            precondition(bounded.accounts.count == expectedVisible && bounded.omittedAccounts == expectedOmitted &&
                bounded.overflowText == "\(expectedOmitted) more accounts · click dock → Quota history → All plans" && bounded.estimatedHeight <= available,
                "Short screens keep more identities before extra windows, with exact reachable overflow guidance")
            let boundedView = NSHostingView(rootView: DockAccountsHoverContent(meter: meter, store: store,
                preferences: preferences, availableHeight: available))
            for account in bounded.accounts {
                let rows = NSHostingView(rootView: DockHoverAccountRows(account: account, now: meter.now))
                rows.frame = NSRect(x: 0, y: 0, width: 356, height: 800)
                rows.layoutSubtreeIfNeeded(); pump(0.05)
                precondition(rows.fittingSize.height <= account.height,
                    "Every natural account row must fit its fixed footprint without overlapping the next divider")
            }
            boundedView.layoutSubtreeIfNeeded(); pump(0.05)
            let boundedSize = boundedView.fittingSize
            precondition(boundedSize.height <= available, "The intrinsic native content must fit; window clipping is insufficient")
            let placed = DockHoverPanel.placement(anchor: anchor, size: boundedSize, visible: bounds)
            precondition(bounds.contains(placed) && placed.height == ceil(boundedSize.height) && placed.maxY == anchor.minY - 7,
                "Screen placement must preserve every rendered row below the dock")
            let beforeClock = boundedView.fittingSize
            meter.now = meter.now.addingTimeInterval(60); boundedView.layoutSubtreeIfNeeded(); pump(0.05)
            precondition(abs(boundedView.fittingSize.height - beforeClock.height) <= 1, "Adaptive account/window selection stays fixed on countdown ticks")
            boundedView.frame = NSRect(origin: .zero, size: boundedSize)
            let image = boundedView.bitmapImageRepForCachingDisplay(in: boundedView.bounds)!
            boundedView.cacheDisplay(in: boundedView.bounds, to: image)
            try image.representation(using: .png, properties: [:])!.write(to:
                URL(fileURLWithPath: ".build/top-dock-accounts-\(Int(screenHeight)).png"))
        }

        // Same email in separate workspaces stays separate and uses the exact category key.
        store.claudeAccounts.replaceAccountsForTests([])
        let work = report("shared@example.test", used: 20, reset: 3600, workspace: "Example work")
        let personal = report("shared@example.test", used: 30, reset: 3600, workspace: "Example personal")
        store.claudeAccounts.record(work, at: now); store.claudeAccounts.record(personal, at: now)
        classifications.set(.work, provider: .claude, report: work)
        classifications.set(.personal, provider: .claude, report: personal)
        let modelEntry = UsageEntry(id: "opus/week", bucketId: "opus", bucketName: "Claude Opus",
            window: RateLimitWindow(usedPercent: 20, windowDurationMins: 10080, resetsAt: now.timeIntervalSince1970 + 86400))
        claude.report = UsageReport(entries: work.entries + [modelEntry], plan: work.plan, workspace: work.workspace, account: work.account)
        claude.updatedAt = now; claude.now = now; claude.selectedID = "opus/week"
        let scoped = DockAccountsHoverSnapshot(meter: claude, store: store, classifications: classifications)
        precondition(scoped.accounts.count == 2 && Set(scoped.accounts.map(\.id)).count == 2)
        precondition(scoped.accounts.contains { $0.identity.contains("Example work") && $0.category == .work })
        precondition(scoped.accounts.contains { $0.identity.contains("Example personal") && $0.category == .personal })
        precondition(scoped.accounts.first?.windows.first?.id == "opus/week" &&
                     scoped.accounts.first?.label(for: modelEntry).contains("Claude Opus") == true,
                     "A selected limit outside the main bucket keeps its exact model identity")

        store.claudeAccounts.replaceAccountsForTests([]); claude.report = nil
        for type in ["Individual", "Organization"] {
            let typed = UsageReport(entries: current.entries, plan: "Same synthetic plan", accountType: type, account: "typed@example.test")
            store.claudeAccounts.record(typed, at: now)
            classifications.set(.personal, provider: .claude, report: typed)
        }
        let typed = DockAccountsHoverSnapshot(meter: claude, store: store, classifications: classifications)
        precondition(typed.accounts.count == 2 && Set(typed.accounts.map(\.identity)).count == 2 &&
            typed.accounts.allSatisfy { $0.category == .personal && $0.input.report.workspace == nil && $0.input.report.plan == "Same synthetic plan" },
            "Same email, plan and category with different account types must remain visibly distinguishable")
        precondition(typed.accounts.contains { $0.identity == "typed@example.test · Individual" } &&
            typed.accounts.contains { $0.identity == "typed@example.test · Organization" })

        // Typed Cursor identities and Antigravity's reported emails use their own existing caches.
        let cursor = store.meter(.cursor)
        let cursorEntries = ["Included", "Auto", "API"].map { name in
            UsageEntry(id: name.lowercased() + "/plan", bucketId: name.lowercased(), bucketName: name,
                window: RateLimitWindow(usedPercent: 20, windowDurationMins: 43200,
                    resetsAt: now.timeIntervalSince1970 + 86400, periodName: "Billing cycle"))
        }
        var cursorReport = UsageReport(entries: cursorEntries, plan: "Synthetic Cursor",
            accountIdentity: ProviderAccountIdentity(cursorSubject: "synthetic-opaque-subject-one"))
        store.cursorAccounts.record(cursorReport, at: now)
        cursorReport.accountIdentity = ProviderAccountIdentity(cursorSubject: "synthetic-opaque-subject-two")
        store.cursorAccounts.record(cursorReport, at: now)
        let cursorSnapshot = DockAccountsHoverSnapshot(meter: cursor, store: store, classifications: classifications)
        precondition(cursorSnapshot.accountCount == 2 && cursorSnapshot.accounts.allSatisfy { $0.identity.hasPrefix("Cursor account") })
        precondition(cursorSnapshot.accounts.allSatisfy { $0.label(for: cursorEntries[1]) == "Auto · Billing cycle" &&
            $0.label(for: cursorEntries[2]) == "API · Billing cycle" && $0.omittedWindows == 1 }, "Cursor split labels remain distinct")
        let antigravity = store.meter(.antigravity)
        for (email, label) in [("model-one@example.test", "Synthetic Gemini Flash"), ("model-two@example.test", "Synthetic Claude Opus")] {
            let entry = UsageEntry(id: AntigravityUsage.modelID(label), bucketId: "antigravity", bucketName: "Antigravity",
                window: RateLimitWindow(usedPercent: 40, windowDurationMins: nil,
                    resetsAt: now.timeIntervalSince1970 + 3600, periodName: label))
            store.antigravityAccounts.record(UsageReport(entries: [entry], account: email), at: now)
        }
        let modelSnapshot = DockAccountsHoverSnapshot(meter: antigravity, store: store, classifications: classifications)
        precondition(modelSnapshot.accountCount == 2 && Set(modelSnapshot.accounts.map { $0.label(for: $0.windows[0]) }) ==
            ["Synthetic Gemini Flash", "Synthetic Claude Opus"], "Antigravity keeps exact model allowance names")

        // Signed-out, credit-only and token-history-only logins remain actual known
        // accounts; an absent current report must not create a third anonymous row.
        var tokenUsage = CodexTokenUsage()
        tokenUsage.daily = ["2026-09-28": 100]
        store.codexAccounts.replaceAccountsForTests([
            CachedAccount(email: "credits@example.test", plan: nil, entries: [], availableResetCount: nil,
                updatedAt: now, tokenUsage: nil, device: nil, codexCredits: current.codexCredits),
            CachedAccount(email: "tokens@example.test", plan: nil, entries: [], availableResetCount: nil,
                updatedAt: .distantPast, tokenUsage: tokenUsage, device: nil)
        ])
        let withoutLive = DockAccountsHoverSnapshot(meter: meter, store: store, classifications: classifications)
        precondition(withoutLive.accountCount == 2 && withoutLive.accounts.count == 2 && withoutLive.omittedAccounts == 0)
        precondition(withoutLive.accounts.allSatisfy { $0.input.identified && $0.windows.isEmpty && $0.input.source == .saved })
        precondition(withoutLive.accounts.first { $0.identity == "credits@example.test" }?.input.observedAt == now)
        precondition(withoutLive.accounts.first { $0.identity == "tokens@example.test" }?.input.observedAt == nil,
                     "Token history has no successful quota-read timestamp")
        store.codexAccounts.replaceAccountsForTests([])
        let neverRead = DockAccountsHoverSnapshot(meter: meter, store: store, classifications: classifications)
        precondition(neverRead.accountCount == 0 && neverRead.accounts.count == 1 && neverRead.accounts[0].input.observedAt == nil,
                     "An entirely unconfigured provider still has an explicit unavailable reading")
    }
    /// Same provider, live countdown update: ordinary content sizing must not
    /// dismiss an already-open tooltip or restart its presentation delay.
    @MainActor static func verifyDockRelayout(store: MeterStore, preferences: UserDefaults, now: Date) {
        let previousEnabled = store.enabled, previousStyle = store.dockStyle
        let meter = store.meter(.claude)
        let previousReport = meter.report, previousNow = meter.now, previousRead = meter.updatedAt
        defer {
            meter.report = previousReport; meter.now = previousNow; meter.updatedAt = previousRead
            store.enabled = previousEnabled; store.dockStyle = previousStyle
        }
        store.enabled = [.claude]; store.dockStyle = .detailed
        meter.now = now; meter.updatedAt = now
        meter.report = UsageReport(entries: [UsageEntry(id: "synthetic-session", bucketId: "main", bucketName: "Synthetic",
            window: RateLimitWindow(usedPercent: 38, windowDurationMins: 300,
                resetsAt: now.addingTimeInterval(3601).timeIntervalSince1970))], plan: "Synthetic")
        let dock = TopDock(store: store, preferences: preferences, onToggle: {})
        defer { dock.hide(); dock.hoverPanelForTests.window.close(); dock.dockWindow.close() }
        dock.show(); pump(0.15)
        let anchor = dock.dockWindow.contentView!.subviews.first!
        let hover = dock.hoverPanelForTests
        hover.enter(meter, store: store, preferences: preferences, anchor: anchor); pump(0.4)
        precondition(hover.isVisible && hover.providerID == meter.id, "Synthetic tooltip must open before the countdown update")
        let originalWidth = dock.dockWindow.frame.width
        for seconds in [62.0, 122.0, 182.0] {
            meter.now = now.addingTimeInterval(seconds)
            for _ in 0..<6 { dock.dockWindow.contentView!.layoutSubtreeIfNeeded(); pump(0.03) }
            precondition(hover.isVisible && hover.providerID == meter.id,
                         "A live countdown relayout must preserve the visible tooltip for the same provider")
            let rect = dock.dockWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            precondition(abs(hover.window.frame.maxY - (rect.minY - 7)) <= 1,
                         "The retained tooltip must follow its dock anchor")
        }
        precondition(dock.dockWindow.frame.width < originalWidth,
                     "The live 1h→59m boundary must resize the detailed dock; countdowns must not be frozen")
        dock.hide()
        precondition(!hover.isVisible && hover.providerID == nil, "Explicit dock hide still dismisses details")
    }

}
