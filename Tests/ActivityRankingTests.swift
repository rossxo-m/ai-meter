import Foundation

/// Selected-period ranks and aggregation must preserve known and unattributed tokens.
@main enum ActivityRankingTests {
    @MainActor static func main() {
        let now = Date()
        for known in [false, true] {
            let zero = ActivityBarData.Day(id: "explicit-zero", values: ["Zero model": 0], known: known)
            let missing = ActivityBarData.Day(id: "empty", values: [:], known: known)
            precondition(zero.tokenReadout == (known ? "0 tokens" : "0 observed tokens"),
                         "A recorded zero remains distinct from unavailable history")
            precondition(missing.tokenReadout == (known ? "0 tokens" : "No report"))
            let zeroRange = ActivityBarData(rows: [zero], colorHistory: [:], now: now)
            precondition(zeroRange.summary == (known ? "0 tokens" : "0 observed tokens"))
            let missingRange = ActivityBarData(rows: [missing], colorHistory: [:], now: now)
            precondition(missingRange.summary == (known ? "0 tokens" : "No report"))
        }
        let today = dayKey(now)
        let old = dayKey(daysAgo(120, from: now))
        let recent = dayKey(daysAgo(20, from: now))
        var breakdown: [DayKey: [String: Int64]] = [
            old: ["Historical project": 10_000],
            recent: ["Earlier project": 500],
            today: ["Current project": 100, "Other": 30, "Other projects": 20,
                    "Unattributed": 17, "Tail A": 4, "Tail B": 3, "Zero": 0, "Negative": -4]
        ]
        breakdown[dayKey(daysAgo(-1, from: now))] = ["Future project": 90_000]
        let week = ActivityBarData(breakdown: breakdown, now: now, days: 7, namedSeriesLimit: 2)
        precondition(week.names.prefix(2).elementsEqual(["Current project", "Other"]),
                     "a previous-period project must not displace current top projects")
        precondition(week.remaining.map(\.name) == ["Other projects", "Tail A", "Tail B"],
                     "every folded contributor is listed, positive-only and ordered")
        precondition(week.remaining.reduce(0) { $0 + $1.tokens } == 27)
        precondition(week.rows.last?.values[ActivityBarData.remainingKey] == 27,
                     "folded total equals contributor total")
        precondition(week.rows.last?.values["Other"] == 30, "a real folder named Other is not overwritten")
        precondition(week.rows.last?.values["Unattributed"] == 17 && week.total == 174,
                     "unattributed tokens remain separate and daily totals are conserved")
        let month = ActivityBarData(breakdown: breakdown, now: now, days: 30, namedSeriesLimit: 2)
        precondition(month.names.first == "Earlier project", "30 days ranks within 30 days")
        let all = ActivityBarData(breakdown: breakdown, now: now, days: 121, namedSeriesLimit: 2)
        precondition(all.names.first == "Historical project", "All time includes ranks older than 90 days")
        let categories = ActivityBarData(breakdown: breakdown, now: now, days: 7, namedSeriesLimit: nil)
        precondition(categories.remaining.isEmpty && !categories.names.contains(ActivityBarData.remainingKey),
                     "categories/work types can all be named")
        precondition(categories.total == week.total, "showing all groups preserves totals")
        let tie = ActivityBarData(breakdown: [today: ["B": 1, "A": 1]], now: now, days: 1, namedSeriesLimit: 1)
        precondition(tie.names.first == "A" && tie.remaining.first?.name == "B", "ties are deterministic")
        let stable: [DayKey: [String: Int64]] = [
            dayKey(daysAgo(60, from: now)): ["A": 600, "B": 500, "C": 400, "D": 300, "E": 200, "F": 100],
            today: ["A": 10, "G": 30, "H": 10, "I": 9, "J": 8, "K": 7],
            dayKey(daysAgo(20, from: now)): ["B": 50, "C": 50, "D": 50, "E": 50, "F": 50]
        ]
        let narrow = ActivityBarData(breakdown: stable, now: now, days: 7)
        let broad = ActivityBarData(breakdown: stable, now: now, days: 30)
        precondition(narrow.names.contains("G") && broad.names.contains("G"), "compare a named series in both periods")
        precondition(narrow.slots["G"] == broad.slots["G"],
                     "a model outside the recent six keeps its color when the displayed peers change")
        let empty = ActivityBarData(breakdown: breakdown, now: now, days: 0)
        precondition(empty.rows.isEmpty && empty.names.isEmpty && empty.remaining.isEmpty,
                     "an empty range invents no ranked projects")
        let observed = [100, 150, 110].enumerated().map {
            ActivityBarData.Day(id: "sample-\($0.offset)", values: ["A": Int64($0.element)], known: false)
        }
        let runs = activityLineRuns(observed, name: "A")
        precondition(runs.count == 1 && runs[0].points.count == 3 && runs[0].partial,
                     "partial recorded values form a smooth curve instead of disconnected dots")
        let totalRuns = activityLineRuns(observed, name: nil)
        precondition(totalRuns.count == 1 && totalRuns[0].points.map(\.value) == [100, 150, 110], "total curve retains exact values")
        let gap = ActivityBarData.Day(id: "gap", values: [:], known: false)
        let splitRuns = activityLineRuns([observed[0], gap, observed[2]], name: "A")
        precondition(splitRuns.count == 2 && splitRuns.allSatisfy { $0.points.count == 1 },
                     "an unobserved bucket cannot bridge a curve or invent a zero")
        let idle = ActivityBarData.Day(id: "idle", values: [:], known: true)
        let idleRuns = activityLineRuns([observed[0], idle, observed[2]], name: "A")
        precondition(idleRuns.count == 1 && idleRuns[0].points.map(\.value) == [100, 0, 110], "verified idle is an explicit zero")
        let missing = ActivityBarData.Day(id: "missing", values: ["Unattributed": 50], known: true)
        precondition(activityLineRuns([observed[0], missing, observed[2]], name: "A").count == 2,
                     "known totals without dimension detail do not prove a named-series zero")
        precondition(activityResolution(range: -6, requested: 0) == 5 && activityResolution(range: -24, requested: 0) == 5)
        precondition(activityResolution(range: 7, requested: 0) == 60 && activityResolution(range: 90, requested: 60) == 60)
        precondition(activityResolution(range: 0, requested: 5) == 1440, "fine detail is never invented for all-time daily history")
        precondition(activityResolution(range: -24, requested: 60) == 5,
                     "24H does not inherit an hourly choice from a longer range")
        precondition(activityResolution(range: -24, requested: 1440) == 5,
                     "24H does not inherit a daily choice")
        precondition(activityResolution(range: -24, requested: 15) == 15,
                     "an explicit minute-level choice is respected")
        precondition(activityResolution(range: 30, requested: 0) == 1440,
                     "30D keeps the existing daily default")
        precondition(week.originalRows.last?.values["Tail A"] == 4,
                     "the inspector retains exact folded contributors rather than just Remaining")
        precondition(week.totals.values.reduce(0, +) == week.total,
                     "prepared legend totals conserve all observed tokens")
        let plot = ActivityPlotModel(week)
        precondition(plot.index(at: .init(x: 0, y: 10), size: .init(width: 700, height: 140), heatmap: false) == 0)
        precondition(plot.index(at: .init(x: 699, y: 10), size: .init(width: 700, height: 140), heatmap: false) == 6)
        precondition(plot.index(at: .init(x: -1, y: 10), size: .init(width: 700, height: 140), heatmap: false) == nil)
        let grid = activityHeatmapGrid(count: 288)
        precondition(grid.columns * grid.rows >= 288 && grid.columns <= 72,
                     "heatmap geometry is bounded without dropping buckets")
        let heatRows = (0..<288).map { ActivityBarData.Day(id: "heat-\($0)", values: [:], known: false) }
        let heat = ActivityPlotModel(ActivityBarData(rows: heatRows, colorHistory: [:], now: now))
        let cellWidth = 660.0 / Double(grid.columns), cellHeight = 180.0 / Double(grid.rows)
        precondition(heat.index(at: .init(x: cellWidth * 2.5, y: cellHeight * 3.5), size: .init(width: 660, height: 180), heatmap: true) == grid.columns * 3 + 2,
                     "heatmap hit testing reads the exact original interval")
        precondition(heat.index(at: .init(x: 659, y: 179), size: .init(width: 660, height: 180), heatmap: true) == nil,
                     "unused heatmap cells are not invented data")
        let burn = BurnModelSeries((0..<10).map {
            ActivityStore.BurnBar(start: now, series: "Synthetic model \($0)", provider: .claude, tokens: Int64(100 - $0))
        })
        precondition(burn.remaining.count == 4 && burn.details[now]?.count == 10,
                     "Burn exposes every folded model and exact bucket contributor")
        precondition(burn.details[now]!.values.reduce(0, +) == burn.bars.reduce(0) { $0 + $1.tokens },
                     "folding charts conserves the inspector total")
        let pinnedID = "heat-100"
        let shifted = ActivityPlotModel(ActivityBarData(rows: Array(heatRows.dropFirst()), colorHistory: [:], now: now))
        precondition(heat.indices[pinnedID] == 100 && shifted.indices[pinnedID] == 99,
                     "pinned timestamps resolve to their new position rather than advancing to another bucket")
        let cache = ActivityPlotCache()
        let cacheNow = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: now)!
        func cached(_ rows: [ActivityBarData.Day], at date: Date = cacheNow, days: Int = 1) -> ActivityPlotModel {
            cache.model(breakdown: [:], now: date, days: days, knownDays: [], timelineRows: rows, namedSeriesLimit: 6)
        }
        let initial = cached(heatRows)
        precondition(cached(heatRows, at: cacheNow.addingTimeInterval(1)) === initial,
                     "Clock-only updates reuse prepared geometry and prevent Canvas redraws")
        var changedRows = heatRows
        changedRows[0] = .init(id: heatRows[0].id, values: ["Updated": 2], known: true, start: now)
        precondition(cached(changedRows) !== initial, "Value, timestamp and coverage changes invalidate preparation")
        let changed = cached(changedRows)
        precondition(cached(changedRows, days: 7) !== changed, "Range changes invalidate preparation")
        let ranged = cached(changedRows, days: 7)
        precondition(cached(changedRows, at: daysAgo(-1, from: cacheNow), days: 7) !== ranged,
                     "A new calendar day refreshes color history and daily geometry")
        print("Activity ranking regression checks passed.")
    }
}
