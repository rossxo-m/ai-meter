import AppKit
import SwiftUI
import Darwin

@MainActor
private final class PlanningPublisherDriver: ObservableObject {
    @Published var redraw = 0
    @Published var captures = 0
}

/// Hosts the exact persisted publisher/capture path without constructing a live MeterStore.
private struct PlanningPublisherFixture: View {
    let meters: [ProviderMeter]
    let now: Date
    @ObservedObject var driver: PlanningPublisherDriver
    @StateObject private var controller: AccountPlanningController
    init(meters: [ProviderMeter], now: Date, driver: PlanningPublisherDriver, controller: AccountPlanningController) {
        self.meters = meters; self.now = now; self.driver = driver
        _controller = StateObject(wrappedValue: controller)
    }
    var body: some View {
        VStack {
            Text("Parent redraw \(driver.redraw), captures \(driver.captures)")
            Text(controller.computing ? "Updating" : "Settled")
            Text(controller.result?.planning.headroomLabel ?? "Preparing")
        }.frame(width: 280)
            .onAppear { refresh() }
            .onReceive(controller.sourceChangesForView(meters)) { _ in controller.captureAfterChange { refresh() } }
    }
    private func refresh() {
        driver.captures += 1
        let values = meters.map { meter in
            AccountPlanningModel.Input(source: .init(provider: meter.provider, report: meter.report ?? .init(entries: []),
                observedAt: meter.updatedAt, source: .current, healthy: meter.error == nil), category: .personal, cadence: [:])
        }
        controller.submit(inputs: values, now: now, scope: .all, grouping: .provider, scenario: .idle, horizon: 21_600)
    }
}

/// Offline native fixtures: no persistent caches, provider activity, or account information.
@main
struct AccountPlanningUITests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func input(_ index: Int, unknown: Bool = false, failed: Bool = false) -> AccountPlanningModel.Input {
        let used = Double(20 + (index % 5) * 15)
        let reset = now.addingTimeInterval(4 * 3_600).timeIntervalSince1970
        let entry = UsageEntry(id: "main/session", bucketId: "main", bucketName: "Main",
                              window: .init(usedPercent: unknown ? nil : used, windowDurationMins: 600, resetsAt: reset))
        let report = UsageReport(entries: [entry], plan: "Synthetic Pro", accountType: "team",
                                 workspace: index % 2 == 0 ? "Personal" : "Work Studio", account: "fixture-\(index)@example.test")
        var source = CapacityOverviewModel.Input(provider: index % 2 == 0 ? .codex : .claude, report: report,
            observedAt: now.addingTimeInterval(index == 0 ? 0 : -1_800), source: failed ? .current : .saved, healthy: !failed)
        source.history[entry.id] = (0...144).map { tick in
            .init(sample: .init(time: now.addingTimeInterval(-Double(144 - tick) * 600 - (index == 0 ? 0 : 1_800)),
                                used: max(0, used - Double(144 - tick)), resetsAt: reset))
        }
        let cadence = (1...96).map { index in BurnHistory.CadenceHour(start: now.addingTimeInterval(-Double(index) * 3_600), points: 12, coveredSeconds: 3_600) }
        return .init(source: source, category: index % 2 == 0 ? .personal : .work, cadence: [entry.id: cadence])
    }

    static func sharedOrganizationInputs() -> [AccountPlanningModel.Input] {
        (0..<3).map { index in
            let original = input(index)
            var report = original.source.report
            report.account = "shared@example.test"
            report.workspace = "Shared workspace"
            report.accountUuid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
            report.calibrationOrganizationID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb\(index)"
            let source = CapacityOverviewModel.Input(provider: .claude, report: report,
                observedAt: original.source.observedAt, source: index == 0 ? .current : .saved,
                healthy: true, history: original.source.history)
            return .init(source: source, category: original.category, cadence: original.cadence)
        }
    }

    @ViewBuilder static func sharedOrganizationRows(_ inputs: [AccountPlanningModel.Input]) -> some View {
        let labels = ClaudeQuotaOwner.displayLabels(inputs.map { $0.source.report })
        ForEach(inputs, id: \.source.id) { input in
            let report = input.source.report
            let account = CachedAccount(email: report.account!, plan: report.plan,
                accountType: report.accountType, workspace: report.workspace, entries: report.entries,
                availableResetCount: nil, updatedAt: input.source.observedAt!,
                accountUuid: report.accountUuid, claudeOrganizationUuid: report.calibrationOrganizationID)
            CachedAccountRow(account: account, now: now, provider: .claude,
                isCurrent: input.source.source == .current,
                ownerLabel: report.claudeOwnerKey.flatMap { labels[$0] }, forget: {})
        }
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: ".build/account-planning-ui", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        verifySourcePublisherLifecycle()
        try verifyInteractionTransitions(directory: directory)
        for width in [280, 760] {
            for dark in [false, true] {
                for state in ["complete", "partial", "idle", "empty", "error", "logout-idle", "shared-organizations"] {
                    let shared = state == "shared-organizations"
                    let inputs = shared ? sharedOrganizationInputs() : state == "empty" ? [] : (0..<4).map { input($0, unknown: state == "partial" && $0 == 3, failed: state == "error" || state == "logout-idle") }
                    let model = AccountPlanningModel.make(inputs, now: now, grouping: shared ? .account : .provider,
                        scenario: state == "idle" || state == "logout-idle" ? .idle : .cadence)
                    if shared {
                        precondition(model.memberCount == 3 && Set(model.accounts.map(\.label)).count == 3,
                                     "Three identical display labels must remain distinct selectable organizations")
                        precondition(Set(model.accounts.map { String($0.label.prefix(24)) }).count == 3,
                                     "The distinguishing organization must precede labels truncated in narrow cards")
                    }
                    if state == "error" { precondition(model.headroomLabel == "Index unknown", "Default error/cadence UI remains unknown") }
                    if state == "logout-idle" { precondition(model.conditionalCount == 4 && model.headroomLabel.contains("conditional index"), "Literal logout idle UI labels all contributions conditional") }
                    let view = NSHostingView(rootView: VStack(alignment: .leading) {
                        AccountPlanningView(model: model, width: CGFloat(width))
                        if shared { sharedOrganizationRows(inputs) }
                    }
                        .frame(width: CGFloat(width)).padding(12).background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.colorScheme, dark ? .dark : .light))
                    view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 1000),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = view
                    for _ in 0..<5 {
                        view.layoutSubtreeIfNeeded()
                        let size = view.fittingSize
                        window.setContentSize(size); view.frame = NSRect(origin: .zero, size: size)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                    }
                    precondition(abs(view.fittingSize.width - CGFloat(width + 24)) < 1, "Native chart must fit panel width")
                    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("\(state)-\(width)-\(dark ? "dark" : "light").png"))
                    window.close()
                }
            }
        }
        print("Native account planning fixtures rendered: 280/760, light/dark, complete/partial/idle/empty/error/logout-idle/shared-organizations; known/partial/unknown interaction transitions preserved renderer counts and geometry.")
    }

    /// Process CPU includes work performed by native layout during event-loop servicing,
    /// but excludes the intentional waits. Main-wall measures only explicit mount/layout calls.
    static func processCPU() -> TimeInterval {
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0, "Native CPU timing must be available")
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    @MainActor static func verifyInteractionTransitions(directory: URL) throws {
        for width in [280, 760] {
            for coverage in ["known", "partial", "unknown"] {
                let inputs = (0..<20).map { input($0, unknown: coverage == "unknown" || coverage == "partial" && $0 == 19) }
                let model = AccountPlanningModel.make(inputs, now: now, grouping: .account, scenario: .cadence)
                precondition(model.layers.count >= 4_000, "Interaction regression uses thousands of native chart marks")
                let interaction = AccountPlanningInteraction()
                func content(_ value: AccountPlanningModel) -> some View {
                    AccountPlanningView(model: value, width: CGFloat(width), interaction: interaction)
                        .frame(width: CGFloat(width)).padding(12).background(Color.white).environment(\.colorScheme, .light)
                }
                AccountPlanningPlotProbe.reset()
                let mountStart = Date(), mountCPU = processCPU()
                let view = NSHostingView(rootView: content(model))
                view.appearance = NSAppearance(named: .aqua)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 1200),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = view
                let mountWall = Date().timeIntervalSince(mountStart)
                func settle() -> TimeInterval {
                    var directWall: TimeInterval = 0
                    for _ in 0..<5 {
                        let began = Date()
                        view.layoutSubtreeIfNeeded()
                        let size = view.fittingSize
                        if window.contentLayoutRect.size != size { window.setContentSize(size) }
                        if view.frame.size != size { view.frame = NSRect(origin: .zero, size: size) }
                        directWall += Date().timeIntervalSince(began)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                    }
                    return directWall
                }
                let initialWall = mountWall + settle(), initialCPU = processCPU() - mountCPU
                var metrics: [String: [String: Double]] = ["initial": ["mainLayoutWallMS": initialWall * 1_000, "processCPUMS": initialCPU * 1_000]]
                let baselineSize = view.fittingSize, baselineFrames = AccountPlanningPlotProbe.frames
                let baselineBodies = AccountPlanningPlotProbe.bodies, baselineBuilds = AccountPlanningComputationProbe.count
                let baselineMarks = AccountPlanningPlotProbe.markPoints
                let preparedPoints = model.series.filter { $0.areaPath != nil }.reduce(0) { $0 + $1.points.count }
                let baselinePaths = AccountPlanningComputationProbe.pathCount, baselineLabels = AccountPlanningComputationProbe.labelCount
                FileHandle.standardError.write(Data(String(format: "Native %@/%d initial mount/layout: %.3f ms main-wall, %.3f ms process CPU; %d layer points.\n", coverage, width, initialWall * 1_000, initialCPU * 1_000, model.layers.count).utf8))
                precondition(baselineBodies > 0 && baselineMarks >= preparedPoints && baselineMarks > 0 && baselineFrames.count == 4,
                    "Native renderer, mark construction and geometry probes are active")
                precondition(AccountPlanningPlotProbe.nativeHover != nil && AccountPlanningPlotProbe.nativeClick != nil,
                    "Native ChartProxy overlay handlers are installed")
                let plotSize = baselineFrames["plot-area"]!.size
                precondition(AccountPlanningPlotProbe.canvasSize == plotSize, "Prepared path surface exactly matches ChartProxy plot area")
                let expectedAxes: [String: CGFloat] = ["xLower": 0, "xMid": plotSize.width / 2, "xUpper": plotSize.width,
                    "xNow": plotSize.width * model.now.timeIntervalSince(model.range.lowerBound) / model.range.upperBound.timeIntervalSince(model.range.lowerBound),
                    "y0": plotSize.height, "y50": plotSize.height / 2, "y100": 0]
                for (key, expected) in expectedAxes {
                    let actual = AccountPlanningPlotProbe.axes[key]!
                    print("Native axis alignment \(coverage)/\(width) \(key): normalized pixel \(expected), ChartProxy \(actual)")
                    precondition(abs(actual - expected) < 0.5, "Normalized prepared paths must align with actual ChartProxy axes at \(key)")
                }
                func record(_ state: String, change: () -> Void = {}) throws {
                    let began = Date(), cpu = processCPU()
                    change()
                    let eventWall = Date().timeIntervalSince(began)
                    let directWall = eventWall + settle(), usedCPU = processCPU() - cpu
                    precondition(AccountPlanningPlotProbe.bodies == baselineBodies, "\(coverage)/\(width)/\(state) must not rebuild immutable chart marks")
                    precondition(AccountPlanningPlotProbe.markPoints == baselineMarks, "Hover must not reconstruct prepared Canvas content")
                    precondition(AccountPlanningComputationProbe.count == baselineBuilds, "Interaction must not recompute aggregation")
                    precondition(AccountPlanningComputationProbe.pathCount == baselinePaths && AccountPlanningComputationProbe.labelCount == baselineLabels,
                        "Interaction must not prepare paths or format inspector labels")
                    let size = view.fittingSize
                    precondition(abs(size.width - baselineSize.width) < 0.5 && abs(size.height - baselineSize.height) < 0.5,
                        "Interaction must preserve native panel fitting size")
                    for (name, frame) in baselineFrames {
                        let current = AccountPlanningPlotProbe.frames[name]!
                        precondition(abs(current.minX - frame.minX) < 0.5 && abs(current.minY - frame.minY) < 0.5 &&
                            abs(current.width - frame.width) < 0.5 && abs(current.height - frame.height) < 0.5,
                            "\(coverage)/\(width)/\(state) must keep \(name) geometry fixed")
                    }
                    let bitmapStart = Date(), bitmapCPU = processCPU()
                    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let bitmapWall = Date().timeIntervalSince(bitmapStart), bitmapUsedCPU = processCPU() - bitmapCPU
                    metrics[state] = ["mainLayoutWallMS": directWall * 1_000, "processCPUMS": usedCPU * 1_000,
                                      "softwareBitmapWallMS": bitmapWall * 1_000, "softwareBitmapCPUMS": bitmapUsedCPU * 1_000]
                    try bitmap.representation(using: .png, properties: [:])!.write(to:
                        directory.appendingPathComponent("interaction-\(coverage)-\(width)-\(state).png"))
                }
                try record("unselected")
                let first = model.inspections[model.inspections.count / 4].time
                let second = model.inspections[model.inspections.count * 3 / 4].time
                precondition(AccountPlanningPlotProbe.setEvidence != nil, "Native inspector evidence control is installed")
                try record("evidence-open") { AccountPlanningPlotProbe.setEvidence!(true) }
                try record("evidence-closed") { AccountPlanningPlotProbe.setEvidence!(false) }
                try record("hover-first") {
                    AccountPlanningPlotProbe.nativeHover!(first)
                    precondition(interaction.inspectedTime == first, "Hover uses the same bounded lookup as the overlay")
                }
                try record("hover-second") {
                    AccountPlanningPlotProbe.nativeHover!(second)
                    precondition(interaction.inspectedTime == second, "Different hover location updates composition")
                }
                try record("pinned") {
                    AccountPlanningPlotProbe.nativeClick!(second)
                    precondition(interaction.pinned, "Click pins live interaction state")
                }
                try record("pinned-hover") {
                    AccountPlanningPlotProbe.nativeHover!(first)
                    AccountPlanningPlotProbe.nativeHover!(nil)
                    precondition(interaction.pinned && interaction.inspectedTime == second, "Pinned state is read live rather than frozen in a callback")
                }
                try record("unpin") {
                    interaction.unpin()
                    precondition(!interaction.pinned && interaction.inspectedTime == nil, "Unpin restores the live default inspection")
                }
                try record("hover-after-unpin") {
                    AccountPlanningPlotProbe.nativeHover!(first)
                    precondition(interaction.inspectedTime == first, "Hover resumes after unpin")
                }
                let replacement = AccountPlanningModel.make(inputs, now: now.addingTimeInterval(60), grouping: .account, scenario: .cadence)
                let replacementStart = Date(), replacementCPU = processCPU()
                view.rootView = content(replacement)
                let setterWall = Date().timeIntervalSince(replacementStart)
                let replacementWall = setterWall + settle(), replacementUsedCPU = processCPU() - replacementCPU
                metrics["replacement"] = ["mainLayoutWallMS": replacementWall * 1_000, "processCPUMS": replacementUsedCPU * 1_000]
                precondition(AccountPlanningPlotProbe.bodies > baselineBodies, "New immutable result identity invalidates plot rendering")
                precondition(AccountPlanningPlotProbe.markPoints > baselineMarks, "New result installs new prepared Canvas content")
                print("Native prepared paths: \(model.series.filter { $0.areaPath != nil }.count * 2) paths, \(preparedPoints) retained points, \(model.inspections.reduce(0) { $0 + $1.rows.count }) labels; no preparation during interaction.")
                let json = try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
                try json.write(to: directory.appendingPathComponent("interaction-\(coverage)-\(width)-timing.json"))
                let hover = metrics.filter { $0.key.hasPrefix("hover") }.map(\.value)
                print(String(format: "Native %@/%d: %d layers; %d plot bodies/%d prepared path points unchanged across nine transitions; initial %.3f/%.3f ms, hover peak %.3f/%.3f ms, replacement %.3f/%.3f ms (direct layout wall/process CPU; deliberate waits excluded).", coverage, width, model.layers.count, baselineBodies, baselineMarks, initialWall * 1_000, initialCPU * 1_000, hover.compactMap { $0["mainLayoutWallMS"] }.max() ?? 0, hover.compactMap { $0["processCPUMS"] }.max() ?? 0, replacementWall * 1_000, replacementUsedCPU * 1_000))
                window.close()
                AccountPlanningPlotProbe.reset()
            }
        }
    }

    @MainActor static func verifySourcePublisherLifecycle() {
        let suite = "AIMeter.AccountPlanning.NativePublisher.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let meter = ProviderMeter(provider: .codex, preferences: preferences, read: { input(0).source.report })
        meter.report = input(0).source.report; meter.updatedAt = now
        let driver = PlanningPublisherDriver(), controller = AccountPlanningController()
        let view = NSHostingView(rootView: PlanningPublisherFixture(meters: [meter], now: now, driver: driver, controller: controller))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 280, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        func settle() {
            for _ in 0..<10 {
                view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
        }
        settle()
        precondition(driver.captures <= 3 && controller.result != nil && !controller.computing,
            "Native persisted publisher must settle instead of resubscription/computing loops")
        let baseline = driver.captures, revision = controller.result!.revision
        for tick in 1...4 { driver.redraw = tick; meter.now = now.addingTimeInterval(Double(tick) * 15); settle() }
        precondition(driver.captures == baseline && controller.result!.revision == revision,
            "Parent redraws and ProviderMeter clock updates must not resubscribe and capture")
        meter.report?.plan = "Corrected plan"; meter.report?.workspace = "Final workspace"
        settle()
        precondition(driver.captures == baseline + 1 && controller.result!.planning.accounts[0].input.source.report.workspace == "Final workspace",
            "Same-time plan/workspace correction captures once after native publication")
        meter.error = "Synthetic logout"
        settle()
        precondition(driver.captures == baseline + 2 && controller.result!.planning.conditionalCount == 1 && !controller.computing,
            "Native error path recomputes once and settles with the explicit conditional scenario")
        print("Native source publisher: \(baseline) initial captures; unchanged over four parent/provider-clock redraws; one correction and one logout capture, no resubscription loop.")
        window.close()
    }
}
