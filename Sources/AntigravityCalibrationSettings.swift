import SwiftUI

struct AntigravityCalibrationSettings: View {
    @ObservedObject var meter: ProviderMeter

    var body: some View {
        Toggle("Learn full model allowances", isOn: $meter.calibrationEnabled)
        Text("Learns from token usage and quota changes while you use Antigravity. No prompts are sent and no quota is spent by calibration.")
            .font(.caption).foregroundStyle(.secondary)
        Text(meter.calibrationProgress).font(.caption).foregroundStyle(.secondary)
        Text("The combined meter weights each model by its estimated full token allowance. Every model needs enough observations; until then the total stays uncalibrated. Usage on other devices can affect the estimate.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("Show combined meter") { meter.selectedID = nil }
                .disabled(meter.showsAggregate)
            Button("Restart calibration") { meter.restartCalibration() }
                .disabled(AntigravityAllowanceProfile.scope(for: meter.report) == nil || meter.refreshing)
        }
    }
}
