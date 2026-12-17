#if !METER_TESTS
import AppKit
import SwiftUI

/// `--render-panel DIR`: draws the real panel to PNGs from what this Mac already has saved, so a
/// change can be checked visually without clicking through the menu bar. It never reads a provider,
/// polls a peer or fetches a feed: meters replay their newest saved reading, activity scans local logs
/// only, and every write lands in a throwaway copy of the preferences and the cache folder. It can run
/// while the installed meter is open.
@MainActor
enum PanelRender {
    struct Variant {
        let density: Density
        let section: PanelChartSection
        let range: TokenBurnChart.Range
        let appearance: NSAppearance.Name
        var name: String {
            [density.rawValue, section == .activity ? "activity" : "quota", range.rawValue.lowercased(),
             appearance == .darkAqua ? "dark" : "light"].joined(separator: "-")
        }
    }

    enum Failure: LocalizedError {
        case noSavedReading(Provider)
        case offline
        var errorDescription: String? {
            switch self {
            case .noSavedReading(let provider): return "No saved \(provider.name) reading to render."
            case .offline: return "Not read while rendering."
            }
        }
    }

    static func run(arguments: [String]) {
        guard let flag = arguments.firstIndex(of: "--render-panel"), arguments.indices.contains(flag + 1) else {
            print("Usage: AIMeter --render-panel DIR [--quick] [--hide-emails]")
            exit(2)
        }
        let output = URL(fileURLWithPath: arguments[flag + 1], isDirectory: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                let written = try await render(into: output, quick: arguments.contains("--quick"),
                                                hideEmails: arguments.contains("--hide-emails"))
                for file in written { print(file.path) }
                exit(0)
            } catch {
                print("ERROR · \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
                exit(1)
            }
        }
        app.run()
    }

    static func variants(quick: Bool) -> [Variant] {
        let ranges: [TokenBurnChart.Range] = quick ? [.week] : [.day, .week, .month, .all]
        var variants: [Variant] = []
        for range in ranges {
            for section in PanelChartSection.allCases {
                variants.append(Variant(density: .standard, section: section, range: range, appearance: .darkAqua))
            }
            variants.append(Variant(density: .expanded, section: .activity, range: range, appearance: .darkAqua))
        }
        if !quick { variants.append(Variant(density: .standard, section: .quotaHistory, range: .week, appearance: .aqua)) }
        return variants
    }

    private static func render(into output: URL, quick: Bool, hideEmails: Bool) async throws -> [URL] {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let store = makeStore(sandbox)
        // Sandbox preferences only; the installed meter's own setting is untouched.
        if hideEmails { store.hideAccountEmails = true }
        store.activeMeters.forEach { $0.refresh() }
        store.activity.refresh(enabled: store.enabled, force: true)
        await settle(store)
        var written: [URL] = []
        for variant in variants(quick: quick) {
            sandbox.preferences.set(variant.range.rawValue, forKey: "burnRange")
            store.density = variant.density
            let url = output.appendingPathComponent(variant.name + ".png")
            try snapshot(store, variant: variant, preferences: sandbox.preferences, to: url)
            written.append(url)
        }
        return written
    }

    /// Readers replay the newest saved reading; Codex usage and Cursor activity are never fetched.
    private static func makeStore(_ sandbox: Sandbox) -> MeterStore {
        weak var owner: MeterStore?
        var readers: [Provider: () async throws -> UsageReport] = [:]
        for provider in Provider.allCases {
            readers[provider] = {
                guard let store = owner, let report = savedReport(provider, store: store) else { throw Failure.noSavedReading(provider) }
                return report
            }
        }
        let prefs = sandbox.preferences
        let activity = ActivityStore(accounts: AccountCache(preferences: prefs, legacyAccountType: codexAccountKind),
                                     preferences: prefs, cacheDirectory: sandbox.cache,
                                     readCodexUsage: { throw Failure.offline },
                                     readCursor: { _ in throw Failure.offline },
                                     readCursorAccount: { _, _ in throw Failure.offline })
        let store = MeterStore(preferences: prefs, readers: readers, activity: activity,
                               promoFeed: PromoFeed(cache: prefs),
                               burn: BurnHistory(hydrating: sandbox.cache.appendingPathComponent("burn-history.plist")),
                               officialUpdates: OfficialUpdates(cacheURL: sandbox.cache.appendingPathComponent("official-updates.json"),
                                                                fetch: { _ in throw Failure.offline }),
                               sync: SyncClient(ownID: SnapshotWriter.deviceID, cacheDirectory: sandbox.cache))
        owner = store
        return store
    }

    static func savedReport(_ provider: Provider, store: MeterStore) -> UsageReport? {
        switch provider {
        case .codex, .claude:
            let cache = provider == .codex ? store.codexAccounts : store.claudeAccounts
            guard let saved = CachedAccount.visibleAccounts(cache.currentAccounts).filter({ !$0.entries.isEmpty })
                .max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
            return saved.usageReport
        case .cursor:
            return store.cursorAccounts.accounts.max(by: { $0.updatedAt < $1.updatedAt })?.report
        case .antigravity:
            return store.antigravityAccounts.accounts.max(by: { $0.updatedAt < $1.updatedAt })?.report
        }
    }

    /// Waits for saved readings, the local log scan and burn hydration, bounded at two minutes.
    private static func settle(_ store: MeterStore) async {
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            let meters = store.activeMeters.allSatisfy { !$0.refreshing }
            if meters && store.activity.loading.isEmpty && store.burn.hydrationState != .loading { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        store.now = Date()
    }

    private static func snapshot(_ store: MeterStore, variant: Variant, preferences: UserDefaults, to url: URL) throws {
        let dark = variant.appearance == .darkAqua
        let view = NSHostingView(rootView: MeterPanel(store: store, availableSize: CGSize(width: 1_800, height: 20_000),
                                                      initialSection: variant.section)
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(Color(nsColor: .windowBackgroundColor)).defaultAppStorage(preferences))
        view.appearance = NSAppearance(named: variant.appearance)
        view.sizingOptions = [.intrinsicContentSize]
        // Window-backed like StatusPanel; the panel measures its content through an async preference.
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1, height: 1),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        // Quota history computes its account planning in the background after it appears, so give
        // it time before the size counts as settled.
        let start = Date()
        let minimum: TimeInterval = variant.section == .quotaHistory || variant.density == .expanded ? 8 : 0.5
        var previous = NSSize.zero
        var stable = 0
        while Date().timeIntervalSince(start) < 30, stable < 3 || Date().timeIntervalSince(start) < minimum {
            view.layoutSubtreeIfNeeded()
            let fitting = view.fittingSize
            let size = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
            guard size.width > 0, size.height > 0 else { break }
            window.setContentSize(size)
            view.frame = NSRect(origin: .zero, size: size)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            stable = size == previous ? stable + 1 : 0
            previous = size
        }
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure.offline }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// A throwaway copy of the app's preferences domain and cache folder.
    private struct Sandbox {
        let suite: String
        let preferences: UserDefaults
        let cache: URL

        init() throws {
            suite = "AIMeter.PanelRender-\(ProcessInfo.processInfo.processIdentifier)"
            guard let preferences = UserDefaults(suiteName: suite) else { throw Failure.offline }
            let domain = Bundle.main.bundleIdentifier.flatMap(UserDefaults.standard.persistentDomain(forName:)) ?? [:]
            preferences.setPersistentDomain(domain, forName: suite)
            self.preferences = preferences
            cache = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            try? FileManager.default.removeItem(at: cache)
            if let source = LocalLogScanner.defaultCacheURL, FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: cache)
            } else {
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            }
        }

        func remove() {
            preferences.removePersistentDomain(forName: suite)
            CFPreferencesAppSynchronize(suite as CFString)
            try? FileManager.default.removeItem(at: cache)
            // cfprefsd leaves the emptied suite's plist behind; remove it so runs leave nothing.
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            try? FileManager.default.removeItem(at: plist)
        }
    }
}
#endif
