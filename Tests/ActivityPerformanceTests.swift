import AppKit
import SwiftUI

/// Synthetic native stress check. Report timing rather than asserting machine-dependent latency.
@main struct ActivityPerformanceTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let suite = "AIMeter.ActivityPerformance.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        measureTimelinePreparation(preferences: preferences, now: now)
        measureSparseSections(preferences: preferences, now: now)
        var rows: [ActivityBarData.Day] = []
        for index in 0..<2_160 {
            var values: [String: Int64] = [:]
            for series in 0..<12 { values["Category \(series)"] = Int64((index * (series + 1)) % 120 + 1) }
            rows.append(.init(id: "synthetic-\(index)", values: values, known: index % 11 != 0,
                              start: now.addingTimeInterval(Double(index - 2_160) * 3600)))
        }
        let data = ActivityBarData(rows: rows, colorHistory: [:], now: now, namedSeriesLimit: nil)
        let prepared = ActivityPlotModel(data)
        let hitStart = DispatchTime.now().uptimeNanoseconds
        var checksum = 0
        for index in 0..<10_000 {
            checksum += prepared.index(at: CGPoint(x: index % 760, y: 70), size: CGSize(width: 760, height: 140), heatmap: false) ?? 0
        }
        print("10000 exact bucket hit tests: \(Double(DispatchTime.now().uptimeNanoseconds - hitStart) / 1e6) ms; checksum \(checksum)")
        precondition(data.originalRows.count == 2_160 && data.names.count == 12, "Stress test retains every bucket and category")
        for style in TokenChartStyle.allCases {
            preferences.set(style.rawValue, forKey: "activityChartStyle")
            var measurements: [Double] = []
            var displays: [Double] = []
            var updates: [Double] = []
            var updateLayouts: [Double] = []
            for _ in 0..<5 {
                let start = DispatchTime.now().uptimeNanoseconds
                func root(at date: Date) -> AnyView { AnyView(ActivityDailyChart(breakdown: [:], now: date, days: 90, split: .category,
                                             timelineRows: rows, bucketMinutes: 60)
                    .frame(width: 760).defaultAppStorage(preferences)) }
                let view = NSHostingView(rootView: root(at: now))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 500),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                window.setContentSize(view.fittingSize)
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                measurements.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    fatalError("Native stress chart must render")
                }
                let displayStart = DispatchTime.now().uptimeNanoseconds
                view.cacheDisplay(in: view.bounds, to: bitmap)
                displays.append(Double(DispatchTime.now().uptimeNanoseconds - displayStart) / 1e6)
                for tick in 1...10 {
                    let updateStart = DispatchTime.now().uptimeNanoseconds
                    view.rootView = root(at: now.addingTimeInterval(Double(tick * 15)))
                    view.layoutSubtreeIfNeeded()
                    updateLayouts.append(Double(DispatchTime.now().uptimeNanoseconds - updateStart) / 1e6)
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    updates.append(Double(DispatchTime.now().uptimeNanoseconds - updateStart) / 1e6)
                }
                window.contentView = nil
                window.close()
            }
            measurements.sort()
            displays.sort(); updates.sort(); updateLayouts.sort()
            print("\(style.rawValue) 2160 rows × 12 categories mount+layout: median \(measurements[2]) ms, max \(measurements[4]) ms")
            print("\(style.rawValue) first display: median \(displays[2]) ms; clock refresh+display: median \(updates[updates.count / 2]) ms, max \(updates.last!) ms")
            print("\(style.rawValue) clock update+layout: median \(updateLayouts[updateLayouts.count / 2]) ms, max \(updateLayouts.last!) ms (bitmap capture excluded)")
        }
    }

    /// Include the ActivitySection preparation stage, which a prebuilt-row chart cannot measure.
    @MainActor static func measureTimelinePreparation(preferences: UserDefaults, now: Date) {
        let store = ActivityStore(accounts: AccountCache(preferences: preferences), preferences: preferences, cacheDirectory: nil)
        store.deviceScope = "local"
        let start = burnBucketStart(now.addingTimeInterval(-2159 * 3600), minutes: 60)
        let date = start.addingTimeInterval(2159.5 * 3600)
        var ledger = ActivityLedger()
        for index in 0..<2160 {
            let key = hourKey(start.addingTimeInterval(Double(index) * 3600))
            let values = Dictionary(uniqueKeysWithValues: (0..<12).map { ("Synthetic \($0)", Int64(index + $0 + 1)) })
            ledger.hours[key] = values.values.reduce(0, +)
            ledger.hourModels[key] = values
        }
        let interval = ActivityCoverageInterval(since: start, through: date.addingTimeInterval(-60))
        store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: date,
                   coverage: [.claude: ActivityCoverage(status: "complete", hourly: interval)])
        func prepare(_ cache: ActivityTimelineCache, _ now: Date) -> [ActivityBarData.Day] {
            cache.rows(activity: store, enabled: [.claude], since: start, now: now,
                       minutes: 60, split: .models, fineDetail: false)
        }
        let warm = ActivityTimelineCache()
        let original = prepare(warm, date)
        var coldTimes: [Double] = [], hitTimes: [Double] = []
        for _ in 0..<5 {
            let begin = DispatchTime.now().uptimeNanoseconds
            let rows = prepare(ActivityTimelineCache(), date)
            coldTimes.append(Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e6)
            precondition(rows == original)
        }
        for tick in 1...50 {
            let begin = DispatchTime.now().uptimeNanoseconds
            let rows = prepare(warm, date.addingTimeInterval(Double(tick)))
            hitTimes.append(Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e6)
            precondition(rows == original)
        }
        precondition(warm.constructionCount == 1 && warm.formattedIDCount == 2160,
                     "Timing hits must retain every row without repeating ID formatting")
        coldTimes.sort(); hitTimes.sort()
        print("2160-row preparation, warm source aggregation: full construction median \(coldTimes[2]) ms; clock cache hit median \(hitTimes[25]) ms, max \(hitTimes.last!) ms")
        print("Row cache: \(warm.constructionCount) construction, \(warm.formattedIDCount) formatted IDs across 51 requests (coverage reassessed each request)")
    }

    /// Mount the actual section, including store aggregation, summary completeness,
    /// 371-day calendar and chart preparation. All reports/preferences are synthetic.
    @MainActor static func measureSparseSections(preferences: UserDefaults, now: Date) {
        for days in [1_500, 198_319, 398_319] {
            for known in [false, true] {
                let accounts = AccountCache(preferences: preferences)
                let store = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
                store.deviceScope = "local"; store.rangeDays = 0
                let axis = ActivityDailyAxis(now: now, days: days)
                var ledger = ActivityLedger()
                for (index, tokens) in [(0, Int64(100)), (days / 2, 200), (days - 1, 300)] {
                    ledger.add(day: axis.key(at: index), model: "Synthetic model", TokenCounts(input: tokens))
                    ledger.projects[axis.key(at: index)] = ["Synthetic project": tokens]
                }
                let coverage = ActivityCoverage(status: known ? "complete" : "unknown",
                    daily: known ? .init(since: axis.start, through: now) : nil)
                store.load(local: syntheticDayLedgers([.claude: ledger]), cursor: ActivityLedger(), at: now, coverage: [.claude: coverage])
                for width in [320, 760] {
                    for scheme in [ColorScheme.light, .dark] {
                        for style in TokenChartStyle.allCases {
                            autoreleasepool {
                            preferences.set(style.rawValue, forKey: "activityChartStyle")
                            func root(_ clock: Date) -> AnyView {
                                var section = ActivitySection(activity: store, accounts: accounts, enabled: [.claude], width: CGFloat(width), now: clock, expanded: true)
                                section.usePreferencesForTests(preferences)
                                return AnyView(section.padding(12).frame(width: CGFloat(width + 24))
                                    .environment(\.colorScheme, scheme).defaultAppStorage(preferences))
                            }
                            let start = DispatchTime.now().uptimeNanoseconds
                            let view = NSHostingView(rootView: root(now))
                            view.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 600),
                                                  styleMask: [.borderless], backing: .buffered, defer: false)
                            window.isReleasedWhenClosed = false; window.contentView = view
                            view.layoutSubtreeIfNeeded()
                            window.setContentSize(view.fittingSize); view.frame = NSRect(origin: .zero, size: view.fittingSize)
                            let layout = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                            precondition(view.fittingSize.width <= CGFloat(width + 25))
                            let displayStart = DispatchTime.now().uptimeNanoseconds
                            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                            view.cacheDisplay(in: view.bounds, to: bitmap)
                            let display = Double(DispatchTime.now().uptimeNanoseconds - displayStart) / 1e6
                            let tickStart = DispatchTime.now().uptimeNanoseconds
                            for tick in 1...10 {
                                view.rootView = root(now.addingTimeInterval(Double(tick)))
                                view.layoutSubtreeIfNeeded()
                            }
                            let ticks = Double(DispatchTime.now().uptimeNanoseconds - tickStart) / 1e6
                            print("Full ActivitySection \(days) days / 3 reports / \(known ? "verified" : "unknown") / \(width) / \(scheme) / \(style.rawValue): mount+layout \(layout) ms; bitmap \(display) ms; 10 clock layouts \(ticks) ms")
                            window.contentView = nil; window.close()
                            }
                        }
                    }
                }
            }
        }
    }

}
