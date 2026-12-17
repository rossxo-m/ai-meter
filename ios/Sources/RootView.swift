import Charts
import SwiftUI

enum Palette {
    static let background = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let border = Color.primary.opacity(0.08)
    static let muted = Color.secondary
    static let codex = Color(red: 0.34, green: 0.78, blue: 0.95)
    static let claude = Color(red: 0.97, green: 0.60, blue: 0.40)
    static let cursor = Color(red: 0.67, green: 0.62, blue: 0.98)
    static let antigravity = Color(red: 0.37, green: 0.83, blue: 0.60)
    static let other = Color(red: 0.37, green: 0.83, blue: 0.60)

    static func provider(_ id: String) -> Color {
        switch id {
        case "codex": codex
        case "claude": claude
        case "cursor": cursor
        case "antigravity": antigravity
        default: other
        }
    }
}

struct RootView: View {
    let store: PeerStore
    @State private var selectedTab = 0
    @State private var showsSources = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = RenderClock.now(scheduled: context.date)
            let overview = store.overview(now: now)
            let typedPeerSources = SavedPeer.typedQuotaSources(store.saved, failedHosts: Set(store.errors.keys), now: now)
            let unavailableHosts = Set(store.saved.filter {
                store.errors[$0.host] != nil || $0.isHistorical(now: now)
            }.map(\.host))
            TabView(selection: $selectedTab) {
                NavigationStack {
                    OverviewView(store: store, overview: overview, typedPeerSources: typedPeerSources,
                                 unavailableHosts: unavailableHosts, now: now,
                                 showSources: { showsSources = true }, showAccounts: { selectedTab = 2 })
                        .navigationTitle("AI Meter")
                        .toolbar { deviceToolbar }
                }.tabItem { Label("Overview", systemImage: "gauge.with.dots.needle.50percent") }.tag(0)
                NavigationStack {
                    ActivityView(store: store, overview: overview, now: now, showSources: { showsSources = true })
                        .navigationTitle("Activity")
                        .toolbar { deviceToolbar }
                }.tabItem { Label("Activity", systemImage: "chart.bar.xaxis") }.tag(1)
                NavigationStack {
                    AccountsView(store: store, overview: overview, typedPeerSources: typedPeerSources,
                                 unavailableHosts: unavailableHosts, now: now, showSources: { showsSources = true })
                        .navigationTitle("Accounts")
                        .toolbar { deviceToolbar }
                }.tabItem { Label("Accounts", systemImage: "person.2") }.tag(2)
            }
            .sheet(isPresented: $showsSources) {
                NavigationStack {
                    SourcesView(store: store, now: now).navigationTitle("Devices")
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { if !store.hosts.isEmpty { EditButton() } }
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { showsSources = false } }
                        }
                }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await store.refreshIfDue()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    @ToolbarContentBuilder
    private var deviceToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { Task { await store.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .disabled(store.isRefreshing || store.hosts.isEmpty).accessibilityLabel("Refresh usage")
            Button { showsSources = true } label: { Image(systemName: "desktopcomputer") }
                .accessibilityLabel("Devices")
        }
    }
}

/// A periodic timeline reports its last scheduled tick, which can predate a reading fetched since then.
/// Rendering against that tick would make the new reading look future-dated and therefore historical.
enum RenderClock {
    static func now(scheduled: Date, current: Date = Date()) -> Date { max(scheduled, current) }
}

private enum GraphStyle: String, CaseIterable { case bars = "Bars", lines = "Lines" }

struct ActivityView: View {
    let store: PeerStore
    let overview: MeterOverview
    let now: Date
    var showSources: () -> Void = {}
    @AppStorage("phone-burn-range") private var range = 7
    @AppStorage("phone-burn-style") private var graph: GraphStyle = .bars
    @AppStorage("phone-burn-breakdown") private var breakdown = "Models"

    var body: some View {
        ScrollView { content }
            .background(Palette.background)
            .refreshable { await store.refresh() }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            if store.saved.isEmpty {
                ContentUnavailableView {
                    Label("No activity yet", systemImage: "chart.xyaxis.line")
                } description: {
                    Text(store.hosts.isEmpty ? "Connect your Mac or PC to see its local token history." : store.isRefreshing ? "Connecting to your devices…" : "Check your paired devices to refresh activity.")
                } actions: {
                    Button(store.hosts.isEmpty ? "Connect a Computer" : "Devices", action: showSources)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                BurnSection(points: overview.dailyBurn(days: range, now: now),
                            coverage: overview.coverageIssues(days: range, now: now),
                            range: $range, graph: $graph, now: now)
                BreakdownSection(points: breakdown == "Models" ? overview.models : overview.projects,
                                 range: range, selection: $breakdown, now: now)
            }
        }
        .padding(16)
        .safeAreaPadding(.bottom, 24)
    }
}

private struct AccountsView: View {
    let store: PeerStore
    let overview: MeterOverview
    let typedPeerSources: [PeerQuotaSource]
    let unavailableHosts: Set<String>
    let now: Date
    var showSources: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(overview.providers, id: \.provider) { provider in
                    let host = overview.providerHosts[provider.provider]
                    let sourceUnavailable = host.map { unavailableHosts.contains($0) } ?? true
                    ProviderCard(reading: provider, accounts: overview.accounts.filter { $0.provider == provider.provider },
                                 sourceUnavailable: sourceUnavailable, unavailableHosts: unavailableHosts, now: now)
                }
                if !typedPeerSources.isEmpty {
                    PeerQuotaView(sources: typedPeerSources, now: now).phoneSurface()
                }
                if overview.providers.isEmpty && typedPeerSources.isEmpty {
                    ContentUnavailableView {
                        Label("No account readings", systemImage: "person.crop.circle.badge.questionmark")
                    } description: {
                        Text(store.hosts.isEmpty ? "Connect your Mac or PC to see account limits." : "Check your paired devices or refresh.")
                    } actions: {
                        Button(store.hosts.isEmpty ? "Connect a Computer" : "Devices", action: showSources)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(16)
            .safeAreaPadding(.bottom, 24)
        }
        .background(Palette.background)
        .refreshable { await store.refresh() }
    }
}

private struct BreakdownSection: View {
    let points: [ActivityBreakdown]
    let range: Int
    @Binding var selection: String
    let now: Date

    private struct Ranked: Identifiable {
        let name: String
        let providers: [String]
        let tokens: Double
        var id: String { name + "|" + providers.joined(separator: ",") }
    }

    private var ranked: [Ranked] {
        let domain = BurnRange.domain(days: range, now: now)
        let visible = points.filter { $0.day >= domain.lowerBound && $0.day < domain.upperBound }
        let groups = Dictionary(grouping: visible) { point in
            selection == "Projects" ? point.name : point.provider + "|" + point.name
        }
        return groups.values.compactMap { group -> Ranked? in
            guard let first = group.first else { return nil }
            return Ranked(name: first.name, providers: Array(Set(group.map(\.provider))).sorted(),
                          tokens: group.reduce(0) { $0 + $1.tokens })
        }
            .sorted { $0.tokens > $1.tokens }
    }

    var body: some View {
        let peak = max(1.0, ranked.first?.tokens ?? 1.0)
        VStack(alignment: .leading, spacing: 12) {
            Text("Where the tokens went").font(.headline)
            Picker("Breakdown", selection: $selection) {
                Text("Models").tag("Models")
                Text("Projects").tag("Projects")
            }.pickerStyle(.segmented)
            if ranked.isEmpty {
                Text("No \(selection.lowercased()) reported in this \(range)-day range.")
                    .font(.footnote).foregroundStyle(Palette.muted)
            } else {
                ForEach(Array(ranked.prefix(10))) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            ForEach(item.providers, id: \.self) { provider in
                                Circle().fill(Palette.provider(provider)).frame(width: 7, height: 7)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                                if item.providers.count > 1 {
                                    Text(item.providers.map { $0.capitalized }.joined(separator: " + "))
                                        .font(.caption2).foregroundStyle(Palette.muted)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(amount(item.tokens)).font(.caption.weight(.semibold)).monospacedDigit()
                        }
                        GeometryReader { geometry in
                            let tint = Palette.provider(item.providers.first ?? "")
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.06))
                                Capsule().fill(tint.opacity(0.65))
                                    .frame(width: max(2, geometry.size.width * min(1, item.tokens / peak)))
                            }
                        }.frame(height: 3).accessibilityHidden(true)
                    }
                }
                if ranked.count > 10 {
                    Text("Showing top 10 of \(ranked.count)")
                        .font(.caption2).foregroundStyle(Palette.muted)
                }
            }
        }
        .phoneSurface()
    }
}

private struct BurnSection: View {
    let points: [BurnPoint]
    let coverage: [BurnCoverageIssue]
    @Binding var range: Int
    @Binding var graph: GraphStyle
    let now: Date

    private var visible: [BurnPoint] {
        let domain = BurnRange.domain(days: range, now: now)
        return points.filter { $0.day >= domain.lowerBound && $0.day < domain.upperBound }
    }

    private var lineSeries: [String: String] { BurnLineSeries.identifiers(visible) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Daily tokens").font(.headline)
                Spacer()
                HStack(spacing: 6) {
                    if !coverage.isEmpty {
                        Text("Partial").font(.caption).foregroundStyle(.orange)
                    }
                    Text(amount(visible.reduce(0) { $0 + $1.tokens }))
                        .font(.title3.weight(.semibold)).monospacedDigit()
                }
            }
            HStack(spacing: 8) {
                Picker("Range", selection: $range) {
                    Text("7D").tag(7); Text("30D").tag(30); Text("90D").tag(90)
                }.pickerStyle(.segmented)
                Picker("Chart", selection: $graph) {
                    ForEach(GraphStyle.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
                }.pickerStyle(.segmented).frame(width: 112)
            }
            if visible.isEmpty {
                ContentUnavailableView(coverage.isEmpty ? "No token history in range" : "Token history unavailable",
                                       systemImage: "chart.bar.xaxis",
                                       description: Text(coverage.isEmpty
                                                         ? "The connected devices report no local transcript tokens for this range."
                                                         : "Some devices have incomplete or historical local scans. A zero total cannot be confirmed."))
                    .frame(height: 190)
            } else {
                Chart(visible) { point in
                    if graph == .bars && point.tokens == 0 {
                        PointMark(x: .value("Day", point.day, unit: .day), y: .value("Tokens", 0))
                            .symbol(.square).symbolSize(9)
                            .foregroundStyle(Palette.provider(point.provider))
                            .accessibilityLabel("Confirmed idle day")
                    } else if graph == .bars {
                        BarMark(x: .value("Day", point.day, unit: .day), y: .value("Tokens", point.tokens))
                            .foregroundStyle(Palette.provider(point.provider))
                            .cornerRadius(4)
                    } else {
                        LineMark(x: .value("Day", point.day, unit: .day), y: .value("Tokens", point.tokens),
                                 series: .value("Recorded run", lineSeries[point.id] ?? point.provider))
                            .foregroundStyle(Palette.provider(point.provider))
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                        PointMark(x: .value("Day", point.day, unit: .day), y: .value("Tokens", point.tokens))
                            .foregroundStyle(Palette.provider(point.provider))
                            .symbolSize(18)
                    }
                }
                .chartXScale(domain: BurnRange.domain(days: range, now: now))
                .chartYScale(domain: 0...BurnScale.maximum(visible, stacked: graph == .bars))
                .chartYAxis { AxisMarks(position: .leading) { value in
                    AxisGridLine(stroke: StrokeStyle(dash: [3, 4])).foregroundStyle(Palette.border)
                    AxisValueLabel { if let number = value.as(Double.self) { Text(amount(number)) } }
                } }
                .frame(height: 205)
                HStack(spacing: 12) {
                    ForEach(Array(Set(visible.map(\.provider))).sorted(), id: \.self) { provider in
                        HStack(spacing: 5) {
                            Circle().fill(Palette.provider(provider)).frame(width: 7, height: 7)
                            Text(provider.capitalized)
                        }
                    }
                }.font(.caption).foregroundStyle(Palette.muted)
            }
            if !coverage.isEmpty {
                DisclosureGroup("Some days have incomplete logs (\(coverage.count))") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(coverage) { issue in
                            Text("\(issue.device) · \(issue.provider.capitalized): \(issue.status)\(issue.reason.map { " · \($0)" } ?? "")")
                                .font(.caption2).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.top, 4)
                }.font(.caption).foregroundStyle(.orange)
            }
        }
        .phoneSurface()
    }
}

private struct ProviderCard: View {
    let reading: MeterSnapshot.ProviderReading
    let accounts: [AccountReading]
    let sourceUnavailable: Bool
    let unavailableHosts: Set<String>
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Circle().fill(Palette.provider(reading.provider)).frame(width: 8, height: 8)
                Text(reading.provider.capitalized).font(.headline)
            }
            if accounts.isEmpty {
                Text(sourceStatus(status: reading.displayStatus, readAt: MeterDate.parse(reading.updatedAt),
                                  available: !sourceUnavailable, now: now)).font(.footnote).foregroundStyle(.secondary)
                ForEach(reading.windows, id: \.id) { window in
                    QuotaRow(window: window, readAt: MeterDate.parse(reading.updatedAt), healthy: reading.sourceHealthy,
                             available: !sourceUnavailable, now: now)
                }
            } else {
                ForEach(accounts) { account in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(account.displayName).font(.subheadline.weight(.semibold))
                        let subtitle = [account.plan, account.workspace == nil ? nil : account.email].compactMap { $0 }.joined(separator: " · ")
                        if !subtitle.isEmpty {
                            Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                        }
                        if let origin = account.originDevice {
                            Text("Relayed from \(origin) · last known").font(.footnote).foregroundStyle(.orange)
                        } else if !account.sourceHealthy {
                            Text("Source unavailable · last known").font(.footnote).foregroundStyle(.orange)
                        }
                        ForEach(account.windows, id: \.id) { window in
                            QuotaRow(window: window, readAt: account.updatedAt, healthy: account.sourceHealthy,
                                     available: account.host.map { !unavailableHosts.contains($0) } ?? false, now: now)
                        }
                        if account.windows.isEmpty { Text("No limits reported").font(.footnote).foregroundStyle(.secondary) }
                    }
                    if account.id != accounts.last?.id { Divider() }
                }
            }
        }.phoneSurface()
    }
}

private func amount(_ value: Double) -> String {
    if value >= 1_000_000_000 { return String(format: "%.1fB", value / 1_000_000_000) }
    if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
    if value >= 1_000 { return String(format: value >= 100_000 ? "%.0fK" : "%.1fK", value / 1_000) }
    return String(Int(value))
}

private struct SourcesView: View {
    let store: PeerStore
    let now: Date
    @State private var host = ""
    @State private var token = ""
    @State private var isAdding = false
    @State private var showsScanner = false
    @State private var message: String?

    var body: some View {
        Form {
            Section("Connect a device") {
                Button { showsScanner = true } label: { Label("Scan QR Code", systemImage: "qrcode.viewfinder") }
                    .disabled(isAdding)
                Text("On your computer, open AI Meter → Connect iPhone, or enter its details below.")
                    .font(.footnote).foregroundStyle(.secondary)
                DisclosureGroup("Enter details manually") {
                    TextField("device.tailnet.ts.net", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(store.hasToken ? "Sync token (already saved)" : "64-character sync token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(isAdding ? "Connecting…" : "Connect") {
                        Task {
                            isAdding = true
                            defer { isAdding = false }
                            do {
                                try await store.add(host: host, token: token)
                                host = ""; token = ""; message = nil
                            } catch { message = error.localizedDescription }
                        }
                    }
                    .disabled(isAdding || host.isEmpty)
                }
                if let message { Text(message).font(.footnote).foregroundStyle(.orange) }
            }
            Section("Paired devices") {
                if store.hosts.isEmpty { Text("No devices connected").foregroundStyle(.secondary) }
                ForEach(store.hosts, id: \.self) { address in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Circle().fill(store.errors[address] == nil ? Color.green : .orange).frame(width: 7, height: 7)
                            Text(store.saved.first(where: { $0.host == address })?.snapshot.device.name ?? address)
                                .font(.subheadline.weight(.medium))
                        }
                        Text(address).font(.caption).foregroundStyle(.secondary)
                        if let peer = store.saved.first(where: { $0.host == address }) {
                            Text("Updated \(relativeAge(peer.fetchedAt, now: now))").font(.footnote).foregroundStyle(.secondary)
                        }
                        if let error = store.errors[address] { Text(error).font(.caption).foregroundStyle(.orange) }
                    }
                }.onDelete { offsets in
                    for index in offsets { store.remove(host: store.hosts[index]) }
                }
            }
            Section("How it works") {
                Text("Keep your computer and phone on the same Tailscale network, scan the QR code or enter details manually, and view read-only snapshots stored with your Keychain sync token.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !store.saved.isEmpty {
                Section("Diagnostics") {
                    NavigationLink("Raw data diagnostics") {
                        RetainedDiagnosticsView(store: store)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .sheet(isPresented: $showsScanner) { ScanPairingView(store: store) }
    }
}

#Preview {
    RootView(store: PeerStore(preferences: UserDefaults(suiteName: "AIMeterPhone.preview")!))
}
