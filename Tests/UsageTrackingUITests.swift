import AppKit
import SwiftUI

/// Offline native renders: every identity/count is synthetic and provider readers are never called.
@main enum UsageTrackingUITests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let domain = "AIMeter.UsageTrackingUI.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let accounts = AccountCache(preferences: preferences)
        let activity = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        let imports = UsageSourceImports(directory: nil)
        let reports = [ ("local", 100), ("cloud", 40), ("account", 160) ].map { lane, total in
            UsageSourceReport(report_id: "synthetic-\(lane)", provider: "codex",
                account: .init(email: "synthetic@example.invalid", plan_class: "personal"), lane: lane,
                source_label: "Synthetic \(lane) observation", period: .init(label: "Synthetic period; timezone unspecified"),
                observed_at: 1_800_000_000, tokens: .init(basis: "provider-total", total: Int64(total)),
                reported_cost: .init(currency: "USD", micros: 0), estimated_cost: .init(currency: "EUR", micros: 200_000),
                credits_micros: 3_000_000, attribution: "explicit", coverage: "observed")
        }
        imports.loadForTests(reports)
        for width in [280, 760] { for lane in ["local", "cloud", "account"] { for dark in [false, true] {
            var pane = UsageTrackingView(activity: activity, imports: imports)
            pane.configureForTests(lane: lane, preferences: preferences)
            let root = pane.padding(12).frame(width: CGFloat(width)).background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: root)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 1200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded(); let size = host.fittingSize
                window.setContentSize(size); host.frame = NSRect(origin: .zero, size: size)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(abs(host.fittingSize.width - CGFloat(width)) < 1, "Source pane fits native panel width")
            precondition(host.fittingSize.height > 300 && host.fittingSize.height < 4000, "Bounded synthetic source pane")
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to:
                URL(fileURLWithPath: ".build/usage-tracking-\(lane)-\(width)-\(dark ? "dark" : "light").png"))
        } } }
        print("Native usage sources rendered at 280/760 widths, all three lanes, light/dark, hidden synthetic identities and separate money/credits.")
    }
}
