import SwiftUI

@MainActor
private final class PhoneRetainedPreparation: ObservableObject {
    @Published var rows: [MeterOverview.RetainedRow] = []
    @Published var loading = false
    private var revision = 0
    private var running = false
    private var pending: (Int, [SavedPeer])?
    private let queue = DispatchQueue(label: "phone.retained-evidence", qos: .utility)
    func request(_ peers: [SavedPeer]?) {
        revision += 1
        rows = []; loading = peers != nil
        pending = peers.map { (revision, $0) }
        start()
    }
    private func start() {
        guard !running, let (generation, peers) = pending else { return }
        running = true; pending = nil
        queue.async { [weak self] in
            let rows = MeterOverview.prepareRetainedDays(peers)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.running = false
                if generation == self.revision { self.rows = rows; self.loading = false }
                self.start()
            }
        }
    }
}

struct RetainedDiagnosticsView: View {
    let store: PeerStore
    @State private var retainedLimit = 200
    @StateObject private var retainedPreparation = PhoneRetainedPreparation()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.saved.contains(where: { $0.snapshot.activity?.historyState?.values.contains(where: { $0 != "ready" }) == true }) {
                    Text("Some activity history is loading or unavailable on its source device; saved observations remain visible.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if retainedPreparation.loading {
                    ProgressView("Preparing retained observations…").frame(maxWidth: .infinity)
                } else if retainedPreparation.rows.isEmpty {
                    Text("No retained activity or day-basis entries found.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(retainedPreparation.rows.prefix(retainedLimit)) { row in
                            DisclosureGroup(row.title) {
                                Text(row.detail).font(.caption).textSelection(.enabled)
                            }
                        }
                        if retainedLimit < retainedPreparation.rows.count {
                            Button("Show next 200 observations") { retainedLimit += 200 }
                                .font(.footnote)
                        }
                    }.font(.footnote).phoneSurface()
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(16)
        }
        .background(Palette.background)
        .navigationTitle("Raw Data Diagnostics")
        .task(id: store.saved.map { "\($0.host)/\($0.snapshot.generatedAt)/\($0.fetchedAt)" }) {
            retainedLimit = 200
            retainedPreparation.request(store.saved)
        }
        .onDisappear { retainedPreparation.request(nil) }
    }
}

struct OverviewView: View {
    let store: PeerStore
    let overview: MeterOverview
    var typedPeerSources: [PeerQuotaSource] = []
    let unavailableHosts: Set<String>
    let now: Date
    let showSources: () -> Void
    let showAccounts: () -> Void

    var body: some View {
        ScrollView { content }
            .background(Palette.background)
            .refreshable { await store.refresh() }
    }

    var content: some View {
            VStack(alignment: .leading, spacing: 20) {
                if store.saved.isEmpty {
                    empty
                } else {
                    freshness
                    HStack {
                        Text("LIMITS").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Button("See all", action: showAccounts).font(.subheadline)
                    }
                    VStack(spacing: 16) {
                        ForEach(overview.providers, id: \.provider) { provider in
                            ProviderSummary(reading: provider,
                                            accounts: overview.accounts.filter { $0.provider == provider.provider },
                                            unavailableHosts: unavailableHosts,
                                            providerHost: overview.providerHosts[provider.provider], now: now)
                            if provider.provider != overview.providers.last?.provider { Divider() }
                        }
                    }.phoneSurface()
                    if !typedPeerSources.isEmpty {
                        PeerQuotaView(sources: typedPeerSources, now: now).phoneSurface()
                    }
                    let plan = CapacityPlan.make(accounts: overview.accounts,
                                                 unavailableHosts: unavailableHosts, now: now)
                    if plan.horizon != nil {
                        CapacitySection(plan: plan, accountCount: overview.accounts.count, showAccounts: showAccounts)
                    }
                }
            }
            .frame(maxWidth: 640)
            .padding(16).safeAreaPadding(.bottom, 24)
    }

    private var freshness: some View {
        Button(action: showSources) {
            HStack(spacing: 7) {
                if store.isRefreshing { ProgressView().controlSize(.small) }
                else { Circle().fill(unavailableHosts.isEmpty ? Color.green : .orange).frame(width: 6, height: 6) }
                Text(freshnessText).font(.footnote).multilineTextAlignment(.leading)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .foregroundStyle(unavailableHosts.isEmpty ? Color.secondary : .orange)
        }.buttonStyle(.plain)
    }

    private var freshnessText: String {
        if store.isRefreshing { return "Updating…" }
        if !store.errors.isEmpty { return "\(store.errors.count) of \(store.hosts.count) devices offline · saved readings" }
        if !unavailableHosts.isEmpty { return "Offline · last saved readings" }
        let date = store.saved.compactMap { MeterDate.parse($0.snapshot.generatedAt) }.max()
        return date.map { "\(overview.deviceCount) device\(overview.deviceCount == 1 ? "" : "s") · updated \(relativeAge($0, now: now))" } ?? "Waiting for readings"
    }

    private var empty: some View {
        VStack(spacing: 12) {
            if store.loadingHistory { ProgressView("Loading saved readings…") }
            else if store.isRefreshing { ProgressView("Connecting…") }
            else {
                Image(systemName: "iphone.and.arrow.forward").font(.largeTitle)
                Text(store.hosts.isEmpty ? "Connect AI Meter" : "Devices unavailable").font(.headline)
                Text(store.hosts.isEmpty ? "Add your Mac or PC to see its limits and token history."
                     : "Check AI Meter and Tailscale on your paired devices.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if store.hosts.isEmpty {
                    Button("Connect a Computer", action: showSources).buttonStyle(.borderedProminent)
                } else {
                    HStack(spacing: 12) {
                        Button("Retry") { Task { await store.refresh() } }.buttonStyle(.borderedProminent)
                        Button("Devices", action: showSources).buttonStyle(.bordered)
                    }
                }
            }
        }.frame(maxWidth: .infinity).phoneSurface()
    }
}

private struct CapacitySection: View {
    let plan: CapacityPlan
    let accountCount: Int
    let showAccounts: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ESTIMATED HOURS LEFT").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if let horizon = plan.horizon {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) { headline; deadline(horizon) }
                    VStack(alignment: .leading) { headline; deadline(horizon) }
                }
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        ForEach(plan.slots, id: \.account.id) { slot in
                            Palette.provider(slot.account.provider)
                                .frame(width: geometry.size.width * slot.hours / plan.feasibleHours)
                        }
                    }.clipShape(Capsule())
                }.frame(height: 6).accessibilityHidden(true)
                ForEach(Array(plan.slots.prefix(3)), id: \.account.id) { slot in
                    ViewThatFits(in: .horizontal) {
                        HStack { slotName(slot); Spacer(); slotValue(slot) }
                        VStack(alignment: .leading, spacing: 3) { slotName(slot); slotValue(slot) }
                    }
                }
            }
            Button(action: showAccounts) {
                HStack {
                    let word = accountCount == 1 ? "account" : "accounts"
                    Text("\(plan.measuredAccountCount) of \(accountCount) \(word) measured\(plan.measuredAccountCount < accountCount ? " · partial" : "")")
                    Spacer(); Image(systemName: "chevron.right")
                }.font(.footnote)
            }
        }.phoneSurface()
    }

    private var headline: some View {
        Text("≈\(plan.feasibleHours.formatted(.number.precision(.fractionLength(1)))) h")
            .font(.system(.largeTitle, design: .rounded).weight(.semibold)).monospacedDigit()
    }
    private func deadline(_ date: Date) -> some View {
        Text("before \(date.formatted(date: .omitted, time: .shortened))")
            .font(.subheadline).foregroundStyle(.secondary)
    }
    private func slotName(_ slot: CapacityPlan.Slot) -> some View {
        HStack(spacing: 6) {
            Circle().fill(Palette.provider(slot.account.provider)).frame(width: 7, height: 7)
            Text(slot.account.displayName).lineLimit(1).truncationMode(.middle)
        }.font(.subheadline)
    }
    private func slotValue(_ slot: CapacityPlan.Slot) -> some View {
        Text("\(slot.hours.formatted(.number.precision(.fractionLength(1)))) h · \(slot.deadline.formatted(date: .omitted, time: .shortened))")
            .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
    }
}

private struct ProviderSummary: View {
    let reading: MeterSnapshot.ProviderReading
    let accounts: [AccountReading]
    let unavailableHosts: Set<String>
    let providerHost: String?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Circle().fill(Palette.provider(reading.provider)).frame(width: 8, height: 8)
                Text(reading.provider.capitalized).font(.subheadline.weight(.semibold))
                Spacer()
                if !accounts.isEmpty {
                    Text("\(accounts.count) \(accounts.count == 1 ? "account" : "accounts")")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if accounts.isEmpty {
                Text(sourceStatus(status: reading.displayStatus, readAt: MeterDate.parse(reading.updatedAt),
                                  available: providerHost.map { !unavailableHosts.contains($0) } ?? false, now: now))
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(OverviewLimits.shown(reading.windows, provider: reading.provider, now: now), id: \.id) { window in
                    QuotaRow(window: window, readAt: MeterDate.parse(reading.updatedAt),
                             healthy: reading.sourceHealthy, available: providerHost.map { !unavailableHosts.contains($0) } ?? false,
                             now: now)
                }
            } else {
                ForEach(Array(accounts.prefix(3))) { account in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(account.displayName).font(.footnote).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        let shown = OverviewLimits.shown(account.windows, provider: account.provider, now: now)
                        ForEach(shown, id: \.id) { window in
                            QuotaRow(window: window, readAt: account.updatedAt, healthy: account.sourceHealthy,
                                     available: account.host.map { !unavailableHosts.contains($0) } ?? false, now: now)
                        }
                        if shown.isEmpty { Text("No limits reported").font(.footnote).foregroundStyle(.secondary) }
                    }
                }
                if accounts.count > 3 { Text("+\(accounts.count - 3) more in Accounts").font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }
}

struct QuotaRow: View {
    let window: MeterSnapshot.LimitWindow
    let readAt: Date?
    let healthy: Bool
    let available: Bool
    let now: Date
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let state = WindowState(window: window, readAt: readAt, sourceHealthy: healthy, hostAvailable: available, now: now)
        VStack(alignment: .leading, spacing: 4) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading) { label; value(state) }
            } else {
                HStack { label; Spacer(); value(state) }
            }
            if let remaining = state.remaining {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        // An exhausted meter has no fill, so its track carries the critical color.
                        Capsule().fill(state.level == .critical ? Color.red.opacity(0.3) : Color.primary.opacity(0.1))
                        Capsule().fill(Self.color(state.level))
                            .frame(width: max(0, geometry.size.width * remaining / 100))
                    }
                }.frame(height: 4).opacity(state.isCurrent ? 1 : 0.4).accessibilityHidden(true)
            }
            Text(state.resetLabel).font(.footnote).foregroundStyle(state.isCurrent ? Color.secondary : .orange)
            if !state.isCurrent, let readAt {
                Text("Read \(relativeAge(readAt, now: now))").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
    private var label: some View { Text(window.displayLabel).font(.footnote).foregroundStyle(.secondary) }
    private func value(_ state: WindowState) -> some View {
        Text(state.valueLabel).font(.subheadline.weight(.medium)).monospacedDigit()
            .foregroundStyle(!state.isCurrent ? .orange : state.level == .critical ? .red : Color.primary)
    }
    private static func color(_ level: WindowState.Level?) -> Color {
        switch level {
        case .critical: .red
        case .low: .orange
        default: .accentColor
        }
    }
}

func relativeAge(_ date: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    if seconds < 60 { return "\(seconds)s ago" }
    if seconds < 3600 { return "\(seconds / 60)m ago" }
    if seconds < 86400 { return "\(seconds / 3600)h ago" }
    return "\(seconds / 86400)d ago"
}

func sourceStatus(status: String, readAt: Date?, available: Bool, now: Date) -> String {
    if status == "error" { return "Source error · last known" }
    if status == "pending" { return "Waiting for reading" }
    return status == "ok" && available && ReadingFreshness.isRecent(readAt, now: now) ? "Current" : "Last known"
}

extension View {
    func phoneSurface() -> some View {
        padding(16).background(Palette.card, in: RoundedRectangle(cornerRadius: 16))
    }
}
