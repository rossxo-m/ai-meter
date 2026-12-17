import AppKit
import SwiftUI
import Combine

@MainActor private final class DetailProbe: ObservableObject {
    @Published var expanded = false
    var builds = 0
}

@MainActor private struct InlinePreview: View {
    @ObservedObject var probe: DetailProbe
    var body: some View {
        HoverDetails("Synthetic details") {
            let _ = { probe.builds += 1 }()
            Text("Always visible in Expanded").frame(height: 90)
        }.environment(\.inlineHoverDetails, probe.expanded)
    }
}

@main struct HoverDetailsTests {
    @MainActor static func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor static func main() {
        _ = NSApplication.shared
        let state = HoverDetailsState()
        var notifications = 0
        let observation = state.objectWillChange.sink { notifications += 1 }
        state.hover(true)
        pump(0.1)
        state.hover(true)
        pump(0.12)
        precondition(state.presented, "duplicate tracking entry must not restart the preview delay")
        let openedNotifications = notifications
        state.hover(false)
        pump(0.15)
        precondition(state.presented, "preview must remain available while crossing the popover margin")
        state.hover(true, panel: true)
        pump(0.2)
        precondition(state.presented && notifications == openedNotifications,
                     "entering an open preview must cancel dismissal without publishing unchanged presentation")
        state.hover(false, panel: true)
        pump(0.15)
        state.hover(true)
        pump(0.25)
        precondition(state.presented, "returning to the trigger must cancel the old dismissal")
        state.togglePin()
        state.hover(false)
        pump(0.4)
        precondition(state.presented && state.pinned, "pinned details must survive pointer exit")
        state.togglePin()
        let closedNotifications = notifications
        state.close()
        pump(0.4)
        precondition(!state.presented && !state.pinned && notifications == closedNotifications,
                     "repeated close must be idempotent and leave no delayed presentation")
        withExtendedLifetime(observation) {}

        let probe = DetailProbe()
        let host = NSHostingView(rootView: InlinePreview(probe: probe))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 200, width: 350, height: 150),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        pump(0.1)
        precondition(probe.builds == 0, "collapsed details must not build hidden content")
        probe.expanded = true
        pump(0.1)
        host.layoutSubtreeIfNeeded()
        precondition(probe.builds > 0 && host.fittingSize.height >= 90,
                     "Expanded must show inline details without hovering or clicking")
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        print("Hover details tests passed: duplicate tracking, travel grace, pinning, idempotent close, lazy preview, permanent Expanded content")
    }
}
