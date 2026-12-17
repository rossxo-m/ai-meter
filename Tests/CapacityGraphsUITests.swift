import AppKit
import SwiftUI
import Combine

@MainActor private final class CapacityLifecycleDriver: ObservableObject {
    @Published var scope: AccountPlanningModel.Scope = .all
    @Published var redraw = 0
}

private struct CapacityLifecycleHost: View {
    @ObservedObject var store: MeterStore
    @ObservedObject var driver: CapacityLifecycleDriver
    let controller: AccountPlanningController
    let categories: AccountClassificationStore
    let width: CGFloat
    var body: some View {
        CapacityOverview(store: store, width: width, classifications: categories,
                         planning: controller, scope: $driver.scope)
            .accessibilityValue("Lifecycle redraw \(driver.redraw)")
    }
}

@main
struct CapacityGraphsUITests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let preferences = UserDefaults(suiteName: "AIMeter.GroupedGraphs.Synthetic")!
        preferences.removePersistentDomain(forName: "AIMeter.GroupedGraphs.Synthetic")
        defer { preferences.removePersistentDomain(forName: "AIMeter.GroupedGraphs.Synthetic") }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let accounts = AccountCache(preferences: preferences)
        let readers: [Provider: () async throws -> UsageReport] = Dictionary(uniqueKeysWithValues: Provider.allCases.map { provider in
            (provider, { () async throws -> UsageReport in preconditionFailure("Native account fixtures must never read providers") })
        })
        let store = MeterStore(preferences: preferences, readers: readers,
            activity: ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil),
            burn: BurnHistory(url: nil), officialUpdates: OfficialUpdates(cacheURL: nil),
            sync: SyncClient(ownID: "synthetic-account-pane", cacheDirectory: nil, clock: { now }, overrides: UserOverrides()),
            overrides: UserOverrides())
        store.now = now
        store.enabled = Set(Provider.allCases)
        func report(_ account: String, workspace: String? = nil, used: Double, plan: String = "Pro") -> UsageReport {
            UsageReport(entries: [
                UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
                    window: RateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: now.addingTimeInterval(7200).timeIntervalSince1970)),
                UsageEntry(id: "main/week", bucketId: "main", bucketName: "Main",
                    window: RateLimitWindow(usedPercent: used / 2, windowDurationMins: 10080, resetsAt: now.addingTimeInterval(86400).timeIntervalSince1970))
            ], plan: plan, accountType: workspace == nil ? nil : "team", workspace: workspace, account: account)
        }
        for (provider, account, workspace, used, age) in [
            (Provider.codex, "personal@example.test", "Personal", 40.0, 0.0),
            (.codex, "work@example.test", "Studio", 90.0, 0.0),
            (.claude, "shared@example.test", "North team", 60.0, 0.0),
            (.claude, "shared@example.test", "South team", 80.0, 7200.0)
        ] {
            let observedAt = now.addingTimeInterval(-age)
            for minutes in stride(from: 240, through: 0, by: -5) {
                let reading = report(account, workspace: workspace, used: max(0, used - Double(minutes) / 2))
                store.burn.record(provider, report: reading, at: observedAt.addingTimeInterval(-Double(minutes) * 60))
            }
            let reading = report(account, workspace: workspace, used: used)
            let cache = provider == .codex ? store.codexAccounts : store.claudeAccounts
            cache.record(reading, at: observedAt)
            if age == 0 {
                store.meter(provider).report = reading
                store.meter(provider).updatedAt = now
            }
        }
        store.meter(.cursor).error = "Usage unavailable"
        try verifyFullPaneLifecycle(store: store, preferences: preferences, now: now)
        for width in [280, 760, 1031] {
            for dark in [false, true] {
                let view = NSHostingView(rootView: CapacityOverview(store: store, width: CGFloat(width), classifications: AccountClassificationStore(preferences: preferences))
                    .padding(12).background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light))
                view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 1000),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                for _ in 0..<5 {
                    view.layoutSubtreeIfNeeded()
                    let size = view.fittingSize
                    window.setContentSize(size)
                    view.frame = NSRect(origin: .zero, size: size)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                }
                precondition(abs(view.fittingSize.width - CGFloat(width + 24)) < 1, "Graphs and grouped cards must fit the panel width")
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/grouped-accounts-\(width)-\(dark ? "dark" : "light").png"))
                window.contentView = nil
                window.close()
            }
        }
        print("Grouped account graph UI rendered at narrow, standard and expanded widths in light and dark appearances.")
    }

    @MainActor private static func verifyFullPaneLifecycle(store: MeterStore, preferences: UserDefaults, now: Date) throws {
        let controller = AccountPlanningController(), driver = CapacityLifecycleDriver()
        let categories = AccountClassificationStore(preferences: preferences)
        let width: CGFloat = 760
        let host = NSHostingView(rootView: CapacityLifecycleHost(store: store, driver: driver,
            controller: controller, categories: categories, width: width).padding(12))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 1200),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        var layoutWall = 0.0
        func settle(until done: () -> Bool = { true }) {
            let deadline = Date().addingTimeInterval(5)
            var passes = 0
            repeat {
                let start = Date()
                host.layoutSubtreeIfNeeded()
                let size = host.fittingSize
                if window.contentLayoutRect.size != size { window.setContentSize(size) }
                if host.frame.size != size { host.frame = NSRect(origin: .zero, size: size) }
                layoutWall += Date().timeIntervalSince(start)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                passes += 1
            } while (passes < 5 || !done()) && Date() < deadline
            precondition(done(), "The complete account pane must settle within its bounded native fixture")
        }
        settle { controller.result != nil && !controller.computing }
        FileHandle.standardError.write(Data("Complete pane initial: revision=\(controller.result!.revision), members=\(controller.result!.planning.memberCount)\n".utf8))
        let initial = controller.result!.revision
        precondition(initial <= 3 && controller.result!.planning.memberCount == 6 &&
            controller.result!.planning.accounts.filter { $0.input.source.identified }.count == 4,
            "Complete pane deduplicates four accounts and preserves two unverified providers")
        for tick in 1...3 {
            driver.redraw = tick
            store.now = now.addingTimeInterval(Double(tick) * 15)
            settle()
        }
        FileHandle.standardError.write(Data("Complete pane after redraws: revision=\(controller.result!.revision)\n".utf8))
        precondition(controller.result!.revision == initial && !controller.computing,
            "Complete pane parent/provider clock redraws cannot recapture or loop")
        store.meter(.codex).report?.plan = "Corrected synthetic plan"
        settle { controller.result!.revision > initial && !controller.computing }
        let corrected = controller.result!.revision
        precondition(corrected == initial + 1 && controller.result!.planning.accounts.contains {
            $0.input.source.report.plan == "Corrected synthetic plan"
        }, "Real report publication updates the complete pane exactly once")
        store.meter(.codex).error = "Synthetic logout"
        settle { controller.result!.revision > corrected && !controller.computing }
        let loggedOut = controller.result!.revision
        let currentReport = store.meter(.codex).report!
        precondition(loggedOut == corrected + 1 && controller.result!.planning.accounts.contains {
            $0.input.source.provider == .codex && $0.input.source.report.account == currentReport.account &&
                !$0.input.source.sourceHealthy && $0.remaining(at: store.now) != nil && $0.observedRemaining(at: store.now) == nil
        }, "Complete pane retains an explicit idle hypothesis after logout while actual quota stays unknown")
        categories.set(.work, provider: .codex, report: currentReport)
        settle { controller.result!.revision > loggedOut && !controller.computing }
        let tagged = controller.result!.revision
        precondition(tagged == loggedOut + 1, "One account tag edit causes one complete pane capture")
        driver.scope = .work
        settle { controller.result!.revision > tagged && !controller.computing }
        precondition(controller.result!.revision == tagged + 1 &&
            controller.result!.planning.accounts.allSatisfy { $0.input.category == .work } &&
            controller.result!.planning.memberCount == 1, "Work scope uses the same Picker binding and excludes other accounts")
        driver.scope = .all
        settle { controller.result!.planning.memberCount == 6 && !controller.computing }
        categories.set(.uncategorized, provider: .codex, report: currentReport)
        store.meter(.codex).error = nil
        store.now = now
        settle { !controller.computing }
        print(String(format: "Complete account pane lifecycle: initial revision %llu; stable parent/clock redraws; report, logout, category and scope updates settled; %.3f ms direct layout excluding waits", initial, layoutWall * 1000))
    }
}
