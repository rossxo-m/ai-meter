import AppKit
import SwiftUI

/// Isolated synthetic quota history: no provider reads, scanners, canonical caches or network.
@main enum BurnHydrationUITests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor static func main() throws {
        _ = NSApplication.shared
        for state in [BurnHistory.HydrationState.loading, .failed] {
            for width in [CGFloat(280), 760] {
                for dark in [false, true] { try render(state: state, width: width, dark: dark) }
            }
        }
        print("Native hydration states: loading/failure/retry, narrow/wide light/dark and unchanged quota/read time passed")
    }

    @MainActor static func render(state: BurnHistory.HydrationState, width: CGFloat, dark: Bool) throws {
        let domain = "AIMeter.HydrationUI.Synthetic.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: domain)!
        defer { prefs.removePersistentDomain(forName: domain) }
        let history = BurnHistory(evidenceForTests: BurnEvidence(samples: [:], cadence: [:], hydrationState: state))
        let activity = ActivityStore(accounts: AccountCache(preferences: prefs), preferences: prefs, cacheDirectory: nil)
        let readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { provider in
            (provider, { () async throws -> UsageReport in preconditionFailure("Native hydration must never read providers") })
        })
        let store = MeterStore(preferences: prefs, readers: readers, activity: activity, burn: history,
            officialUpdates: OfficialUpdates(cacheURL: nil), sync: SyncClient(ownID: "synthetic-hydration", cacheDirectory: nil),
            overrides: UserOverrides())
        store.enabled = [.codex]; store.now = now
        let report = UsageReport(entries: [.init(id: "main/session", bucketId: "main", bucketName: "Main",
            window: .init(usedPercent: 35, windowDurationMins: 300, resetsAt: now.addingTimeInterval(7_200).timeIntervalSince1970))],
            plan: "Synthetic", account: "fixture@example.test")
        store.meter(.codex).report = report; store.meter(.codex).updatedAt = now
        let planning = AccountPlanningController()
        let root = AnyView(CapacityOverview(store: store, width: width, classifications: AccountClassificationStore(preferences: prefs),
            planning: planning).padding(12).frame(width: width + 24)
            .background(Color(nsColor: .windowBackgroundColor)).defaultAppStorage(prefs)
            .environment(\.colorScheme, dark ? .dark : .light))
        let view = NSHostingView(rootView: root)
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 1000),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.contentView = nil; window.close() }
        func settle(until done: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            var passes = 0
            repeat {
                view.layoutSubtreeIfNeeded()
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                window.setContentSize(view.fittingSize)
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                passes += 1
            } while (passes < 20 || !done()) && Date() < deadline
            precondition(done(), "The synthetic hydration pane must finish planning within its bounded native fixture")
        }
        func save(_ label: String) throws {
            precondition(abs(view.fittingSize.width - width - 24) < 1, "Hydration notice fits the panel width")
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to:
                URL(fileURLWithPath: ".build/burn-hydration-\(label)-\(Int(width))-\(dark ? "dark" : "light").png"))
        }
        settle { planning.result != nil && !planning.computing }
        precondition(planning.result != nil && planning.result?.capacity.feasibleHours == nil,
                     "Unavailable history cannot establish measured active-use capacity")
        try save(state.status)
        if state == .failed {
            let beforeRetry = planning.result!.revision
            history.retryHydration(now: now)
            settle { history.hydrationState == .ready && !planning.computing
                && planning.result.map { $0.revision > beforeRetry } == true }
            precondition(history.hydrationState == .ready, "Explicit retry publishes its result to the mounted view")
            precondition(store.meter(.codex).updatedAt == now && store.meter(.codex).report?.entries == report.entries,
                         "Retry never creates a provider read or changes quota")
            try save("retry-ready")
        }
    }
}
