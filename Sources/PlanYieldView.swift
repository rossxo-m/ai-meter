import AppKit
import SwiftUI

/// Independent yield estimates, including overlapping session, weekly and model caps.
struct PlanYieldView: View {
    let estimates: [LimitYieldEstimate]
    var label: (String) -> String = { $0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(estimates) { estimate in
                VStack(alignment: .leading, spacing: 3) {
                    Text(label(estimate.id)).fontWeight(.medium)
                    HStack {
                        Text("Full: " + Self.amount(estimate.fullAllowance, unit: estimate.unit))
                        Spacer(minLength: 6)
                        Text("Left: " + Self.amount(estimate.remainingAllowance, unit: estimate.unit))
                    }.monospacedDigit()
                    Text(estimate.reason).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if estimate.fullAllowance == nil, estimate.state == .learning {
                        Text("\(min(3, estimate.observations))/3 observations · \(Int(min(10, max(0, estimate.observedQuotaPoints))))/10 quota points")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text("Estimates reflect observed workload. Session, weekly and model limits overlap; their yields are separate.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 10))
    }

    static func amount(_ value: Double?, unit: PlanYieldUnit) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        let text: String
        if value >= 1_000_000_000 { text = String(format: "%.1fB", value / 1_000_000_000) }
        else if value >= 1_000_000 { text = String(format: "%.1fM", value / 1_000_000) }
        else if value >= 1_000 { text = String(format: "%.1fK", value / 1_000) }
        else { text = String(format: "%.0f", value) }
        return (value == 0 ? "" : "≈") + text + (unit == .tokens ? " tokens" : " requests")
    }
}

struct PlanCalibrationSettings: View {
    @ObservedObject var store: MeterStore
    @State private var expanded = false

    var body: some View {
        Section {
            DisclosureGroup("Plan calibration (advanced)", isExpanded: $expanded) {
                Text("Learn what a full allowance yields from normal usage. Each limit learns separately; no requests are generated for calibration.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(store.activeMeters) { meter in
                    PlanCalibrationProviderSettings(store: store, meter: meter)
                }
                if let notice = store.planTelemetryNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                }
                PlanTelemetryStatus(store: store.planTelemetry, server: store.planTelemetryServer)
            }
        }
    }
}

private struct PlanCalibrationProviderSettings: View {
    @ObservedObject var store: MeterStore
    @ObservedObject var meter: ProviderMeter

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Learn \(meter.provider.name) allowances", isOn: Binding(
                get: { meter.yieldLearningEnabled }, set: { meter.yieldLearningEnabled = $0 }))
            if meter.provider == .codex {
                connectionButtons()
                Text("Connect native CLI metadata, then open new CLI sessions. AI Meter keeps token counters only; other telemetry is discarded locally.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if meter.provider == .claude {
                let profiles = Array(ClaudeLogin.listed().prefix(12))
                if profiles.count <= 1, let login = profiles.first {
                    HStack {
                        Text(login.name).font(.caption)
                        Spacer()
                        connectionButtons(config: login.directory.appendingPathComponent("settings.json"))
                    }
                } else if !profiles.isEmpty {
                    DisclosureGroup("Claude Code profiles (\(profiles.count))") {
                        ForEach(profiles, id: \.key) { login in
                            HStack {
                                Text(login.name).font(.caption)
                                Spacer()
                                connectionButtons(config: login.directory.appendingPathComponent("settings.json"))
                            }
                        }
                    }.font(.caption)
                }
                Text("Connect Claude Code, then open new CLI sessions. Only numeric metrics are enabled. Chats or usage on unconnected devices can affect accuracy.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Learns automatically from the signed-in app's local usage metadata.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(meter.yieldEstimates.filter { $0.fullAllowance != nil }.count) of \(meter.yieldEstimates.count) limits calibrated")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Restart learning") { meter.restartPlanYield() }.disabled(meter.refreshing)
            }
            if meter.provider == .antigravity {
                Button("Show combined meter") { meter.selectedID = nil }.disabled(meter.showsAggregate)
            }
        }.padding(.vertical, 4)
    }

    private func connectionButtons(config: URL? = nil) -> some View {
        let connected = store.isPlanTelemetryConnected(meter.provider, config: config)
        return HStack(spacing: 6) {
            Text(connected ? "Connected" : "Not connected")
                .font(.caption2.weight(.medium))
                .foregroundStyle(connected ? Color(nsColor: .systemGreen) : Color.secondary)
            if connected {
                Button("Disconnect") { store.disconnectPlanTelemetry(meter.provider, config: config) }
            } else {
                Button("Connect locally") { store.connectPlanTelemetry(meter.provider, config: config) }
            }
        }.controlSize(.small)
    }
}

private struct PlanTelemetryStatus: View {
    @ObservedObject var store: PlanTelemetryStore
    @ObservedObject var server: PlanTelemetryServer
    var body: some View {
        Text(store.receivedCount > 0 ? store.status : server.status == "Stopped" ? "Local CLI metadata is not connected" : store.status)
            .font(.caption).foregroundStyle(.secondary)
    }
}
