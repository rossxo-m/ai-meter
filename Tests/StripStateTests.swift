import AppKit
import Foundation

/// The glance state the menu bar strip and the top dock pill share, checked against the iPhone's
/// LoginBoard cases and the Windows tray: Week first, any used-up main window stops the login, Cursor's
/// plan and single Antigravity models never do, and older or relayed values are never current.
/// Synthetic windows only.
@main enum StripStateTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static var t: Double { now.timeIntervalSince1970 }

    static func window(_ id: String, used: Double?, minutes: Int?, in offset: Double?, period: String? = nil,
                       bucketName: String? = nil) -> UsageEntry {
        let bucket = String(id.split(separator: "/").first ?? "")
        return UsageEntry(id: id, bucketId: bucket, bucketName: bucketName ?? bucket.capitalized,
                          window: RateLimitWindow(usedPercent: used, windowDurationMins: minutes,
                                                  resetsAt: offset.map { t + $0 }, periodName: period))
    }

    static func claude(short: Double?, week: Double?, shortIn: Double = 4_800, weekIn: Double = 4 * 86_400) -> [UsageEntry] {
        [window("claude/five_hour", used: short, minutes: 300, in: shortIn),
         window("claude/seven_day", used: week, minutes: 10_080, in: weekIn)]
    }

    static func state(_ entries: [UsageEntry], provider: Provider = .claude, stale: Bool = false, via: String? = nil,
                      selected: String? = nil, error: String? = nil) -> StripState {
        StripState(provider: provider, entries: entries, selectedID: selected, readAt: now.addingTimeInterval(-30),
                   stale: stale, via: via, error: error, now: now)
    }

    @MainActor static func main() throws {
        weekLeads()
        usedUpMainWindowsStopTheLogin()
        separateLimitsNeverStopTheLogin()
        antigravityLeadsWithTheModelThatHasRoom()
        olderAndRelayedValuesAreNeverCurrent()
        try meterIntegration()
        try exhaustedRingIsNotAClosedArc()
        print("Strip state tests passed: \(checks) synthetic checks.")
    }

    static func weekLeads() {
        let healthy = state(claude(short: 30, week: 38))
        check(healthy.headline?.id == "claude/seven_day" && healthy.label == "Week", "the Week leads, not the busier 5 hours")
        check(healthy.left == 62 && healthy.leftText == "62" && healthy.level == .ok, "the number is the Week's percent left")
        check(healthy.current && !healthy.atLimit && !healthy.stop && healthy.mark == .none, "a healthy current login")
        check(healthy.short?.id == "claude/five_hour", "the 5 hours is shown beside the Week")
        check(abs(healthy.arcFraction - 0.62) < 0.0001, "the arc fills by what is left")
        check(state(claude(short: 10, week: 88)).level == .low, "12% left is Low")
        check(state(claude(short: 10, week: 96)).level == .nearlyOut, "4% left is Nearly out")
        check(state(claude(short: 10, week: 80)).level == .low && state(claude(short: 10, week: 79)).level == .ok,
              "20% left is the Low boundary")
        let shortNearlyOut = state(claude(short: 99, week: 20))
        check(shortNearlyOut.level == .ok && !shortNearlyOut.atLimit, "a nearly empty 5 hours with room left: the Week decides")
        check(shortNearlyOut.shortLevel == .nearlyOut && shortNearlyOut.accessibilityText.contains("Week · 80% left · 5 hours 1% left, nearly out"),
              "the nearly empty 5 hours is still named")
        check(healthy.accessibilityText.hasPrefix("Claude · Week · 62% left · 5 hours 70% left · resets "),
              "spoken: the Week, then the 5 hours, then the Week's reset")
        check(state(claude(short: 10, week: 88)).accessibilityText.hasPrefix("Claude · Week · 12% left, low · 5 hours 90% left"),
              "the level is said in words, not only by color")
        check(state(claude(short: 10, week: 96)).accessibilityText.contains("4% left, nearly out"), "nearly out is said")
        // The same boundary as the label: anything that rounds to "0% left" is used up.
        check(!StripState.usedUp(RateLimitWindow(usedPercent: 99.4, windowDurationMins: 300, resetsAt: nil)), "1% left is not used up")
        check(!StripState.usedUp(RateLimitWindow(usedPercent: 99.5, windowDurationMins: 300, resetsAt: nil)), "99.5% used reads 1% left")
        check(StripState.usedUp(RateLimitWindow(usedPercent: 99.6, windowDurationMins: 300, resetsAt: nil)), "0% left is used up")
        check(state(claude(short: 10, week: 99.6)).leftText == "0" && state(claude(short: 10, week: 99.6)).arcFraction == 0,
              "0% left draws no arc")
        check(state(claude(short: 10, week: 0)).arcFraction == 1, "an untouched Week is a full arc")
        let unknown = state(claude(short: nil, week: nil))
        check(unknown.label == "Week" && unknown.left == nil && unknown.level == nil && !unknown.current,
              "an unknown Week still leads, as unknown")
        check(unknown.short?.id == "claude/five_hour" && unknown.shortLevel == nil, "an unknown 5 hours still follows the Week")
        check(unknown.accessibilityText.hasPrefix("Claude · Week · usage unknown · 5 hours usage unknown"), "unknown is spoken as unknown")
        let chosen = state(claude(short: 30, week: 38), selected: "claude/five_hour")
        check(chosen.label == "5 hours" && chosen.left == 70 && chosen.short == nil, "a chosen headline limit is kept")
    }

    static func usedUpMainWindowsStopTheLogin() {
        let blockedShort = state(claude(short: 100, week: 45))
        check(blockedShort.headline?.id == "claude/seven_day" && blockedShort.left == 55, "the Week still leads at limit")
        check(blockedShort.atLimit && blockedShort.stop && !blockedShort.exhausted && !blockedShort.headlineBlocks,
              "an exhausted 5 hours under a healthy Week puts the login at limit")
        check(blockedShort.blocking.map(\.id) == ["claude/five_hour"] && blockedShort.backAt == t + 4_800,
              "back when the 5 hours resets")
        check(blockedShort.blockedText == "5 hours: at limit · back \(StripState.clock(t + 4_800, now: now)) (in 1 h 20 min)",
              "the back time is said in words")
        check(blockedShort.blockedShort == "at limit · back " + StripState.clock(t + 4_800, now: now),
              "the detailed pill says when it is back")
        check(blockedShort.shortLevel == nil && !blockedShort.accessibilityText.contains("5 hours 0% left"),
              "the blocking 5 hours is said once, as at limit")
        check(blockedShort.accessibilityText.contains("55% left · 5 hours: at limit · back"), "spoken: the Week, then at limit")
        let both = state(claude(short: 100, week: 100))
        check(both.atLimit && both.exhausted && both.headlineBlocks && both.backAt == t + 4 * 86_400,
              "both used up: back at the latest reset")
        check(both.blockedText?.hasPrefix("5 hours and Week: at limit · back") == true, "every blocking window is named")
        let unknownWeek = state(claude(short: 100, week: nil))
        check(unknownWeek.atLimit && unknownWeek.backAt == nil && unknownWeek.blockedShort == "at limit",
              "no back time while another main window is unknown")
        check(unknownWeek.blockedText == "5 hours: at limit · resets \(StripState.clock(t + 4_800, now: now))",
              "without a promise, only the window's own reset")
        let passed = state(claude(short: 100, week: 45, shortIn: -60))
        check(!passed.atLimit, "a window past its reset may have refilled, so it does not stop the login")
        let noReset = state([window("claude/five_hour", used: 100, minutes: 300, in: nil),
                             window("claude/seven_day", used: 45, minutes: 10_080, in: 86_400)])
        check(noReset.atLimit && noReset.backAt == nil && noReset.blockedText == "5 hours: at limit · back time unknown",
              "a window without a reset never borrows another's")
    }

    static func separateLimitsNeverStopTheLogin() {
        let modelCap = state(claude(short: 10, week: 45) + [window("fable/seven_day", used: 100, minutes: 10_080, in: 86_400,
                                                                     bucketName: "Fable")])
        check(!modelCap.atLimit && modelCap.caps.map(\.id) == ["fable/seven_day"] && modelCap.level == .ok,
              "a model cap is a separate limit")
        check(modelCap.capNotes == ["Fable: at limit · resets \(StripState.clock(t + 86_400, now: now)) · other limits still apply"],
              "the cap is named without stopping the login")
        let cursor = state([window("cursor/plan", used: 100, minutes: nil, in: 10 * 86_400, period: "Billing cycle"),
                            window("auto/plan", used: 100, minutes: nil, in: 10 * 86_400, period: "Auto")], provider: .cursor)
        check(!cursor.atLimit && cursor.backAt == nil && cursor.blocking.isEmpty, "Cursor's plan running out never stops the login")
        check(cursor.exhausted && cursor.stop && cursor.arcFraction == 0, "a used-up plan is an empty track with the stop mark")
        check(cursor.capNotes.first?.hasPrefix("Billing cycle: included usage used") == true
              && cursor.capNotes.first?.hasSuffix("bonus or on-demand usage may continue") == true, "plan used, not blocked")
        check(cursor.capNotes.count == 2 && cursor.capNotes[1].hasPrefix("Auto: at limit"), "Cursor's other buckets are caps")
        let ring = StatusRing(cursor)
        check(ring.stop && ring.current && ring.left == 0, "the menu bar marks the used-up plan")
    }

    static func antigravityLeadsWithTheModelThatHasRoom() {
        func model(_ name: String, _ used: Double?, _ offset: Double?) -> UsageEntry {
            window("antigravity/\(name)", used: used, minutes: nil, in: offset, period: name)
        }
        let oneCapped = state([model("Claude Opus 4.6", 100, 3 * 3_600), model("Gemini 3.1 Pro", 20, 5 * 3_600),
                               model("Gemini 3.8 Flash", 10, 5 * 3_600)], provider: .antigravity)
        check(oneCapped.label == "Gemini 3.8 Flash" && oneCapped.left == 90, "one capped model is not the provider's state")
        check(!oneCapped.atLimit && !oneCapped.stop && oneCapped.caps.count == 1, "a single model never stops the login")
        check(oneCapped.capNotes == ["1 of 3 models at limit"], "the capped model is counted")
        let capped = model("A", 100, 3_600)
        let pastReset = state([capped, model("B", 30, -60)], provider: .antigravity)
        check(pastReset.headline?.id == "antigravity/B" && pastReset.lastKnown, "a model past its reset may have room")
        check(state([capped, model("B", nil, nil)], provider: .antigravity).headline?.id == "antigravity/B",
              "an unknown model may have room")
        let incomplete = state([capped, model("B", nil, nil)], provider: .antigravity)
        check(incomplete.capNotes == ["1 of 2 models at limit"] && !incomplete.accessibilityText.contains("still available"),
              "an unknown model is not asserted available")
        check(pastReset.capNotes == ["1 of 2 models at limit"] && !pastReset.accessibilityText.contains("still available"),
              "a reset-pending model is not asserted available")
        let all = state([capped, model("B", 100, 7_200)], provider: .antigravity)
        check(all.headline?.id == "antigravity/A" && all.atLimit && all.backAt == t + 3_600,
              "every model a current cap: at limit, back when the first resets")
        check(all.blockedText?.hasPrefix("Every model: at limit · back") == true, "named as every model")
    }

    static func olderAndRelayedValuesAreNeverCurrent() {
        let stale = state(claude(short: 100, week: 38), stale: true)
        check(!stale.current && stale.lastKnown && stale.mark == .lastKnown && stale.left == 62, "an old value is last known")
        check(!stale.atLimit && !stale.stop, "an old reading cannot promise the login is at its limit")
        check(stale.lastKnownText == "Last known · read just now", "the age is said")
        check(stale.accessibilityText.contains("62% left, last known") && stale.accessibilityText.contains("read just now")
              && !stale.accessibilityText.contains("at limit"), "spoken as last known")
        let staleRing = StatusRing(stale)
        check(!staleRing.current && staleRing.mark == .lastKnown && !staleRing.stop, "the ring is gray and marked")
        let relayed = state(claude(short: 100, week: 45), via: "Studio")
        check(!relayed.current && !relayed.lastKnown && relayed.mark == .relayed, "a relayed value is marked, not current")
        check(relayed.atLimit && relayed.stop, "a fresh relayed reading still shows the login at its limit")
        check(relayed.viaText == "Via Studio · read just now" && relayed.accessibilityText.contains("via Studio"),
              "spoken with its device")
        let pending = state(claude(short: 30, week: 38, weekIn: -60))
        check(pending.lastKnown && !pending.current && !pending.exhausted, "a Week past its reset is last known")
        let failed = state([], error: "Synthetic failure")
        check(failed.headline == nil && StatusRing(failed).failed && failed.accessibilityText == "Claude · usage unavailable",
              "a failed read with nothing known")
        check(StatusRing(state(claude(short: nil, week: nil))).mark == .none, "unknown is a dashed track, not a mark")
    }

    @MainActor static func meterIntegration() throws {
        let suite = "AIMeter.StripState.Synthetic"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let meter = ProviderMeter(provider: .antigravity, preferences: preferences, read: { fatalError("Tests must not read providers") })
        meter.now = now
        meter.updatedAt = now.addingTimeInterval(-30)
        meter.report = UsageReport(entries: [
            window("antigravity/Claude Opus 4.6", used: 100, minutes: nil, in: 3_600, period: "Claude Opus 4.6"),
            window("antigravity/Gemini 3.1 Pro", used: 20, minutes: nil, in: 3_600, period: "Gemini 3.1 Pro")])
        check(meter.report?.entries.first?.id == "antigravity/Claude Opus 4.6", "the report keeps its own main limit")
        check(meter.report?.preferredEntry?.id == "antigravity/Gemini 3.1 Pro", "the preferred entry leads with the model that has room")
        let uncalibrated = StripState(meter)
        check(meter.entry?.id == "antigravity/Gemini 3.1 Pro" && uncalibrated.headline?.id == AntigravityAggregate.entryID
              && uncalibrated.left == nil, "uncalibrated Combined stays unknown across the pill and menu bar")
        check(uncalibrated.caps.count == 1 && uncalibrated.modelCount == 2,
              "model caps still use the raw provider entries")
        meter.selectedID = "antigravity/Gemini 3.1 Pro"
        check(StripState(meter).headline?.id == meter.selectedID && StripState(meter).left == 80,
              "an explicitly selected model drives the shared display")
        let codex = ProviderMeter(provider: .codex, preferences: preferences, read: { fatalError("Tests must not read providers") })
        codex.now = now
        codex.updatedAt = now.addingTimeInterval(-60)
        var report = UsageReport(entries: [window("codex/primary", used: 100, minutes: 300, in: 4_800),
                                           window("codex/secondary", used: 45, minutes: 10_080, in: 3 * 86_400)])
        report.sourceDevice = "Studio"
        codex.report = report
        let relayed = StripState(codex)
        check(relayed.via == "Studio" && relayed.atLimit && relayed.label == "Week" && relayed.left == 55, "a relayed meter")
        let ring = StatusIndicator.rings([codex], codexUnread: true)[0]
        check(ring.mark == .relayed && ring.stop && ring.unreadAnnouncement && StatusIndicator.ringWidth(ring) == 24,
              "the status item ring carries the relayed mark and the stop mark")
        codex.report?.entries[0] = window("codex/primary", used: 100, minutes: 300, in: -1)
        codex.selectedID = codex.report?.entries[0].id
        let projected = StripState(codex)
        check(projected.left == 100 && !projected.current && projected.assumedReset != nil
              && projected.accessibilityText.contains("not read since"), "scheduled resets match the panel and remain unconfirmed")
        check(codex.report?.entries[0].window.usedPercent == 100, "display projection leaves raw usage unchanged")
        codex.selectedID = nil
        codex.universalReset = UniversalReset(id: "synthetic-reset", provider: .codex,
            date: now.addingTimeInterval(-30), note: "Synthetic universal reset", url: nil)
        let announced = StripState(codex)
        check(announced.left == 100 && !announced.current && announced.accessibilityText.contains("reset for everyone"),
              "universal reset display agrees across the panel and shared glance")
        check(codex.report?.entries[1].window.usedPercent == 45, "universal projection preserves observed quota")
        codex.universalReset = nil
        let shortProjected = StripState(codex)
        check(shortProjected.headline?.id == "codex/secondary" && shortProjected.assumedReset == nil
              && shortProjected.accessibilityText.contains("5 hours 100% left · Reset")
              && shortProjected.accessibilityText.contains("not read since"), "a projected shorter window carries its own reset provenance")
        check(DockHoverSummary(codex).lines.contains { $0.text.hasPrefix("5 hours · 100% left") && $0.text.contains("not read since") },
              "hover discloses the short window's projected reset")
        codex.report?.entries[1] = window("codex/secondary", used: 100, minutes: 10_080, in: 3 * 86_400)
        check(StripState(codex).atLimit && StripState(codex).backAt == nil,
              "an assumed-reset short window cannot prove the login's future back time")
        codex.error = "Synthetic failure"
        check(StripState(codex).lastKnown && !StripState(codex).atLimit, "a failed refresh makes the value last known")
    }

    /// Draws the strip at 4x and samples along the ring: a used-up Week is an empty track with a red
    /// stop mark at 12 o'clock, never a closed arc; 62% left fills only the first 62% clockwise.
    @MainActor static func exhaustedRingIsNotAClosedArc() throws {
        let appearance = NSAppearance(named: .aqua)!
        let scale: CGFloat = 4
        func render(_ ring: StatusRing) -> NSBitmapImageRep {
            let strip = StatusIndicator.strip([ring], showPercentage: true, appearance: appearance)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(strip.size.width * scale),
                                       pixelsHigh: Int(strip.size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = strip.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            strip.draw(in: NSRect(origin: .zero, size: strip.size))
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        // The ring's centre: after the glyph and gap, in the middle of a 20 pt ring.
        let center = NSPoint(x: StatusIndicator.glyphSize + StatusIndicator.glyphGap + 10, y: 10)
        func sample(_ rep: NSBitmapImageRep, clockwise degrees: CGFloat) -> NSColor {
            let radians = (90 - degrees) * .pi / 180
            let x = (center.x + cos(radians) * StatusIndicator.radius) * scale
            let y = (center.y + sin(radians) * StatusIndicator.radius) * scale
            return rep.colorAt(x: Int(x.rounded()), y: Int((CGFloat(rep.pixelsHigh) - y).rounded()))!
        }
        let exhausted = state(claude(short: 10, week: 100))
        let empty = render(StatusRing(exhausted))
        let around = stride(from: CGFloat(30), through: 330, by: 10).map { sample(empty, clockwise: $0).alphaComponent }
        check(around.allSatisfy { $0 < 0.4 }, "a used-up window draws only the faint track, never a closed ring")
        let top = sample(empty, clockwise: 0)
        check(top.alphaComponent > 0.8 && top.redComponent > 0.6 && top.greenComponent < 0.35, "a red stop mark at 12 o'clock")

        let healthy = render(StatusRing(state(claude(short: 10, week: 38))))
        check(stride(from: CGFloat(25), through: 200, by: 15).allSatisfy { sample(healthy, clockwise: $0).alphaComponent > 0.7 },
              "62% left fills clockwise from 12 o'clock")
        check(stride(from: CGFloat(245), through: 340, by: 15).allSatisfy { sample(healthy, clockwise: $0).alphaComponent < 0.4 },
              "the used part stays track")
        check(sample(healthy, clockwise: 0).redComponent < 0.3, "no stop mark while the login has room")
        check(StatusIndicator.arcAngles(left: 0.4) == nil && StatusIndicator.arcAngles(left: nil) == nil,
              "nothing left, or unknown, draws no arc")
    }
}
