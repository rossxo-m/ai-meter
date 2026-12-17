import AppKit
import SwiftUI

@MainActor private final class AntigravityScopeDriver: ObservableObject {
    @Published var scope: AccountPlanningModel.Scope = .all
}

private struct AntigravityAccountsHost: View {
    @ObservedObject var store: MeterStore
    @ObservedObject var driver: AntigravityScopeDriver
    let planning: AccountPlanningController
    let categories: AccountClassificationStore
    let width: CGFloat
    var body: some View {
        CapacityOverview(store: store, width: width, classifications: categories,
                         planning: planning, scope: $driver.scope)
    }
}

/// Complete native pane using synthetic identities, preferences and provider traps only.
@main enum AntigravityAccountsUITests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func report(_ email: String?, used: Double) -> UsageReport {
        UsageReport(entries: [
            .init(id: AntigravityUsage.modelID("Claude Opus (Thinking)"), bucketId: "antigravity", bucketName: "Antigravity",
                  window: .init(usedPercent: 100, windowDurationMins: nil,
                                resetsAt: now.addingTimeInterval(2 * 3_600).timeIntervalSince1970, periodName: "Claude Opus (Thinking)")),
            .init(id: AntigravityUsage.modelID("Gemini 3.8 Flash (High)"), bucketId: "antigravity", bucketName: "Antigravity",
                  window: .init(usedPercent: used, windowDurationMins: nil,
                                resetsAt: now.addingTimeInterval(6 * 3_600).timeIntervalSince1970, periodName: "Gemini 3.8 Flash (High)"))],
            plan: "Synthetic Pro", account: email)
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared
        let domain = "AIMeter.AntigravityUI.Synthetic.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let accounts = AccountCache(preferences: preferences)
        let readers = Dictionary(uniqueKeysWithValues: Provider.allCases.map { provider in
            (provider, { () async throws -> UsageReport in preconditionFailure("Antigravity UI fixtures must never read providers") })
        })
        let store = MeterStore(preferences: preferences, readers: readers,
            activity: ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil),
            burn: BurnHistory(url: nil, now: now), officialUpdates: OfficialUpdates(cacheURL: nil),
            sync: SyncClient(ownID: "synthetic-antigravity-pane", cacheDirectory: nil, clock: { now }, overrides: UserOverrides()),
            overrides: UserOverrides())
        store.enabled = [.antigravity]
        let work = report("work@example.test", used: 90)
        let personal = report("personal@example.test", used: 50)
        store.antigravityAccounts.record(personal, at: now)
        let categories = AccountClassificationStore(preferences: preferences)
        categories.set(.work, provider: .antigravity, report: work)
        categories.set(.personal, provider: .antigravity, report: personal)
        for width in [280, 760] {
            for dark in [false, true] {
                store.now = now
                store.antigravityAccounts.record(personal, at: now)
                store.antigravityAccounts.record(work, at: now)
                store.meter(.antigravity).report = work
                store.meter(.antigravity).updatedAt = now
                store.meter(.antigravity).error = nil
                try render(store: store, categories: categories, work: work, width: CGFloat(width), dark: dark)
                try renderDenseEvents(width: CGFloat(width), dark: dark)
            }
        }
        print("Native Antigravity accounts: exact email dedup, model-only unknown index, retained logout and anonymous shares, stable clock redraw, Work/Personal filtering; 280/760 light/dark rendered.")
    }

    @MainActor static func render(store: MeterStore, categories: AccountClassificationStore,
                                  work: UsageReport, width: CGFloat, dark: Bool) throws {
        let planning = AccountPlanningController(), driver = AntigravityScopeDriver()
        let host = NSHostingView(rootView: AntigravityAccountsHost(store: store, driver: driver,
            planning: planning, categories: categories, width: width).padding(12)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width + 24, height: 1200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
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
            precondition(done(), "Synthetic Antigravity pane must settle within its bounded native fixture")
            precondition(abs(host.fittingSize.width - width - 24) < 1, "Antigravity pane fits the requested width")
        }
        func save(_ state: String) throws {
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to:
                URL(fileURLWithPath: ".build/antigravity-accounts-\(state)-\(Int(width))-\(dark ? "dark" : "light").png"))
        }
        settle { planning.result != nil && !planning.computing }
        precondition(planning.result!.planning.memberCount == 2 && planning.result!.planning.accounts.allSatisfy { $0.input.source.identified },
                     "Two email-bound Antigravity accounts include the current login exactly once")
        precondition(planning.result!.capacity.rows.allSatisfy { $0.traceLabel == "Gemini 3.8 Flash (High)" && $0.remaining == nil },
                     "Retained model traces show available Flash without inventing an account balance")
        let revision = planning.result!.revision
        store.now = now.addingTimeInterval(15)
        settle { !planning.computing }
        precondition(planning.result!.revision == revision, "Antigravity clock redraw cannot recapture account history")
        try save("all")
        driver.scope = .work
        settle { planning.result!.planning.memberCount == 1 && !planning.computing }
        precondition(planning.result!.planning.accounts[0].input.category == .work, "Work scope selects the saved manual tag")
        try save("work")
        driver.scope = .personal
        settle { planning.result!.planning.memberCount == 1 && planning.result!.planning.accounts[0].input.category == .personal && !planning.computing }
        driver.scope = .all
        settle { planning.result!.planning.memberCount == 2 && !planning.computing }
        let successful = store.antigravityAccounts.accounts
        let revisionBeforeHealth = planning.result!.revision
        store.antigravityAccounts.markUnavailable()
        settle { planning.result!.revision > revisionBeforeHealth && !planning.computing }
        precondition(planning.result!.planning.accounts.first { $0.input.category == .personal }!.input.source.report.sourceUnavailable,
                     "Retained Antigravity cache health publisher recaptures the saved account")
        store.meter(.antigravity).report = nil
        store.meter(.antigravity).updatedAt = nil
        store.meter(.antigravity).error = "Synthetic sign-out"
        settle { planning.result!.planning.accounts.allSatisfy { $0.input.source.report.sourceUnavailable } && !planning.computing }
        precondition(planning.result!.planning.memberCount == 2 && planning.result!.planning.accounts.allSatisfy {
            $0.observedRemaining(at: store.now) == nil && $0.remaining(at: store.now) == nil && $0.main.isEmpty
        }, "Sign-out retains accounts and categories while model-only account index and idle estimate remain unknown")
        precondition(planning.result!.capacity.feasibleHours == nil, "Model allowances never imply combined active-use hours")
        try save("logout")
        let anonymous = report(nil, used: 20)
        store.meter(.antigravity).report = anonymous
        store.meter(.antigravity).updatedAt = now.addingTimeInterval(15)
        store.meter(.antigravity).error = nil
        store.antigravityAccounts.record(anonymous, at: now.addingTimeInterval(15))
        settle { planning.result!.planning.memberCount == 3 && !planning.computing }
        precondition(planning.result!.planning.accounts.filter { !$0.input.source.identified }.count == 1 &&
                     planning.result!.planning.accounts.filter { $0.input.source.identified }.allSatisfy { !$0.input.source.sourceHealthy },
                     "Anonymous successful quotas add an explicit unknown provider share without claiming either saved email")
        precondition(store.antigravityAccounts.accounts.map(\.updatedAt) == successful.map(\.updatedAt),
                     "Anonymous successful quota read cannot advance retained email timestamps")
        try save("anonymous")
    }

    @MainActor static func renderDenseEvents(width: CGFloat, dark: Bool) throws {
        let events = (0..<400).map { index in
            AccountPlanningModel.Event(accountID: "synthetic-account", accountLabel: "Antigravity · fixture@example.test",
                limitLabel: "Synthetic model \(index) (High)", limitID: "synthetic-model-\(index)",
                time: now.addingTimeInterval(Double(index) * 60), modelCap: true, composition: [])
        }
        let host = NSHostingView(rootView: AccountPlanningModelEvents(events: events, width: width)
            .frame(width: width).background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let height: CGFloat = width < 400 ? 105 : 78
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
        defer { window.contentView = nil; window.close() }
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(abs(host.fittingSize.height - height) < 1 && abs(host.fittingSize.width - width) < 1,
                     "400 expanded model events retain a fixed footprint in narrow/wide panes")
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to:
            URL(fileURLWithPath: ".build/antigravity-model-events-\(Int(width))-\(dark ? "dark" : "light").png"))
    }
}
