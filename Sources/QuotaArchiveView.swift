import SwiftUI
import Charts

/// Old accounts/windows stay reachable even when every provider is signed out.
struct QuotaArchiveBrowser: View {
    @Environment(\.hideAccountEmails) private var hideEmails
    @ObservedObject var archive: QuotaArchiveStore
    let now: Date
    var activity: ActivityStore? = nil
    @State private var provider: Provider = .codex
    @State private var selection: String?
    @State private var days = 0
    @State private var estimates = false
    @State private var recoveryDetails = false
    @State private var historicalEstimate = false
    private var rows: [QuotaArchiveSeries] { archive.series.filter { $0.provider == provider } }
    private var selected: QuotaArchiveSeries? { rows.first { $0.id == selection } ?? rows.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Saved quota history").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Recover older readings") { recoveryDetails.toggle() }.controlSize(.small)
            }
            Picker("History provider", selection: $provider) {
                ForEach(Provider.allCases) { Text($0.name).tag($0) }
            }.pickerStyle(.segmented).controlSize(.small).labelsHidden().accessibilityLabel("History provider")
                .onChange(of: provider) { _ in selection = nil }
            if recoveryDetails {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recover saved Codex session limits and Claude Desktop percentages from local metadata. Accounts remain unverified. No provider requests are made. A scan reads up to 64 MiB; the larger scan reads up to 512 MiB.")
                    HStack {
                        Button("Quick scan (64 MiB)") { archive.recover() }
                        Button("Deep scan (512 MiB)") { archive.recover(maximumBytes: 512 * 1_024 * 1_024) }
                    }.disabled(archive.recovering).controlSize(.small)
                    Text("Token totals alone cannot recover an unknown quota percentage. Optional estimates only shape the gaps between compatible observed Codex readings, using local tokens; they never change live limits or forecasts.")
                }.font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if archive.recovering { ProgressView().controlSize(.small) }
            if let receipt = archive.recoveryStatus {
                Text(receipt).font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(archive.status).font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let row = selected {
                Text("Account & limit").font(.system(size: 9)).foregroundStyle(.secondary)
                Picker("Saved account, plan and limit", selection: Binding(get: { row.id }, set: { selection = $0 })) {
                    ForEach(rows) { candidate in
                        Text(AccountPrivacy.redact(candidate.title, hide: hideEmails)).tag(candidate.id)
                    }
                }.pickerStyle(.menu).controlSize(.small).labelsHidden()
                    .accessibilityLabel("Saved account, plan and limit").help(AccountPrivacy.redact(row.title, hide: hideEmails))
                Text(row.provenance).font(.system(size: 9)).foregroundStyle(.secondary)
                Picker("Quota history range", selection: $days) {
                    Text("7D").tag(7); Text("30D").tag(30); Text("90D").tag(90); Text("All saved").tag(0)
                }.pickerStyle(.segmented).controlSize(.mini).labelsHidden().accessibilityLabel("Quota history range")
                if !row.estimates.isEmpty {
                    Toggle("Show token guide between readings", isOn: $estimates)
                        .font(.system(size: 10)).toggleStyle(.checkbox)
                }
                QuotaArchivePlot(row: row, days: days, showEstimates: estimates, now: now)
                    .id(row.id + "/" + String(days) + "/" + String(estimates))
            } else {
                Text("No saved \(provider.name) readings yet. Recover older readings to check local history.")
                    .font(.system(size: 10)).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80)
            }
            if let activity, provider == .codex || provider == .claude {
                DisclosureGroup("Estimate earlier history from tokens", isExpanded: $historicalEstimate) {
                    if historicalEstimate {
                        HistoricalQuotaView(provider: provider, series: archive.series, archiveRevision: archive.publicationRevision, activity: activity, now: now)
                            .id(provider.rawValue)
                    }
                }.font(.system(size: 11))
            }
        }
    }

}

/// Prepare range and render bounds only when inputs change, not for each hover event.
private struct QuotaArchivePlot: View {
    let samples: [BurnHistory.Sample]
    let plotted: [BurnHistory.Sample]
    let guide: [QuotaEstimatedPoint]
    let start: Date
    let now: Date
    @State private var inspectedIndex: Int?
    @State private var hoveredEstimate: QuotaEstimatedPoint?

    init(row: QuotaArchiveSeries, days: Int, showEstimates: Bool, now: Date) {
        self.now = now
        let lower = days == 0 ? row.samples.first?.time ?? now.addingTimeInterval(-3_600) : now.addingTimeInterval(-Double(days) * 86_400)
        samples = row.samples.filter { $0.time >= lower && $0.time <= now }
        let chartStart = min(lower, now.addingTimeInterval(-3_600))
        start = chartStart
        plotted = Self.bounded(samples)
        guide = showEstimates ? Self.bounded(row.estimates.filter { $0.date >= chartStart && $0.date <= now }) : []
    }

    private static func bounded<T>(_ values: [T]) -> [T] {
        let step = max(1, Int(ceil(Double(values.count) / 2_000)))
        return values.enumerated().filter { $0.offset % step == 0 || $0.offset == values.count - 1 }.map(\.element)
    }

    var body: some View {
        let point = inspectedIndex.flatMap { samples.indices.contains($0) ? samples[$0] : nil }
        let readout = hoveredEstimate.map { "\($0.date.formatted(date: .abbreviated, time: .shortened)) · ≈\(percentage($0.used)) used · estimated from local tokens" }
            ?? point.map { "\($0.time.formatted(date: .abbreviated, time: .shortened)) · \(percentage($0.used)) used · saved reading" }
            ?? "\(samples.count.formatted()) readings in range" + (plotted.count < samples.count ? " · sampled for display" : "")
        VStack(alignment: .leading, spacing: 4) {
            Text(readout).font(.system(size: 9)).foregroundStyle(.secondary)
            if samples.isEmpty {
                Text("No readings in this range. Try All saved.").font(.system(size: 10)).frame(height: 130)
            } else {
                Chart {
                    ForEach(Array(plotted.enumerated()), id: \.offset) { _, point in
                        PointMark(x: .value("Time", point.time), y: .value("Quota used", point.used))
                            .foregroundStyle(.blue).symbolSize(12)
                    }
                    ForEach(Array(guide.enumerated()), id: \.offset) { _, point in
                        PointMark(x: .value("Time", point.date), y: .value("Estimated quota used", point.used))
                            .foregroundStyle(.orange).symbol(.cross).symbolSize(16)
                    }
                    if let point {
                        RuleMark(x: .value("Inspected time", point.time)).foregroundStyle(.secondary.opacity(0.4))
                    }
                }
                .chartXScale(domain: start...now).chartYScale(domain: 0...100)
                .chartYAxis { AxisMarks(values: [0, 50, 100]) { value in
                    AxisGridLine(); AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%") }
                } }
                .chartOverlay { proxy in GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            if let date: Date = proxy.value(atX: location.x - geometry[proxy.plotAreaFrame].origin.x) { inspect(date) }
                        case .ended: inspectedIndex = nil; hoveredEstimate = nil
                        }
                    }
                } }
                .frame(height: 150)
                .accessibilityLabel("Saved quota readings; gaps are unknown")
                .accessibilityValue(readout)
                HStack {
                    Button("Previous reading") { step(-1) }
                    Button("Next reading") { step(1) }
                    Spacer()
                }.font(.system(size: 9)).controlSize(.mini)
                Text(guide.isEmpty ? "Observed points · gaps stay unknown" : "Blue: observed · Orange ×: estimated")
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
    }

    private func inspect(_ date: Date) {
        inspectedIndex = Self.nearest(samples, date: date, at: { $0.time })
        guard let index = Self.nearest(guide, date: date, at: { $0.date }),
              let sampleIndex = inspectedIndex,
              abs(guide[index].date.timeIntervalSince(date)) < abs(samples[sampleIndex].time.timeIntervalSince(date)) else {
            hoveredEstimate = nil; return
        }
        hoveredEstimate = guide[index]
    }

    private static func nearest<T>(_ values: [T], date: Date, at: (T) -> Date) -> Int? {
        guard !values.isEmpty else { return nil }
        var low = 0, high = values.count
        while low < high {
            let mid = (low + high) / 2
            if at(values[mid]) < date { low = mid + 1 } else { high = mid }
        }
        if low == 0 { return 0 }
        if low == values.count { return low - 1 }
        return abs(at(values[low]).timeIntervalSince(date)) < abs(at(values[low - 1]).timeIntervalSince(date)) ? low : low - 1
    }

    private func step(_ offset: Int) {
        guard !samples.isEmpty else { return }
        hoveredEstimate = nil
        let index = inspectedIndex ?? (offset < 0 ? samples.count : -1)
        inspectedIndex = min(samples.count - 1, max(0, index + offset))
    }
}
