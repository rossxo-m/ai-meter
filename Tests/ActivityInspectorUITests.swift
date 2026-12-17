import AppKit
import SwiftUI

private final class InspectorScrollDriver: ObservableObject {
    @Published var target: String?
}

private struct InspectorScrollFixture: View {
    let chart: ActivityDailyChart
    @ObservedObject var driver: InspectorScrollDriver
    var body: some View {
        ScrollViewReader { proxy in
            chart.onChange(of: driver.target) { target in
                if let target { proxy.scrollTo(target, anchor: .bottom) }
            }
        }
    }
}

extension ActivityChartUITests {
    @MainActor static func verifyInspectorReadoutHeight() throws {
        let now = ISO8601DateFormatter().date(from: "2026-10-12T16:55:00Z")!
        let suite = "AIMeter.Inspector.Readout.\(UUID().uuidString)", prefs = UserDefaults(suiteName: suite)!
        defer {
            prefs.removePersistentDomain(forName: suite)
            ActivityDailyChart.initialSelectionForTests = nil
            ActivityDailyChart.initialHoverForTests = nil
        }
        for minutes in [5, 60, 1440] {
            let rows = [
                ActivityBarData.Day(id: minutes == 1440 ? "2026-10-11" : "few", values: ["Synthetic series": 1],
                                    known: false, start: minutes == 1440 ? nil : now.addingTimeInterval(-Double(minutes) * 60)),
                ActivityBarData.Day(id: minutes == 1440 ? "2026-10-12" : "many", values: ["Synthetic series": 3_500_000],
                                    known: false, start: minutes == 1440 ? nil : now)
            ]
            for style in ["Bars", "Lines", "Heatmap"] {
                prefs.set(style, forKey: "activityChartStyle")
                for width in [280, 760] {
                    var heights = [Int](), plotTops = [Double]()
                    let selections: [(name: String, pin: DayKey?, hover: Int?)] = [
                        ("unselected", nil, nil), ("hover-first", nil, 0), ("hover-next", nil, 1),
                        ("pin-first", rows[0].id, nil), ("pin-next", rows[1].id, nil)
                    ]
                    for selection in selections {
                        ActivityDailyChart.initialSelectionForTests = selection.pin
                        ActivityDailyChart.initialHoverForTests = selection.hover
                        let chart = ActivityDailyChart(breakdown: [dayKey(now): ["Synthetic series": 1]], now: now,
                            days: 2, narrow: width < 600, timelineRows: rows, bucketMinutes: minutes)
                        let bitmap = try render(chart.padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                            .environment(\.colorScheme, .light).defaultAppStorage(prefs),
                            name: "activity-readout-\(minutes)-\(style)-\(width)-\(selection.name)", width: width)
                        heights.append(bitmap.pixelsHigh)
                        plotTops.append(firstPlotBlueRow(bitmap, width: width))
                    }
                    precondition(heights.max()! == heights.min()!, "Entering hover, changing buckets or pinning must not resize the chart: \(minutes), \(style), \(width), \(heights)")
                    precondition(plotTops.max()! - plotTops.min()! <= 1,
                                 "Selecting or changing a bucket must not move the plot: \(minutes), \(style), \(width), \(plotTops)")
                }
            }
        }
    }

    static func firstPlotBlueRow(_ bitmap: NSBitmapImageRep, width: Int) -> Double {
        let scale = Double(bitmap.pixelsWide) / Double(width + 24)
        for y in Int(35 * scale)..<min(bitmap.pixelsHigh, Int(220 * scale)) {
            var count = 0
            for x in Int(12 * scale)..<Int(Double(width + 12) * scale) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.blueComponent - color.redComponent > 0.2 && color.blueComponent - color.greenComponent > 0.1 { count += 1 }
            }
            if count >= 2 { return Double(y) / scale }
        }
        preconditionFailure("Synthetic blue plot must be present in the native render")
    }

    @MainActor static func verifySparseBucketGaps() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for width in [280, 760] {
            let count = 1500, active = count / 2
            let rows = (0..<count).map {
                ActivityBarData.Day(id: "sparse-\($0)", values: $0 == active ? ["Synthetic series": 100] : [:], known: false)
            }
            let data = ActivityBarData(rows: rows, colorHistory: [:], now: now)
            let plot = ActivityDailyChart.plotForTests(data).frame(height: 140).padding(12)
                .frame(width: CGFloat(width + 24)).background(Color.white).environment(\.colorScheme, .light)
            let bitmap = try render(plot, name: "activity-sparse-gap-\(width)", width: width)
            let scale = Double(bitmap.pixelsWide) / Double(width + 24)
            let stride = Double(width) / Double(count)
            let firstUnknownPixel = Int(ceil((12 + Double(active + 1) * stride) * scale))
            let y = Int((12 + 35) * scale)
            let gapEnd = Int(floor((12 + Double(active + 4) * stride) * scale))
            func isColored(_ x: Int) -> Bool {
                let c = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                let components = [c.redComponent, c.greenComponent, c.blueComponent]
                return components.max()! - components.min()! > 0.03
            }
            let activeStart = Int(floor((12 + Double(active) * stride) * scale))
            precondition((activeStart..<firstUnknownPixel).contains(where: isColored),
                         "The isolated active bucket must remain visible at subpixel widths")
            var coloredGapPixels = 0
            for x in firstUnknownPixel...max(firstUnknownPixel, gapEnd) {
                if isColored(x) { coloredGapPixels += 1 }
            }
            precondition(coloredGapPixels == 0, "An active dense bar must not paint neighboring unknown buckets; saw \(coloredGapPixels) pixels")
        }
    }

    @MainActor static func verifyInspectorZeroReports() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let suite = "AIMeter.Inspector.Zero.\(UUID().uuidString)", prefs = UserDefaults(suiteName: suite)!
        defer {
            prefs.removePersistentDomain(forName: suite)
            ActivityDailyChart.initialSelectionForTests = nil
            ActivityDailyChart.inspectorRowAppearedForTests = nil
        }
        prefs.set("Bars", forKey: "activityChartStyle")
        for known in [true, false] {
            for hasReport in [true, false] {
                let row = ActivityBarData.Day(id: "selected", values: hasReport ? ["Synthetic zero model": 0] : [:], known: known, start: now)
                let expected = !hasReport && !known ? "No report" : known ? "0 tokens" : "0 observed tokens"
                precondition(row.tokenReadout == expected, "Explicit zero and missing reports stay distinct")
                if hasReport && !known {
                    let data = ActivityBarData(rows: [row], colorHistory: [:], now: now)
                    precondition(data.summary == "0 observed tokens", "A reported zero is not a missing report in the range summary")
                }
                for width in [280, 760] {
                    var appeared = Set<String>()
                    ActivityDailyChart.initialSelectionForTests = row.id
                    ActivityDailyChart.inspectorRowAppearedForTests = { appeared.insert($0) }
                    let chart = ActivityDailyChart(breakdown: [:], now: now, days: 1, narrow: width < 600,
                                                  timelineRows: [row], bucketMinutes: 5)
                    let bitmap = try render(chart.padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                        .environment(\.colorScheme, .light).defaultAppStorage(prefs),
                                   name: "activity-zero-inspector-\(known)-\(hasReport)-\(width)", width: width)
                    precondition(appeared.contains("Synthetic zero model") == hasReport,
                                 "Native inspector must retain an explicitly reported zero contributor")
                    if !known && width == 280 {
                        var orangeRows = Set<Int>()
                        for y in 0..<bitmap.pixelsHigh {
                            for x in 0..<bitmap.pixelsWide {
                                let c = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                                if c.redComponent - c.greenComponent > 0.25 && c.greenComponent - c.blueComponent > 0.2 {
                                    orangeRows.insert(y); break
                                }
                            }
                        }
                        let scale = Double(bitmap.pixelsWide) / Double(width + 24)
                        let extent = (orangeRows.max() ?? 0) - (orangeRows.min() ?? 0)
                        precondition(Double(extent) > 14 * scale, "The narrow partial-coverage explanation must wrap instead of truncating")
                    }
                }
            }
        }
    }

    @MainActor static func verifyInspectorSelectionHeight() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let values = Dictionary(uniqueKeysWithValues: (0..<40).map { ("Synthetic model \($0)", Int64(4000 - $0)) })
        let rows = [ActivityBarData.Day(id: "few", values: ["Synthetic model 0": 0], known: true, start: now.addingTimeInterval(-300)),
                    ActivityBarData.Day(id: "many", values: values, known: true, start: now)]
        let suite = "AIMeter.Inspector.Height.\(UUID().uuidString)", prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite); ActivityDailyChart.initialSelectionForTests = nil }
        for width in [280, 760] {
            var heights = [Int]()
            for pin in ["few", "many"] {
                ActivityDailyChart.initialSelectionForTests = pin
                let chart = ActivityDailyChart(breakdown: [:], now: now, days: 1, narrow: width < 600,
                                              timelineRows: rows, bucketMinutes: 5)
                let bitmap = try render(chart.padding(12).frame(width: CGFloat(width + 24)).background(Color.white)
                    .environment(\.colorScheme, .light).defaultAppStorage(prefs),
                                       name: "activity-inspector-height-\(pin)-\(width)", width: width)
                heights.append(bitmap.pixelsHigh)
            }
            precondition(heights[0] == heights[1], "Changing contributor count must not resize the selected chart; saw \(heights)")
        }
    }

    @MainActor static func verifyInspectorTail() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let values = Dictionary(uniqueKeysWithValues: (0..<40).map {
            ("Synthetic contributor \($0) with a complete readable model name", Int64(9_876_543_210_000 - $0))
        })
        let tail = "Synthetic contributor 39 with a complete readable model name"
        let row = ActivityBarData.Day(id: "selected", values: values, known: false, start: now)
        let suite = "AIMeter.Inspector.Tail.\(UUID().uuidString)", prefs = UserDefaults(suiteName: suite)!
        defer {
            prefs.removePersistentDomain(forName: suite)
            ActivityDailyChart.initialSelectionForTests = nil
            ActivityDailyChart.inspectorRowAppearedForTests = nil
        }
        prefs.set("Lines", forKey: "activityChartStyle")
        for width in [280, 760] {
            var appeared = Set<String>()
            ActivityDailyChart.initialSelectionForTests = row.id
            ActivityDailyChart.inspectorRowAppearedForTests = { appeared.insert($0) }
            let driver = InspectorScrollDriver()
            let chart = ActivityDailyChart(breakdown: [:], now: now, days: 1, narrow: width < 600,
                                          timelineRows: [row], bucketMinutes: 5)
            let fixture = InspectorScrollFixture(chart: chart, driver: driver).padding(12)
                .frame(width: CGFloat(width + 24)).background(Color.white)
                .environment(\.colorScheme, .light).defaultAppStorage(prefs)
            let view = NSHostingView(rootView: fixture)
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 600),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = view; window.orderBack(nil)
            defer { window.contentView = nil; window.close() }
            func settle() {
                for _ in 0..<10 {
                    view.layoutSubtreeIfNeeded(); window.setContentSize(view.fittingSize)
                    view.frame = NSRect(origin: .zero, size: view.fittingSize); window.displayIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                }
            }
            settle()
            precondition(appeared.count > 0 && !appeared.contains(tail), "The inspector initially shows a viewport, not all contributors")
            let initialHeight = view.fittingSize.height
            driver.target = tail; settle()
            precondition(appeared.contains(tail), "Every recorded contributor beyond the chart's ranked series remains reachable")
            precondition(abs(view.fittingSize.height - initialHeight) < 1, "Inspector scrolling must not resize the chart")
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!; view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: ".build/activity-inspector-tail-\(width).png"))
            print("Native inspector \(width): final contributor reachable; chart height stable.")
        }
    }
}
