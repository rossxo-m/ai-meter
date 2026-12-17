import AppKit
import SwiftUI

/// An empty native document supplies the scroll extent. One viewport-sized child
/// paints cells, bounding its backing even when SwiftUI adds layers to the bridge.
struct ActivityVirtualHeatmap: NSViewRepresentable {
    let plot: ActivityPlotModel
    let scheme: ColorScheme
    let selected: Int?
    let pinned: Bool
    let hover: (Int?) -> Void
    let tap: (Int?) -> Void
    let move: (Int) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ActivityHeatmapScroll()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.drawsBackground = false
        let document = ActivityHeatmapDocument()
        scroll.documentView = document
        document.observeViewport(scroll.contentView)
        updateNSView(scroll, context: context)
        return scroll
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? ActivityHeatmapDocument)?.dismantle()
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) { update(scroll) }
    func update(_ scroll: NSScrollView) {
        guard let document = scroll.documentView as? ActivityHeatmapDocument else { return }
        let reveal = (document.plot == nil && selected != nil) || (selected != document.selected && pinned)
        document.plot = plot
        document.scheme = scheme
        document.selected = selected
        document.pinned = pinned
        document.hover = hover
        document.tap = tap
        document.move = move
        document.resize(to: scroll.contentSize)
        if reveal, let selected {
            scroll.contentView.scrollToVisible(document.cellRect(selected))
        }
        document.invalidateViewport()
    }
}

struct ActivityHeatmapViewport {
    static let cellHeight: CGFloat = 14
    let columns: Int
    let count: Int
    init(width: CGFloat, count: Int) {
        columns = max(1, min(72, Int(max(1, width) / 14)))
        self.count = count
    }
    var rows: Int { max(1, (count + columns - 1) / columns) }
    var height: CGFloat { CGFloat(rows) * Self.cellHeight }
    func indices(in rect: CGRect) -> Range<Int> {
        let first = max(0, Int(floor(rect.minY / Self.cellHeight)))
        let end = min(rows, Int(ceil(rect.maxY / Self.cellHeight)))
        let lower = min(count, first * columns)
        let upper = min(count, max(first, end) * columns)
        return lower..<max(lower, upper)
    }
    func index(at point: CGPoint, width: CGFloat) -> Int? {
        guard point.x >= 0, point.x < width, point.y >= 0, point.y < height else { return nil }
        let value = Int(point.y / Self.cellHeight) * columns + Int(point.x / width * CGFloat(columns))
        return value < count ? value : nil
    }
}

final class ActivityHeatmapScroll: NSScrollView {
    override func keyDown(with event: NSEvent) {
        if let document = documentView as? ActivityHeatmapDocument, document.routeKey(event) { return }
        super.keyDown(with: event)
    }
    override func tile() {
        super.tile()
        (documentView as? ActivityHeatmapDocument)?.resize(to: contentSize)
    }
}

final class ActivityHeatmapDocument: NSView {
    var plot: ActivityPlotModel?
    var scheme: ColorScheme = .light
    var selected: Int?
    var pinned = false
    var hover: ((Int?) -> Void)?
    var tap: ((Int?) -> Void)?
    var move: ((Int) -> Void)?
    private let canvas = ActivityHeatmapCanvas()
    var viewportCanvasSize: CGSize { canvas.bounds.size }
    var hasBoundedBacking: Bool {
        layer?.contents == nil && canvas.bounds.height <= 161 && canvas.bounds.width <= bounds.width
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        canvas.document = self
        addSubview(canvas)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    private var viewportObserver: NSObjectProtocol?
    private var hoverRefreshPending = false
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    private var grid: ActivityHeatmapViewport {
        ActivityHeatmapViewport(width: bounds.width, count: plot?.data.rows.count ?? 0)
    }

    func resize(to size: CGSize) {
        let width = max(1, size.width)
        let height = ActivityHeatmapViewport(width: width, count: plot?.data.rows.count ?? 0).height
        let changedWidth = frame.width != width
        if frame.size != CGSize(width: width, height: height) { setFrameSize(CGSize(width: width, height: height)) }
        updateViewport()
        if changedWidth { scheduleHoverRefresh() }
        if changedWidth, pinned, let selected, let scroll = enclosingScrollView {
            scroll.contentView.scrollToVisible(cellRect(selected))
        }
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let scroll = enclosingScrollView { resize(to: scroll.contentSize) }
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateViewport()
    }
    func invalidateViewport() { canvas.needsDisplay = true }
    private func updateViewport() {
        let rect = visibleRect
        if canvas.frame != rect { canvas.frame = rect }
        canvas.needsDisplay = true
    }
    func cellRect(_ index: Int) -> CGRect {
        let width = bounds.width / CGFloat(grid.columns)
        return CGRect(
            x: CGFloat(index % grid.columns) * width,
            y: CGFloat(index / grid.columns) * ActivityHeatmapViewport.cellHeight,
            width: width, height: ActivityHeatmapViewport.cellHeight)
    }
    func drawCells(_ dirtyRect: NSRect, origin: CGPoint) {
        guard let plot else { return }
        // AppKit may invalidate the entire document: intersect again with the visible
        // viewport before materializing keys and reports.
        let clipped = dirtyRect.offsetBy(dx: origin.x, dy: origin.y).intersection(visibleRect)
        guard !clipped.isNull else { return }
        for index in grid.indices(in: clipped) {
            let row = plot.data.rows[index]
            let rect = cellRect(index).offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            if row.total > 0 || row.known {
                let level = row.total > 0 ? max(1, Int(ceil(Double(row.total) / Double(plot.data.peak) * 4))) : 0
                NSColor(ActivityPalette.level(level, scheme)).setFill()
                path.fill()
            }
            if !row.known {
                NSColor.secondaryLabelColor.withAlphaComponent(0.45).setStroke()
                path.lineWidth = 0.7
                path.setLineDash([2, 2], count: 2, phase: 0)
                path.stroke()
            }
            if selected == index {
                NSColor.labelColor.setStroke()
                path.lineWidth = 1.5
                path.setLineDash([], count: 0, phase: 0)
                path.stroke()
            }
        }
    }
    func observeViewport(_ clip: NSClipView) {
        clip.postsBoundsChangedNotifications = true
        viewportObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clip, queue: .main
        ) { [weak self] _ in
            self?.updateViewport()
            self?.scheduleHoverRefresh()
        }
    }
    private func scheduleHoverRefresh() {
        guard !hoverRefreshPending else { return }
        hoverRefreshPending = true
        // Geometry changes may originate in updateNSView. SwiftUI state remains owned
        // by the chart, and is only updated after the native layout turn finishes.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hoverRefreshPending = false
            guard !self.pinned, let window = self.window else { return }
            let point = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            self.hover?(self.visibleRect.contains(point) ? self.grid.index(at: point, width: self.bounds.width) : nil)
        }
    }
    func routeKey(_ event: NSEvent) -> Bool {
        guard event.keyCode == 123 || event.keyCode == 124 else { return false }
        move?(event.keyCode == 123 ? -1 : 1)
        return true
    }
    override func keyDown(with event: NSEvent) {
        if !routeKey(event) { super.keyDown(with: event) }
    }
    func dismantle() {
        if let tracking {
            removeTrackingArea(tracking)
            self.tracking = nil
        }
        if let viewportObserver {
            NotificationCenter.default.removeObserver(viewportObserver)
            self.viewportObserver = nil
        }
        hover = nil
        tap = nil
        move = nil
        plot = nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited], owner: self
        )
        tracking = area
        addTrackingArea(area)
    }
    override func mouseMoved(with event: NSEvent) {
        guard !pinned else { return }
        hover?(grid.index(at: convert(event.locationInWindow, from: nil), width: bounds.width))
    }
    override func mouseExited(with event: NSEvent) { if !pinned { hover?(nil) } }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let index = grid.index(at: convert(event.locationInWindow, from: nil), width: bounds.width)
        if pinned { hover?(index) }
        tap?(index)
    }
}

/// Only this view draws and obtains a backing bitmap. Its size is independent of
/// history age; the document remains an empty scroll-extent container.
private final class ActivityHeatmapCanvas: NSView {
    weak var document: ActivityHeatmapDocument?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { document?.drawCells(dirtyRect, origin: frame.origin) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
