import AppKit
import SwiftUI

@MainActor private final class CursorScopeDriver: ObservableObject {
    @Published var scope: AccountPlanningModel.Scope = .all
}

private struct CursorAccountsHost: View {
    @ObservedObject var store: MeterStore
    @ObservedObject var driver: CursorScopeDriver
    let planning: AccountPlanningController
    let categories: AccountClassificationStore
    let width: CGFloat
    var body: some View {
        CapacityOverview(store: store, width: width, classifications: categories,
                         planning: planning, scope: $driver.scope)
    }
}

/// Complete native pane using synthetic identities, preferences and provider traps only.
@main enum CursorAccountsUITests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func report(_ subject: String, used: Double, hours: Int, resetHours: Double) -> UsageReport {
        UsageReport(entries: [.init(id: "cursor/plan", bucketId: "cursor", bucketName: "Included",
            window: .init(usedPercent: used, windowDurationMins: hours * 60,
                          resetsAt: now.addingTimeInterval(resetHours * 3_600).timeIntervalSince1970))],
            plan: "Synthetic Pro", accountIdentity: ProviderAccountIdentity(cursorSubject: subject)!)
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared
        let domain = "AIMeter.CursorUI.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let accounts = AccountCache(preferences: preferences)
        let readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { provider in
            (provider, { () async throws -> UsageReport in preconditionFailure("Cursor UI fixtures must never read providers") })
        })
        let store = MeterStore(preferences: preferences, readers: readers,
            activity: ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil),
            burn: BurnHistory(url: nil, now: now), officialUpdates: OfficialUpdates(cacheURL: nil),
            sync: SyncClient(ownID: "synthetic-cursor-pane", cacheDirectory: nil, clock: { now }, overrides: UserOverrides()),
            overrides: UserOverrides())
        store.enabled = [.cursor]
        let work = report("synthetic-issuer|work-account", used: 90, hours: 5, resetHours: 2)
        let personal = report("synthetic-issuer|personal-account", used: 50, hours: 10, resetHours: 6)
        store.cursorAccounts.record(personal, at: now)
        let categories = AccountClassificationStore(preferences: preferences)
        categories.set(.work, provider: .cursor, report: work)
        categories.set(.personal, provider: .cursor, report: personal)
        for width in [280, 760] {
            for dark in [false, true] {
                store.now = now
                store.cursorAccounts.record(work, at: now)
                store.meter(.cursor).report = work
                store.meter(.cursor).updatedAt = now
                store.meter(.cursor).error = nil
                try render(store: store, categories: categories, work: work, width: CGFloat(width), dark: dark)
            }
        }
        print("Native Cursor accounts: exact current/saved dedup, idle logout, stable clock redraw, Work/Personal filtering; 280/760 light/dark rendered.")
    }

    @MainActor static func render(store: MeterStore, categories: AccountClassificationStore,
                                  work: UsageReport, width: CGFloat, dark: Bool) throws {
        let planning = AccountPlanningController(), driver = CursorScopeDriver()
        let host = NSHostingView(rootView: CursorAccountsHost(store: store, driver: driver,
            planning: planning, categories: categories, width: width).padding(12)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width + 24, height: 1200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func settle(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            var passes = 0
            repeat {
                host.layoutSubtreeIfNeeded()
                let size = host.fittingSize
                window.setContentSize(size)
                host.frame = NSRect(origin: .zero, size: size)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                passes += 1
            } while (passes < 5 || !done()) && Date() < deadline
            precondition(done(), "Synthetic Cursor pane must settle within its bounded native fixture")
            precondition(abs(host.fittingSize.width - width - 24) < 1, "Cursor pane fits the requested width")
        }
        func save(_ state: String) throws {
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to:
                URL(fileURLWithPath: ".build/cursor-accounts-\(state)-\(Int(width))-\(dark ? "dark" : "light").png"))
        }
        settle { planning.result != nil && !planning.computing }
        precondition(planning.result!.planning.memberCount == 2 && planning.result!.planning.accounts.allSatisfy { $0.input.source.identified },
                     "Two typed Cursor accounts include the current login exactly once")
        let revision = planning.result!.revision
        store.now = now.addingTimeInterval(15)
        settle { !planning.computing }
        precondition(planning.result!.revision == revision, "Cursor clock redraw cannot recapture account history")
        try save("all")
        driver.scope = .work
        settle { planning.result!.planning.memberCount == 1 && !planning.computing }
        precondition(planning.result!.planning.accounts[0].input.category == .work, "Work scope selects the saved manual tag")
        try save("work")
        driver.scope = .personal
        settle { planning.result!.planning.memberCount == 1 && planning.result!.planning.accounts[0].input.category == .personal && !planning.computing }
        driver.scope = .all
        settle { planning.result!.planning.memberCount == 2 && !planning.computing }
        store.cursorAccounts.markUnavailable([work.accountIdentity!])
        store.meter(.cursor).report = nil
        store.meter(.cursor).updatedAt = nil
        store.meter(.cursor).error = "Synthetic sign-out"
        settle { planning.result!.planning.accounts.contains { $0.input.source.report.sourceUnavailable } && !planning.computing }
        let saved = planning.result!.planning.accounts.first { $0.input.category == .work }!
        precondition(planning.result!.planning.memberCount == 2 && saved.observedRemaining(at: store.now) == nil && saved.remaining(at: store.now) != nil,
                     "Sign-out retains a conditional idle estimate without reviving observed quota")
        try save("logout-idle")
    }
}
