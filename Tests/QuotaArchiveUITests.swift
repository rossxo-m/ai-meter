import AppKit
import SwiftUI

@main enum QuotaArchiveUITests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let now = Date()
        let store = QuotaArchiveStore(url: nil)
        let points: [BurnHistory.Sample] = (0..<100).map { index in
            .init(time: now.addingTimeInterval(Double(index - 100) * 3_600),
                  used: Double(index % 40) * 2, resetsAt: now.timeIntervalSince1970 + 3_600)
        }
        store.capture(["account-v2/codex/17:demo@example.test0:0:/3:pro": ["codex/primary/minutes:10080": points]], now: now)
        store.flush()
        let deadline = Date().addingTimeInterval(5)
        while store.series.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(store.series.count == 1)
        for width in [CGFloat(320), 900] {
            for dark in [false, true] {
                let root = QuotaArchiveBrowser(archive: store, now: now).padding(12).frame(width: width)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let view = NSHostingView(rootView: root)
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 600),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                for _ in 0..<10 {
                    view.frame = NSRect(origin: .zero, size: view.fittingSize)
                    window.setContentSize(view.fittingSize)
                    view.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                precondition(view.fittingSize.width <= width + 1 && view.fittingSize.height > 200)
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/quota-archive-\(Int(width))-\(dark ? "dark" : "light").png"))
                window.contentView = nil; window.close()
            }
        }
        print("Quota archive native UI renders passed: 320/900 px, light/dark, saved readings with no signed-in provider")
    }
}
