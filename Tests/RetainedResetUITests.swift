import AppKit
import SwiftUI
import Combine

private struct RetainedCapacityHost: View {
    @ObservedObject var store: MeterStore
    let planning: AccountPlanningController
    let categories: AccountClassificationStore
    let width: CGFloat
    var expandedDetails = true
    var body: some View {
        CapacityOverview(store: store, width: width, classifications: categories, planning: planning, expandedDetails: expandedDetails)
    }
}

/// Synthetic account data and isolated preferences. No provider reads, scanners,
/// credentials, network calls, or real account data are part of this fixture.
@main enum RetainedResetUITests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func entry(_ id: String, used: Double = 65, minutes: Int? = 300, seconds: Double = 3_600,
                      bucket: String = "main", name: String? = nil) -> UsageEntry {
        .init(id: id, bucketId: bucket, bucketName: bucket,
              window: .init(usedPercent: used, windowDurationMins: minutes,
                            resetsAt: now.addingTimeInterval(seconds).timeIntervalSince1970, periodName: name))
    }
    static func report(_ account: String, provider: Provider, unavailable: Bool = false) -> UsageReport {
        let entries: [UsageEntry]
        if provider == .antigravity {
            entries = [entry(AntigravityUsage.modelID("Synthetic Fast (High)"), used: 20, minutes: nil,
                             seconds: 7_200, bucket: "antigravity", name: "Synthetic Fast (High)"),
                       entry(AntigravityUsage.modelID("Synthetic Reasoning (Thinking)"), used: 75, minutes: nil,
                             seconds: 14_400, bucket: "antigravity", name: "Synthetic Reasoning (Thinking)")]
        } else {
            entries = [entry("main/five"), entry("main/week", used: 25, minutes: 10_080, seconds: 86_400),
                       entry("model/week", used: 50, minutes: 10_080, seconds: 7_200, bucket: "Synthetic model")]
        }
        var report = UsageReport(entries: entries, plan: "Synthetic plan", account: provider == .cursor ? nil : account,
            accountIdentity: provider == .cursor ? ProviderAccountIdentity(cursorSubject: "synthetic-issuer|" + account) : nil)
        report.sourceUnavailable = unavailable
        return report
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared
        let domain = "AIMeter.RetainedResetUI.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let accounts = AccountCache(preferences: preferences)
        let readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { provider in
            (provider, { () async throws -> UsageReport in preconditionFailure("Retained reset fixtures must never read providers") })
        })
        let store = MeterStore(preferences: preferences, readers: readers,
            activity: ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil),
            burn: BurnHistory(url: nil, now: now), officialUpdates: OfficialUpdates(cacheURL: nil),
            sync: SyncClient(ownID: "synthetic-retained-reset-pane", cacheDirectory: nil, clock: { now }, overrides: UserOverrides()),
            overrides: UserOverrides())
        store.enabled = Set(Provider.allCases)
        store.now = now
        let categories = AccountClassificationStore(preferences: preferences)
        for provider in Provider.allCases {
            let current = report("current@example.test", provider: provider)
            let saved = report("saved@example.test", provider: provider, unavailable: provider == .codex || provider == .claude)
            store.meter(provider).report = current; store.meter(provider).updatedAt = now
            categories.set(.work, provider: provider, report: current)
            categories.set(.personal, provider: provider, report: saved)
            switch provider {
            case .codex: store.codexAccounts.record(saved, at: now.addingTimeInterval(-3_600))
            case .claude: store.claudeAccounts.record(saved, at: now.addingTimeInterval(-3_600))
            case .cursor: store.cursorAccounts.record(saved, at: now.addingTimeInterval(-3_600))
            case .antigravity: store.antigravityAccounts.record(saved, at: now.addingTimeInterval(-3_600))
            }
        }
        store.cursorAccounts.markUnavailable([])
        store.antigravityAccounts.markUnavailable()
        try verifyManyDeadlineClockUpdates()
        for dark in [false, true] {
            for width in [196, 280] {
                let account = store.codexAccounts.accounts[0]
                try cachedRow(account: account, width: CGFloat(width), dark: dark)
                try providerSummary(width: CGFloat(width), dark: dark)
                try modelWindows(width: CGFloat(width), dark: dark)
            }
            for width in [280, 760] {
                store.now = now
                try capacity(store: store, categories: categories, preferences: preferences, width: CGFloat(width), dark: dark)
            }
        }
        print("Native retained reset fixtures rendered: cached rows 196/280 and full All plans 280/760 light/dark; current/saved/signed-out, stable tick footprint, exact dates, bounded models and no preference writes on ticking.")
    }

    @MainActor static func host<V: View>(_ view: V, width: CGFloat, dark: Bool) -> (NSWindow, NSHostingView<AnyView>) {
        let root = AnyView(view.frame(width: width, alignment: .leading).padding(8)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light))
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width + 16, height: 1200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
        return (window, host)
    }
    @MainActor static func settle(_ host: NSHostingView<AnyView>, window: NSWindow, width: CGFloat, ready: () -> Bool = { true }) {
        let deadline = Date().addingTimeInterval(5)
        var passes = 0
        repeat {
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            window.setContentSize(size); host.frame = NSRect(origin: .zero, size: size)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02)); passes += 1
        } while (passes < 5 || !ready()) && Date() < deadline
        precondition(ready(), "Retained reset UI must settle within a bounded native fixture")
        precondition(abs(host.fittingSize.width - width - 16) < 1, "Retained reset detail fits the requested width")
    }
    @MainActor static func save(_ host: NSHostingView<AnyView>, _ label: String, width: CGFloat, dark: Bool) throws {
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to:
            URL(fileURLWithPath: ".build/retained-reset-\(label)-\(Int(width))-\(dark ? "dark" : "light").png"))
    }

    @MainActor static func cachedRow(account: CachedAccount, width: CGFloat, dark: Bool) throws {
        let (window, view) = host(CachedAccountRow(account: account, now: now, provider: .codex, forget: {}), width: width, dark: dark)
        defer { window.contentView = nil; window.close() }
        settle(view, window: window, width: width)
        let height = view.fittingSize.height
        try save(view, "cached-future", width: width, dark: dark)
        view.rootView = AnyView(CachedAccountRow(account: account, now: now.addingTimeInterval(3_601), provider: .codex, forget: {})
            .frame(width: width, alignment: .leading).padding(8).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light))
        settle(view, window: window, width: width)
        precondition(abs(view.fittingSize.height - height) < 1, "Passing a reset cannot change a cached hover row's height")
        try save(view, "cached-passed", width: width, dark: dark)
    }
    @MainActor static func verifyManyDeadlineClockUpdates() throws {
        let entries = (1...400).map { index in
            entry("model/\(index)", minutes: nil, seconds: Double(index) * 60, bucket: "model")
        }
        let clock = PassthroughSubject<Date, Never>()
        let (window, view) = host(RetainedProviderResetSummary(entries: entries, modelOnly: true, now: now,
            clock: clock.eraseToAnyPublisher()), width: 280, dark: false)
        defer { window.contentView = nil; window.close() }
        settle(view, window: window, width: 280)
        let height = view.fittingSize.height
        let requests = RetainedResetFormattingProbe.requests
        for minute in 1...100 {
            clock.send(now.addingTimeInterval(Double(minute) * 60))
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            view.layoutSubtreeIfNeeded()
        }
        let tickRequests = RetainedResetFormattingProbe.requests - requests
        precondition(tickRequests > 0 && tickRequests <= 300,
                     "400 deadline clock updates format only selected dates, without revalidating every model")
        precondition(view.fittingSize.height == height, "Deadline selection/count changes keep the collapsed card footprint fixed")
        print("Native 400-deadline summary: 100 ticks, bounded label work and stable height")
    }

    @MainActor static func providerSummary(width: CGFloat, dark: Bool) throws {
        let entries = [entry("main/five"), entry("main/week", minutes: 10_080, seconds: 86_400)]
        func root(_ clock: Date) -> RetainedProviderResetSummary {
            RetainedProviderResetSummary(entries: entries, modelOnly: false, now: clock,
                                         clock: Just(clock).eraseToAnyPublisher())
        }
        let (window, view) = host(root(now), width: width, dark: dark)
        defer { window.contentView = nil; window.close() }
        settle(view, window: window, width: width)
        let height = view.fittingSize.height
        try save(view, "provider-future", width: width, dark: dark)
        view.rootView = AnyView(root(now.addingTimeInterval(3_601)).frame(width: width, alignment: .leading).padding(8)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light))
        settle(view, window: window, width: width)
        precondition(abs(view.fittingSize.height - height) < 1, "Collapsed provider reset summary cannot resize when a reset passes")
        try save(view, "provider-passed", width: width, dark: dark)
    }

    @MainActor static func modelWindows(width: CGFloat, dark: Bool) throws {
        let models = (0..<80).map { entry("model/\($0)", minutes: nil, seconds: Double($0 + 1) * 3_600,
                                       bucket: "model", name: "Synthetic allowance \($0) (Thinking)") }
        let (window, view) = host(RetainedAccountWindows(main: [], models: models, labels: [:], observedAt: now,
            sourceHealthy: false, now: now, clock: Just(now).eraseToAnyPublisher(), modelsExpanded: true), width: width, dark: dark)
        defer { window.contentView = nil; window.close() }
        settle(view, window: window, width: width)
        precondition(view.fittingSize.height < 270, "80 model allowances stay inside a bounded native disclosure")
        try save(view, "models", width: width, dark: dark)
    }
    @MainActor static func capacity(store: MeterStore, categories: AccountClassificationStore, preferences: UserDefaults,
                                    width: CGFloat, dark: Bool) throws {
        let planning = AccountPlanningController()
        let (window, view) = host(RetainedCapacityHost(store: store, planning: planning, categories: categories, width: width), width: width, dark: dark)
        defer { window.contentView = nil; window.close() }
        settle(view, window: window, width: width) { planning.result != nil && !planning.computing }
        precondition(planning.result!.capacity.accountCount == 8, "All four providers retain current and saved identities independently")
        let revision = planning.result!.revision
        let cached = [AccountCache.preferenceKey, "claudeAccountCache", CursorAccountCache.preferenceKey, AntigravityAccountCache.preferenceKey]
            .map { preferences.data(forKey: $0) }
        store.now = now.addingTimeInterval(15)
        settle(view, window: window, width: width) { !planning.computing }
        precondition(planning.result!.revision == revision, "Countdown ticks do not recapture account planning history")
        precondition(cached == [AccountCache.preferenceKey, "claudeAccountCache", CursorAccountCache.preferenceKey, AntigravityAccountCache.preferenceKey]
            .map { preferences.data(forKey: $0) }, "Countdown ticks cannot rewrite retained accounts")
        try save(view, "capacity-current-saved", width: width, dark: dark)
        for provider in Provider.allCases {
            store.meter(provider).report = nil; store.meter(provider).updatedAt = nil; store.meter(provider).error = "Synthetic sign-out"
        }
        settle(view, window: window, width: width) { planning.result!.capacity.accountCount == 4 && !planning.computing }
        try save(view, "capacity-signed-out", width: width, dark: dark)
        let (collapsedWindow, collapsedView) = host(RetainedCapacityHost(store: store, planning: planning, categories: categories,
            width: width, expandedDetails: false), width: width, dark: dark)
        defer { collapsedWindow.contentView = nil; collapsedWindow.close() }
        settle(collapsedView, window: collapsedWindow, width: width) { !planning.computing }
        precondition(collapsedView.fittingSize.height < view.fittingSize.height,
                     "Default collapsed provider details keep account reset summaries without mounting every account row")
        try save(collapsedView, "capacity-collapsed-signed-out", width: width, dark: dark)
        // Restore the fixture's current rows for the next appearance/width.
        for provider in Provider.allCases {
            store.meter(provider).report = report("current@example.test", provider: provider)
            store.meter(provider).updatedAt = now; store.meter(provider).error = nil
        }
    }
}
