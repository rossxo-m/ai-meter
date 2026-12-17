import AppKit
import SwiftUI

@main
struct MeterSettingsTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let suite = "AIMeter.SyntheticSettings"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        defer { preferences.removePersistentDomain(forName: suite) }
        func syntheticStore() -> MeterStore {
            MeterStore(preferences: preferences,
                       activity: ActivityStore(accounts: AccountCache(preferences: preferences),
                                               preferences: preferences, cacheDirectory: nil),
                       burn: BurnHistory(url: nil), officialUpdates: OfficialUpdates(cacheURL: nil))
        }
        let store = syntheticStore()
        precondition(store.backgroundOpacity == 0.92)
        var updates = 0
        var providerUpdates = 0
        store.onAppearanceChange = { updates += 1 }
        store.onChange = { providerUpdates += 1 }
        store.setBackgroundOpacity(0.8, persist: false)
        precondition(store.backgroundOpacity == 0.8 && preferences.object(forKey: "backgroundOpacity") == nil,
                     "Slider previews must not write preferences on each drag frame")
        store.setBackgroundOpacity(0.8)
        precondition(preferences.double(forKey: "backgroundOpacity") == 0.8 && updates == 1)
        precondition(providerUpdates == 0, "Opacity cannot re-run status snapshots or provider evaluations")
        store.setBackgroundOpacity(-1)
        precondition(store.backgroundOpacity == 0.65)
        store.setBackgroundOpacity(8)
        precondition(store.backgroundOpacity == 1)
        store.setBackgroundOpacity(.nan)
        precondition(store.backgroundOpacity == 0.92)
        store.setBackgroundOpacity(0.81)
        let reloaded = syntheticStore()
        precondition(reloaded.backgroundOpacity == 0.81, "Opacity survives settings reload")
        var opened = 0
        store.onOpenSettings = { opened += 1 }
        store.openSettings()
        precondition(opened == 1)
        store.enabled = Set(Provider.allCases)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for page in MeterSettingsPage.allCases {
                let host = NSHostingView(rootView: MeterSettingsView(store: store, page: page))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 540),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.25))
                host.layoutSubtreeIfNeeded()
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath:
                    ".build/settings-\(page.rawValue.lowercased())-\(appearance.rawValue).png"))
                precondition(host.bounds.width == 560 && host.bounds.height == 540)
                window.orderOut(nil)
            }
        }
        print("Settings persistence, isolated appearance updates and eight native page renders passed")
    }
}
