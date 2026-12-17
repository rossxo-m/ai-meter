import SwiftUI
import Charts
import Combine

/// Native chart and keyboard-reachable event composition read only the worker's immutable result.
struct AccountPlanningView: View {
    @Environment(\.hideAccountEmails) private var hideEmails
    let model: AccountPlanningModel
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme
    @State private var showLegend = false
    @StateObject private var interaction: AccountPlanningInteraction

    init(model: AccountPlanningModel, width: CGFloat, interaction: AccountPlanningInteraction? = nil) {
        self.model = model
        self.width = width
        _interaction = StateObject(wrappedValue: interaction ?? AccountPlanningInteraction())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            Text("Equal-weight index · \(model.memberDescription) · \(model.supportedCount) supported forecasts")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            Text(paceText).font(.system(size: 10)).foregroundStyle(.secondary)
            if model.memberCount == 0 {
                Text("No accounts in this scope").font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 155)
            } else { AccountPlanningPlot(model: model, width: width, interaction: interaction).equatable() }
            legend
            AccountPlanningInspection(model: model, width: width, interaction: interaction)
            AccountPlanningAssumptions(scenario: model.scenario, condensed: model.condensed)
            AccountPlanningEvents(model: model, width: width)
        }.accessibilityElement(children: .contain)
            .accessibilityLabel("Account planning, \(model.scenario.label), \(model.supportedCount) of \(model.memberCount) supported")
    }

    @ViewBuilder private var header: some View {
        if width < 400 {
            VStack(alignment: .leading, spacing: 3) {
                Text("Account headroom").font(.system(size: 13, weight: .semibold))
                Text(model.headroomLabel).font(.system(size: 10, weight: .medium)).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text("Account headroom").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 3)
                Text(model.headroomLabel)
                    .font(.system(size: 10, weight: .medium)).monospacedDigit().lineLimit(1)
            }
        }
    }

    private var paceText: String {
        let pace = model.scenario == .idle ? model.idlePace : model.observedPace
        let label = model.scenario == .idle ? "Idle scenario pace" : "Last measured pace (limiting quota)"
        let rate = pace.indexRate.map { String(format: "%.2f index points/h", $0) } ?? "Unmeasured"
        return "\(label): \(rate) · \(pace.covered)/\(pace.total) members\(pace.covered < pace.total ? " · partial contribution" : "")"
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 3) {
            if model.legend.count > 6 {
                DisclosureGroup("\(model.legend.count) account layers", isExpanded: $showLegend) { legendRows }
                    .font(.system(size: 9))
            } else { legendRows }
            HStack(spacing: 4) {
                Rectangle().fill(Color.secondary.opacity(0.25)).frame(width: 9, height: 5)
                Text("Unknown member share · dashed boundary").font(.system(size: 8)).foregroundStyle(.secondary)
            }
        }
    }
    private var legendRows: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), alignment: .leading)], alignment: .leading, spacing: 4) {
            ForEach(model.legend) { item in
                HStack(alignment: .top, spacing: 4) {
                    Rectangle().fill(AccountPlanningPalette.color(item.id, scheme: scheme)).frame(width: 9, height: 5).padding(.top, 4)
                    Text(AccountPrivacy.redact("\(item.label) · \(item.memberDescription)", hide: hideEmails))
                        .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}

/// Expanded model events retain a bounded footprint even with many exact model labels.
struct AccountPlanningModelEvents: View {
    let events: [AccountPlanningModel.Event]
    let width: CGFloat
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(events) { event in
                    Text("\(event.accountLabel) · \(event.limitLabel) · \(event.time.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 8)).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("\(event.accountLabel), \(event.limitLabel), \(event.time.formatted(date: .abbreviated, time: .shortened))")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: width < 400 ? 105 : 78)
    }
}

/// Mutable interaction has no quota/model computation. Both pointer and keyboard use
/// this bounded lookup path; overlay callbacks read the live reference, never a captured pin flag.
@MainActor
final class AccountPlanningInteraction: ObservableObject {
    struct Selection: Equatable { var time: Date?; var pinned = false }
    @Published private(set) var selection = Selection()
    var inspectedTime: Date? { selection.time }
    var pinned: Bool { selection.pinned }

    func hover(_ time: Date?, inspections: [AccountPlanningModel.Inspection]) {
        guard !pinned else { return }
        set(time.flatMap { Self.nearest($0, inspections: inspections)?.time }, pinned: false)
    }
    func click(_ time: Date, inspections: [AccountPlanningModel.Inspection]) {
        if pinned { unpin() }
        else { set(Self.nearest(time, inspections: inspections)?.time, pinned: true) }
    }
    func unpin() { set(nil, pinned: false) }
    func move(_ direction: Int, inspections: [AccountPlanningModel.Inspection], now: Date) {
        guard let index = Self.nearestIndex(inspectedTime ?? now, inspections: inspections) else { return }
        let next = min(max(0, index + direction), inspections.count - 1)
        set(inspections[next].time, pinned: true)
    }
    private func set(_ time: Date?, pinned: Bool) {
        let next = Selection(time: time, pinned: pinned)
        if selection != next { selection = next }
    }
    static func nearest(_ time: Date, inspections: [AccountPlanningModel.Inspection]) -> AccountPlanningModel.Inspection? {
        nearestIndex(time, inspections: inspections).map { inspections[$0] }
    }
    private static func nearestIndex(_ time: Date, inspections: [AccountPlanningModel.Inspection]) -> Int? {
        guard !inspections.isEmpty else { return nil }
        var low = 0, high = inspections.count - 1
        while low + 1 < high {
            let middle = (low + high) / 2
            if inspections[middle].time <= time { low = middle } else { high = middle }
        }
        return abs(inspections[low].time.timeIntervalSince(time)) <= abs(inspections[high].time.timeIntervalSince(time)) ? low : high
    }
}

/// O(1) invalidation: result identity, layout width and interaction reference. The renderer
/// does not observe selection; the independently observed overlay and inspector own that work.
private struct AccountPlanningPlot: View, Equatable {
    let model: AccountPlanningModel
    let width: CGFloat
    let interaction: AccountPlanningInteraction
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model.chartID == rhs.model.chartID && lhs.width == rhs.width && lhs.interaction === rhs.interaction
    }
    var body: some View {
        #if METER_TESTS
        AccountPlanningPlotProbe.recordBody()
        #endif
        return Chart {
            RuleMark(x: .value("Now", model.now)).foregroundStyle(Color.primary.opacity(0.35))
                .annotation(position: .top, alignment: .leading) { Text("Now").font(.system(size: 8)) }
        }.chartPlotStyle { plot in
            plot.background(AccountPlanningCanvas(model: model).equatable())
        }
            .chartXScale(domain: model.range).chartYScale(domain: 0...100).chartLegend(.hidden)
            .chartYAxis {
                AxisMarks(values: [0, 50, 100]) { value in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                    AxisValueLabel { Text("\(value.as(Int.self) ?? 0)").font(.system(size: 8)) }
                }
            }.chartXAxis {
                AxisMarks(values: .automatic(desiredCount: width < 400 ? 3 : 5)) { _ in
                    AxisValueLabel(format: .dateTime.hour().minute()).font(.system(size: 8))
                }
            }.frame(height: 155).padding(.top, width < 400 ? 12 : 4)
            .chartOverlay { proxy in
                AccountPlanningPlotOverlay(proxy: proxy, inspections: model.inspections, range: model.range, now: model.now, interaction: interaction)
            }
            .accessibilityLabel("Stacked account headroom index, from 0 to 100")
            .accessibilityValue(model.unknownWeight >= 100 ? "All member headroom unknown. Solid past readings, dashed conditional future. Gaps and resets stay unknown." : "\(Int(model.knownHeadroom.rounded())) index points from covered contributions, \(percent(model.unknownWeight)) unknown member weight. Solid past readings, dashed conditional future. Gaps and resets stay unknown.")
            .background(AccountPlanningGeometryProbe(name: "plot"))
    }

    private func percent(_ value: Double) -> String { String(format: "%.0f%%", value) }

}

/// One native drawing surface replaces thousands of mark view structures. Paths already
/// exist in the immutable model; plot resize applies only a native affine transform.
private struct AccountPlanningCanvas: View, Equatable {
    let model: AccountPlanningModel
    @Environment(\.colorScheme) private var scheme
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model.chartID == rhs.model.chartID }
    var body: some View {
        GeometryReader { geometry in
            AccountPlanningCanvasSurface(model: model, size: geometry.size, scheme: scheme).equatable()
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Pixel paths are constructed only when result, size or appearance changes. Canvas
/// repaint (including software capture) draws the existing paths without reconstructing them.
private struct AccountPlanningCanvasSurface: View, Equatable {
    let model: AccountPlanningModel
    let size: CGSize
    let scheme: ColorScheme
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model.chartID == rhs.model.chartID && lhs.size == rhs.size && lhs.scheme == rhs.scheme
    }
    private struct Prepared {
        let area: Path
        let boundary: Path
        let color: Color
        let fillOpacity: Double
        let lineOpacity: Double
        let stroke: StrokeStyle
    }
    var body: some View {
        #if METER_TESTS
        let _ = AccountPlanningPlotProbe.recordPaths(size: size, points: model.series.reduce(0) { $0 + ($1.areaPath == nil ? 0 : $1.points.count) })
        #endif
        let transform = CGAffineTransform(scaleX: size.width, y: size.height)
        let paths = model.series.compactMap { series -> Prepared? in
            guard let area = series.areaPath, let boundary = series.boundaryPath, let style = series.points.first else { return nil }
            return Prepared(area: Path(area).applying(transform), boundary: Path(boundary).applying(transform),
                color: AccountPlanningPalette.color(series.key, scheme: scheme),
                fillOpacity: style.unknown ? 0.22 : style.projected ? 0.27 : 0.62,
                lineOpacity: style.unknown ? 0.5 : style.projected ? 0.6 : 1,
                stroke: StrokeStyle(lineWidth: style.unknown ? 0.7 : 1, dash: style.projected || style.unknown ? [4, 3] : []))
        }
        return Canvas { context, _ in
            for path in paths {
                context.fill(path.area, with: .color(path.color.opacity(path.fillOpacity)))
                context.stroke(path.boundary, with: .color(path.color.opacity(path.lineOpacity)), style: path.stroke)
            }
        }
    }
}


private struct AccountPlanningPlotOverlay: View {
    let proxy: ChartProxy
    let inspections: [AccountPlanningModel.Inspection]
    let range: ClosedRange<Date>
    let now: Date
    @ObservedObject var interaction: AccountPlanningInteraction
    var body: some View {
        GeometryReader { geometry in
            let plot = geometry[proxy.plotAreaFrame]
            let origin = plot.minX
            #if METER_TESTS
            let _ = AccountPlanningPlotProbe.recordPlotFrame(geometry[proxy.plotAreaFrame])
            let _ = recordAxisAlignment()
            let _ = AccountPlanningPlotProbe.installNativeHandlers(hover: { time in
                guard let time else { hoverAt(nil, origin: origin); return }
                if let x = proxy.position(forX: time) { hoverAt(x + origin, origin: origin) }
            }, click: { time in
                if let x = proxy.position(forX: time) { clickAt(x + origin, origin: origin) }
            })
            #endif
            ZStack {
                Rectangle().fill(Color.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): hoverAt(point.x, origin: origin)
                        case .ended: hoverAt(nil, origin: origin)
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0).onEnded { point in
                        clickAt(point.location.x, origin: origin)
                    })
                if let selected = interaction.inspectedTime,
                   let inspected = AccountPlanningInteraction.nearest(selected, inspections: inspections),
                   let x = proxy.position(forX: inspected.time) {
                    Rectangle().fill(Color.primary.opacity(0.28)).frame(width: 1, height: plot.height)
                        .position(x: origin + x, y: plot.midY)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
    }
    #if METER_TESTS
    private func recordAxisAlignment() {
        let midpoint = range.lowerBound.addingTimeInterval(range.upperBound.timeIntervalSince(range.lowerBound) / 2)
        if let lower = proxy.position(forX: range.lowerBound), let middle = proxy.position(forX: midpoint),
           let upper = proxy.position(forX: range.upperBound), let current = proxy.position(forX: now),
           let zero = proxy.position(forY: 0), let half = proxy.position(forY: 50), let full = proxy.position(forY: 100) {
            AccountPlanningPlotProbe.axes = ["xLower": lower, "xMid": middle, "xUpper": upper, "xNow": current,
                "y0": zero, "y50": half, "y100": full]
        }
    }
    #endif
    private func hoverAt(_ x: CGFloat?, origin: CGFloat) {
        guard let x else { interaction.hover(nil, inspections: inspections); return }
        if let time: Date = proxy.value(atX: x - origin) { interaction.hover(time, inspections: inspections) }
    }
    private func clickAt(_ x: CGFloat, origin: CGFloat) {
        if let time: Date = proxy.value(atX: x - origin) { interaction.click(time, inspections: inspections) }
    }
}

private struct AccountPlanningInspection: View {
    @Environment(\.hideAccountEmails) private var hideEmails
    let model: AccountPlanningModel
    let width: CGFloat
    @ObservedObject var interaction: AccountPlanningInteraction
    @State private var showEvidence = false
    private var chosenInspection: AccountPlanningModel.Inspection? {
        AccountPlanningInteraction.nearest(interaction.inspectedTime ?? model.now, inspections: model.inspections)
    }
    private func percent(_ value: Double) -> String { String(format: "%.0f%%", value) }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(chosenInspection?.heading ?? "Unknown composition")
                    .font(.system(size: 9, weight: .medium)).lineLimit(1)
                Spacer(minLength: 1)
                Button { interaction.move(-1, inspections: model.inspections, now: model.now) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Inspect previous account composition")
                Button { interaction.move(1, inspections: model.inspections, now: model.now) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Inspect next account composition")
                Button { showEvidence.toggle() } label: {
                    Image(systemName: showEvidence ? "info.circle.fill" : "info.circle")
                }.accessibilityLabel(showEvidence ? "Hide composition evidence" : "Show composition evidence")
                Button("Unpin") { interaction.unpin() }
                    .opacity(interaction.pinned ? 1 : 0)
                    .disabled(!interaction.pinned).accessibilityHidden(!interaction.pinned)
            }.buttonStyle(.borderless).font(.system(size: 8))
                .background(AccountPlanningGeometryProbe(name: "controls"))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if let selected = chosenInspection {
                        Text(selected.timeLabel).font(.system(size: 8)).foregroundStyle(.secondary)
                        ForEach(selected.rows) { item in
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(alignment: .top, spacing: 5) {
                                    Text(AccountPrivacy.redact(item.label, hide: hideEmails)).lineLimit(2)
                                    Spacer(minLength: 1)
                                    Text(item.value).monospacedDigit()
                                }
                                Text(item.detail).foregroundStyle(.secondary)
                                if showEvidence {
                                    if let reads = item.reads { Text(reads).foregroundStyle(.secondary) }
                                    if let index = item.index { Text(index).foregroundStyle(.secondary) }
                                    if let support = item.support { Text(support).foregroundStyle(.secondary) }
                                }
                            }.font(.system(size: 9)).accessibilityElement(children: .combine)
                        }
                    } else { Text("No composition to inspect").font(.system(size: 8)).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: width < 400 ? 94 : 68)
        }.accessibilityElement(children: .contain).accessibilityLabel("Account composition inspection")
            .background(AccountPlanningGeometryProbe(name: "inspection"))
            #if METER_TESTS
            .onAppear { AccountPlanningPlotProbe.setEvidence = { showEvidence = $0 } }
            .onDisappear { AccountPlanningPlotProbe.setEvidence = nil }
            #endif
    }
}

private enum AccountPlanningPalette {
    static func color(_ key: String, scheme: ColorScheme) -> Color {
        if key == "unknown" { return .secondary }
        if let provider = Provider(rawValue: key) { return ActivityPalette.series(provider.colorSlot, scheme) }
        // FNV-1a is deterministic across processes, category changes, and legend ordering.
        let hash = key.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return Color(hue: Double(hash % 360) / 360, saturation: scheme == .dark ? 0.55 : 0.7, brightness: scheme == .dark ? 0.9 : 0.68)
    }
}

/// Constant-size test instrumentation, absent from release builds.
private struct AccountPlanningGeometryProbe: View {
    let name: String
    var body: some View {
        #if METER_TESTS
        GeometryReader { geometry in
            let frame = geometry.frame(in: .global)
            Color.clear.onAppear { AccountPlanningPlotProbe.frames[name] = frame }
                .onChange(of: frame) { AccountPlanningPlotProbe.frames[name] = $0 }
        }
        #else
        EmptyView()
        #endif
    }
}

#if METER_TESTS
@MainActor
enum AccountPlanningPlotProbe {
    private(set) static var bodies = 0
    private(set) static var markPoints = 0
    static var frames: [String: CGRect] = [:]
    static var axes: [String: CGFloat] = [:]
    static var canvasSize: CGSize?
    static var nativeHover: ((Date?) -> Void)?
    static var nativeClick: ((Date) -> Void)?
    static var setEvidence: ((Bool) -> Void)?
    static func recordBody() { bodies += 1 }
    static func recordPaths(size: CGSize, points: Int) { canvasSize = size; markPoints += points }
    static func recordPlotFrame(_ frame: CGRect) { frames["plot-area"] = frame }
    static func installNativeHandlers(hover: @escaping (Date?) -> Void, click: @escaping (Date) -> Void) {
        nativeHover = hover; nativeClick = click
    }
    static func reset() { bodies = 0; markPoints = 0; frames = [:]; axes = [:]; canvasSize = nil; nativeHover = nil; nativeClick = nil }
}
enum AccountPlanningComputationProbe {
    private static let lock = NSLock()
    private static var builds = 0, paths = 0, labels = 0
    static var count: Int { lock.withLock { builds } }
    static func record() { lock.withLock { builds += 1 } }
    static var pathCount: Int { lock.withLock { paths } }
    static var labelCount: Int { lock.withLock { labels } }
    static func recordPaths() { lock.withLock { paths += 2 } }
    static func recordLabel() { lock.withLock { labels += 1 } }
}
#endif
