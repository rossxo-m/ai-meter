import AppKit
import SwiftUI

@MainActor
private final class LayoutModel: ObservableObject {
    @Published var height: CGFloat = 107
    var bodyCount = 0
    var opacity = 0.92
    var reduceTransparency = false
}

private struct TestContent: View {
    @ObservedObject var model: LayoutModel
    var body: some View {
        let _ = { model.bodyCount += 1 }()
        Text("Codex Meter layout check")
            .frame(width: 270, height: model.height)
    }
}

@MainActor
private final class TestDelegate: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem!
    private var panel: StatusPanel!
    private let model = LayoutModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Layout check"
        panel = StatusPanel(content: AnyView(TestContent(model: model)),
                            anchor: { [weak self] in self?.item.button?.window },
                            backgroundOpacity: { [weak self] in self?.model.opacity ?? 0.92 },
                            reduceTransparency: { [weak self] in self?.model.reduceTransparency ?? false })
        Task { await runChecks() }
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func require(_ value: Bool, _ message: String) {
        guard value else {
            print("FAIL: \(message)")
            panel.hide()
            NSStatusBar.system.removeStatusItem(item)
            exit(1)
        }
    }

    private func layoutMatches(height: CGFloat) -> Bool {
        guard let anchor = item.button?.window else { return false }
        return abs(panel.frame.height - height) < 0.01 && abs(panel.frame.maxY - anchor.frame.minY) < 0.01
    }

    private func checkPosition(height: CGFloat) {
        let anchor = item.button!.window!
        require(abs(panel.frame.maxY - anchor.frame.minY) < 0.01,
                "panel top must touch menu bar: panel=\(panel.frame), anchor=\(anchor.frame)")
        require(abs(panel.frame.height - height) < 0.01,
                "content height must update: expected \(height), got \(panel.frame.height)")
        require(abs(panel.frame.width - 270) < 0.01, "panel width must stay compact")
        require(anchor.screen!.frame.contains(panel.frame), "panel must stay on anchor display")
        print("PASS: native panel height \(Int(height)), menu bar gap 0 pt")
    }

    private func runChecks() async {
        let anchorReady = await waitUntil {
            self.item.button?.window.map { $0.isVisible && $0.frame.height > 0 && $0.screen != nil } ?? false
        }
        require(anchorReady, "status item must be visible in an interactive macOS session")
        try? await Task.sleep(nanoseconds: 100_000_000)
        require(model.bodyCount == 0, "an unopened panel must not evaluate its content")
        let opened = await waitUntil { self.panel.show() }
        require(opened, "panel must open")
        let initial = await waitUntil { self.layoutMatches(height: 107) }
        require(initial, "initial content must lay out")
        checkPosition(height: 107)
        let panelWindow = NSApp.windows.first { $0.title == "AI Meter" }!
        let backdrop = panelWindow.contentView!.subviews.compactMap { $0 as? NSVisualEffectView }.first!
        for (requested, expected) in [(0.3, 0.65), (0.8, 0.8), (2.0, 1.0), (Double.nan, 0.92)] {
            model.opacity = requested
            panel.updateAppearance()
            panelWindow.contentView!.displayIfNeeded()
            require(abs(backdrop.alphaValue - expected) < 0.001, "backdrop opacity must be bounded")
            require(backdrop.isHidden == (expected == 1), "the Solid endpoint must replace the material with opaque color")
            require(panelWindow.contentView!.layer?.backgroundColor?.alpha == (expected == 1 ? 1 : 0),
                    "Solid must paint an opaque backdrop; material uses a clear container")
            require(panelWindow.alphaValue == 1 && panelWindow.contentView!.alphaValue == 1,
                    "opacity must never fade the window or text container")
            require(panelWindow.contentView!.subviews.filter { $0 !== backdrop }.allSatisfy { $0.alphaValue == 1 },
                    "text must stay fully opaque")
        }
        model.opacity = 0.65
        model.reduceTransparency = true
        panel.updateAppearance()
        panelWindow.contentView!.displayIfNeeded()
        require(backdrop.isHidden, "Reduce Transparency must override translucent preferences")
        require(panelWindow.contentView!.layer?.backgroundColor?.alpha == 1,
                "Reduce Transparency must paint an opaque backdrop")
        model.reduceTransparency = false
        panel.updateAppearance()
        require(!backdrop.isHidden, "material must return when Reduce Transparency is disabled")

        // Exercise the production hosting view's automatic layout callback. No
        // manual position request after changing SwiftUI's content height.
        model.height = 230
        let grew = await waitUntil { self.layoutMatches(height: 230) }
        require(grew, "panel must grow when loaded content arrives")
        checkPosition(height: 230)
        model.height = 140.5
        let shrank = await waitUntil { self.layoutMatches(height: 141) }
        require(shrank, "panel must shrink when content changes: frame=\(panel.frame), visible=\(panel.isVisible)")
        checkPosition(height: 141)

        // A menu bar preference changes the anchor width while the panel is open.
        let previousAnchor = item.button!.window!.frame
        item.button?.title = "◉"
        let followed = await waitUntil {
            let anchor = self.item.button!.window!
            guard anchor.frame != previousAnchor else { return false }
            let expected = PanelPlacement.frame(anchor: anchor.frame,
                size: self.panel.frame.size, screen: anchor.screen!.frame)
            return abs(self.panel.frame.midX - expected.midX) <= 0.5 && self.panel.frame.maxY == expected.maxY
        }
        require(followed, "panel must follow status item movement")
        checkPosition(height: 141)
        panel.hide()
        require(!panel.isVisible, "panel must hide")
        try? await Task.sleep(nanoseconds: 100_000_000)
        let hiddenCount = model.bodyCount
        model.height = 151
        try? await Task.sleep(nanoseconds: 100_000_000)
        require(model.bodyCount == hiddenCount, "hidden panels must stop observing content changes")
        require(panel.show(), "panel must reopen")
        checkPosition(height: 151)
        panel.hide()
        NSStatusBar.system.removeStatusItem(item)
        print("Status panel integration tests passed")
        NSApplication.shared.terminate(nil)
    }
}

@main
struct StatusPanelTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = TestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
