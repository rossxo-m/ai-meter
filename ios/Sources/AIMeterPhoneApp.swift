import SwiftUI

@main
struct AIMeterPhoneApp: App {
    @State private var store = makeStore()

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if let demo = launchDemoMode() { DemoRoot(store: store, mode: demo) } else { RootView(store: store) }
#else
            RootView(store: store)
#endif
        }
    }
}

#if DEBUG
private var isTestHost: Bool {
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil
}

/// The XCTest host always wins so tests never run against demo or real pairing state.
private func launchDemoMode() -> DemoMode? { isTestHost ? nil : DemoMode.requested() }
#endif

@MainActor
private func makeStore() -> PeerStore {
#if DEBUG
    // The test host must never use paired devices or a token from a prior app run.
    if isTestHost {
        let id = UUID().uuidString
        return PeerStore(preferences: UserDefaults(suiteName: "AIMeterPhoneTests.host.\(id)")!,
                         cacheURL: FileManager.default.temporaryDirectory.appendingPathComponent(id), readToken: { nil },
                         saveToken: { _ in }, deleteToken: {})
    }
    // Synthetic review data: isolated preferences, cache and in-memory token; no networking.
    if let demo = launchDemoMode() { return DemoData.makeStore(demo) }
#endif
    return PeerStore()
}
