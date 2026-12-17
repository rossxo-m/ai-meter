import SwiftUI

/// Shared native disclosure. Numbered account labels keep opaque IDs and email addresses
/// out of the UI; the device and exact typed identity still determine grouping.
struct PeerQuotaView: View {
    let sources: [PeerQuotaSource]
    let now: Date

    private var visible: [PeerQuotaSource] {
        sources.filter { !$0.readings.isEmpty }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    var body: some View {
        if !visible.isEmpty {
            DisclosureGroup("Peer account readings") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Read-only quota reported by paired devices. Current readings require a recent provider read and a connected device.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, source in
                        sourceRows(source, number: index + 1)
                    }
                }
                .padding(.top, 6)
            }
            .accessibilityIdentifier("peer-quota-readings")
        }
    }

    private func sourceRows(_ source: PeerQuotaSource, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(visible.count == 1 ? source.name : "Device \(number) · \(source.name)")
                .font(.subheadline.weight(.semibold))
            ForEach(PeerQuotaReading.Provider.allCases, id: \.self) { provider in
                let accounts = source.readings.filter { $0.identity.provider == provider }
                ForEach(Array(accounts.enumerated()), id: \.element.identity) { index, account in
                    accountRow(account, number: index + 1, connected: source.transportCurrent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func accountRow(_ account: PeerQuotaReading, number: Int, connected: Bool) -> some View {
        let title = "\(account.identity.provider.title) account \(number)"
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(account.windows, id: \.byteID) { window in
                    windowRow(window, account: account, connected: connected)
                }
            }
            .padding(.vertical, 6)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(providerColor(account.identity.provider)).frame(width: 7, height: 7)
                    Text(account.plan.map { title + " · " + $0 } ?? title).font(.subheadline)
                }
                Text("Provider read \(timestamp(account.observedAt))").font(.caption).foregroundStyle(.secondary)
                if !connected {
                    Text("Device unavailable or out of date").font(.caption).foregroundStyle(.secondary)
                } else if account.sourceUnavailable {
                    Text("Provider reading unavailable").font(.caption).foregroundStyle(.secondary)
                } else if !account.sourceIsCurrent(transportCurrent: connected, at: now) {
                    Text("Provider reading out of date").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func windowRow(_ window: PeerQuotaReading.Window, account: PeerQuotaReading, connected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(window.title).font(.caption.weight(.semibold))
                Spacer()
                if let current = account.currentRemaining(window, transportCurrent: connected, at: now) {
                    Text("\(percent(current)) left").font(.caption.weight(.medium)).monospacedDigit()
                }
            }
            if let current = account.currentRemaining(window, transportCurrent: connected, at: now) {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.1))
                        Capsule().fill(current <= 5 ? Color.red : current <= 20 ? Color.orange : Color.accentColor)
                            .frame(width: max(0, geometry.size.width * current / 100))
                    }
                }.frame(height: 4).accessibilityHidden(true)
            } else if let used = window.usedPercent {
                Text("Current: Unknown · Last reported: \(percent(100 - used)) left")
            } else {
                Text("Current: Unknown")
            }
            if let reset = window.resetsAt {
                Text("\(window.resetPassed(at: now) ? "Reset unconfirmed" : "Reported reset"): \(timestamp(reset))")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    private func providerColor(_ provider: PeerQuotaReading.Provider) -> Color {
        switch provider {
        case .cursor: Color(red: 0.67, green: 0.62, blue: 0.98)
        case .antigravity: Color(red: 0.37, green: 0.83, blue: 0.60)
        }
    }

    private func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().second().timeZone(.specificName(.short)))
    }
}

private extension PeerQuotaReading.Window {
    var byteID: Data { Data(id.utf8) }
}

#if os(macOS)
struct MacPeerQuotaView: View {
    @ObservedObject var sync: SyncClient
    let now: Date

    var body: some View {
        let sources = Self.sources(sync: sync, configuredHosts: Set(SyncConfig.peers),
                                   hasToken: SyncConfig.token != nil, now: now)
        PeerQuotaView(sources: sources, now: now)
    }

    @MainActor static func sources(sync: SyncClient, configuredHosts: Set<String>,
                                   hasToken: Bool, now: Date) -> [PeerQuotaSource] {
        sync.peers.values.filter { !$0.typedQuotaAccounts.isEmpty }.map { peer in
            let connected = hasToken && sync.peerIDByHost.contains { host, id in
                configuredHosts.contains(host) && id == peer.id && sync.lastErrors[host] == nil
            }
            return PeerQuotaSource(id: peer.id, name: peer.name, transportCurrent: connected &&
                PeerQuotaFields.transportIsCurrent(generatedAt: peer.generatedAt, fetchedAt: peer.fetchedAt, now: now),
                readings: peer.typedQuotaAccounts.filter { $0.observedAt <= now })
        }
    }
}
#endif
