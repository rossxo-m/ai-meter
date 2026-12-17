import AppKit
import SwiftUI

@main
struct PanelDensityTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let suite = "AIMeter.PanelDensity.Synthetic"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let activity = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil,
                                     readCodexUsage: { throw URLError(.notConnectedToInternet) })
        let updates = OfficialUpdates(cacheURL: nil, fetch: { _ in throw URLError(.notConnectedToInternet) })
        let store = MeterStore(preferences: preferences, activity: activity, burn: BurnHistory(url: nil), officialUpdates: updates)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        store.now = now
        store.showActivity = true
        store.enabled = Set(Provider.allCases)
        func report(_ account: String, used: Double = 37) -> UsageReport {
            UsageReport(entries: [
                UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
                    window: RateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: now.addingTimeInterval(7200).timeIntervalSince1970)),
                UsageEntry(id: "main/week", bucketId: "main", bucketName: "Main",
                    window: RateLimitWindow(usedPercent: 52, windowDurationMins: 10080, resetsAt: now.addingTimeInterval(345600).timeIntervalSince1970)),
                UsageEntry(id: "model/week", bucketId: "model", bucketName: "Reasoning model",
                    window: RateLimitWindow(usedPercent: nil, windowDurationMins: 10080, resetsAt: nil))
            ], plan: "Pro", accountType: "team", workspace: "Synthetic workspace", account: account)
        }
        for provider in [Provider.codex, .claude, .cursor] {
            store.meter(provider).report = report("\(provider.rawValue)@example.test")
            store.meter(provider).updatedAt = now
        }
        store.meter(.cursor).error = "Could not read usage. Showing the last saved reading."
        store.meter(.antigravity).error = "Open the app to read usage."
        store.codexAccounts.record(report("saved@example.test", used: 75), at: now.addingTimeInterval(-1200))
        var ledger = ActivityLedger()
        ledger.add(day: dayKey(now), model: "synthetic-model", TokenCounts(input: 2400, output: 1200))
        activity.load(local: syntheticDayLedgers([.codex: ledger, .claude: ActivityLedger()]), cursor: ActivityLedger(), at: now)
        let empty = ActivityBarData(breakdown: [:], now: now, days: 30)
        precondition(empty.summary == "No report", "Unknown compact activity cannot appear as zero tokens")
        precondition(!empty.complete && empty.rows.allSatisfy { !$0.known }, "Unreported days remain unknown")

        Task { await activity.refreshCodexHistory() }
        for _ in 0..<30 where activity.codexHistoryError == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let compact = CompactActivitySummary(activity: activity, enabled: store.enabled, now: now, width: 600, showDetails: {})
        precondition(compact.coverageProblems.contains { $0.contains("Codex account history") },
                     "Compact must retain account-history refresh failures alongside observed activity")
        activity.deviceScope = "peer:unavailable-synthetic-device"
        precondition(compact.coverageProblems.contains { $0.contains("selected device is unavailable") },
                     "An unavailable selected device must not appear as an empty verified source")
        activity.deviceScope = "all"

        try FileManager.default.createDirectory(atPath: ".build/density-after", withIntermediateDirectories: true)
        var heights: [Density: CGFloat] = [:]
        for density in Density.allCases {
            // Expanded cards keep account and model lists behind popovers, as the panel grid does.
            let provider = ProviderColumn(meter: store.meter(.codex), accounts: store.codexAccounts, density: density)
                .environment(\.inlineHoverDetails, false)
            heights[density] = try render(AnyView(provider.padding(14)), name: "provider-\(density.rawValue)", dark: false).height
            for available in [CGSize(width: 640, height: 480), CGSize(width: 1440, height: 900)] {
                let layout = MeterPanelLayout(density: density, providerCount: 4, availableSize: available)
                precondition(layout.contentWidth + 22 <= available.width)
                precondition(layout.maxContentHeight + 70 <= available.height)
                if density == .compact {
                    precondition(layout.columnCount == 1 && layout.contentWidth <= 380,
                                 "Compact stays a tight single-column popover list")
                } else if density == .standard {
                    precondition(layout.columnCount == 2 && layout.contentWidth <= 600,
                                 "Standard stays a balanced 2-column popover, not a full-width wall")
                } else if available.width == 640 {
                    precondition(layout.columnCount == 2, "Expanded providers wrap on narrow screens")
                }
                store.density = density
                for dark in [false, true] {
                    let name = "panel-\(density.rawValue)-\(Int(available.width))-\(dark ? "dark" : "light")"
                    let size = try render(AnyView(MeterPanel(store: store, staticPreview: true, availableSize: available)), name: name, dark: dark)
                    precondition(size.width <= available.width && size.height <= available.height,
                                 "The whole panel, including header and margins, must fit the available display: \(name) \(size)")
                    if density == .standard && available.width >= 1440 {
                        precondition(size.width <= 640 && size.height <= 640,
                                     "Standard must naturally stay compact without dead whitespace or full-screen sprawl: \(size)")
                    }
                }
            }
        }
        precondition(heights[.standard]! > heights[.compact]! + 20, "Standard shows richer secondary-window detail")
        // Expanded adds inline pace, model and account rows, but at the narrowest card width it must
        // stay scannable rather than taller than the old single-column sprawl.
        precondition(heights[.expanded]! <= 380,
                     "Expanded shows pace/model/account detail inline within a bounded card: \(heights[.expanded]!)")
        for count in [0, 1, 2, 3, 4] {
            store.enabled = Set(Provider.allCases.prefix(count))
            store.density = .standard
            let available = CGSize(width: 640, height: 480)
            let size = try render(AnyView(MeterPanel(store: store, staticPreview: true, availableSize: available)),
                                  name: "providers-\(count)", dark: false)
            precondition(size.width <= available.width && size.height <= available.height)
        }
        store.enabled = Set(Provider.allCases)
        store.density = .standard
        let quotaSize = try render(AnyView(MeterPanel(store: store, staticPreview: true, availableSize: CGSize(width: 1440, height: 900), initialSection: .quotaHistory)),
                                   name: "standard-quota-history", dark: false)
        precondition(quotaSize.width <= 640 && quotaSize.height <= 640,
                     "Standard Quota history tab must stay compact without stacked planning/burn sprawl: \(quotaSize)")
        store.showActivity = false
        _ = try render(AnyView(MeterPanel(store: store, staticPreview: true, availableSize: CGSize(width: 1440, height: 900))),
                       name: "standard-activity-hidden", dark: false)

        // Expanded model glance: a used-up model surfaces first wherever the provider lists it, and
        // unknown usage sorts last instead of reading as headroom.
        let models: [UsageEntry] = (0..<18).map { index in
            let used: Double? = index == 5 ? nil : (index == 13 ? 100 : Double(index * 3))
            let end = now.timeIntervalSince1970 + 3600 * Double(index + 1)
            let window = RateLimitWindow(usedPercent: used, windowDurationMins: nil, resetsAt: end,
                                         periodName: "Model \(index)")
            return UsageEntry(id: "antigravity/model-\(index)", bucketId: "antigravity",
                              bucketName: "Synthetic model \(index)", window: window)
        }
        let ordered = ProviderColumn.limitingOrder(models, now: now)
        precondition(ordered.first?.id == "antigravity/model-13", "An exhausted model is the first inline row, not hidden at its list position")
        precondition(ordered.dropFirst().first?.id == "antigravity/model-17", "Known models follow by least remaining")
        precondition(ordered.last?.id == "antigravity/model-5", "Unknown model usage sorts last")
        precondition(Set(ordered.map(\.id)) == Set(models.map(\.id)), "Ordering never drops a model")

        func resetTime(_ interval: Double?, used: Double? = 10) -> String {
            let window = RateLimitWindow(usedPercent: used, windowDurationMins: 300,
                                         resetsAt: interval.map { now.timeIntervalSince1970 + $0 })
            return CompactWindowRow.resetTime(window, now: now)
        }
        precondition(resetTime(1) == "1m" && resetTime(60 * 61) == "1h 1m")
        precondition(resetTime(7200) == "2h" && resetTime(86400 + 7200) == "1d 2h")
        precondition(resetTime(0) == "Pending" && resetTime(-1) == "Pending")
        precondition(resetTime(nil, used: 0) == "Unused" && resetTime(nil) == "—")
        precondition(resetTime(.greatestFiniteMagnitude) == "—")

        // Account glance amounts keep known, last-known, unconfirmed, unknown and never-read distinct.
        func glance(used: Double?, resetIn: Double?, observedAgo: Double, healthy: Bool = true, neverRead: Bool = false) -> String {
            let reading = RetainedResetPresentation(usedPercent: used, resetsAt: resetIn.map { now.addingTimeInterval($0).timeIntervalSince1970 },
                                                    windowDurationMins: 300, observedAt: neverRead ? nil : now.addingTimeInterval(-observedAgo),
                                                    sourceHealthy: healthy, now: now)
            return AccountGlanceRow.amount(reading, neverRead: neverRead, resetsAt: resetIn.map { now.addingTimeInterval($0).timeIntervalSince1970 }, now: now)
        }
        precondition(glance(used: 37, resetIn: 7200, observedAgo: 60) == "63% left")
        precondition(glance(used: 37, resetIn: 7200, observedAgo: 1200) == "63% saved", "An old reading is never shown as current")
        precondition(glance(used: 100, resetIn: 7200, observedAgo: 60) == "0% left · 2 h 0 min", "A used-up account shows when it returns")
        precondition(glance(used: 100, resetIn: 7200, observedAgo: 1200) == "0% saved",
                     "An old snapshot cannot promise a reset countdown")
        precondition(glance(used: 37, resetIn: -60, observedAgo: 1200) == "Unconfirmed", "A passed reset needs another read")
        precondition(glance(used: nil, resetIn: 7200, observedAgo: 60) == "Unknown")
        precondition(glance(used: nil, resetIn: nil, observedAgo: 0, neverRead: true) == "Never read")
        var saved = store.codexAccounts.accounts[0]
        saved.updatedAt = now
        let healthy = AccountGlanceRow.summary(saved, now: now)
        precondition(healthy.reading.currentUsageKnown && healthy.reading.reportedUsed == 75)
        precondition(!AccountGlanceRow.summary(saved, now: now, loginError: "Offline").reading.currentUsageKnown)
        let expired = RateLimitWindow(usedPercent: 10, windowDurationMins: 300, resetsAt: now.timeIntervalSince1970 - 1)
        saved.entries[0] = UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main", window: expired)
        precondition(AccountGlanceRow.summary(saved, now: now).reading.state == .unconfirmed,
                     "An expired five-hour limit cannot be hidden by the weekly balance")

        for n in [2, 3, 4] {
            let wide = MeterPanelLayout(density: .expanded, providerCount: n,
                                        availableSize: CGSize(width: 1440, height: 900), showActivity: true)
            let narrow = MeterPanelLayout(density: .expanded, providerCount: n,
                                          availableSize: CGSize(width: 640, height: 480), showActivity: true)
            precondition(wide.contentWidth >= MeterPanelLayout.pairedChartWidth && wide.contentWidth <= 1060)
            precondition(narrow.contentWidth <= 584, "Chart pairing must respect available width")
        }

        // Masonry: a short card stacks under the shortest column instead of leaving one empty.
        let packed = ProviderMasonry.pack(heights: [400, 380, 150, 80], columns: 3, columnWidth: 345, spacing: 12)
        precondition(ProviderMasonry.preferredIndex([(320, 82), (326, 12), (530, 4)], spacing: 12) == 1,
                     "A short status card shares a column when the total heights are nearly equal")
        precondition(ProviderMasonry.preferredIndex([(380, 58), (430, 0)], spacing: 12) == 0,
                     "Packing the cards cannot push the plots below the fold")
        precondition(packed[3].minX == 2 * 357 && packed[3].minY == 162 && (packed.map(\.maxY).max() ?? 0) == 400,
                     "The fourth card fills the gap under the shortest column: \(packed)")

        // Busy accounts and models (4 Codex, 6 Claude, 18 Antigravity models): the provider grid
        // must leave both chart plots inside the initial Expanded viewport.
        for index in 0..<2 {
            store.codexAccounts.record(report("codex-saved-\(index)@example.test", used: Double(20 + index * 30)),
                                       at: now.addingTimeInterval(-1300 - Double(index) * 60))
        }
        store.claudeAccounts.record(report("claude-exhausted@example.test", used: 100), at: now.addingTimeInterval(-1200))
        for index in 0..<4 {
            store.claudeAccounts.record(report("claude-saved-\(index)@example.test", used: Double(10 + index * 20)),
                                        at: now.addingTimeInterval(-1300 - Double(index) * 60))
        }
        store.meter(.antigravity).error = nil
        store.meter(.antigravity).report = UsageReport(entries: models, plan: "Pro", account: "antigravity@example.test")
        store.meter(.antigravity).updatedAt = now
        store.showActivity = true
        store.density = .expanded
        let grid = ProviderMasonry(maxColumns: 4, spacing: MeterPanelLayout.columnGap) {
            ForEach(store.activeMeters) { meter in
                ProviderColumn(meter: meter, accounts: meter.provider == .codex ? store.codexAccounts : (meter.provider == .claude ? store.claudeAccounts : nil),
                               density: .expanded, flexibleWidth: true)
            }
        }.frame(width: 1060).environment(\.inlineHoverDetails, false)
        let gridSize = try render(AnyView(grid), name: "expanded-grid-dense", dark: false)
        precondition(gridSize.height <= 450,
                     "Dense Expanded cards must leave both chart plots in the initial 1088×870 panel: grid \(gridSize)")
        for available in [CGSize(width: 1440, height: 900), CGSize(width: 640, height: 480)] {
            for dark in [false, true] {
                let name = "panel-expanded-dense-\(Int(available.width))-\(dark ? "dark" : "light")"
                let size = try render(AnyView(MeterPanel(store: store, staticPreview: true, availableSize: available)), name: name, dark: dark)
                precondition(size.width <= available.width && size.height <= available.height, "Dense Expanded fits the display: \(name) \(size)")
                if available.width == 1440 {
                    precondition(size.width <= 1088 && size.height <= 870, "Dense Expanded keeps the 1088×870 footprint: \(size)")
                }
            }
        }
        print("Density regression checks passed: compact/standard/expanded content, missing activity, 0–4 providers, narrow-screen wrapping, bounded panels, dense Expanded accounts/models, limiting-model order, account glance states, masonry packing, light/dark synthetic renders.")
    }

    @MainActor private static func render(_ content: AnyView, name: String, dark: Bool) throws -> CGSize {
        let view = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light)
            .background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.sizingOptions = [.intrinsicContentSize]
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1, height: 1),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        var previous = CGSize.zero
        var stable = 0
        for _ in 0..<20 {
            view.layoutSubtreeIfNeeded()
            let fitting = view.fittingSize
            let size = CGSize(width: ceil(fitting.width), height: ceil(fitting.height))
            precondition(size.width > 0 && size.height > 0)
            window.setContentSize(size)
            view.frame = NSRect(origin: .zero, size: size)
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            stable = size == previous ? stable + 1 : 0
            previous = size
            if stable >= 3 { break }
        }
        view.layoutSubtreeIfNeeded()
        precondition(abs(view.fittingSize.width - view.bounds.width) < 1 && abs(view.fittingSize.height - view.bounds.height) < 1,
                     "Capture uses the settled viewport")
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/density-after/\(name).png"))
        return view.bounds.size
    }
}
