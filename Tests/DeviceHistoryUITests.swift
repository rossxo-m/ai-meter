import AppKit
import SwiftUI

@main struct DeviceHistoryUITests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        var cursorCheckFinished = false
        var cursorCheckError: Error?
        Task { @MainActor in
            do { try await verifyCursorPersistenceWarning() } catch { cursorCheckError = error }
            cursorCheckFinished = true
        }
        let deadline = Date().addingTimeInterval(10)
        while !cursorCheckFinished && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(cursorCheckFinished, "Synthetic Cursor persistence check completes")
        if let cursorCheckError { throw cursorCheckError }
        let suite = "AIMeter.DeviceHistory.Synthetic"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        let accounts = AccountCache(preferences: preferences)
        let activity = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let catalog = try JSONDecoder().decode(ModelCapabilities.self,
            from: Data(contentsOf: URL(fileURLWithPath: "docs/model-capabilities.json")))
        func ledger(_ value: Int64, model: String) -> ActivityLedger {
            var result = ActivityLedger()
            for day in 0..<10 {
                result.add(now.addingTimeInterval(-Double(day) * 86400 - 120), model: model,
                           TokenCounts(input: value, cacheWrite: value * 1000), now: now, project: "Sample project")
            }
            return result
        }
        activity.load(local: [.claude: ledger(1000, model: "claude-sonnet-4-6")], cursor: ActivityLedger(), at: now)
        activity.peers = [PeerDevice(id: "pc", name: "Studio PC", platform: "windows", generatedAt: now,
                                    fetchedAt: now, ledgers: [.claude: ledger(2000, model: "claude-opus-5-5")])]
        for scope in ["all", "local", "peer:pc", "peer:missing"] {
            activity.deviceScope = scope
            for width in [280, 760, 1031] {
                let root = VStack(alignment: .leading, spacing: 12) {
                    ActivitySection(activity: activity, accounts: accounts, enabled: [.claude],
                                    width: CGFloat(width), now: now, compact: width < 600,
                                    capabilities: catalog, plans: [.claude: "Pro"])
                    TokenBurnChart(activity: activity, enabled: [.claude], now: now, compact: width < 600)
                }.frame(width: CGFloat(width)).padding(12).background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, .dark)
                let view = NSHostingView(rootView: root)
                view.appearance = NSAppearance(named: .darkAqua)
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 1000),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                for _ in 0..<5 {
                    view.layoutSubtreeIfNeeded()
                    window.setContentSize(view.fittingSize)
                    view.frame = NSRect(origin: .zero, size: view.fittingSize)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                }
                precondition(abs(view.fittingSize.width - CGFloat(width + 24)) < 1, "Device controls must fit panel width")
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let name = scope.replacingOccurrences(of: ":", with: "-")
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/device-history-\(name)-\(width).png"))
                window.contentView = nil
                window.close()
            }
        }
        print("Device history controls and graphs rendered for combined, local, PC and missing peer at three widths.")
    }

    @MainActor static func verifyCursorPersistenceWarning() async throws {
        let suite = "AIMeter.CursorWarning.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try Data("Synthetic unwritable cache directory".utf8).write(to: directory)
        let now = Date()
        let accounts = AccountCache(preferences: preferences)
        let activity = ActivityStore(accounts: accounts, preferences: preferences, cacheDirectory: directory,
                                     readCursor: { _ in
            var ledger = ActivityLedger()
            ledger.add(now, model: "Synthetic model", TokenCounts(input: 123), now: now)
            return ledger
        })
        await activity.waitForCursorHistoryForTests()
        activity.refresh(enabled: [.cursor], force: true)
        for _ in 0..<100 where activity.loading.contains(.cursor) { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(!activity.loading.contains(.cursor), "Synthetic provider read completes")
        await activity.waitForCursorCacheForTests()
        let displayNow = Date()
        activity.scope = .cursor
        activity.deviceScope = "all"
        activity.rangeDays = 30
        for width in [280, 760] {
            let section = ActivitySection(activity: activity, accounts: accounts, enabled: [.cursor],
                                          width: CGFloat(width), now: displayNow, compact: true)
            precondition(section.visibleCursorPersistenceWarning != nil, "Selected Cursor shows the save warning")
            renderCursorWarning(section, width: width)
            activity.scope = .claude
            precondition(section.visibleCursorPersistenceWarning == nil, "Unselected Cursor cannot show a save warning")
            activity.scope = .cursor
            activity.deviceScope = "local"
            precondition(section.visibleCursorPersistenceWarning == nil, "Device-only views exclude account-wide Cursor warnings")
            activity.deviceScope = "all"
            precondition(ActivitySection(activity: activity, accounts: accounts, enabled: [.claude],
                                         width: CGFloat(width), now: displayNow).visibleCursorPersistenceWarning == nil,
                         "Disabled Cursor cannot show a save warning")
        }
    }

    @MainActor static func renderCursorWarning(_ section: ActivitySection, width: Int) {
        let view = NSHostingView(rootView: section.padding(12).background(Color.white)
            .environment(\.colorScheme, .light).environment(\.inlineHoverDetails, true))
        view.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width + 24, height: 1000),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            window.setContentSize(view.fittingSize)
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        precondition(abs(view.fittingSize.width - CGFloat(width + 24)) < 1, "Save warning stays within the panel")
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: ".build/cursor-save-warning-\(width).png"))
    }
}
