import SwiftUI

struct GuidanceTipCard: View {
    let tip: GuidanceTip
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(tip.title, systemImage: "lightbulb").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Dismiss", action: dismiss).buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss contextual tip")
            }
            Text(tip.suggestion).font(.system(size: 11))
            Text(tip.evidence).font(.system(size: 10)).foregroundStyle(.secondary)
            Text("Tradeoff: \(tip.tradeoff)").font(.system(size: 10)).foregroundStyle(.secondary)
            Text("Based on your selected work type and local readings only.")
                .font(.system(size: 9)).foregroundStyle(.secondary)
        }
        .padding(12).frame(width: 350, alignment: .leading)
    }
}

/// At most one optional tip appears; opening it starts a 24-hour cooldown.
struct GuidanceButton: View {
    @ObservedObject var store: MeterStore
    @ObservedObject private var settings: GuidanceSettings
    @State private var tip: GuidanceTip?
    @State private var showing = false

    init(store: MeterStore) {
        self.store = store
        settings = store.guidance
    }

    var body: some View {
        Group {
            if let tip {
                Button {
                    settings.markShown(tip, now: store.now)
                    showing = true
                } label: {
                    Label("Tip", systemImage: "lightbulb").font(.system(size: 10))
                }
                .buttonStyle(.borderless)
                .help("A contextual tip with its evidence and tradeoff")
                .accessibilityLabel("Show contextual tip: \(tip.title)")
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    GuidanceTipCard(tip: tip) {
                        settings.dismiss(tip, now: store.now)
                        showing = false
                        self.tip = nil
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: store.now) { _ in refresh() }
        .onChange(of: store.workType) { _ in refresh() }
        .onChange(of: settings.useHistory) { _ in refresh() }
        .onChange(of: showing) { open in if !open { refresh() } }
    }

    private func refresh() {
        guard let candidate = store.guidanceCandidate else { tip = nil; showing = false; return }
        if showing, tip?.id == candidate.id { tip = candidate; return }
        tip = settings.canShow(candidate, now: store.now) ? candidate : nil
    }
}
