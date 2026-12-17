import CoreGraphics
import Foundation

/// Synthetic parity and bounded-work tests, with controlled calendars only.
@main enum ActivitySparseAxisTests {
    static func calendar(_ zone: String, identifier: Calendar.Identifier = .gregorian) -> Calendar {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    // Expanding constant zero endpoints is deliberately confined to small reference fixtures.
    static func geometry(_ runs: [ActivityLineRun]) -> [String: String] {
        var result: [String: String] = [:]
        for run in runs {
            if run.points.count == 1, let point = run.points.first { result["p\(point.index)"] = "\(point.value)" }
            for pair in zip(run.points, run.points.dropFirst()) {
                if pair.1.index > pair.0.index + 1 {
                    precondition(pair.0.value == 0 && pair.1.value == 0, "Only constant zeros may be compressed")
                }
                for index in pair.0.index..<pair.1.index {
                    let from = index == pair.0.index ? pair.0.value : 0
                    let to = index + 1 == pair.1.index ? pair.1.value : 0
                    result["e\(index)"] = "\(from):\(to):\(run.partial)"
                }
            }
        }
        return result
    }
    @MainActor static func parity(days: Int, calendar: Calendar) {
        let axis = ActivityDailyAxis(now: now, days: days, calendar: calendar)
        let intervals = ActivityKnownIndices([0..<min(days, 5), min(days, 8)..<min(days, 25), max(0, days - 5)..<days])
        var values: [DayKey: [String: Int64]] = [:]
        for index in [0, min(days - 1, 4), min(days - 1, 8), days / 2, days - 2, days - 1] {
            values[axis.key(at: index)] = [
                "A": Int64(index + 10), "B": 9, "Tail": 2, "Other": 3, "Unattributed": index % 2 == 0 ? 7 : 0,
                "Zero": 0,
            ]
        }
        if days == 1500 {
            for index in stride(from: 0, to: days, by: 7) {
                values[axis.key(at: index)] = ["A": Int64(index + 1), "B": 3, "Tail": 1, "Zero": 0]
            }
        }
        values[axis.key(at: min(days - 1, 10))] = ["Zero": 0]
        for limit in [nil, 2, 6] as [Int?] {
            let dense = (0..<days).map { index in
                let key = dayKey(daysAgo(days - index - 1, from: now, calendar: calendar), calendar: calendar)
                return ActivityBarData.Day(id: key, values: values[key] ?? [:], known: intervals.contains(index))
            }
            let expected = ActivityBarData(rows: dense, colorHistory: values, now: now, namedSeriesLimit: limit)
            let actual = ActivityBarData(
                breakdown: values, now: now, days: days, namedSeriesLimit: limit, dailyKnown: intervals,
                calendar: calendar)
            precondition(Array(actual.originalRows) == dense)
            precondition(Array(actual.rows) == Array(expected.rows))
            precondition(
                actual.totals == expected.totals && actual.total == expected.total && actual.peak == expected.peak)
            precondition(actual.names == expected.names && actual.slots == expected.slots)
            precondition(
                actual.remaining.map(\.name) == expected.remaining.map(\.name)
                    && actual.remaining.map(\.tokens) == expected.remaining.map(\.tokens))
            precondition(
                actual.summary == expected.summary && actual.complete == expected.complete
                    && actual.hasReportedValues == expected.hasReportedValues)
            let model = ActivityPlotModel(actual)
            precondition(model.verifiedCount == dense.filter(\.known).count)
            let plotted = Array(expected.rows)
            precondition(geometry(model.totalRuns) == geometry(activityLineRuns(plotted, name: nil)))
            for name in actual.names {
                precondition(geometry(model.runs[name]!) == geometry(activityLineRuns(plotted, name: name)))
            }
            for index in 0..<days {
                precondition(model.inspection(at: index) == dense[index])
                precondition(model.movedIndex(from: index, offset: 1) == min(days - 1, index + 1))
                precondition(model.movedIndex(from: index, offset: -1) == max(0, index - 1))
            }
        }
    }
    @MainActor static func huge(days: Int, calendar: Calendar) {
        let axis = ActivityDailyAxis(now: now, days: days, calendar: calendar)
        let locations = [0, days / 2, days - 1]
        let values = Dictionary(
            uniqueKeysWithValues: locations.enumerated().map {
                (axis.key(at: $0.element), ["A": Int64(($0.offset + 1) * 100), "Zero": 0])
            })
        for verified in [false, true] {
            let known = ActivityKnownIndices(verified ? [0..<days] : [])
            let data = ActivityBarData(breakdown: values, now: now, days: days, dailyKnown: known, calendar: calendar)
            let model = ActivityPlotModel(data)
            precondition(
                data.rows.count == days && data.originalRows.count == days && data.total == 600 && data.peak == 300)
            precondition(
                data.rows.observations.count == 3 && data.originalRows.observations.count == 3
                    && model.indices.count == 3)
            precondition(model.verifiedCount == (verified ? days : 0))
            precondition(
                model.totalRuns.flatMap(\.points).count <= 15 && model.runs["A"]!.flatMap(\.points).count <= 15)
            precondition(data.complete == verified)
            for index in locations {
                precondition(model.inspection(at: index)?.values == values[axis.key(at: index)])
                precondition(data.originalRows.index(for: axis.key(at: index)) == index)
                let center = (Double(index) + 0.5) / Double(days) * 760
                precondition(
                    model.index(at: CGPoint(x: center, y: 70), size: CGSize(width: 760, height: 140), heatmap: false)
                        == index)
                precondition(model.movedIndex(from: index, offset: -1) == max(0, index - 1))
                precondition(model.movedIndex(from: index, offset: 1) == min(days - 1, index + 1))
            }
            let missing = model.inspection(at: 1)!
            precondition(
                missing.values.isEmpty && missing.known == verified
                    && missing.tokenReadout == (verified ? "0 tokens" : "No report"))
            for width in [320.0, 760.0] {
                let viewport = ActivityHeatmapViewport(width: width, count: days)
                for y in [0.0, viewport.height / 2, max(0, viewport.height - 160)] {
                    let indices = viewport.indices(in: CGRect(x: 0, y: y, width: width, height: 160))
                    precondition(indices.count <= 13 * viewport.columns, "Drawing must be bounded by visible rows")
                    for index in indices {
                        let x = (Double(index % viewport.columns) + 0.5) * width / Double(viewport.columns)
                        let y = (Double(index / viewport.columns) + 0.5) * 14
                        precondition(viewport.index(at: CGPoint(x: x, y: y), width: width) == index)
                    }
                }
            }
        }
        let empty = ActivityBarData(
            breakdown: [:], now: now, days: days, dailyKnown: ActivityKnownIndices([0..<days]), calendar: calendar)
        let idle = ActivityPlotModel(empty)
        precondition(
            empty.rows.observations.isEmpty && idle.totalRuns.count == 1 && idle.totalRuns[0].points.count == 2)
        precondition(idle.verifiedCount == days && empty.summary == "0 tokens")
        let unknown = ActivityPlotModel(ActivityBarData(breakdown: [:], now: now, days: days, calendar: calendar))
        precondition(unknown.totalRuns.isEmpty && unknown.data.summary == "No report")
    }
    static func intervalBoundaries(calendar: Calendar) {
        let axis = ActivityDailyAxis(now: now, days: 90, calendar: calendar)
        let d = { axis.date(at: $0) }
        let intervals: [ActivityCoverageInterval] = [
            .init(since: d(0).addingTimeInterval(1), through: d(4).addingTimeInterval(-1)),
            .init(since: d(8), through: d(20)), .init(since: d(18), through: d(24)),
            .init(since: d(30), through: d(35).addingTimeInterval(1)),
        ]
        let history = ActivityCoverageAssessment(knownThrough: nil, problems: ["stale"], intervals: intervals)
        let current = ActivityCoverageAssessment(
            knownThrough: now, problems: [], intervals: [.init(since: d(89), through: now)])
        let known = ActivityKnownIndices(axis: axis, history: history, current: current)
        precondition(known.ranges == [1..<3, 8..<24, 30..<35, 89..<90])
        for index in 0..<90 {
            let expected =
                index == 89
                || history.contains(since: d(index), through: calendar.date(byAdding: .day, value: 1, to: d(index))!)
            precondition(known.contains(index) == expected)
        }
        let noCurrent = ActivityCoverageAssessment(knownThrough: nil, problems: ["stale"], intervals: current.intervals)
        precondition(!ActivityKnownIndices(axis: axis, history: history, current: noCurrent).contains(89))
    }
    @MainActor static func storeParity() throws {
        let suite = "AIMeter.SparseAxis.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        store.deviceScope = "local"
        let axis = ActivityDailyAxis(now: now, days: 30)
        let runs: [ActivityCoverageInterval] = [
            .init(since: axis.start, through: axis.date(at: 5)), .init(since: axis.date(at: 8), through: now),
        ]
        var ledger = ActivityLedger()
        ledger.add(day: axis.key(at: 0), model: "A", TokenCounts(input: 100))
        ledger.add(day: axis.key(at: 29), model: "B", TokenCounts(input: 200))
        ledger.projects[axis.key(at: 29)] = ["Synthetic project": 200]
        ledger = syntheticDayLedger(ledger)
        func load(through date: Date, codex: Bool = false) {
            let evidence = ActivityCoverage(status: "partial", dailyIntervals: runs)
            store.load(
                local: codex ? [.claude: ledger, .codex: ledger] : [.claude: ledger], cursor: ActivityLedger(),
                at: date,
                coverage: codex ? [.claude: evidence, .codex: evidence] : [.claude: evidence])
        }
        for scope in [nil, Provider.claude] as [Provider?] {
            store.scope = scope
            for time in [now, now.addingTimeInterval(1200), now.addingTimeInterval(-1)] {
                load(through: time, codex: scope == nil)
                let actual = store.knownDailyIndices(enabled: [.claude, .codex], axis: axis, now: time)
                let expected = store.knownDays(enabled: [.claude, .codex], now: time, days: 30)
                for index in 0..<30 { precondition(actual.contains(index) == expected.contains(axis.key(at: index))) }
                for split in ActivitySplit.allCases {
                    let detail = store.dailyBreakdown(enabled: [.claude, .codex], split: split)
                    let data = ActivityBarData(breakdown: detail, now: time, days: 30, dailyKnown: actual)
                    precondition(data.total == (scope == nil ? 600 : 300))
                }
            }
        }
        store.scope = .claude
        load(through: now)
        store.deviceScope = "all"
        for evidence in [
            ActivityCoverage(status: "unknown"),
            ActivityCoverage(
                status: "partial", dailyIntervals: [.init(since: axis.date(at: 3), through: axis.date(at: 29))]),
            ActivityCoverage(status: "complete", daily: .init(since: axis.start, through: PeerClock.horizon(after: now).addingTimeInterval(1))),
        ] {
            let document: [String: Any] = [
                "schema": "ai-meter.snapshot/1", "generated_at": ISO8601DateFormatter().string(from: now),
                "device": ["id": "synthetic-peer", "name": "Synthetic peer", "platform": "windows"],
                "activity": ["device": [:], "device_coverage": ["claude": evidence.snapshot]],
            ]
            let peer = PeerDevice.parse(try JSONSerialization.data(withJSONObject: document), fetchedAt: now)
            if evidence.daily?.through ?? now > now {
                precondition(peer == nil, "Future coverage must reject the peer snapshot")
                continue
            }
            precondition(peer != nil, "Unknown and partial coverage remain readable")
            store.peers = [peer!]
            let actual = store.knownDailyIndices(enabled: [.claude], axis: axis, now: now)
            let expected = store.knownDays(enabled: [.claude], now: now, days: 30)
            for index in 0..<30 { precondition(actual.contains(index) == expected.contains(axis.key(at: index))) }
            precondition(!actual.contains(29), "Stale, future or unknown peer evidence cannot claim today")
        }
        store.peers = []
        store.deviceScope = "unavailable-synthetic-peer"
        precondition(store.knownDailyIndices(enabled: [.claude], axis: axis, now: now).count == 0)
        store.deviceScope = "all"
        store.scope = .codex
        store.codexAccount = "synthetic@example.com"
        precondition(store.knownDailyIndices(enabled: [.codex], axis: axis, now: now).count == 0)
        store.scope = nil
        store.codexAccount = nil
        store.deviceScope = "local"
        load(through: now)
        precondition(
            store.knownDailyIndices(enabled: [.claude, .codex], axis: axis, now: now).count == 0,
            "Missing selected source cannot supply idle zeros")
    }
    @MainActor static func ambiguousKeysRemainRetained() {
        let calendar = calendar("UTC", identifier: .chinese)
        let key = dayKey(now, calendar: calendar)
        let data = ActivityBarData(
            breakdown: [key: ["Synthetic": 19, "Explicit zero": 0]], now: now, days: 1500,
            dailyKnown: ActivityKnownIndices([0..<1500]), calendar: calendar)
        precondition(data.rows.observations.isEmpty && data.unmapped[key]?["Synthetic"] == 19)
        precondition(data.total == 19 && !data.complete && data.summary == "19 observed tokens")
        let plot = ActivityPlotModel(data)
        precondition(plot.verifiedCount == 0 && plot.totalRuns.isEmpty)
        precondition(plot.inspection(at: 0)?.tokenReadout == "No report")
        var pin = ActivityChartPin.at(0, in: plot)
        precondition(pin.index(in: plot) == 0)
        for expected in 1...5 {
            let moved = plot.movedIndex(from: pin.index(in: plot), offset: 1)!
            pin = ActivityChartPin.at(moved, in: plot)
            precondition(pin.index(in: plot) == expected)
        }
        precondition(data.originalRows.axis?.index(for: data.originalRows.axis!.date(at: 800)) == 800)
        pin = ActivityChartPin.at(1499, in: plot)
        precondition(pin.index(in: plot) == 1499)
        let axis = ActivityDailyAxis(now: now, days: 800_000, calendar: Self.calendar("UTC"))
        precondition(!axis.hasUnambiguousKeys && axis.index(for: dayKey(now, calendar: axis.calendar)) == nil)
    }
    @MainActor static func fragmentedCoverage() {
        let count = 198_319
        let known = ActivityKnownIndices(stride(from: 0, to: count - 1, by: 20).map { $0..<($0 + 3) })
        for range in known.ranges {
            precondition(known.contains(range))
            precondition(!known.contains(range.lowerBound..<(range.upperBound + 1)))
        }
        let data = ActivityBarData(breakdown: [:], now: now, days: count, dailyKnown: known)
        let plot = ActivityPlotModel(data)
        precondition(plot.totalRuns.count == known.ranges.count)
        precondition(plot.totalRuns.allSatisfy { $0.points.count == 2 && !$0.partial })
        precondition(plot.verifiedCount == known.ranges.count * 3)
    }
    @MainActor static func midnightTransitions() {
        for (zone, year, month, day, days) in [
            ("America/Sao_Paulo", 2018, 11, 6, 3),
            ("Pacific/Apia", 2012, 1, 1, 4),
        ] {
            let calendar = calendar(zone)
            let now = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
            let axis = ActivityDailyAxis(now: now, days: days, calendar: calendar)
            for index in 0..<days {
                let reference = calendar.startOfDay(for: daysAgo(days - index - 1, from: now, calendar: calendar))
                precondition(axis.date(at: index) == reference)
                precondition(axis.index(for: dayKey(reference, calendar: calendar)) == index)
            }
            let reports = Dictionary(
                uniqueKeysWithValues: (0..<days).map { (axis.key(at: $0), ["Synthetic": Int64($0 + 1)]) })
            let data = ActivityBarData(breakdown: reports, now: now, days: days, calendar: calendar)
            precondition(data.unmapped.isEmpty && data.rows.observations.count == days)
            let historical = ActivityCoverageAssessment(
                knownThrough: nil, problems: [],
                intervals: [.init(since: axis.date(at: 1), through: axis.date(at: 2))])
            let current = ActivityCoverageAssessment(knownThrough: nil, problems: [], intervals: [])
            let known = ActivityKnownIndices(axis: axis, history: historical, current: current)
            precondition(known.ranges == [1..<2], "Midnight transitions must not shift verified days")
            let partial = ActivityCoverageAssessment(
                knownThrough: nil, problems: [],
                intervals: [.init(since: axis.date(at: 0).addingTimeInterval(3600), through: axis.date(at: 2))])
            precondition(ActivityKnownIndices(axis: axis, history: partial, current: current).ranges == [1..<2])
        }
    }
    @MainActor static func main() throws {
        for calendar in [
            calendar("America/New_York"), calendar("Asia/Kathmandu"), calendar("UTC", identifier: .buddhist),
        ] {
            parity(days: 30, calendar: calendar)
            parity(days: 1500, calendar: calendar)
            huge(days: 198_319, calendar: calendar)
            huge(days: 398_319, calendar: calendar)
            intervalBoundaries(calendar: calendar)
        }
        fragmentedCoverage()
        midnightTransitions()
        try storeParity()
        ambiguousKeysRemainRetained()
        print(
            "Sparse daily axis tests passed: dense parity, long history, exact inspection/navigation, bounded storage/runs/viewport and source coverage"
        )
    }
}
