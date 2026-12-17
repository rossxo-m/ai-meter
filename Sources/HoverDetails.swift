import AppKit
import SwiftUI

private struct InlineHoverDetailsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var inlineHoverDetails: Bool {
        get { self[InlineHoverDetailsKey.self] }
        set { self[InlineHoverDetailsKey.self] = newValue }
    }
}

/// Details preview on hover and stay open after a click. Leaving either the trigger or
/// the panel has a short grace period so the pointer can cross the popover's margin.
@MainActor
final class HoverDetailsState: ObservableObject {
    @Published private(set) var presented = false {
        didSet { updateEscapeMonitor() }
    }
    @Published private(set) var pinned = false
    private var triggerInside = false
    private var panelInside = false
    private var pending: DispatchWorkItem?
    private var escapeMonitor: Any?

    private func updateEscapeMonitor() {
        if !presented, let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        } else if presented, escapeMonitor == nil {
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, let self, self.presented else { return event }
                self.close()
                return nil
            }
        }
    }

    deinit {
        pending?.cancel()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }

    func hover(_ inside: Bool, panel: Bool = false) {
        guard inside != (panel ? panelInside : triggerInside) else { return }
        if panel { panelInside = inside } else { triggerInside = inside }
        pending?.cancel()
        pending = nil
        guard !pinned else { return }
        let shouldOpen = triggerInside || panelInside
        guard shouldOpen != presented else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pinned else { return }
            self.pending = nil
            self.presented = self.triggerInside || self.panelInside
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (shouldOpen ? 0.18 : 0.32), execute: work)
    }

    func togglePin() {
        pending?.cancel()
        pending = nil
        if pinned { close() } else {
            pinned = true
            if !presented { presented = true }
        }
    }

    func close() {
        pending?.cancel()
        pending = nil
        if presented { presented = false }
        if pinned { pinned = false }
        triggerInside = false
        panelInside = false
    }
}

struct HoverDetails<Content: View>: View {
    let title: String
    var width: CGFloat = 350
    var symbol: String? = nil
    var triggerOnHover: Bool = true
    @ViewBuilder let content: () -> Content
    @StateObject private var state = HoverDetailsState()
    @Environment(\.inlineHoverDetails) private var inline

    init(_ title: String, width: CGFloat = 350, symbol: String? = nil, triggerOnHover: Bool = true,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.width = width
        self.symbol = symbol
        self.triggerOnHover = triggerOnHover
        self.content = content
    }

    var body: some View {
        Group {
            if inline {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        if let symbol { Image(systemName: symbol) }
                        Text(title)
                    }.accessibilityAddTraits(.isHeader)
                    content().padding(.leading, 10)
                }
            } else {
                trigger
                    .onHover { if triggerOnHover { state.hover($0) } }
                    .background(HoverDetailsAnchor(state: state, title: title, width: width, content: content))
            }
        }.onDisappear { state.close() }
    }

    private var trigger: some View {
        Button(action: state.togglePin) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
                if state.pinned { Image(systemName: "pin.fill").font(.system(size: 8)) }
                else {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(triggerOnHover ? "Hover to preview. Click to pin; click again to close." : "Click to show details; click again to close.")
        .accessibilityLabel(title)
        .accessibilityValue(state.pinned ? "Expanded, pinned" : (state.presented ? "Expanded preview" : "Collapsed"))
        .accessibilityHint("Activate to pin details, or close pinned details.")
    }
}

private struct HoverDetailsAnchor<Content: View>: NSViewRepresentable {
    @ObservedObject var state: HoverDetailsState
    let title: String
    let width: CGFloat
    let content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        if state.presented {
            let panelWidth = max(1, min(width, (view.window?.screen?.visibleFrame.width ?? 1_000) - 64))
            context.coordinator.mount(AnyView(
                HoverDetailsBody(state: state, title: title, content: content)
                    .padding(14).frame(width: panelWidth)
                    .contentShape(Rectangle())
                    .onHover { state.hover($0, panel: true) }
            ))
        }
        context.coordinator.update(anchor: view)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.state.close()
        coordinator.popover.close()
        coordinator.unmount()
    }

    @MainActor final class Coordinator: NSObject, NSPopoverDelegate {
        let state: HoverDetailsState
        let popover = NSPopover()
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        private var contentMounted = false
        private var updateScheduled = false
        private weak var anchor: NSView?

        init(state: HoverDetailsState) {
            self.state = state
            super.init()
            popover.contentViewController = host
            popover.behavior = .applicationDefined
            popover.animates = false
            popover.delegate = self
        }

        func mount(_ content: AnyView) {
            host.rootView = content
            contentMounted = true
        }

        func unmount() {
            guard contentMounted else { return }
            host.rootView = AnyView(EmptyView())
            contentMounted = false
        }

        func update(anchor: NSView) {
            self.anchor = anchor
            guard state.presented || popover.isShown || contentMounted else { return }
            guard !updateScheduled else { return }
            updateScheduled = true
            // SwiftUI may update the anchor before it has joined its window.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateScheduled = false
                guard let anchor = self.anchor else { return }
                if self.state.presented, anchor.window?.isVisible == true {
                    let size = self.host.view.fittingSize
                    if self.popover.contentSize != size { self.popover.contentSize = size }
                    if !self.popover.isShown {
                        self.popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
                    }
                } else {
                    if self.popover.isShown { self.popover.close() }
                    self.unmount()
                }
            }
        }

        func popoverDidClose(_ notification: Notification) {
            state.close()
            unmount()
        }
    }
}

private struct HoverDetailsBody<Content: View>: View {
    @ObservedObject var state: HoverDetailsState
    let title: String
    let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 11, weight: .semibold))
                Spacer()
                Button(action: state.togglePin) { Image(systemName: state.pinned ? "pin.fill" : "pin") }
                    .accessibilityLabel(state.pinned ? "Unpin and close \(title)" : "Pin \(title)")
                Button(action: state.close) { Image(systemName: "xmark") }
                    .accessibilityLabel("Close \(title)")
            }.buttonStyle(.plain).foregroundStyle(.secondary)
            ViewThatFits(in: .vertical) {
                content().fixedSize(horizontal: false, vertical: true)
                ScrollView { content() }
            }.frame(maxHeight: 420)
        }
        .onExitCommand { state.close() }
    }
}
