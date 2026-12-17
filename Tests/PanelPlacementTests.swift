import Foundation
import CoreGraphics

@main
enum PanelPlacementTests {
    static func main() {
        func close(_ actual: CGFloat, _ expected: CGFloat, _ message: String) {
            precondition(abs(actual - expected) < 0.000_001, message)
        }
        func contained(_ frame: NSRect, in screen: NSRect, _ message: String) {
            precondition(frame.minX >= screen.minX && frame.maxX <= screen.maxX
                         && frame.minY >= screen.minY && frame.maxY <= screen.maxY, message)
        }

        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = NSRect(x: 1000, y: 875, width: 40, height: 25)
        let loading = PanelPlacement.frame(anchor: anchor, size: NSSize(width: 270, height: 107), screen: screen)
        let loaded = PanelPlacement.frame(anchor: anchor, size: NSSize(width: 270, height: 230), screen: screen)
        close(loading.maxY, anchor.minY, "Loading panel attaches to the menu bar")
        close(loaded.maxY, loading.maxY, "Fetching data and growing from 107 to 230 points must not move the top")
        close(loaded.minY, loading.minY - 123, "Additional content grows downward")
        close(loaded.midX, anchor.midX, "Panel is centered below the status item")
        close(loaded.width, 270, "Normal display preserves the compact width")

        for origin in [NSPoint(x: -1440, y: -200), NSPoint(x: 1440, y: 300)] {
            let translatedScreen = screen.offsetBy(dx: origin.x, dy: origin.y)
            let translatedAnchor = anchor.offsetBy(dx: origin.x, dy: origin.y)
            let result = PanelPlacement.frame(anchor: translatedAnchor,
                size: loaded.size, screen: translatedScreen)
            close(result.minX, loaded.minX + origin.x, "Horizontal display origin is preserved")
            close(result.maxY, loaded.maxY + origin.y, "Vertical display origin is preserved")
            contained(result, in: translatedScreen, "Panel fits the selected display")
        }

        for (x, expectedX) in [(CGFloat(0), CGFloat(8)), (CGFloat(1400), CGFloat(1162))] {
            let edgeAnchor = NSRect(x: x, y: 875, width: 40, height: 25)
            let result = PanelPlacement.frame(anchor: edgeAnchor, size: loaded.size, screen: screen)
            close(result.minX, expectedX, "Horizontal edge keeps an 8-point inset")
            close(result.maxY, anchor.minY, "Clamping horizontally must not move the top")
        }

        let huge = PanelPlacement.frame(anchor: anchor, size: NSSize(width: 5000, height: 5000), screen: screen)
        close(huge.height, 875, "Oversized content is limited to the space below the menu bar")
        close(huge.minY, screen.minY, "Tall panel stays above the screen bottom")
        close(huge.maxY, anchor.minY, "Tall panel does not overlap the menu bar")
        close(huge.width, 1424, "Oversized width leaves both horizontal margins")

        let narrowScreen = NSRect(x: -200, y: -100, width: 200, height: 500)
        let narrow = PanelPlacement.frame(anchor: NSRect(x: -40, y: 375, width: 40, height: 25),
            size: loaded.size, screen: narrowScreen)
        close(narrow.width, 184, "Narrow display caps the panel width")
        contained(narrow, in: narrowScreen, "Narrow display does not produce an offscreen panel")
        let tinyScreen = NSRect(x: 0, y: 0, width: 12, height: 40)
        let tiny = PanelPlacement.frame(anchor: NSRect(x: 0, y: 30, width: 12, height: 10),
            size: loaded.size, screen: tinyScreen)
        close(tiny.width, 12, "A screen smaller than the margins retains usable width")
        contained(tiny, in: tinyScreen, "Tiny screen still contains the frame")

        let fractionalAnchor = NSRect(x: 1000.25, y: 875.5, width: 39.5, height: 24.5)
        let fractional = PanelPlacement.frame(anchor: fractionalAnchor,
            size: NSSize(width: 270, height: 230.25), screen: screen)
        close(fractional.maxY, 875.5, "Fractional point geometry is not rounded to pixels")
        close(fractional.height, 230.25, "Content height stays in points")

        precondition(PanelPlacement.frame(anchor: anchor, size: loaded.size, screen: .zero) == .zero,
                     "Invalid screen returns an empty frame")
        precondition(PanelPlacement.frame(anchor: anchor, size: NSSize(width: CGFloat.infinity, height: 230), screen: screen) == .zero,
                     "Non-finite input returns an empty frame")
        let bottomAnchor = NSRect(x: 400, y: 12, width: 150, height: 34)
        let above = PanelPlacement.frame(anchor: bottomAnchor, size: loaded.size, screen: screen)
        close(above.minY, bottomAnchor.maxY, "A freely placed pill near the bottom opens its panel above")
        close(above.height, loaded.height, "Bottom placement preserves usable panel height")
        let screens = [DockPlacement.Screen(id: "main", visible: screen),
                       DockPlacement.Screen(id: "left", visible: screen.offsetBy(dx: -1440, dy: -200))]
        precondition(DockPlacement.screen(screens, savedID: "left") == screens[1])
        precondition(DockPlacement.screen(screens.reversed(), savedID: "main") == screens[0])
        precondition(DockPlacement.screen(screens, savedID: "unplugged") == screens[0])
        precondition(DockPlacement.screen(screens, savedID: "main", point: CGPoint(x: -500, y: 100)) == screens[1])
        for display in screens {
            for point in [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0.3, y: 0.4), CGPoint(x: -2, y: 5)] {
                let pill = DockPlacement.frame(size: CGSize(width: 280, height: 34), visible: display.visible,
                                               relative: point, locked: false)
                contained(pill, in: display.visible, "Free movement clamps on every display")
                let saved = DockPlacement.relative(frame: pill, visible: display.visible)
                precondition(DockPlacement.frame(size: pill.size, visible: display.visible, relative: saved, locked: false) == pill,
                             "Relative placement round trips independently of screen origin")
                let locked = DockPlacement.frame(size: pill.size, visible: display.visible, relative: saved, locked: true)
                close(locked.maxY, display.visible.maxY - 8, "Top lock overrides only vertical placement")
            }
        }
        let detachedCenter = CGRect(x: 1290, y: 500, width: 800, height: 400)
        precondition(DockPlacement.screen(screens, savedID: "left", targetFrame: detachedCenter) == screens[0],
                     "An offscreen midpoint still attaches to the display containing the window's visible portion")
        let spanning = CGRect(x: -1200, y: 50, width: 1400, height: 500)
        precondition(DockPlacement.screen(screens, savedID: "main", targetFrame: spanning) == screens[1],
                     "A spanning window chooses the display with the greatest visible intersection")
        let defaults = DockDisplayPreferences.resolve(dock: nil, menu: nil)
        precondition(!defaults.dock && defaults.menu, "A new install starts with one glance surface")
        for dock in [false, true] {
            for menu in [false, true] {
                let restored = DockDisplayPreferences.resolve(dock: dock, menu: menu)
                precondition(restored.dock == dock && restored.menu == (menu || !dock),
                             "Explicit choices survive except unreachable both-hidden configuration")
            }
        }
        func candidate(_ id: Int, _ bundle: String, onScreen: Bool = true, layer: Int = 0,
                       alpha: Double = 1, frame: CGRect = CGRect(x: 0, y: 0, width: 800, height: 600)) -> AIControlWindows.Candidate {
            .init(id: id, pid: Int32(id), bundleID: bundle, frame: frame, layer: layer, alpha: alpha, onScreen: onScreen)
        }
        let ai = candidate(1, "com.google.antigravity")
        let claude = candidate(2, "com.anthropic.claudefordesktop", frame: CGRect(x: 900, y: 0, width: 800, height: 600))
        let browser = candidate(3, "com.google.Chrome")
        let terminal = candidate(4, "com.apple.Terminal")
        precondition(AIControlWindows.select([browser, terminal], frontmostPID: 3, previousID: nil) == nil,
                     "Generic browser and terminal windows never trigger attachment")
        precondition(AIControlWindows.select([ai, claude], frontmostPID: 2, previousID: 1) == claude)
        precondition(AIControlWindows.select([ai, claude], frontmostPID: 3, previousID: 2) == claude,
                     "An unrelated active app does not cause target churn")
        precondition(AIControlWindows.select([candidate(5, ai.bundleID, onScreen: false),
            candidate(6, ai.bundleID, layer: 2), candidate(7, ai.bundleID, alpha: 0),
            candidate(8, ai.bundleID, frame: CGRect(x: 0, y: 0, width: 20, height: 20))],
            frontmostPID: nil, previousID: nil) == nil, "Hidden, utility and tiny windows are excluded")
        let covered = candidate(20, "com.google.antigravity")
        let fullCover = candidate(21, "com.apple.finder")
        precondition(AIControlWindows.select([fullCover, covered], frontmostPID: nil, previousID: 20) == nil,
                     "One higher opaque window fully covers the AI window")
        let leftCover = candidate(22, "com.apple.finder", frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let rightCover = candidate(23, "com.apple.finder", frame: CGRect(x: 400, y: 0, width: 400, height: 600))
        precondition(AIControlWindows.select([leftCover, rightCover, covered], frontmostPID: nil, previousID: 20) == nil,
                     "Several higher windows can jointly cover the AI window")
        precondition(AIControlWindows.select([leftCover, covered], frontmostPID: nil, previousID: 20) == covered,
                     "A partially visible AI window remains eligible")
        precondition(AIControlWindows.select([covered, fullCover], frontmostPID: nil, previousID: nil) == covered,
                     "A lower window never covers a higher AI window")
        let offscreenAI = candidate(27, "com.google.antigravity", frame: CGRect(x: -400, y: 0, width: 800, height: 600))
        precondition(AIControlWindows.select([leftCover, offscreenAI], frontmostPID: nil, previousID: nil,
            screens: [CGRect(x: 0, y: 0, width: 1440, height: 900)]) == nil,
            "Offscreen fragments cannot make a completely covered on-screen portion appear visible")
        for transparentCover in [candidate(24, "com.apple.finder", alpha: 0.5),
                                 candidate(25, "com.apple.finder", alpha: .nan),
                                 candidate(26, "com.apple.finder", layer: 2)] {
            precondition(AIControlWindows.select([transparentCover, covered], frontmostPID: nil, previousID: nil) == covered,
                         "Translucent, unknown-opacity and non-normal windows do not prove complete cover")
        }
        print("PanelPlacementTests passed")
    }
}
