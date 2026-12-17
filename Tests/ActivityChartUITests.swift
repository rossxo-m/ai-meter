import AppKit
import SwiftUI

private final class ProjectScrollDriver: ObservableObject {
    @Published var target: String?
}

private struct ProjectScrollFixture: View {
    let projects: [(name: String, tokens: Int64)]
    let byWorkType: Bool
    let width: CGFloat
    @ObservedObject var driver: ProjectScrollDriver

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                ProjectSections(projects: projects, byWorkType: byWorkType).padding(12)
            }
            .onChange(of: driver.target) { target in
                if let target { proxy.scrollTo(target, anchor: .bottom) }
            }
        }.frame(width: width, height: 400).background(Color.white)
            .environment(\.colorScheme, .light)
    }
}

/// Checks pixels from the production SwiftUI chart: positive daily data must occupy
/// a visible area across the full plot even when there are more days than points.
@main struct ActivityChartUITests {
    @MainActor static func render<V: View>(_ root: V, name: String, width: Int, appearance: NSAppearance.Name = .aqua) throws -> NSBitmapImageRep {
        let view = NSHostingView(rootView: root)
        view.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = view
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            window.setContentSize(view.fittingSize)
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        precondition(abs(view.fittingSize.width - CGFloat(width + 24)) < 1, "Chart must stay inside panel width")
        func verifyNativeBacking(_ node: NSView) {
            if let document = node as? ActivityHeatmapDocument {
                precondition(document.hasBoundedBacking,
                             "SwiftUI-hosted heatmap must paint only a viewport-sized backing")
                precondition(document.visibleRect.height <= 161)
            }
            for child in node.subviews { verifyNativeBacking(child) }
        }
        verifyNativeBacking(view)
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/\(name).png"))
        return bitmap
    }

    static func coloredRows(_ bitmap: NSBitmapImageRep) -> Int {
        var broadRows = 0
        for y in 0..<bitmap.pixelsHigh {
            var quarters = [Int](repeating: 0, count: 4)
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      color.blueComponent - color.redComponent > 0.2,
                      color.blueComponent - color.greenComponent > 0.1 else { continue }
                quarters[min(3, x * 4 / bitmap.pixelsWide)] += 1
            }
            // A legend swatch or a single stray bar cannot satisfy this assertion.
            if quarters.allSatisfy({ $0 > bitmap.pixelsWide / 20 }) { broadRows += 1 }
        }
        return broadRows
    }

    @MainActor static func verifySparseReportMarks(now: Date) throws {
        let days = 198_319, axis = ActivityDailyAxis(now: now, days: days)
        let locations = [0, days / 2, days - 1]
        let values = Dictionary(uniqueKeysWithValues: locations.map { (axis.key(at: $0), ["Synthetic model": Int64(300)]) })
        let data = ActivityBarData(breakdown: values, now: now, days: days)
        let bitmap = try render(ActivityDailyChart.plotForTests(data).frame(width: 320, height: 140)
            .padding(12).frame(width: 344).background(Color.white).environment(\.colorScheme, .light),
            name: "activity-sparse-visible-marks", width: 320)
        let scale = Double(bitmap.pixelsWide) / 344
        for index in locations {
            let center = Int((12 + (Double(index) + 0.5) / Double(days) * 320) * scale)
            let visible = (max(0, center - 2)..<min(bitmap.pixelsWide, center + 3)).reduce(0) { count, x in
                count + (0..<bitmap.pixelsHigh).filter { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return color.blueComponent - color.redComponent > 0.2 && color.blueComponent - color.greenComponent > 0.1
                }.count
            }
            precondition(visible > 20, "Every sparse positive report must remain visible at its full-axis position")
        }
    }

    @MainActor static func verifySparseHistory(now: Date, preferences: UserDefaults) throws {
        for days in [1_500, 198_319] {
            let axis = ActivityDailyAxis(now: now, days: days)
            let values = Dictionary(uniqueKeysWithValues: [0, days / 2, days - 1].enumerated().map {
                (axis.key(at: $0.element), ["Synthetic model": Int64(($0.offset + 1) * 100), "Explicit zero": 0])
            })
            for style in TokenChartStyle.allCases {
                preferences.set(style.rawValue, forKey: "activityChartStyle")
                for width in [320, 760] {
                    for scheme in [ColorScheme.light, .dark] {
                        for pin in [0, days / 2, days - 1] {
                            ActivityDailyChart.initialSelectionForTests = axis.key(at: pin)
                            let chart = ActivityDailyChart(breakdown: values, now: now, days: days, narrow: width < 600,
                                dailyKnown: ActivityKnownIndices([0..<4, (days / 2)..<(days / 2 + 3)]))
                            try autoreleasepool {
                                _ = try render(chart.padding(12).frame(width: CGFloat(width + 24))
                                    .environment(\.colorScheme, scheme).defaultAppStorage(preferences)
                                    .background(scheme == .dark ? Color(NSColor.windowBackgroundColor) : Color.white),
                                    name: "activity-sparse-\(days)-\(style.rawValue)-\(width)-\(scheme)-\(pin)", width: width, appearance: scheme == .dark ? .darkAqua : .aqua)
                            }
                        }
                    }
                }
            }
        }
        ActivityDailyChart.initialSelectionForTests = nil
    }

    @MainActor static func verifyDisplayedCoverage(now: Date, preferences: UserDefaults) throws {
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        store.deviceScope = "local"
        store.rangeDays = 0
        let first = Calendar.current.startOfDay(for: daysAgo(399, from: now))
        let oldActive = dayKey(daysAgo(380, from: now))
        let oldIdle = dayKey(daysAgo(379, from: now))
        var ledger = ActivityLedger()
        for (day, tokens) in [(dayKey(first), Int64(100)), (oldActive, 40), (dayKey(now), 80)] {
            ledger.add(day: day, model: "Synthetic model", TokenCounts(input: tokens))
            ledger.projects[day] = ["Synthetic project": tokens]
        }
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", daily: .init(since: first, through: now))])
        let section = ActivitySection(activity: store, accounts: accounts, enabled: [.claude], width: 760, now: now)
        // Inspect the exact chart composed by ActivitySection, including its coverage input.
        let chart = section.dailyChart
        let data = ActivityBarData(breakdown: chart.breakdown, now: chart.now, days: chart.days, knownDays: chart.knownDays, dailyKnown: chart.dailyKnown)
        precondition(data.rows.count == 400 && data.complete, "All time chart must cover all 400 verified days")
        precondition(data.rows.first { $0.id == oldActive }.map { $0.known && $0.total == 40 } == true,
                     "an old active day is known, not merely observed")
        precondition(data.rows.first { $0.id == oldIdle }.map { $0.known && $0.total == 0 } == true,
                     "an old confirmed idle day retains its zero marker and line continuity")
        preferences.set("Lines", forKey: "activityChartStyle")
        _ = try render(chart.padding(12).frame(width: 784).background(Color.white)
            .environment(\.colorScheme, .light).defaultAppStorage(preferences),
                       name: "activity-all-time-known-400", width: 760)
        store.rangeDays = 30
        precondition(section.dailyChart.days == 30 && section.dailyChart.dailyKnown?.count == 30,
                     "fixed chart ranges request only their displayed known days")
        store.codexAccount = "synthetic@example.com"
        store.scope = .claude
        store.deviceScope = "all"
        store.rangeDays = 7
        precondition(section.dailyChart.bucketMinutes == 60, "a previous Codex account selection cannot disable Claude intraday detail")
        store.codexAccount = nil
        store.scope = nil
        store.deviceScope = "local"
        store.rangeDays = 0
        let gapStart = Calendar.current.startOfDay(for: daysAgo(379, from: now))
        let gapEnd = Calendar.current.date(byAdding: .day, value: 1, to: gapStart)!
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "partial", dailyIntervals: [
                    .init(since: first, through: gapStart), .init(since: gapEnd, through: now)])])
        let partial = section.dailyChart
        let partialData = ActivityBarData(breakdown: partial.breakdown, now: partial.now, days: partial.days,
            knownDays: partial.knownDays, dailyKnown: partial.dailyKnown)
        precondition(partialData.rows.first { $0.id == oldActive }?.known == true &&
                     partialData.rows.first { $0.id == oldIdle }?.known == false,
                     "extending coverage range must preserve a real historical gap")
        store.rangeDays = 7
        let today = Calendar.current.startOfDay(for: now)
        let gap = today.addingTimeInterval(-2 * 86400)
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "partial", dailyIntervals: [
                    .init(since: first, through: gap), .init(since: gap.addingTimeInterval(86400), through: now)])])
        let known = store.knownDays(enabled: [.claude], now: now, days: 400)
        precondition(!known.contains(dayKey(gap)) && known.contains(dayKey(gap.addingTimeInterval(-86400))),
                     "known-days batching preserves historical gaps and complete old days")
        precondition(known.contains(dayKey(now)), "a historical gap does not erase verified current-day coverage")
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", daily: .init(since: today.addingTimeInterval(3600), through: now))])
        precondition(!store.knownDays(enabled: [.claude], now: now, days: 7).contains(dayKey(now)),
                     "midday-only coverage cannot certify an idle whole day")
        preferences.set("Bars", forKey: "activityChartStyle")
    }

    @MainActor static func verifyAccountOnlyHistory(now: Date) throws {
        let suite = "AIMeter.AccountOnly.Native.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        store.deviceScope = "all"; store.scope = .codex; store.rangeDays = 30
        var usage = CodexTokenUsage()
        usage.daily = Dictionary(uniqueKeysWithValues: (0..<30).map { (dayKey(daysAgo($0, from: now)), Int64(1000)) })
        usage.lifetimeTokens = 30000
        accounts.recordTokenUsage(usage, account: "account-only@example.test", at: now)
        preferences.set("Bars", forKey: "activityChartStyle")
        store.codexAccount = "account-only@example.test"
        precondition(store.local[.codex] == nil && store.hasRead(.codex), "Account history arrives before local logs")
        for width in [280, 760] {
            var section = ActivitySection(activity: store, accounts: accounts, enabled: [.codex], width: CGFloat(width), now: now)
            section.usePreferencesForTests(preferences)
            store.codexAccount = "account-only@example.test"
            let reported = try render(section.padding(12).background(Color.white)
                .environment(\.colorScheme, .light).defaultAppStorage(preferences), name: "activity-account-only-\(width)", width: width)
            store.codexAccount = "missing@example.test"
            let unavailable = try render(section.padding(12).background(Color.white)
                .environment(\.colorScheme, .light).defaultAppStorage(preferences), name: "activity-account-unread-\(width)", width: width)
            precondition(reported.pixelsHigh > unavailable.pixelsHigh + 200,
                         "Available API history must retain the chart and summary instead of the unread placeholder")
        }
    }

    @MainActor static func verifyIntraday(now: Date, preferences: UserDefaults) throws {
        let accounts = AccountCache(preferences: preferences)
        let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        store.deviceScope = "local"
        store.rangeDays = -24
        let start = now.addingTimeInterval(-24 * 3600)
        let interval = ActivityCoverageInterval(since: start, through: now)
        var ledger = ActivityLedger()
        ledger.add(now.addingTimeInterval(-3600), model: "Synthetic model", TokenCounts(output: 100), now: now)
        ledger.add(now.addingTimeInterval(-3300), model: "Synthetic model", TokenCounts(output: 200), now: now)
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", daily: interval, hourly: interval, fine: interval)])
        var section = ActivitySection(activity: store, accounts: accounts, enabled: [.claude], width: 760, now: now)
        section.usePreferencesForTests(preferences)
        section.resolutionSelection.wrappedValue = 15
        precondition(section.resolutionSelection.wrappedValue == 15)
        store.rangeDays = 7
        precondition(section.resolutionSelection.wrappedValue == 0 && section.dailyChart.bucketMinutes == 60,
                     "the visible picker resets to Auto when minute detail is unavailable")
        store.rangeDays = 30
        section.resolutionSelection.wrappedValue = 1440
        store.rangeDays = -24
        precondition(section.resolutionSelection.wrappedValue == 0 && section.dailyChart.bucketMinutes == 5,
                     "a daily selection cannot leave 24H with an invalid visible choice")
        section.resolutionSelection.wrappedValue = 0
        let chart = section.dailyChart
        let rows = chart.timelineRows!
        precondition([5, 15].contains(chart.bucketMinutes), "24H always uses minute granularity")
        precondition(rows.count == 24 * 60 / chart.bucketMinutes, "24H contains the full minute-bucket timeline")
        precondition(rows[1].start!.timeIntervalSince(rows[0].start!) == Double(chart.bucketMinutes * 60),
                     "minute buckets retain their actual timestamps")
        precondition(rows.reduce(0) { $0 + $1.total } == 300, "minute detail preserves observed usage")
        for style in ["Bars", "Lines", "Heatmap"] {
            preferences.set(style, forKey: "activityChartStyle")
            _ = try render(chart.padding(12).frame(width: 784).background(Color.white)
                .environment(\.colorScheme, .light).defaultAppStorage(preferences),
                           name: "activity-24h-minute-\(style)", width: 760)
            precondition(section.dailyChart.timelineRows!.map(\.id) == rows.map(\.id),
                         "Bars and Lines use exactly the same timestamp buckets")
        }
        store.load(local: syntheticDayLedgers([.claude: ActivityLedger()]), cursor: ActivityLedger(), at: now,
                   coverage: [.claude: ActivityCoverage(status: "complete", daily: interval, hourly: interval)])
        precondition(section.dailyChart.timelineRows!.allSatisfy { !$0.known },
                     "hourly-only coverage cannot certify absent minute data as zero")
        precondition(!section.displayedCoverage.contains(since: start, through: now) && !section.displayedCoverage.problems.isEmpty,
                     "the visible warning reports minute coverage gaps despite complete daily coverage")
    }

    @MainActor static func verifyProjectExpansion() throws {
        let projects = (0..<1000).map {
            (name: String(format: "synthetic project %04d", $0), tokens: Int64(1000 - $0))
        }
        let rules = [ProjectRule(match: "synthetic*", overview: "Synthetic category", workType: "Synthetic work")]
        ProjectSections.rulesForTests = rules
        defer {
            ProjectSections.rulesForTests = nil
            ProjectSections.initialExpansionForTests = []
            ProjectSections.rowAppearedForTests = nil
        }
        for byWorkType in [false, true] {
            let sections = ProjectCategories.sections(projects, byWorkType: byWorkType, rules: rules)
            precondition(sections.count == 1 && sections[0].rows.count == 1000 && sections[0].tokens == 500500,
                         "Grouping retains every project and its token contribution")
            let tail = sections[0].rows.last!.id
            ProjectSections.initialExpansionForTests = ["\(byWorkType ? "type" : "category")/\(sections[0].id)"]
            for width in [280, 760] {
                var appeared = Set<String>()
                ProjectSections.rowAppearedForTests = { appeared.insert($0) }
                let driver = ProjectScrollDriver()
                let view = NSHostingView(rootView: ProjectScrollFixture(projects: projects, byWorkType: byWorkType,
                                                                       width: CGFloat(width), driver: driver))
                view.appearance = NSAppearance(named: .aqua)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 400),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                defer { window.contentView = nil; window.close() }
                view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
                window.orderBack(nil)
                func settle() {
                    for _ in 0..<10 {
                        view.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: bitmap)
                        }
                        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                    }
                }
                settle()
                let initialCount = appeared.count
                precondition(initialCount > 0 && initialCount < 100,
                             "Opening 1000 projects must create only a bounded viewport of rows; saw \(initialCount)")
                precondition(!appeared.contains(tail), "The final row starts outside the viewport")
                let firstBitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: firstBitmap)
                let prefix = "project-sections-\(byWorkType ? "work" : "category")-\(width)"
                try firstBitmap.representation(using: .png, properties: [:])!
                    .write(to: URL(fileURLWithPath: ".build/\(prefix)-first.png"))
                driver.target = tail
                settle()
                precondition(appeared.contains(tail), "Scrolling reaches the final project without truncating history")
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!
                    .write(to: URL(fileURLWithPath: ".build/\(prefix)-tail.png"))
                print("Project sections \(width) / \(byWorkType ? "work" : "category"): \(initialCount) initial rows; final project reachable.")
            }
        }
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared
        if CommandLine.arguments.contains("--long-history-only") {
            let suite = "AIMeter.LongHistoryUI.\(UUID().uuidString)", preferences = UserDefaults(suiteName: suite)!
            defer { preferences.removePersistentDomain(forName: suite) }
            _ = NSApplication.shared
            ActivityHeatmapNativeUITests.run()
            try verifySparseReportMarks(now: Date(timeIntervalSince1970: 1_800_000_000))
            try verifySparseHistory(now: Date(timeIntervalSince1970: 1_800_000_000), preferences: preferences)
            print("Long-history native chart checks passed")
            return
        }
        if CommandLine.arguments.contains("--sparse-only") { try verifySparseBucketGaps(); return }
        if CommandLine.arguments.contains("--height-only") { try verifyInspectorSelectionHeight(); return }
        if CommandLine.arguments.contains("--readout-only") { try verifyInspectorReadoutHeight(); return }
        try verifyInspectorZeroReports()
        try verifyInspectorSelectionHeight()
        try verifyInspectorReadoutHeight()
        try verifyInspectorTail()
        try verifySparseBucketGaps()
        if CommandLine.arguments.contains("--inspectors-only") { return }
        try verifyProjectExpansion()
        if CommandLine.arguments.contains("--projects-only") { return }
        let suite = "AIMeter.ActivityChart.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set("Bars", forKey: "activityChartStyle")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        preferences.set("Lines", forKey: "activityChartStyle")
        for width in [280, 760] {
            let rows: [ActivityBarData.Day] = (0..<72).map { index in
                let amount = Int64(80 + (index % 12) * 15)
                let values: [String: Int64] = index == 35 ? [:] : ["Synthetic project": amount]
                let time = now.addingTimeInterval(Double(index - 72) * 300)
                return ActivityBarData.Day(id: "synthetic-\(index)", values: values, known: false, start: time)
            }
            let lines = ActivityDailyChart(breakdown: [:], now: now, days: 1, narrow: width < 600,
                                          split: .projects, timelineRows: rows, bucketMinutes: 5)
            _ = try render(lines.padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                .environment(\.colorScheme, .light).defaultAppStorage(preferences),
                           name: "activity-lines-five-minute-\(width)", width: width)
        }
        preferences.set("Bars", forKey: "activityChartStyle")
        for width in [280, 760] {
            var projects = Dictionary(uniqueKeysWithValues: (0..<10).map {
                ("Synthetic project \($0) with a long working-folder name", Int64(100 - $0))
            })
            projects["Unattributed"] = 80
            let chart = ActivityDailyChart(breakdown: [dayKey(now): projects], now: now, days: 7,
                                          knownDays: [dayKey(now)], narrow: width < 600,
                                          split: .projects, showsRemaining: true)
            _ = try render(chart.padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                .environment(\.colorScheme, .light).defaultAppStorage(preferences),
                           name: "activity-remaining-projects-\(width)", width: width)
            let categoryChart = ActivityDailyChart(breakdown: [dayKey(now): projects], now: now, days: 7,
                                                  narrow: width < 600, split: .category)
            _ = try render(categoryChart.padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                .environment(\.colorScheme, .light).defaultAppStorage(preferences),
                           name: "activity-all-categories-\(width)", width: width)
        }
        for width in [280, 760] {
            for days in [90, 190, 400, 1_500] {
                let daily = Dictionary(uniqueKeysWithValues: (0..<days).map {
                    (dayKey(daysAgo($0, from: now)), ["Synthetic model": Int64(100 + $0 % 20)])
                })
                let chart = ActivityDailyChart(breakdown: daily, now: now, days: days,
                                              knownDays: Set(daily.keys), narrow: width < 600)
                    .padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                    .environment(\.colorScheme, .light).defaultAppStorage(preferences)
                let bitmap = try render(chart, name: "activity-bars-\(days)-\(width)", width: width)
                let visibleRows = coloredRows(bitmap)
                precondition(visibleRows > 40, "\(days) days at \(width) points must render bars across every plot quarter; got \(visibleRows) colored rows")
                print("Rendered \(days) days at \(width) points: \(visibleRows) broad rows of visible bars.")
            }
        }
        // A long project list must occupy section-header space until the user expands it.
        let projects: [(name: String, tokens: Int64)] = (0..<60).map { ("scratch-project-\($0)", 100) }
        for width in [280, 760] {
            let grouped = ProjectSections(projects: projects)
                .padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                .environment(\.colorScheme, .light)
            let bitmap = try render(grouped, name: "project-sections-collapsed-\(width)", width: width)
            precondition(bitmap.pixelsHigh < 500,
                         "60 projects must start collapsed instead of rendering the giant project list")
        }
        let empty = ActivityDailyChart(breakdown: [:], now: now, days: 400, narrow: true)
            .padding(12).frame(width: 304).background(Color.white)
            .environment(\.colorScheme, .light).defaultAppStorage(preferences)
        let emptyBitmap = try render(empty, name: "activity-bars-unknown-280", width: 280)
        precondition(coloredRows(emptyBitmap) == 0, "Unknown history must not acquire positive bars")
        preferences.set("Heatmap", forKey: "activityChartStyle")
        var heatRows: [ActivityBarData.Day] = []
        for index in 0..<288 {
            let values: [String: Int64] = index % 17 == 0 ? [:] : ["Synthetic model": Int64(index % 50 + 1)]
            let start = now.addingTimeInterval(Double(index - 288) * 300)
            heatRows.append(.init(id: "heat-\(index)", values: values, known: index % 17 != 0, start: start))
        }
        for scheme in [ColorScheme.light, .dark] {
            let heatmap = ActivityDailyChart(breakdown: [:], now: now, days: 1, narrow: true, timelineRows: heatRows, bucketMinutes: 5)
            _ = try render(heatmap.padding(12).frame(width: 304).background(scheme == .dark ? Color.black : Color.white)
                .environment(\.colorScheme, scheme).defaultAppStorage(preferences), name: "activity-heatmap-\(scheme)-280", width: 280)
        }
        try verifyDisplayedCoverage(now: now, preferences: preferences)
        ActivityHeatmapNativeUITests.run()
        try verifySparseReportMarks(now: now)
        try verifySparseHistory(now: now, preferences: preferences)
        try verifyAccountOnlyHistory(now: now)
        try verifyIntraday(now: now, preferences: preferences)
        print("Activity chart synthetic native rendering and displayed-coverage tests passed.")
    }
}
