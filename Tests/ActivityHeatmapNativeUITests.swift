import AppKit
import SwiftUI

/// Synthetic events are delivered directly to an offscreen native view. No global
/// pointer, keyboard event, provider state or user preference is changed.
@MainActor enum ActivityHeatmapNativeUITests {
    static func run() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let axis = ActivityDailyAxis(now: now, days: 198_319)
        let values = [axis.key(at: 0): ["Synthetic": Int64(100)], axis.key(at: 198_318): ["Synthetic": Int64(300)]]
        let plot = ActivityPlotModel(ActivityBarData(breakdown: values, now: now, days: axis.count))
        let scroll = ActivityHeatmapScroll(frame: NSRect(x: 0, y: 0, width: 760, height: 160))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let document = ActivityHeatmapDocument()
        scroll.documentView = document
        document.observeViewport(scroll.contentView)
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 160),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        var hovered: Int? = 0
        var pin: ActivityChartPin? = .at(0, in: plot)
        var keyMoves = 0
        func update() {
            ActivityVirtualHeatmap(
                plot: plot, scheme: .light, selected: pin?.index(in: plot) ?? hovered,
                pinned: pin != nil, hover: { hovered = $0 },
                tap: { index in
                    if pin == nil, let index {
                        pin = .at(index, in: plot)
                    } else {
                        hovered = index
                        pin = nil
                    }
                },
                move: { offset in
                    keyMoves += 1
                    if let next = plot.movedIndex(from: pin?.index(in: plot) ?? hovered, offset: offset) {
                        pin = .at(next, in: plot)
                    }
                }
            ).update(scroll)
            scroll.layoutSubtreeIfNeeded()
        }
        update()
        precondition(document.hasBoundedBacking, "Tall document must not allocate a painted full-history backing")
        for index in [0, axis.count / 2, axis.count - 1] {
            pin = .at(index, in: plot)
            update()
            precondition(document.visibleRect.intersects(document.cellRect(index)))
            let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds)!
            precondition(bitmap.pixelsHigh < 500, "Backing bitmap must cover the viewport")
            scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
        }
        scroll.setFrameSize(NSSize(width: 320, height: 160))
        update()
        precondition(document.visibleRect.intersects(document.cellRect(axis.count - 1)))
        pin = .at(10, in: plot)
        update()
        let point = document.convert(NSPoint(x: document.cellRect(11).midX, y: document.cellRect(11).midY), to: nil)
        let click = NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        document.mouseDown(with: click)
        precondition(pin == nil && hovered == 11, "Unpin must restore the current hit, not the old hover")
        precondition(window.firstResponder === document)
        update()
        let right = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 124)!
        document.keyDown(with: right)
        update()
        precondition(keyMoves == 1 && pin?.index(in: plot) == 12)
        let left = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 123)!
        scroll.keyDown(with: left)
        update()
        precondition(keyMoves == 2 && pin?.index(in: plot) == 11)
        pin = nil
        update()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        hovered = 11
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height - 160))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        precondition(hovered == nil, "Scrolling under an outside stationary pointer must clear stale hover")
        document.dismantle()
        precondition(document.plot == nil && document.hover == nil && document.tap == nil && document.move == nil)
        window.contentView = nil
        window.close()
        print(
            "Native virtual heatmap passed: viewport backing, first/middle/last, resize pin, click-unpin, arrows, stale-hover clearing and teardown"
        )
    }
}
