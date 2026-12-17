import SwiftUI
import Charts

@MainActor final class HistoricalQuotaController: ObservableObject {
    @Published private(set) var results: [HistoricalQuotaEstimate.Result] = []
    @Published private(set) var loading = false
    private var generation = 0

    func prepare(series: [QuotaArchiveSeries], ledger: ActivityLedger, coverage: ActivityCoverage,
                 context: ActivityDayContext, now: Date) async {
        generation += 1
        let current = generation
        loading = true
        results = []
        let result = await Task.detached(priority: .userInitiated) {
            series.filter(HistoricalQuotaEstimate.supports).compactMap {
                HistoricalQuotaEstimate.make(series: $0, ledger: ledger, coverage: coverage, context: context, now: now)
            }.sorted {
                if $0.calibration.through != $1.calibration.through { return $0.calibration.through > $1.calibration.through }
                return $0.referenceID < $1.referenceID
            }
        }.value
        guard generation == current, !Task.isCancelled else { return }
        results = result
        loading = false
    }
}

/// A counterfactual usage model, separate from measured quota charts and forecasts.
struct HistoricalQuotaView: View {
    let provider: Provider
    let series: [QuotaArchiveSeries]
    let archiveRevision: UInt64
    @ObservedObject var activity: ActivityStore
    let now: Date
    @StateObject private var controller = HistoricalQuotaController()
    @State private var sourceID: String?
    @State private var referenceID: String?
    @State private var rolling = true
    @State private var details = false
    private struct Source: Identifiable {
        let id: String
        let name: String
        let ledger: ActivityLedger
        let coverage: ActivityCoverage
    }
    private var sources: [Source] {
        var list: [Source] = []
        if let ledger = activity.local[provider] {
            list.append(Source(id: "local", name: "This Mac", ledger: ledger, coverage: activity.sourceCoverage(provider)))
        }
        for peer in activity.peers {
            if let ledger = peer.ledgers[provider] {
                list.append(Source(id: peer.id, name: peer.name, ledger: ledger, coverage: peer.coverage[provider] ?? ActivityCoverage()))
            }
        }
        // Start with the device carrying the longest dated history; never add devices together.
        return list.sorted {
            let a = $0.ledger.dayBuckets.values.filter { $0.valid && $0.context.timeZone == ActivityDayContext.current.timeZone }.map(\.start).min() ?? .distantFuture
            let b = $1.ledger.dayBuckets.values.filter { $0.valid && $0.context.timeZone == ActivityDayContext.current.timeZone }.map(\.start).min() ?? .distantFuture
            return a == b ? $0.id < $1.id : a < b
        }
    }
    private var source: Source? { sources.first { $0.id == sourceID } ?? sources.first }
    private var result: HistoricalQuotaEstimate.Result? {
        controller.results.first { $0.referenceID == referenceID } ?? controller.results.first
    }
    private var taskKey: String {
        [provider.rawValue, source?.id ?? "none", String(activity.preparationRevision),
         String(archiveRevision)].joined(separator: "/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Estimated historical quota equivalent").font(.system(size: 12, weight: .semibold))
            Text("Earlier token activity modeled at a reference plan's weekly limit. These are estimates of demand, not recorded limits or remaining quota.")
                .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let source {
                Picker("Token history device", selection: Binding(get: { source.id }, set: { sourceID = $0; referenceID = nil })) {
                    ForEach(sources) { Text($0.name).tag($0.id) }
                }.pickerStyle(.menu).controlSize(.small)
                if controller.loading {
                    ProgressView("Matching token activity to saved weekly readings…").font(.system(size: 10))
                } else if let result {
                    Text("Reference weekly plan").font(.system(size: 9)).foregroundStyle(.secondary)
                    Picker("Reference weekly plan", selection: Binding(get: { result.referenceID }, set: { referenceID = $0 })) {
                        ForEach(controller.results, id: \.referenceID) { Text($0.referenceTitle).tag($0.referenceID) }
                    }.pickerStyle(.menu).controlSize(.small).labelsHidden().accessibilityLabel("Reference weekly plan")
                        .help(result.referenceTitle)
                    Text(result.referenceProvenance).font(.system(size: 9)).foregroundStyle(.secondary)
                    Picker("Estimated demand period", selection: $rolling) {
                        Text("Daily demand").tag(false)
                        Text("Rolling 7 days").tag(true)
                    }.pickerStyle(.segmented).controlSize(.small).labelsHidden().accessibilityLabel("Estimated demand period")
                    HistoricalQuotaPlot(result: result, rolling: rolling).id(result.referenceID + "/" + String(rolling))
                    DisclosureGroup("Assumptions and fit", isExpanded: $details) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Fit: \(result.calibration.intervals) separate intervals, \(Int(result.calibration.quotaPoints.rounded())) observed quota points, \(result.calibration.from.formatted(date: .abbreviated, time: .omitted))–\(result.calibration.through.formatted(date: .abbreviated, time: .omitted)).")
                            Text("The line applies the median quota-points-per-token conversion. The shaded band uses the middle half of observed conversions; it is a sensitivity range, not a confidence interval.")
                            Text("Tokens are provider-wide on \(source.name), across logins. The reference series does not establish the historical paying plan or account. Model mix, caching and activity on other devices can change the conversion.")
                            Text("Only dated token observations are used (\(result.timeZone)). Missing days stay gaps; a seven-day estimate requires all seven dates. Counts may still be partial. Hourly tokens are spread uniformly within their recorded hour when fitting. Extra resets and old reset schedules are not reconstructed. Values above 100% mean more than one reference weekly allowance.")
                        }.font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.font(.system(size: 10))
                } else {
                    Text("Not enough overlapping weekly quota and verified hourly token coverage on this device to fit an estimate. Try another history device. At least three intervals and ten quota points are needed.")
                        .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("No local or synced token history is loaded for this provider yet.").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .task(id: taskKey) {
            guard let source else { return }
            await controller.prepare(series: series.filter { $0.provider == provider }, ledger: source.ledger,
                                     coverage: source.coverage, context: .current, now: now)
        }
    }
}

private struct HistoricalQuotaPlot: View {
    let result: HistoricalQuotaEstimate.Result
    let rolling: Bool
    @State private var inspection: Int?
    private struct Point: Identifiable {
        let day: HistoricalQuotaEstimate.Day
        let value: HistoricalQuotaEstimate.Value
        let run: Int
        var id: String { day.label }
    }
    private var points: [Point] {
        var output: [Point] = [], run = 0
        var previous: Date?
        let calendar = ActivityDayContext(timeZone: TimeZone(identifier: result.timeZone) ?? .gmt).calendar
        for day in result.days {
            guard let value = rolling ? day.rolling : day.daily else { continue }
            if let previous, calendar.date(byAdding: .day, value: 1, to: previous) != day.date { run += 1 }
            output.append(Point(day: day, value: value, run: run)); previous = day.date
        }
        return output
    }
    var body: some View {
        let data = points
        let selected = inspection.flatMap { data.indices.contains($0) ? data[$0] : nil }
        VStack(alignment: .leading, spacing: 5) {
            if let selected {
                Text("\(selected.day.label) · ≈\(selected.value.points.formatted(.number.precision(.fractionLength(1))))% of a reference week · sensitivity \(selected.value.low.formatted(.number.precision(.fractionLength(1))))–\(selected.value.high.formatted(.number.precision(.fractionLength(1))))%")
                    .font(.system(size: 10)).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("\(data.count) estimated \(rolling ? "seven-day periods" : "days") · \(data.first?.day.label ?? "—")–\(data.last?.day.label ?? "—")")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if data.isEmpty {
                Text("No complete seven-date window is available. Daily demand can show individually recorded dates.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            } else {
                Chart {
                    ForEach(data) { point in
                        AreaMark(x: .value("Date", point.day.date), yStart: .value("Lower sensitivity", point.value.low),
                                 yEnd: .value("Upper sensitivity", point.value.high), series: .value("Run", point.run))
                            .foregroundStyle(Color.orange.opacity(0.15))
                        LineMark(x: .value("Date", point.day.date), y: .value("Estimated quota equivalent", point.value.points), series: .value("Run", point.run))
                            .foregroundStyle(.orange).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                        PointMark(x: .value("Date", point.day.date), y: .value("Estimated quota equivalent", point.value.points))
                            .foregroundStyle(.orange).symbolSize(10)
                    }
                    RuleMark(y: .value("One reference week", 100)).foregroundStyle(.secondary).lineStyle(StrokeStyle(dash: [2, 4]))
                    if let selected { RuleMark(x: .value("Inspected date", selected.day.date)).foregroundStyle(.secondary.opacity(0.5)) }
                }
                .chartYAxis { AxisMarks { value in AxisGridLine(); AxisValueLabel {
                    Text("\((value.as(Double.self) ?? 0).formatted(.number.notation(.compactName).precision(.fractionLength(0))))%")
                } } }
                .chartOverlay { proxy in GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            if let date: Date = proxy.value(atX: location.x - geometry[proxy.plotAreaFrame].origin.x) {
                                inspection = data.indices.min { abs(data[$0].day.date.timeIntervalSince(date)) < abs(data[$1].day.date.timeIntervalSince(date)) }
                            }
                        case .ended: break
                        }
                    }
                } }
                .frame(height: 180).accessibilityLabel("Estimated historical quota equivalent, not recorded quota")
                HStack {
                    Button("Previous estimate") { inspection = max(0, (inspection ?? data.count) - 1) }
                    Button("Next estimate") { inspection = min(data.count - 1, (inspection ?? -1) + 1) }
                    Spacer()
                }.controlSize(.mini).font(.system(size: 9))
                Text("Dashed orange: estimate · band: fit sensitivity · 100%: one reference weekly allowance")
                    .font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
