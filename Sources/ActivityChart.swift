import SwiftUI

enum TokenChartStyle: String, CaseIterable, Identifiable {
    case bars = "Bars", lines = "Lines", heatmap = "Heatmap"
    var id: String { rawValue }
}

func activityResolutions(range: Int) -> [Int] {
    range < 0 ? [5, 15] : range == 0 ? [1440] : [60, 1440]
}

func activityResolution(range: Int, requested: Int) -> Int {
    if activityResolutions(range: range).contains(requested) { return requested }
    return range < 0 ? 5 : range == 7 ? 60 : 1440
}

func activityResolutionLabel(_ minutes: Int) -> String {
    minutes == 1440 ? "Daily" : minutes == 60 ? "Hourly" : "\(minutes) min"
}

func activitySeriesLabel(_ key: String) -> String {
    ActivityRemainder(key: key)?.displayName ?? key
}

func activitySeriesIsRemainder(_ key: String) -> Bool {
    key == "Unattributed" || (key.hasPrefix("remainder/") && ActivityRemainder(key: key) != nil)
}

/// One calendar-day bar. Named series are ranked within the displayed period.
/// Random access preserves the original dense interface without storing absent days.
/// Iteration is intentionally available for bounded reference tests; production preparation
/// and drawing visit `observations` and interval endpoints instead.
struct ActivityRows: RandomAccessCollection {
    typealias Element = ActivityBarData.Day
    typealias Index = Int
    let axis: ActivityDailyAxis?
    let dense: [Element]?
    let observations: [Int: Element]
    let observationIndices: [Int]
    let known: ActivityKnownIndices
    let count: Int
    var startIndex: Int { 0 }
    var endIndex: Int { count }
    var indices: Range<Int> { 0..<count }
    func index(after i: Int) -> Int { i + 1 }
    func index(before i: Int) -> Int { i - 1 }
    func index(_ i: Int, offsetBy distance: Int) -> Int { i + distance }
    func distance(from start: Int, to end: Int) -> Int { end - start }
    init(_ rows: [Element]) {
        axis = nil
        dense = rows
        count = rows.count
        observations = [:]
        observationIndices = []
        var ranges: [Range<Int>] = [], first: Int?
        for (index, row) in rows.enumerated() {
            if row.known { if first == nil { first = index } }
            else if let lower = first { ranges.append(lower..<index); first = nil }
        }
        if let first { ranges.append(first..<rows.count) }
        known = ActivityKnownIndices(ranges)
    }
    init(axis: ActivityDailyAxis, observations: [Int: Element], known: ActivityKnownIndices) {
        self.axis = axis; dense = nil; self.observations = observations
        observationIndices = observations.keys.sorted()
        self.known = known; count = axis.count
    }
    subscript(index: Int) -> Element {
        precondition((0..<count).contains(index))
        if let dense { return dense[index] }
        if let row = observations[index] { return row }
        return Element(id: axis!.key(at: index), values: [:], known: known.contains(index))
    }
    func index(for key: DayKey) -> Int? {
        axis?.index(for: key) ?? dense?.firstIndex(where: { $0.id == key })
    }
    var reports: AnySequence<(index: Int, row: Element)> {
        if let dense { return AnySequence(dense.enumerated().lazy.map { (index: $0.offset, row: $0.element) }) }
        return AnySequence(observationIndices.lazy.map { (index: $0, row: observations[$0]!) })
    }
}

struct ActivityBarData {
    // A NUL cannot occur in a working-folder name; real projects named Other stay distinct.
    static let remainingKey = "\u{0}activity-remaining"
    struct Contributor: Identifiable {
        let name: String
        let tokens: Int64
        var id: String { name }
    }
    struct Day: Identifiable, Equatable {
        let id: DayKey
        let values: [String: Int64]
        let known: Bool
        var start: Date? = nil
        var total: Int64 { values.values.reduce(0, +) }
        var tokenReadout: String {
            values.isEmpty && !known ? "No report" : "\(tokenAmount(total))\(known ? "" : " observed") tokens"
        }
    }
    let rows: ActivityRows
    let originalRows: ActivityRows
    let unmapped: [DayKey: [String: Int64]]
    let totals: [String: Int64]
    let names: [String]
    let slots: [String: Int]
    let remaining: [Contributor]
    let peak: Int64
    let observedPeak: Int64
    let total: Int64
    let complete: Bool
    let hasReportedValues: Bool
    var summary: String {
        total == 0 && !complete && !hasReportedValues ? "No report" : "\(tokenAmount(total)) \(complete ? "tokens" : "observed tokens")"
    }

    init(breakdown: [DayKey: [String: Int64]], now: Date, days: Int, knownDays: Set<DayKey> = [],
         namedSeriesLimit: Int? = 6, dailyKnown: ActivityKnownIndices? = nil,
         calendar: Calendar = ActivityDayContext.current.calendar) {
        let axis = ActivityDailyAxis(now: now, days: days, calendar: calendar)
        let known = (dailyKnown ?? ActivityKnownIndices(knownDays.compactMap { key in
            axis.index(for: key).map { $0..<($0 + 1) }
        })).clamped(to: axis.count)
        var observations: [Int: Day] = [:]
        var unmapped: [DayKey: [String: Int64]] = [:]
        for (key, values) in breakdown {
            if let index = axis.index(for: key) {
                observations[index] = Day(id: key, values: values, known: known.contains(index))
            } else if axis.count > 0, !axis.hasUnambiguousKeys || (key >= axis.key(at: 0) && key <= axis.key(at: axis.count - 1)) {
                unmapped[key] = values
            }
        }
        // Unplaced reports can belong to any day. Scan coverage alone cannot
        // certify idle values until those reports have a unique dated assignment.
        let placedKnown = unmapped.isEmpty ? known : ActivityKnownIndices()
        if !unmapped.isEmpty { observations = observations.mapValues { Day(id: $0.id, values: $0.values, known: false) } }
        self.init(rows: ActivityRows(axis: axis, observations: observations, known: placedKnown),
                  colorHistory: breakdown, now: now, namedSeriesLimit: namedSeriesLimit, unmapped: unmapped)
    }

    init(rows observed: [Day], colorHistory: [DayKey: [String: Int64]], now: Date,
         namedSeriesLimit: Int? = 6) {
        self.init(rows: ActivityRows(observed), colorHistory: colorHistory, now: now, namedSeriesLimit: namedSeriesLimit)
    }

    private init(rows observed: ActivityRows, colorHistory: [DayKey: [String: Int64]], now: Date,
                 namedSeriesLimit: Int?, unmapped: [DayKey: [String: Int64]] = [:]) {
        originalRows = observed
        self.unmapped = unmapped
        let observedValues = observed.dense ?? Array(observed.observations.values)
        hasReportedValues = observedValues.contains { $0.values.values.contains { $0 >= 0 } }
            || unmapped.values.contains { $0.values.contains { $0 >= 0 } }
        var reference: [String: Int64] = [:]
        let reported = observedValues + unmapped.map { Day(id: $0.key, values: $0.value, known: false) }
        for row in reported {
            for (name, tokens) in row.values where tokens > 0 && !activitySeriesIsRemainder(name) {
                reference[name, default: 0] += tokens
            }
        }
        let ordered = reference.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        let ranked = ordered.prefix(namedSeriesLimit.map { max(0, $0) } ?? ordered.count).map(\.key)
        let rankedNames = Set(ranked)
        remaining = ordered.dropFirst(ranked.count).map { Contributor(name: $0.key, tokens: $0.value) }
        slots = Self.colorSlots(breakdown: colorHistory, now: now, ranked: ranked)
        func folded(_ row: Day) -> Day {
            var values: [String: Int64] = [:]
            for (name, tokens) in row.values where tokens > 0 {
                let label = activitySeriesIsRemainder(name) || rankedNames.contains(name) ? name : Self.remainingKey
                values[label, default: 0] += tokens
            }
            return Day(id: row.id, values: values, known: row.known, start: row.start)
        }
        if let dense = observed.dense {
            rows = ActivityRows(dense.map(folded))
        } else {
            rows = ActivityRows(axis: observed.axis!, observations: observed.observations.mapValues(folded), known: observed.known)
        }
        let plotted = rows.dense ?? Array(rows.observations.values)
        var unmappedSums: [String: Int64] = [:]
        for values in unmapped.values {
            for (name, tokens) in values where tokens > 0 {
                let label = activitySeriesIsRemainder(name) || rankedNames.contains(name) ? name : Self.remainingKey
                unmappedSums[label, default: 0] += tokens
            }
        }
        let present = Set(plotted.flatMap { $0.values.keys }).union(unmappedSums.keys)
        names = (ranked + [Self.remainingKey] + present.filter(activitySeriesIsRemainder).sorted()).filter(present.contains)
        var sums: [String: Int64] = [:]
        for row in plotted { for (name, tokens) in row.values { sums[name, default: 0] += tokens } }
        for (name, tokens) in unmappedSums { sums[name, default: 0] += tokens }
        totals = sums
        observedPeak = plotted.map(\.total).max() ?? 0
        peak = max(1, observedPeak)
        total = sums.values.reduce(0, +)
        complete = !rows.isEmpty && rows.known.count == rows.count && unmapped.isEmpty
    }

    /// Color identity uses recent history independently of which names the selected period ranks.
    private static func colorSlots(breakdown: [DayKey: [String: Int64]], now: Date,
                                   ranked: [String]) -> [String: Int] {
        let start = dayKey(daysAgo(89, from: now)), end = dayKey(now)
        var totals: [String: Int64] = [:]
        for (day, values) in breakdown where day >= start && day <= end {
            for (name, tokens) in values where tokens > 0 && !activitySeriesIsRemainder(name) {
                totals[name, default: 0] += tokens
            }
        }
        let stable = totals.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(6)
        var result = Dictionary(uniqueKeysWithValues: stable.enumerated().map { ($1.key, $0) })
        for name in ranked where result[name] == nil {
            // Deterministic identity for names outside the recent six, independent of this range's peers.
            let hash = name.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
            result[name] = Int(hash % UInt64(ActivityPalette.lightSeries.count))
        }
        return result
    }
}

/// Adjacent observations form curves even when source coverage is partial. An absent,
/// unverified bucket breaks the run; only a verified empty bucket supplies a zero.
struct ActivityLineRun {
    struct Point { let index: Int; let value: Int64 }
    let points: [Point]
    let partial: Bool
}

func activityLineRuns(_ rows: [ActivityBarData.Day], name: String?, namedCoverage: [Bool]? = nil) -> [ActivityLineRun] {
    var result: [ActivityLineRun] = []
    var points: [ActivityLineRun.Point] = []
    var partial = false
    var previousKnown = false
    func finish() {
        if !points.isEmpty { result.append(ActivityLineRun(points: points, partial: partial)) }
        points = []
    }
    for (index, row) in rows.enumerated() {
        let value = name.map { row.values[$0] } ?? (row.total > 0 ? row.total : nil)
        let zeroKnown = name == nil ? row.known
            : namedCoverage?[index] ?? (row.known && !row.values.keys.contains(where: activitySeriesIsRemainder))
        guard let amount = value ?? (zeroKnown ? 0 : nil) else { finish(); continue }
        let point = ActivityLineRun.Point(index: index, value: amount)
        let pointKnown = zeroKnown
        let edgePartial = !pointKnown || !previousKnown
        if points.count > 1 && partial != edgePartial {
            let last = points.last!
            finish()
            points = [last]
        }
        if !points.isEmpty { partial = edgePartial }
        points.append(point)
        previousKnown = pointKnown
    }
    finish()
    return result
}

/// Visits every report and each coverage boundary. Between them, only an exactly
/// constant verified zero run is compressed; unknown absence still breaks a curve.
func activitySparseLineRuns(_ rows: ActivityRows, name: String?) -> [ActivityLineRun] {
    var candidates = Set(rows.observations.keys)
    for range in rows.known.ranges { candidates.insert(range.lowerBound); candidates.insert(range.upperBound - 1) }
    for index in rows.observations.keys {
        for neighbor in [index - 1, index + 1] where rows.known.contains(neighbor) { candidates.insert(neighbor) }
    }
    var result: [ActivityLineRun] = [], points: [ActivityLineRun.Point] = []
    var partial = false, previousKnown = false
    var previousIndex: Int?
    func finish() {
        if !points.isEmpty { result.append(ActivityLineRun(points: points, partial: partial)) }
        points = []
    }
    for index in candidates.sorted() {
        if let previousIndex, index > previousIndex + 1,
           !rows.known.contains((previousIndex + 1)..<index) { finish() }
        let row = rows[index]
        let value = name.map { row.values[$0] } ?? (row.total > 0 ? row.total : nil)
        let zeroKnown = row.known && (name == nil || !row.values.keys.contains(where: activitySeriesIsRemainder))
        guard let amount = value ?? (zeroKnown ? 0 : nil) else {
            finish(); previousIndex = index; continue
        }
        let point = ActivityLineRun.Point(index: index, value: amount)
        let edgePartial = !zeroKnown || !previousKnown
        if points.count > 1 && partial != edgePartial {
            let last = points.last!
            finish(); points = [last]
        }
        if !points.isEmpty { partial = edgePartial }
        points.append(point)
        previousKnown = zeroKnown; previousIndex = index
    }
    finish()
    return result
}

/// The data owner has no pointer state: hovering never reranks or rebuilds the timeline.
@MainActor struct ActivityDailyChart: View {
    #if METER_TESTS
    static var initialSelectionForTests: DayKey?
    static var initialHoverForTests: Int?
    static var inspectorRowAppearedForTests: ((String) -> Void)?
    static func plotForTests(_ data: ActivityBarData) -> some View {
        ActivityPlot(plot: ActivityPlotModel(data), style: .bars, scheme: .light)
    }
    #endif
    @StateObject private var preparation = ActivityPlotCache()
    let breakdown: [DayKey: [String: Int64]]
    let now: Date
    let days: Int
    var knownDays: Set<DayKey> = []
    var compact = false
    var narrow = false
    var split: ActivitySplit = .models
    var timelineRows: [ActivityBarData.Day]? = nil
    var bucketMinutes = 1440
    var showsRemaining = false
    var dailyKnown: ActivityKnownIndices? = nil

    var body: some View {
        let limit: Int? = split == .category || split == .workType ? nil : 6
        let plot = preparation.model(breakdown: breakdown, now: now, days: days, knownDays: knownDays,
                                     timelineRows: timelineRows, namedSeriesLimit: limit, dailyKnown: dailyKnown)
        ActivityChartContent(plot: plot, compact: compact, narrow: narrow,
                             split: split, bucketMinutes: bucketMinutes, showsRemaining: showsRemaining)
    }
}

/// One bounded row preparation before plot construction. Coverage is assessed on every clock tick:
/// future-dated evidence can become usable (or unusable after clock reversal) without a source write.
/// Only the first and last bucket have moving completeness bounds. Interior coverage, source data,
/// source filtering, calendar and bucket geometry must match before reusing the retained COW array.
@MainActor final class ActivityTimelineCache: ObservableObject {
    private struct Input: Equatable {
        let store: ObjectIdentifier
        let revision: Int
        let enabled: Set<Provider>
        let minutes: Int
        let split: ActivitySplit
        let fineDetail: Bool
        let sourceFirst: TimeInterval
        let calendar: Calendar
        let start: Date
        let count: Int
        let interiorCoverage: [ActivityCoverageInterval]
    }
    private var input: Input?
    private var prepared: [ActivityBarData.Day] = []
    private weak var source: ActivityStore?
    #if METER_TESTS
    private(set) var constructionCount = 0
    private(set) var formattedIDCount = 0
    #endif

    func rows(activity: ActivityStore, enabled: Set<Provider>, since: Date, now: Date,
              minutes: Int, split: ActivitySplit, fineDetail: Bool,
              calendar: Calendar = ActivityDayContext.current.calendar) -> [ActivityBarData.Day] {
        precondition(minutes > 0 && minutes < 1440)
        let seconds = Double(minutes * 60)
        let start = burnBucketStart(since, minutes: minutes, calendar: calendar)
        let count = max(0, Int(ceil(now.timeIntervalSince(start) / seconds)))
        let last = start.addingTimeInterval(Double(max(0, count - 1)) * seconds)
        let coverage = activity.coverage(enabled: enabled, since: start, through: now,
                                         bucketMinutes: fineDetail ? 5 : minutes, now: now)
        // timedBreakdown excludes the first partially included five-minute source bucket in a
        // trailing range, even when the displayed bucket is larger. That cutoff can move mid-row.
        let sourceFirst = fineDetail ? ceil(since.timeIntervalSince1970 / 300) * 300
            : start.timeIntervalSince1970
        let interior = count > 1 ? ActivityCoverageInterval.intersection(coverage.intervals,
            [.init(since: start, through: last)]) : []
        let next = Input(store: ObjectIdentifier(activity), revision: activity.preparationRevision,
                         enabled: enabled, minutes: minutes, split: split, fineDetail: fineDetail,
                         sourceFirst: sourceFirst, calendar: calendar, start: start, count: count,
                         interiorCoverage: interior)
        if source === activity, input == next {
            updateBoundary(0, since: since, now: now, seconds: seconds, coverage: coverage)
            if count > 1 { updateBoundary(count - 1, since: since, now: now, seconds: seconds, coverage: coverage) }
            return prepared
        }
        let detail = activity.timedBreakdown(enabled: enabled, since: since, bucketMinutes: minutes,
                                              split: split, fineDetail: fineDetail)
        var result: [ActivityBarData.Day] = []
        result.reserveCapacity(count)
        var cursor = start
        while cursor < now {
            let end = min(now, cursor.addingTimeInterval(seconds))
            result.append(.init(id: fineKey(cursor), values: detail[cursor] ?? [:],
                                known: cursor >= since && coverage.contains(since: cursor, through: end), start: cursor))
            cursor = cursor.addingTimeInterval(seconds)
        }
        #if METER_TESTS
        constructionCount += 1
        formattedIDCount += result.count
        #endif
        input = next
        source = activity
        prepared = result
        return prepared
    }

    private func updateBoundary(_ index: Int, since: Date, now: Date, seconds: Double,
                                coverage: ActivityCoverageAssessment) {
        guard prepared.indices.contains(index), let start = prepared[index].start else { return }
        let known = start >= since && coverage.contains(since: start, through: min(now, start.addingTimeInterval(seconds)))
        // Avoid even a COW mutation on unchanged ticks: retained plot inputs share this array.
        guard prepared[index].known != known else { return }
        let row = prepared[index]
        prepared[index] = .init(id: row.id, values: row.values, known: known, start: row.start)
    }
}

/// One retained preparation per chart. Plain cache mutation never publishes during view evaluation.
@MainActor final class ActivityPlotCache: ObservableObject {
    private struct Input: Equatable {
        let breakdown: [DayKey: [String: Int64]]
        let day: DayKey
        let calendar: Calendar
        let days: Int
        let knownDays: Set<DayKey>
        let rows: [ActivityBarData.Day]?
        let limit: Int?
        let dailyKnown: ActivityKnownIndices?
    }
    private var input: Input?
    private var prepared: ActivityPlotModel?

    func model(breakdown: [DayKey: [String: Int64]], now: Date, days: Int, knownDays: Set<DayKey>,
               timelineRows: [ActivityBarData.Day]?, namedSeriesLimit: Int?, dailyKnown: ActivityKnownIndices? = nil) -> ActivityPlotModel {
        let next = Input(breakdown: breakdown, day: dayKey(now), calendar: ActivityDayContext.current.calendar, days: days,
                         knownDays: knownDays, rows: timelineRows, limit: namedSeriesLimit, dailyKnown: dailyKnown)
        if input == next, let prepared { return prepared }
        let data = timelineRows.map { ActivityBarData(rows: $0, colorHistory: breakdown, now: now, namedSeriesLimit: namedSeriesLimit) }
            ?? ActivityBarData(breakdown: breakdown, now: now, days: days, knownDays: knownDays, namedSeriesLimit: namedSeriesLimit, dailyKnown: dailyKnown)
        let result = ActivityPlotModel(data)
        input = next; prepared = result
        return result
    }
}

/// Immutable preparation shared by all three views. Only selection changes during inspection.
final class ActivityPlotModel {
    let data: ActivityBarData
    let runs: [String: [ActivityLineRun]]
    let totalRuns: [ActivityLineRun]
    let verifiedCount: Int
    let indices: [DayKey: Int]
    init(_ data: ActivityBarData) {
        self.data = data
        if let dense = data.rows.dense {
            indices = Dictionary(uniqueKeysWithValues: dense.enumerated().map { ($0.element.id, $0.offset) })
            let namedCoverage = dense.map { $0.known && !$0.values.keys.contains(where: activitySeriesIsRemainder) }
            runs = Dictionary(uniqueKeysWithValues: data.names.map { ($0, activityLineRuns(dense, name: $0, namedCoverage: namedCoverage)) })
            totalRuns = activityLineRuns(dense, name: nil)
        } else {
            indices = Dictionary(uniqueKeysWithValues: data.originalRows.observations.map { ($0.value.id, $0.key) })
            runs = Dictionary(uniqueKeysWithValues: data.names.map { ($0, activitySparseLineRuns(data.rows, name: $0)) })
            totalRuns = activitySparseLineRuns(data.rows, name: nil)
        }
        verifiedCount = data.rows.known.count
    }
    func index(for key: DayKey) -> Int? { indices[key] ?? data.originalRows.axis?.index(for: key) }
    func inspection(at index: Int) -> ActivityBarData.Day? {
        data.originalRows.indices.contains(index) ? data.originalRows[index] : nil
    }
    func movedIndex(from index: Int?, offset: Int) -> Int? {
        guard data.rows.count > 0 else { return nil }
        return min(data.rows.count - 1, max(0, (index ?? data.rows.count - 1) + offset))
    }
    func index(at point: CGPoint, size: CGSize, heatmap: Bool) -> Int? {
        guard !data.rows.isEmpty, size.width > 0, size.height > 0,
              point.x >= 0, point.y >= 0, point.x < size.width, point.y < size.height else { return nil }
        if !heatmap { return min(data.rows.count - 1, Int(point.x / size.width * Double(data.rows.count))) }
        let grid = activityHeatmapGrid(count: data.rows.count)
        let index = Int(point.y / size.height * Double(grid.rows)) * grid.columns
            + Int(point.x / size.width * Double(grid.columns))
        return index < data.rows.count ? index : nil
    }
}

func activityHeatmapGrid(count: Int) -> (columns: Int, rows: Int) {
    let columns = min(72, max(12, Int(sqrt(Double(max(1, count)) * 4))))
    return (columns, max(1, (count + columns - 1) / columns))
}

/// One native drawing surface replaces thousands of views and hover targets.
private struct ActivityPlot: View, Equatable {
    let plot: ActivityPlotModel
    let style: TokenChartStyle
    let scheme: ColorScheme
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.plot === rhs.plot && lhs.style == rhs.style && lhs.scheme == rhs.scheme
    }
    private func tint(_ name: String) -> Color {
        activitySeriesIsRemainder(name) ? Color.secondary.opacity(0.5) : ActivityPalette.series(plot.data.slots[name], scheme)
    }
    var body: some View {
        Canvas { context, size in
            let data = plot.data
            guard !data.rows.isEmpty else { return }
            if style == .heatmap { drawHeatmap(&context, size: size); return }
            let colors = Dictionary(uniqueKeysWithValues: data.names.map { ($0, tint($0)) })
            let stride = size.width / CGFloat(data.rows.count)
            let visibleDailyMark = data.rows.axis != nil && stride < 0.6
            let barWidth = visibleDailyMark ? 1 : min(stride, max(0.6, stride * 0.85))
            for fraction in [0.0, 0.5, 1.0] {
                let y = size.height * fraction
                var path = Path(); path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(path, with: .color(.secondary.opacity(0.14)), lineWidth: 0.5)
            }
            if style == .lines {
                drawRuns(plot.totalRuns, context: &context, size: size, color: .primary.opacity(0.75), width: 1.5)
                for name in data.names { drawRuns(plot.runs[name] ?? [], context: &context, size: size, color: tint(name), width: 2) }
            } else {
                if stride >= 2 || data.rows.dense != nil {
                    // This branch is bounded by the viewport width, never by history age.
                    for range in data.rows.known.ranges {
                        for index in range where data.rows[index].total == 0 {
                            context.fill(Path(CGRect(x: CGFloat(index) * stride, y: size.height - 2,
                                                     width: barWidth, height: 2)), with: .color(.secondary.opacity(0.25)))
                        }
                    }
                } else {
                    // The compact baseline explicitly denotes verified coverage, including
                    // reported positive buckets. Reports retain their exact logical position.
                    for range in data.rows.known.ranges {
                        let rect = CGRect(x: CGFloat(range.lowerBound) * stride, y: size.height - 2,
                                          width: CGFloat(range.count) * stride, height: 2)
                        context.fill(Path(rect), with: .color(.secondary.opacity(0.25)))
                    }
                }
                for (index, row) in data.rows.reports {
                    var y = size.height
                    let x = CGFloat(index) * stride + (visibleDailyMark ? (stride - barWidth) / 2 : 0)
                    for name in data.names {
                        guard let value = row.values[name], value > 0 else { continue }
                        let height = size.height * CGFloat(value) / CGFloat(data.peak)
                        y -= height
                        context.fill(Path(CGRect(x: x, y: y, width: barWidth, height: height)), with: .color(colors[name] ?? .secondary))
                    }

                }
            }
        }.accessibilityHidden(true)
    }
    private func drawRuns(_ runs: [ActivityLineRun], context: inout GraphicsContext, size: CGSize, color: Color, width: CGFloat) {
        let data = plot.data
        for run in runs {
            var path = Path(); var previous: CGPoint?
            for point in run.points {
                let next = CGPoint(x: (CGFloat(point.index) + 0.5) / CGFloat(data.rows.count) * size.width,
                                   y: size.height * (1 - CGFloat(point.value) / CGFloat(data.peak)))
                if let before = previous {
                    if size.width / CGFloat(data.rows.count) < 2 {
                        path.addLine(to: next)
                    } else {
                        let middle = (before.x + next.x) / 2
                        path.addCurve(to: next, control1: CGPoint(x: middle, y: before.y), control2: CGPoint(x: middle, y: next.y))
                    }
                } else { path.move(to: next) }
                if run.points.count == 1 {
                    context.fill(Path(ellipseIn: CGRect(x: next.x - 2, y: next.y - 2, width: 4, height: 4)), with: .color(color))
                }
                previous = next
            }
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: run.partial ? [4, 3] : []))
        }
    }
    private func drawHeatmap(_ context: inout GraphicsContext, size: CGSize) {
        let grid = activityHeatmapGrid(count: plot.data.rows.count)
        let cell = CGSize(width: size.width / CGFloat(grid.columns), height: size.height / CGFloat(grid.rows))
        for index in 0..<plot.data.rows.count {
            let row = plot.data.rows[index]
            let rect = CGRect(x: CGFloat(index % grid.columns) * cell.width, y: CGFloat(index / grid.columns) * cell.height,
                              width: max(1, cell.width - 2), height: max(1, cell.height - 2))
            let path = Path(roundedRect: rect, cornerRadius: min(2, cell.height / 4))
            if row.total > 0 || row.known {
                let level = row.total > 0 ? max(1, Int(ceil(Double(row.total) / Double(plot.data.peak) * 4))) : 0
                context.fill(path, with: .color(ActivityPalette.level(level, scheme)))
            }
            if !row.known { context.stroke(path, with: .color(.secondary.opacity(0.45)), style: StrokeStyle(lineWidth: 0.7, dash: [2, 2])) }
        }
    }
}

/// Daily pins use the logical date, since a DayKey may omit an era or repeated
/// month identity. Intraday pins retain their exact timestamp bucket key.
enum ActivityChartPin: Equatable {
    case key(DayKey)
    case day(Date)
    func index(in plot: ActivityPlotModel) -> Int? {
        switch self {
        case .key(let key): return plot.index(for: key)
        case .day(let date): return plot.data.originalRows.axis?.index(for: date)
        }
    }
    static func at(_ index: Int, in plot: ActivityPlotModel) -> Self {
        if let axis = plot.data.originalRows.axis { return .day(axis.date(at: index)) }
        return .key(plot.data.originalRows[index].id)
    }
}

private struct ActivityChartContent: View {
    let plot: ActivityPlotModel
    let compact: Bool
    let narrow: Bool
    let split: ActivitySplit
    let bucketMinutes: Int
    @State var showsRemaining: Bool
    #if METER_TESTS
    @State private var hovered = ActivityDailyChart.initialHoverForTests
    #else
    @State private var hovered: Int?
    #endif
    #if METER_TESTS
    @State private var pinned = ActivityDailyChart.initialSelectionForTests.map(ActivityChartPin.key)
    #else
    @State private var pinned: ActivityChartPin?
    #endif
    @State private var navigationDate = Date(timeIntervalSince1970: 0)
    @Environment(\.colorScheme) private var scheme
    @AppStorage("activityChartStyle") private var chartStyle: TokenChartStyle = .bars
    private var data: ActivityBarData { plot.data }
    private var selected: Int? { pinned.flatMap { $0.index(in: plot) } ?? hovered }
    private var focus: ActivityBarData.Day? { selected.flatMap { data.originalRows.indices.contains($0) ? data.originalRows[$0] : nil } }
    private var virtualHeatmap: Bool { chartStyle == .heatmap && activityHeatmapGrid(count: data.rows.count).rows > (compact ? 3 : 11) }
    private var bucketLabel: String { bucketMinutes >= 1440 ? "day" : bucketMinutes == 60 ? "hour" : "\(bucketMinutes) min" }
    private func timeLabel(_ row: ActivityBarData.Day) -> String {
        row.start.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? shortDay(row.id)
    }
    private func readout(_ row: ActivityBarData.Day) -> String {
        let date = selected.map(axisLabel) ?? timeLabel(row)
        return "\(date) · \(row.tokenReadout)"
    }
    private func axisLabel(_ index: Int) -> String {
        if let axis = data.rows.axis, axis.count > 366 {
            return axis.date(at: index).formatted(date: .abbreviated, time: .omitted)
        }
        return timeLabel(data.rows[index])
    }
    private func select(_ index: Int) {
        guard data.rows.indices.contains(index) else { return }
        pinned = ActivityChartPin.at(index, in: plot)
        if let axis = data.rows.axis { navigationDate = axis.date(at: index) }
    }
    private func move(_ offset: Int) {
        guard !data.rows.isEmpty else { return }
        if let index = plot.movedIndex(from: selected, offset: offset) { select(index) }
    }
    private func tint(_ name: String) -> Color {
        activitySeriesIsRemainder(name) ? Color.secondary.opacity(0.5) : ActivityPalette.series(data.slots[name], scheme)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 8) {
            if !compact {
                HStack {
                    Picker("Activity chart style", selection: $chartStyle) {
                        ForEach(TokenChartStyle.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    if !narrow { Spacer(); Text("\(data.rows.count) \(bucketLabel) buckets").font(.system(size: 11)).foregroundStyle(.secondary) }
                }
            }
            Text(focus.map(readout) ?? data.summary).font(.system(size: compact ? 11 : 12, weight: .medium)).monospacedDigit()
                // Keep the plot stationary as intraday dates and amounts wrap in a narrow panel.
                .lineLimit((narrow && (bucketMinutes < 1440 || data.rows.count > 366) ? 2 : 1)...)
            if !compact {
                Text(data.complete || data.hasReportedValues || data.observedPeak > 0
                     ? "\(data.unmapped.isEmpty ? (data.complete ? "" : "Observed ") : "Mapped ")peak \(tokenAmount(data.observedPeak))/\(bucketLabel)"
                     : "Peak unavailable")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Group {
                if virtualHeatmap {
                    ActivityVirtualHeatmap(plot: plot, scheme: scheme, selected: selected, pinned: pinned != nil,
                        hover: { hovered = $0 }, tap: { index in
                            if pinned == nil, let index { select(index) }
                            else { hovered = index; pinned = nil }
                        }, move: { move($0) })
                        .frame(height: compact ? 60 : 160)
                } else {
                    GeometryReader { geometry in
                        ZStack {
                            ActivityPlot(plot: plot, style: chartStyle, scheme: scheme).equatable()
                            if let index = selected, data.rows.indices.contains(index) {
                                selectionMark(index, size: geometry.size)
                            }
                            Rectangle().fill(Color.clear).contentShape(Rectangle())
                                .onContinuousHover { phase in
                                    guard pinned.flatMap({ $0.index(in: plot) }) == nil else { return }
                                    switch phase {
                                    case .active(let location): hovered = plot.index(at: location, size: geometry.size, heatmap: chartStyle == .heatmap)
                                    case .ended: hovered = nil
                                    }
                                }
                                .onTapGesture {
                                    if pinned == nil, let hovered, data.rows.indices.contains(hovered) { select(hovered) }
                                    else { pinned = nil }
                                }
                        }
                    }.frame(height: compact ? 60 : chartStyle == .heatmap ? 160 : 140)
                }
            }
                .focusable().onMoveCommand { direction in
                    if direction == .left { move(-1) }; if direction == .right { move(1) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Token activity in \(bucketLabel) buckets")
                .accessibilityValue(focus.map(readout) ?? "Use left and right arrows to inspect time buckets")
            HStack {
                Text(data.rows.isEmpty ? "" : axisLabel(0))
                Spacer(minLength: 4)
                Text(data.rows.isEmpty ? "" : axisLabel(data.rows.count - 1))
            }.font(.system(size: 10)).foregroundStyle(.secondary)
            if !compact {
                HStack(spacing: 8) {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }.help("Previous bucket").accessibilityLabel("Previous bucket")
                    Button { move(1) } label: { Image(systemName: "chevron.right") }.help("Next bucket").accessibilityLabel("Next bucket")
                    if data.rows.axis != nil {
                        Button { select(0) } label: { Image(systemName: "backward.end") }
                            .help("First day").accessibilityLabel("First day")
                        Button { select(data.rows.count - 1) } label: { Image(systemName: "forward.end") }
                            .help("Last day").accessibilityLabel("Last day")
                    }
                    Button("Unpin") { pinned = nil; hovered = nil }
                        .opacity(pinned == nil ? 0 : 1).disabled(pinned == nil)
                        .accessibilityHidden(pinned == nil)
                    Text("\(plot.verifiedCount)/\(data.rows.count) buckets verified").font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }.buttonStyle(.borderless)
                if let axis = data.originalRows.axis, data.rows.count > 90 {
                    HStack {
                        DatePicker("Inspect day", selection: $navigationDate,
                                   in: axis.start...axis.date(at: axis.count - 1), displayedComponents: .date)
                            .datePickerStyle(.field).controlSize(.small)
                            .environment(\.calendar, axis.calendar)
                        Button("Go") { if let index = axis.index(for: navigationDate) { select(index) } }
                    }.font(.system(size: 10))
                }
            }
            if !data.unmapped.isEmpty {
                Text("\(data.unmapped.count) reports cannot be placed on this calendar axis · \(tokenAmount(data.unmapped.values.flatMap { $0.values }.filter { $0 > 0 }.reduce(0, +))) observed tokens")
                    .font(.system(size: 10)).foregroundStyle(.orange)
                DisclosureGroup("Inspect unplaced reports") {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(data.unmapped.keys.sorted(), id: \.self) { key in
                                Text(key).font(.system(size: 11, weight: .medium))
                                ForEach((data.unmapped[key] ?? [:]).filter { $0.value >= 0 }.sorted { $0.key < $1.key }, id: \.key) { name, tokens in
                                    inspectorContributor(name, tokens: tokens)
                                }
                            }
                        }
                    }.frame(height: 120)
                }.font(.system(size: 10))
            }
            if !compact { inspector }
            legend
            if !data.remaining.isEmpty { remainingDetails }
        }.onAppear { if let axis = data.rows.axis, axis.count > 0 { navigationDate = axis.date(at: selected ?? axis.count - 1) } }
         .onChange(of: data.rows.first?.id) { _ in clearMissingPin() }
         .onChange(of: bucketMinutes) { _ in clearMissingPin() }
         .onChange(of: data.rows.count) { _ in clearMissingPin() }
    }
    private func clearMissingPin() {
        if let pinned, pinned.index(in: plot) == nil { self.pinned = nil; hovered = nil }
    }
    @ViewBuilder private func selectionMark(_ index: Int, size: CGSize) -> some View {
        if chartStyle == .heatmap {
            let grid = activityHeatmapGrid(count: data.rows.count)
            RoundedRectangle(cornerRadius: 2).stroke(Color.primary, lineWidth: 1.5)
                .frame(width: size.width / CGFloat(grid.columns), height: size.height / CGFloat(grid.rows))
                .position(x: (CGFloat(index % grid.columns) + 0.5) * size.width / CGFloat(grid.columns),
                          y: (CGFloat(index / grid.columns) + 0.5) * size.height / CGFloat(grid.rows))
        } else {
            Path { path in
                let x = (CGFloat(index) + 0.5) / CGFloat(data.rows.count) * size.width
                path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height))
            }.stroke(Color.primary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }
    private var inspectionPrompt: String {
        chartStyle == .heatmap
            ? "Earlier → later, row by row · cell color shows total tokens · outlined cells lack complete coverage"
            : "Hover to inspect · click to pin · arrows step through buckets · baseline band marks verified coverage; missing reports stay gaps"
    }
    /// Reserve the existing inspector layout before the first hover. A changing
    /// viewport height can otherwise move the chart under a stationary pointer.
    private var inspector: some View {
        let row = focus
        return VStack(alignment: .leading, spacing: 6) {
            Text(row?.known == true ? "Verified interval · recorded contributors below" : "Partial interval · recorded values only; missing values are unknown")
                .font(.system(size: 10)).foregroundStyle(row?.known == true ? Color.secondary : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: narrow ? 28 : 0, alignment: .topLeading)
                .opacity(row == nil ? 0 : 1).accessibilityHidden(row == nil)
            ScrollView {
                if let row {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(row.values.filter { $0.value >= 0 }.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }, id: \.key) { name, tokens in
                            inspectorContributor(name, tokens: tokens)
                        }
                        if row.values.isEmpty { Text(row.known ? "Verified idle interval" : "No timestamped report available").font(.system(size: 11)).foregroundStyle(.secondary) }
                    }
                }
            }.frame(height: 120).allowsHitTesting(row != nil).accessibilityHidden(row == nil)
        }.padding(8)
            .background(Color.primary.opacity(row == nil ? 0 : 0.04), in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topLeading) {
                if row == nil {
                    Text(inspectionPrompt).font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(8)
                        .allowsHitTesting(false)
                }
            }
    }
    private func inspectorContributor(_ name: String, tokens: Int64) -> some View {
        let content = HStack(alignment: .top) {
            Text(activitySeriesLabel(name)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text("\(tokens.formatted())").monospacedDigit()
        }.font(.system(size: 11)).help(ActivityRemainder(key: name)?.explanation ?? "Tokens in this bucket")
        #if METER_TESTS
        return content.id(name).onAppear { ActivityDailyChart.inspectorRowAppearedForTests?(name) }
        #else
        return content
        #endif
    }
    private var legend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(data.names.filter { $0 != ActivityBarData.remainingKey }, id: \.self) { name in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(chartStyle == .heatmap ? Color.secondary : tint(name)).frame(width: 8, height: 8)
                    Text(activitySeriesLabel(name)).lineLimit(1).help(activitySeriesLabel(name))
                    Spacer(minLength: 2)
                    Text(tokenAmount(data.totals[name] ?? 0)).monospacedDigit()
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }
    private var remainingDetails: some View {
        DisclosureGroup(isExpanded: $showsRemaining) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(data.remaining) { item in
                        HStack(alignment: .top) {
                            Text(item.name).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Text(tokenAmount(item.tokens)).monospacedDigit().help("\(item.tokens) tokens")
                        }.font(.system(size: 11))
                    }
                }
            }.frame(maxHeight: 180)
        } label: {
            Text("Remaining \(data.remaining.count) \(split == .models ? "models" : "contributors") · \(tokenAmount(data.totals[ActivityBarData.remainingKey] ?? 0))")
        }.font(.system(size: 11)).foregroundStyle(.secondary)
    }
}
