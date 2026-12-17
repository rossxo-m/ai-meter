import AppKit
import SwiftUI
import Combine

private final class DockWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var dismissHover: (() -> Void)?
    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged].contains(event.type) { dismissHover?() }
        super.sendEvent(event)
    }
    override func orderOut(_ sender: Any?) { dismissHover?(); super.orderOut(sender) }
}

private final class DockBackgroundView: NSVisualEffectView {
    override func updateLayer() {
        super.updateLayer()
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
    }
}

private final class DockHostingView: NSHostingView<AnyView> {
    var onLayout: (() -> Void)?
    override func layout() {
        super.layout()
        onLayout?()
    }
    // Clicks go straight to the dock without first activating the app.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A floating pill, optionally locked below the menu bar or attached to a native AI app window.
/// Stays above other windows on every Space, but not over full-screen apps.
@MainActor
final class TopDock {
    private let window: DockWindow
    private let hosting: DockHostingView
    private let preferences: UserDefaults
    private weak var store: MeterStore?
    private var windowTimer: Timer?
    private var target: AIControlWindows.Candidate?
    private var revealUntil = Date.distantPast
    private let hover = DockHoverPanel()
    private var content = AnyView(EmptyView())
    private var contentMounted = false
    private var positionScheduled = false
    private var screenObserver: NSObjectProtocol?
    var isVisible: Bool { window.isVisible }
    var dockWindow: NSWindow { window }
    #if METER_TESTS
    var hoverPanelForTests: DockHoverPanel { hover }
    #endif

    init(store: MeterStore, preferences: UserDefaults = .standard, onToggle: @escaping () -> Void) {
        self.preferences = preferences
        self.store = store
        window = DockWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 34),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hosting = DockHostingView(rootView: AnyView(EmptyView()))
        window.level = .statusBar
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.title = "AI Meter Dock"

        let background = DockBackgroundView(frame: window.contentView!.bounds)
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 17
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
        hosting.frame = background.bounds
        hosting.autoresizingMask = [.width, .height]
        background.addSubview(hosting)
        window.contentView = background
        hosting.sizingOptions = [.intrinsicContentSize]
        window.dismissHover = { [weak self] in self?.hover.hide() }
        content = AnyView(DockView(store: store, onToggle: { [weak self] in
            self?.hover.hide(); onToggle()
        }, onDrag: { [weak self] in self?.drag($0, ended: $1) }, hover: hover, preferences: preferences))
        hosting.onLayout = { [weak self] in self?.schedulePosition() }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePosition() }
        }
    }

    deinit {
        windowTimer?.invalidate()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    func show() {
        if store?.dockVisibilityMode != .always, windowTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateWindowContext() }
            }
            windowTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if store?.dockVisibilityMode == .always {
            windowTimer?.invalidate(); windowTimer = nil
        }
        updateWindowContext()
    }

    /// Reopen and notification actions remain reachable while automatic visibility has hidden the pill.
    func showForPanel() {
        revealUntil = Date().addingTimeInterval(1)
        show()
    }

    private func present() {
        if !contentMounted { hosting.rootView = content; contentMounted = true }
        hosting.layoutSubtreeIfNeeded()
        position()
        if !window.isVisible { window.orderFrontRegardless() }
    }

    private func conceal() {
        window.orderOut(nil)
        if contentMounted { hosting.rootView = AnyView(EmptyView()); contentMounted = false }
        dragStartFrame = nil; dragFrame = nil
    }

    func hide() {
        windowTimer?.invalidate(); windowTimer = nil
        target = nil; revealUntil = .distantPast
        conceal()
    }

    private func updateWindowContext() {
        guard let store else { return }
        if store.dockVisibilityMode == .always { target = nil; present(); return }
        target = Self.visibleAIWindow(previousID: target?.id)
        let hasOpenPanel = NSApp.isActive && NSApp.windows.contains { $0.title == "AI Meter" && $0.isVisible }
        if target != nil || Date() < revealUntil || hasOpenPanel { present() }
        else { conceal() }
    }

    private static func visibleAIWindow(previousID: Int?) -> AIControlWindows.Candidate? {
        guard let metadata = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]], let primary = NSScreen.screens.first else { return nil }
        let apps = Dictionary(NSWorkspace.shared.runningApplications.compactMap { app in
            app.bundleIdentifier.map { (app.processIdentifier, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let candidates = metadata.compactMap { row -> AIControlWindows.Candidate? in
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32,
                  let id = row[kCGWindowNumber as String] as? Int,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            // Quartz is top-down from the primary screen; AppKit is bottom-up, including other displays.
            let frame = CGRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
            return .init(id: id, pid: pid, bundleID: apps[pid] ?? "", frame: frame,
                         layer: row[kCGWindowLayer as String] as? Int ?? -1,
                         alpha: row[kCGWindowAlpha as String] as? Double ?? 0,
                         onScreen: row[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
        return AIControlWindows.select(candidates, frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                       previousID: previousID, screens: NSScreen.screens.map(\.frame))
    }

    private static func screenID(_ screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else {
            return screen.localizedName
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private var dragStartFrame: NSRect?
    private var dragFrame: NSRect?
    private var dragScreenID: String?

    private func drag(_ translation: CGSize, ended: Bool) {
        hover.hide()
        if dragStartFrame == nil {
            dragStartFrame = window.frame
            if store?.dockVisibilityMode == .attachToAIWindow { store?.dockVisibilityMode = .always }
        }
        guard let initial = dragStartFrame else { return }
        dragFrame = initial.offsetBy(dx: translation.width, dy: translation.height)
        dragScreenID = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }.map(Self.screenID)
        position()
        if ended {
            if let screen = window.screen {
                let relative = DockPlacement.relative(frame: window.frame, visible: screen.visibleFrame)
                preferences.set(Self.screenID(screen), forKey: "dockScreenID")
                preferences.set(Double(relative.x), forKey: "dockRelativeX")
                preferences.set(Double(relative.y), forKey: "dockRelativeY")
            }
            dragStartFrame = nil; dragFrame = nil; dragScreenID = nil
        }
    }

    private func schedulePosition() {
        guard contentMounted, !positionScheduled else { return }
        positionScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.positionScheduled = false
            self.position()
        }
    }

    private func position() {
        guard contentMounted else { return }
        let screens = NSScreen.screens.map { DockPlacement.Screen(id: Self.screenID($0), visible: $0.visibleFrame) }
        let savedID = dragScreenID ?? preferences.string(forKey: "dockScreenID")
        let attached = store?.dockVisibilityMode == .attachToAIWindow ? target : nil
        guard let screen = DockPlacement.screen(screens, savedID: savedID, targetFrame: attached?.frame) else { return }
        let size = hosting.fittingSize
        var relative = CGPoint(x: preferences.object(forKey: "dockRelativeX") as? Double ?? 0.5,
                               y: preferences.object(forKey: "dockRelativeY") as? Double ?? 1)
        // Convert the former horizontal offset once, without rewriting saved explicit placement.
        if preferences.object(forKey: "dockRelativeX") == nil {
            relative.x += CGFloat(preferences.double(forKey: "dockOffset")) / max(1, screen.visible.width - size.width - 16)
        }
        if let dragFrame { relative = DockPlacement.relative(frame: dragFrame, visible: screen.visible) }
        if let attached {
            relative = DockPlacement.relative(frame: CGRect(x: attached.frame.midX - size.width / 2,
                y: attached.frame.maxY - size.height - 8, width: size.width, height: size.height), visible: screen.visible)
        }
        let frame = DockPlacement.frame(size: size, visible: screen.visible, relative: relative,
                                        locked: attached == nil && (store?.dockLockedToTop ?? true))
        guard frame.width > 0, frame.height > 0 else { return }
        if window.frame != frame { window.setFrame(frame, display: true) }
        hover.reposition()
    }
}

/// The dock's content: one gauge per provider and a promotions badge.
struct DockView: View {
    @ObservedObject var store: MeterStore
    let onToggle: () -> Void
    let onDrag: (CGSize, Bool) -> Void
    var hover: DockHoverPanel? = nil
    var preferences: UserDefaults = .standard
    @State private var dragOrigin: CGPoint?
    @State private var readingRevision = 0

    var body: some View {
        let _ = readingRevision
        let claimable = store.actionablePromotions.count
        let style = store.dockStyle
        let meters = store.activeMeters
        // Minimal: one ring, a login at its limit first, else the current reading with the least left (as on Windows).
        let shown = style == .minimal
            ? DockStyle.glanceIndex(meters.map { meter in
                let state = StripState(meter)
                return (used: state.left.map { 100 - $0 }, atLimit: state.atLimit, current: state.current, relayed: state.via != nil)
            }).map { [meters[$0]] } ?? []
            : meters
        HStack(spacing: 10) {
            ForEach(shown) { meter in
                DockGauge(meter: meter, showPercentage: !store.iconOnly, detailed: style == .detailed)
                    .overlay { if let hover { DockHoverArea(id: meter.id, hover: hover, onEnter: {
                        hover.enter(meter, store: store, preferences: preferences, anchor: $0)
                    }) } }
            }
            // Minimal drops the credits badge; the panel still lists them.
            if claimable > 0, style != .minimal {
                HStack(spacing: 3) {
                    Image(systemName: "gift.fill").font(.system(size: 10))
                    Text("\(claimable)").font(.system(size: 10, weight: .semibold)).monospacedDigit()
                }.foregroundStyle(Color(nsColor: .systemGreen))
                    .overlay { if let hover {
                        DockHoverArea(id: "promotions", hover: hover, onEnter: { hover.enterPromotions(store, anchor: $0) })
                    } }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Credits and resets. Click to open details.")
                    .accessibilityValue(DockPromotionsSummary(store).items.map(\.accessibleText).joined(separator: ". "))
            }
            if store.activeMeters.isEmpty { Text("AI Meter").font(.system(size: 11, weight: .medium)) }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .contentShape(Rectangle())
        // Track the pointer in screen coordinates: the window moves under the gesture.
        .gesture(DragGesture(minimumDistance: 4)
            .onChanged { _ in
                if dragOrigin == nil { dragOrigin = NSEvent.mouseLocation }
                let origin = dragOrigin ?? NSEvent.mouseLocation
                onDrag(CGSize(width: NSEvent.mouseLocation.x - origin.x, height: NSEvent.mouseLocation.y - origin.y), false)
            }
            .onEnded { _ in
                let origin = dragOrigin ?? NSEvent.mouseLocation
                onDrag(CGSize(width: NSEvent.mouseLocation.x - origin.x, height: NSEvent.mouseLocation.y - origin.y), true)
                dragOrigin = nil
            })
        .onTapGesture(perform: onToggle)
        .onReceive(Publishers.MergeMany(store.meters.map { $0.objectWillChange.eraseToAnyPublisher() })) { _ in readingRevision &+= 1 }
        .contextMenu {
            Button("Open AI Meter", action: onToggle)
            Button("Refresh") { store.refresh() }
            Divider()
            Picker("Dock detail", selection: $store.dockStyle) { ForEach(DockStyle.allCases) { Text($0.title).tag($0) } }
            Picker("Density", selection: $store.density) { ForEach(Density.allCases) { Text($0.title).tag($0) } }
            Button("Settings…") { store.openSettings() }
            Divider()
            Toggle("Rings Only", isOn: $store.iconOnly)
            Toggle("Lock to Top of Display", isOn: $store.dockLockedToTop)
            Picker("Dock visibility", selection: $store.dockVisibilityMode) {
                ForEach(DockVisibilityMode.allCases) { Text($0.title).tag($0) }
            }
            Toggle("Show in Menu Bar", isOn: $store.showMenuBarItem)
            Button("Hide Floating Dock") { store.showDock = false }
            Divider()
            Button("Quit AI Meter") { NSApplication.shared.terminate(nil) }
        }
    }
}

struct DockGauge: View {
    @ObservedObject var meter: ProviderMeter
    let showPercentage: Bool
    var detailed = false

    /// Detailed: when an at-limit login is back, else the headline window's reset countdown, and Codex
    /// credits usable now.
    private func detail(_ state: StripState) -> String {
        let parts = [state.blockedShort ?? DockStyle.shortCountdown(state.headline?.window.resetsAt, now: meter.now),
                     meter.provider == .codex ? DockStyle.creditNote(meter.report?.codexCredits?.markingStale(meter.stale)) : nil]
        let text = parts.compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? "—" : text
    }

    var body: some View {
        let state = StripState(meter)
        HStack(spacing: 5) {
            Image(nsImage: ProviderGlyph.image(meter.provider, size: 13)).frame(width: 13, height: 13)
                .opacity(state.current || state.left == nil ? 1 : 0.6)
            DockRing(state: state, showPercentage: showPercentage)
            // Older and relayed readings are marked wherever they show, ring-only included.
            if let symbol = StatusIndicator.symbolName(state.mark) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.leading, -2)
            }
            if showPercentage, let pace = state.fiveHourPace {
                Text(pace.glance).font(.system(size: 9, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(pace.tone == .ahead ? Color.orange : Color.secondary)
                    .padding(.leading, -2).help("5-hour pace: \(pace.text.lowercased())")
            }
            if showPercentage, meter.provider == .antigravity, let entry = meter.headlineEntry {
                Text(meter.showsAggregate ? (meter.aggregate.remainingPercent == nil ? "—" : "Combined") : AntigravityUsage.compactModelLabel(entry.window.label)).font(.system(size: 9)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 76)
                    .help(meter.modelAllowanceContext)
            }
            if showPercentage && detailed {
                Text(detail(state)).font(.system(size: 9)).monospacedDigit().lineLimit(1)
                    .foregroundStyle(state.atLimit ? Color(nsColor: MeterHealth.criticalText) : Color.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meter.provider.name + " usage. Click to open details.")
        // The glance as the menu bar says it, then the hover card's other limits and credits.
        .accessibilityValue(([state.accessibilityText] + DockHoverSummary(meter).details).joined(separator: ". "))
    }
}

/// The pill's ring, filled by what is left so it agrees with the number. Health colors (green, gold,
/// red for the Week's level) only for a current reading made here; an older or relayed value is gray.
/// A used-up window is an empty track with a red stop mark at 12 o'clock, never a closed ring; a login
/// at its limit gets the stop mark and a red-tinted track; an unknown value is a dashed track.
struct DockRing: View {
    let state: StripState
    let showPercentage: Bool
    private let line: CGFloat = 2.2

    var body: some View {
        ZStack {
            if state.left == nil {
                Circle().inset(by: 0.7).stroke(Color.secondary, style: StrokeStyle(lineWidth: 1.4, dash: [2.2, 2.2]))
            } else {
                Circle().stroke(state.atLimit ? Color(nsColor: MeterHealth.critical).opacity(0.3) : Color.primary.opacity(0.16),
                                lineWidth: line)
                if state.arcFraction > 0 {
                    Circle().trim(from: 0, to: CGFloat(state.arcFraction))
                        .stroke(state.current ? Color(nsColor: MeterHealth.color(state.level)) : Color.secondary,
                                style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            if state.stop {
                Capsule().fill(Color(nsColor: MeterHealth.critical)).frame(width: 2.4, height: 6).offset(y: -10)
            }
            if showPercentage {
                let text = state.leftText ?? (state.refreshing ? "…" : state.error != nil ? "!" : "—")
                Text(text).font(.system(size: text.count >= 3 ? 7 : 8, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(state.current || state.left == nil ? Color.primary : Color.secondary)
            }
        }.frame(width: 20, height: 20)
    }
}

/// AppKit tracking is needed because the dock stays inactive while other apps have focus.
private struct DockHoverArea: NSViewRepresentable {
    let id: String
    let hover: DockHoverPanel
    let onEnter: (NSView) -> Void
    func makeNSView(context: Context) -> DockHoverTrackingView { DockHoverTrackingView() }
    func updateNSView(_ view: DockHoverTrackingView, context: Context) {
        view.enter = { [weak view] in if let view { onEnter(view) } }
        view.leave = { hover.leave(id) }
    }
    static func dismantleNSView(_ view: DockHoverTrackingView, coordinator: ()) { view.leave?() }
}

private final class DockHoverTrackingView: NSView {
    var enter: (() -> Void)?
    var leave: (() -> Void)?
    private var tracking: NSTrackingArea?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { if NSEvent.pressedMouseButtons == 0 { enter?() } }
    override func mouseExited(with event: NSEvent) { leave?() }
    override func viewWillMove(toWindow newWindow: NSWindow?) { if newWindow == nil { leave?() } }
}

/// A single nonactivating, pointer-transparent tooltip shared by the pill's provider sections.
@MainActor final class DockHoverPanel {
    let window: NSPanel
    private let hosting: DockHostingView
    private weak var anchor: NSView?
    private var pending: Timer?
    private var keyWindowObserver: NSObjectProtocol?
    private(set) var providerID: String?
    var isVisible: Bool { window.isVisible }

    init() {
        window = DockWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hosting = DockHostingView(rootView: AnyView(EmptyView()))
        window.title = "AI Meter Provider Details"
        window.level = .popUpMenu
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        hosting.sizingOptions = [.intrinsicContentSize]
        window.contentView = hosting
        hosting.onLayout = { [weak self] in self?.position() }
        keyWindowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    deinit {
        pending?.invalidate()
        if let keyWindowObserver { NotificationCenter.default.removeObserver(keyWindowObserver) }
    }

    func enter(_ meter: ProviderMeter, anchor: NSView) {
        enter(id: meter.id, anchor: anchor) { AnyView(DockHoverContent(meter: meter)) }
    }

    func enter(_ meter: ProviderMeter, store: MeterStore, preferences: UserDefaults = .standard, anchor: NSView) {
        enter(id: meter.id, anchor: anchor) {
            let visible = anchor.window?.screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1000, height: 800)
            let rect = anchor.window.map { $0.convertToScreen(anchor.convert(anchor.bounds, to: nil)) } ?? visible
            let availableHeight = Self.heightBudget(anchor: rect, visible: visible)
            return AnyView(DockAccountsHoverContent(meter: meter, store: store, preferences: preferences,
                                                  availableHeight: availableHeight))
        }
    }

    func enterPromotions(_ store: MeterStore, anchor: NSView) {
        enter(id: "promotions", anchor: anchor) { AnyView(DockPromotionsHoverContent(store: store)) }
    }

    private func enter(id: String, anchor: NSView, content: @escaping () -> AnyView) {
        // Tracking areas can be renewed during layout without a real pointer exit.
        guard providerID != id || self.anchor !== anchor else { return }
        hide()
        providerID = id
        self.anchor = anchor
        let timer = Timer(timeInterval: 0.32, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.providerID == id else { return }
                self.pending = nil
                guard self.anchor?.window?.isVisible == true else { self.hide(); return }
                self.hosting.rootView = content()
                self.hosting.layoutSubtreeIfNeeded()
                self.position()
                self.window.orderFrontRegardless()
            }
        }
        pending = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func leave(_ id: String) { if providerID == id { hide() } }
    func hide() {
        guard providerID != nil || pending != nil || window.isVisible else { return }
        pending?.invalidate(); pending = nil
        providerID = nil; anchor = nil
        window.orderOut(nil)
        hosting.rootView = AnyView(EmptyView())
    }

    /// Keep an already-open tip attached when live dock text changes size.
    func reposition() {
        guard window.isVisible else { return }
        position()
    }

    private func position() {
        guard let anchor, let dock = anchor.window, let screen = dock.screen else { return }
        let rect = dock.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let frame = Self.placement(anchor: rect, size: hosting.fittingSize, visible: screen.visibleFrame)
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    static func placement(anchor: NSRect, size: NSSize, visible: NSRect) -> NSRect {
        let bounds = visible.insetBy(dx: min(8, visible.width / 4), dy: min(8, visible.height / 4))
        let padded = anchor.insetBy(dx: 0, dy: -7)
        return PanelPlacement.frame(anchor: padded, size: size, screen: bounds)
    }

    /// Preserve the gap below the dock as well as the display's bottom margin.
    static func heightBudget(anchor: NSRect, visible: NSRect) -> CGFloat {
        max(1, min(visible.height - 16, max(anchor.minY - visible.minY - 15, visible.maxY - anchor.maxY - 15)))
    }
}

/// Presentation facts stay derived from the observed provider meter; opening a tip never reads a provider.
/// The Week comes first, then the 5 hours, then what stops the login and when it is back, then whether
/// the value is last known or relayed.
@MainActor struct DockHoverSummary {
    struct Line {
        let text: String
        var warning = false
        /// The line says the login cannot be used now.
        var critical = false
    }
    let title: String
    let plan: String
    let identity: String
    let lines: [Line]
    /// The lines after the glance (other limits, resets and credits), for the pill's spoken value.
    let details: [String]

    init(_ meter: ProviderMeter) {
        let state = StripState(meter)
        let now = meter.now
        title = meter.provider.name
        let report = meter.displayReport
        plan = report?.plan ?? "Plan unknown"
        // Built on each hover, so it reads the current privacy setting directly.
        let hide = AccountPrivacy.hidden
        let account = [AccountPrivacy.redact(report?.account, hide: hide) ?? report?.accountIdentity?.label(hide: hide),
                       AccountPrivacy.workspace(report?.workspace, hide: hide)].compactMap { $0 }.joined(separator: " · ")
        identity = meter.showingSavedQuota && !account.isEmpty ? "Saved account · " + account : account
        func amount(_ entry: UsageEntry) -> String {
            guard let used = entry.window.usedPercent else { return "usage unknown" }
            if !meter.showingSavedQuota, entry.window.resetsAt.map({ $0 <= now.timeIntervalSince1970 }) ?? false { return "current usage unknown" }
            return "\(state.fresh || meter.assumedResets[entry.id] != nil ? "" : "last known ")\(percentage(100 - used)) left"
        }
        var facts: [Line] = []
        if let entry = state.headline {
            let window = entry.window
            // The Week decides the login's level, said in words beside its color.
            let level = state.lastKnown || state.stop ? nil : StripState.word(state.level)
            let value = window.usedPercent == nil ? "usage unknown"
                : "\(state.lastKnown ? "last known " : "")\(percentage(state.left)) left · \(percentage(window.usedPercent)) used"
                    + (level.map { " · " + $0 } ?? "")
            facts.append(Line(text: "\(state.label(for: entry)) · \(value)",
                              warning: (state.exhausted && !state.headlineBlocks) || level != nil, critical: state.headlineBlocks))
            if meter.provider == .antigravity {
                facts.append(Line(text: meter.modelAllowanceContext))
                if meter.showsAggregate, meter.aggregate.remainingPercent == nil {
                    facts.append(Line(text: "Combined estimate unavailable · model quotas available"))
                }
            }
            facts.append(state.resetPassed ? Line(text: "Reset unconfirmed · current usage unknown", warning: true)
                                           : Line(text: meter.headlineAssumedReset?.summary ?? resetSummary(window, now: now)))
            if meter.showsAggregate { facts.append(Line(text: meter.calibrationSummary)) }
            if let short = state.short {
                // A nearly empty 5 hours is called out even while the Week decides the login's level.
                facts.append(Line(text: "\(state.label(for: short)) · \(amount(short)) · \(meter.assumedResets[short.id]?.summary ?? resetSummary(short.window, now: now))",
                                  warning: state.shortLevel.map { $0 != .ok } ?? false,
                                  critical: state.blocking.contains { $0.id == short.id }))
            }
            if let blocked = state.blockedText { facts.append(Line(text: blocked, critical: true)) }
            for note in state.capNotes { facts.append(Line(text: note, warning: true)) }
        } else { facts.append(Line(text: meter.refreshing ? "Reading usage…" : "Usage unavailable", warning: meter.error != nil)) }
        if !state.fresh, let text = state.lastKnownText { facts.append(Line(text: text + " · current usage unknown", warning: true)) }
        if let text = state.viaText { facts.append(Line(text: text)) }
        // The spoken glance (`StripState.accessibilityText`) already covers the lines above.
        let glance = facts.count
        if let error = meter.error { facts.append(Line(text: error, warning: true)) }
        if let entry = state.headline, !state.stop {
            if state.fresh, !state.resetPassed, state.assumedReset == nil, !meter.showsAggregate, let runway = Runway(window: entry.window, now: now) {
                facts.append(Line(text: runway.shortSummary, warning: runway.state == .exhausted))
            } else { facts.append(Line(text: "Average pace unavailable")) }
        }
        if let pace = state.fiveHourPace { facts.append(Line(text: "5-hour pace · \(pace.text)", warning: pace.tone == .ahead)) }
        let shown = Set([state.headline?.id, state.short?.id].compactMap { $0 })
        let others = (meter.shownReport?.entries ?? []).filter { !shown.contains($0.id) }
        for entry in others.prefix(6) {
            let reset = meter.assumedResets[entry.id]
            facts.append(Line(text: "\(state.label(for: entry)) · \(amount(entry)) · \(reset?.summary ?? resetSummary(entry.window, now: now))"))
        }
        if others.count > 6 { facts.append(Line(text: "\(others.count - 6) more limits in the panel")) }
        if meter.provider == .codex { facts.append(Line(text: "Usage-limit resets: \(meter.resetAvailabilityText)")) }
        let reported = meter.report?.details ?? []
        for detail in reported { facts.append(Line(text: "\(detail.label): \(detail.value)")) }
        let labels = Set(reported.map { $0.label.lowercased() })
        for promo in meter.report?.promotions ?? [] where !labels.contains(promo.title.lowercased()) {
            facts.append(Line(text: "\(promo.title): \(promo.value)"))
        }
        lines = facts
        details = facts.dropFirst(glance).map(\.text)
    }
}

struct DockHoverContent: View {
    @ObservedObject var meter: ProviderMeter
    var body: some View {
        let summary = DockHoverSummary(meter)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(nsImage: ProviderGlyph.image(meter.provider, size: 15)).frame(width: 15, height: 15)
                Text(summary.title).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 4)
                Text(summary.plan).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if !summary.identity.isEmpty { Text(summary.identity).font(.system(size: 10)).foregroundStyle(.secondary) }
            Divider()
            ForEach(Array(summary.lines.enumerated()), id: \.offset) { _, line in
                Text(line.text).font(.system(size: 11))
                    .foregroundStyle(line.critical ? Color(nsColor: MeterHealth.criticalText) : line.warning ? Color.orange : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(12).frame(width: 320, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
            .accessibilityElement(children: .combine)
    }
}


/// Keep each reported benefit and its account source separate; amounts are never pooled.
@MainActor struct DockPromotionsSummary {
    struct Item: Identifiable {
        let id: String
        let provider: Provider
        let title: String
        let value: String
        let source: String
        let status: String
        let expiry: String?
        let stale: Bool
        var accessibleText: String { [provider.name, title, value, source, status, expiry].compactMap { $0 }.joined(separator: ". ") }
    }
    let items: [Item]
    let unavailableSources: [String]

    init(_ store: MeterStore) {
        items = store.actionablePromotions.compactMap { promotion in
            guard let meter = store.activeMeters.first(where: { $0.provider == promotion.provider }) else { return nil }
            let identity = [meter.report?.account, meter.report?.workspace].compactMap { $0 }.joined(separator: " · ")
            let status = meter.updatedAt.map { "Provider reading · read " + ageText($0, now: store.now) } ?? "Read time unknown"
            return Item(id: promotion.id, provider: meter.provider, title: promotion.title,
                        value: promotion.value, source: identity.isEmpty ? "Account unverified" : identity, status: status,
                        expiry: promotion.expires.map { "Expires " + $0.formatted(date: .abbreviated, time: .shortened) },
                        stale: false)
        }
        unavailableSources = store.activeMeters.filter { meter in
            meter.stale && (meter.report?.promotions.contains(where: { $0.actionable }) ?? false)
        }.map { $0.provider.name + ": saved reading · availability unknown" }
    }
}

struct DockPromotionsHoverContent: View {
    @ObservedObject var store: MeterStore
    @State private var readingRevision = 0
    var body: some View {
        let _ = readingRevision
        let summary = DockPromotionsSummary(store)
        VStack(alignment: .leading, spacing: 9) {
            Label("Credits & resets", systemImage: "gift.fill").font(.system(size: 12, weight: .semibold))
            if summary.items.isEmpty {
                Text("No current reported benefits").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(summary.unavailableSources, id: \.self) { source in
                Text(source).font(.system(size: 10)).foregroundStyle(.orange)
            }
            ForEach(summary.items) { item in
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.provider.name + " · " + item.title).font(.system(size: 11, weight: .semibold))
                    Text(item.value).font(.system(size: 11))
                    Text(item.source).font(.system(size: 10)).foregroundStyle(.secondary)
                    Text(item.status).font(.system(size: 10)).foregroundStyle(item.stale ? Color.orange : Color.secondary)
                    if let expiry = item.expiry { Text(expiry).font(.system(size: 10)).foregroundStyle(.secondary) }
                }.fixedSize(horizontal: false, vertical: true)
            }
        }.padding(12).frame(width: 320, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
            .accessibilityElement(children: .combine)
            .onReceive(Publishers.MergeMany(store.meters.map { $0.objectWillChange.eraseToAnyPublisher() })) { _ in readingRevision &+= 1 }
    }
}
