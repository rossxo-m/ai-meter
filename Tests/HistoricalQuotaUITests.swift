import AppKit
import SwiftUI

@main enum HistoricalQuotaUITests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let now = Date()
        let start = now.addingTimeInterval(-10 * 3_600)
        let context = ActivityDayContext.current
        var ledger = ActivityLedger()
        for hour in 0..<8 { ledger.hours[hourKey(start.addingTimeInterval(Double(hour) * 3_600))] = 10_000 }
        for day in 1...180 where day != 30 && day != 60 {
            let date = context.calendar.date(byAdding: .day, value: -day, to: now)!
            ledger.add(date, model: "Synthetic model", .init(input: Int64(day % 20) * 50_000), now: now, context: context)
        }
        let samples: [BurnHistory.Sample] = [0, 2, 4, 6].map { hour in
            .init(time: start.addingTimeInterval(Double(hour) * 3_600), used: 10 + Double(hour) * 2,
                  resetsAt: start.addingTimeInterval(6 * 86_400).timeIntervalSince1970)
        }
        let row = QuotaArchiveSeries(id: "account-v2/claude/claude-owner-v1/7:account12:organization/3:pro|claude/weekly_all/minutes:10080", provider: .claude,
            title: "Synthetic reference plan · Week", provenance: "Saved original account and plan", minutes: 10_080, samples: samples)
        let coverage = ActivityCoverage(status: "complete", hourly: .init(since: start, through: start.addingTimeInterval(8 * 3_600)))
        let suite = "AIMeter.HistoricalQuota.Synthetic.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let activity = ActivityStore(accounts: AccountCache(preferences: prefs), preferences: prefs, cacheDirectory: nil)
        activity.load(local: [.claude: ledger], cursor: ActivityLedger(), coverage: [.claude: coverage])
        let controller = HistoricalQuotaController()
        Task { await controller.prepare(series: [row], ledger: ledger, coverage: coverage, context: context, now: now) }
        let deadline = Date().addingTimeInterval(5)
        while controller.results.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(controller.results.count == 1 && controller.results[0].days.count == 178)
        for width in [CGFloat(320), 900] {
            for dark in [false, true] {
                let root = HistoricalQuotaView(provider: .claude, series: [row], archiveRevision: 1, activity: activity, now: now)
                    .padding(12).frame(width: width).background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: root)
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 700),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = view
                for _ in 0..<50 {
                    view.frame = NSRect(origin: .zero, size: view.fittingSize)
                    window.setContentSize(view.fittingSize); view.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                precondition(view.fittingSize.width <= width + 1 && view.fittingSize.height > 300)
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/historical-quota-\(Int(width))-\(dark ? "dark" : "light").png"))
                window.contentView = nil; window.close()
            }
        }
        print("Historical quota native UI passed: worker preparation, 180-day history with gaps, 320/900 widths, light/dark, separate estimate chart")
    }
}
