import AppKit
import SwiftUI

enum MeterAppearance {
    static let defaultOpacity = 0.92
    static let opacityRange = 0.65...1.0
    static func boundedOpacity(_ value: Double) -> Double {
        value.isFinite ? min(opacityRange.upperBound, max(opacityRange.lowerBound, value)) : defaultOpacity
    }
}

/// A retained, ordinary utility window: preferences stay open while the meter is dismissed.
@MainActor
final class MeterSettingsWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let store: MeterStore
    private let hosting = NSHostingView(rootView: AnyView(EmptyView()))

    init(store: MeterStore) {
        self.store = store
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 540),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.title = "AI Meter Settings"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 400)
        window.contentView = hosting
        window.center()
    }

    func windowWillClose(_ notification: Notification) { hosting.rootView = AnyView(EmptyView()) }

    func show() {
        if !window.isVisible { hosting.rootView = AnyView(MeterSettingsView(store: store)) }
        store.login.refresh()
        if let screen = window.screen ?? NSScreen.main {
            var frame = window.frame
            frame.size.width = min(frame.width, screen.visibleFrame.width)
            frame.size.height = min(frame.height, screen.visibleFrame.height)
            frame.origin.x = max(screen.visibleFrame.minX, min(frame.minX, screen.visibleFrame.maxX - frame.width))
            frame.origin.y = max(screen.visibleFrame.minY, min(frame.minY, screen.visibleFrame.maxY - frame.height))
            window.setFrame(frame, display: false)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

enum MeterSettingsPage: String, CaseIterable, Identifiable {
    case appearance = "Appearance", providers = "Providers", notifications = "Notifications", general = "General"
    var id: String { rawValue }
}

struct MeterSettingsView: View {
    @ObservedObject var store: MeterStore
    @State var page: MeterSettingsPage = .appearance

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $page) {
                ForEach(MeterSettingsPage.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().padding(16)
            Divider()
            Group {
                switch page {
                case .appearance: AppearanceSettings(store: store)
                case .providers: ProviderSettings(store: store, announcements: store.announcements)
                case .notifications: NotificationSettings(alerts: store.alerts, guidance: store.guidance)
                case .general: GeneralSettings(store: store, login: store.login, updater: store.updater)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, Locale(identifier: "en_GB"))
    }
}

private struct AppearanceSettings: View {
    @ObservedObject var store: MeterStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Form {
            Section("Panel") {
                Picker("Density", selection: $store.density) {
                    ForEach(Density.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                Text(densityDescription).font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Background opacity")
                        Spacer()
                        Text("\(Int((store.backgroundOpacity * 100).rounded()))%")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: Binding(get: { store.backgroundOpacity },
                                          set: { store.setBackgroundOpacity($0, persist: false) }),
                           in: MeterAppearance.opacityRange, step: 0.01,
                           onEditingChanged: { editing in
                               if !editing { store.setBackgroundOpacity(store.backgroundOpacity) }
                           }) { Text("Background opacity") }
                        .labelsHidden()
                        .disabled(reduceTransparency)
                    HStack { Text("Clearer"); Spacer(); Text("Solid") }
                        .font(.caption).foregroundStyle(.secondary)
                    if reduceTransparency {
                        Text("Reduce Transparency keeps the background solid.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 4)
                Toggle("Show activity", isOn: $store.showActivity)
            }
            Section("Dock and menu bar") {
                Toggle("Show floating dock", isOn: $store.showDock)
                Toggle("Lock dock to top of display", isOn: $store.dockLockedToTop).disabled(!store.showDock)
                Picker("Dock visibility", selection: $store.dockVisibilityMode) {
                    ForEach(DockVisibilityMode.allCases) { Text($0.title).tag($0) }
                }.disabled(!store.showDock)
                Text("Automatic modes use visible native Codex, ChatGPT, Claude, Cursor and Antigravity windows. Browser and terminal sessions are not detected. Attaching temporarily follows a window; your saved free position is retained.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Dock detail", selection: $store.dockStyle) {
                    ForEach(DockStyle.allCases) { Text($0.title).tag($0) }
                }.disabled(!store.showDock)
                Toggle("Show menu bar item", isOn: $store.showMenuBarItem)
                Toggle("Rings only in menu bar and dock", isOn: $store.iconOnly)
            }
            Section("Privacy") {
                Toggle("Hide account emails", isOn: $store.hideAccountEmails)
                Text("For screen sharing and screenshots. Emails, workspace names and Cursor account IDs are masked in the panel, dock, menu bar and Usage Sources. Each history still belongs to its original account.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
        .onDisappear { store.setBackgroundOpacity(store.backgroundOpacity) }
    }

    private var densityDescription: String {
        switch store.density {
        case .compact: return "At a glance: usage, resets and a small activity summary."
        case .standard: return "Daily view: usage and charts, with details on demand."
        case .expanded: return "Full view: limits, account details and charts inline."
        }
    }
}

private struct ProviderSettings: View {
    @ObservedObject var store: MeterStore
    @ObservedObject var announcements: ResetAnnouncements
    @State private var confirmingForget = false

    var body: some View {
        Form {
            Section("Show providers") {
                ForEach(Provider.allCases) { provider in
                    Toggle(provider.name, isOn: Binding(get: { store.enabled.contains(provider) },
                                                        set: { store.setEnabled(provider, $0) }))
                }
            }
            PlanCalibrationSettings(store: store)
            if store.enabled.contains(.claude) {
                Section("Claude") {
                    Text("When a Claude Code sign-in needs attention, use Sign In to Claude Code in the meter and finish in your browser.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if store.enabled.contains(.cursor) {
                // The late-answer callback can outlive this view; skip the read once Cursor is hidden.
                CursorKeychainSettings(refresh: { if store.enabled.contains(.cursor) { store.meter(.cursor).refresh() } })
            }
            if store.enabled.contains(.codex) {
                Section("Codex") {
                    Toggle("Codex reset announcements", isOn: $announcements.enabled)
                    Text("Checks the public RSS feed every 30 minutes.").font(.caption).foregroundStyle(.secondary)
                    Button("Forget other saved Codex accounts…") { confirmingForget = true }
                        .disabled(store.codexAccounts.others(than: store.meter(.codex).report, now: store.now).isEmpty)
                }
            }
        }.formStyle(.grouped)
        .confirmationDialog("Forget other saved Codex accounts?", isPresented: $confirmingForget) {
            Button("Forget accounts", role: .destructive) {
                store.codexAccounts.forgetAll(except: store.meter(.codex).report)
            }
        } message: { Text("The current account stays saved. This does not sign out of Codex.") }
    }
}

/// Opt-in Keychain read for Cursor's encrypted sign-in. Only these controls may start a lookup;
/// background refreshes never raise a Keychain prompt.
private struct CursorKeychainSettings: View {
    let refresh: () -> Void
    @AppStorage(CursorSafeStorage.enabledKey) private var enabled = false
    @AppStorage(CursorSafeStorage.deniedKey) private var denied = false
    @State private var checking = false
    @State private var outcome: CursorSafeStorage.AccessOutcome?

    var body: some View {
        Section("Cursor") {
            Toggle("Read Cursor sign-in from Keychain", isOn: Binding(get: { enabled }, set: { on in
                outcome = nil
                CursorSafeStorage.setEnabled(on)
                if on { connect() }
            }))
            Text("Cursor encrypts its sign-in with a key kept in macOS Keychain. AI Meter reads it only when you turn this on or choose Try Again, and keeps it in memory until AI Meter quits. macOS asks whether AI Meter may use \"Cursor Safe Storage\". Background refreshes never ask.")
                .font(.caption).foregroundStyle(.secondary)
            if enabled {
                HStack {
                    Button(checking ? "Checking…" : "Try Again", action: connect).disabled(checking)
                    if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }

    private var status: String? {
        switch outcome {
        case .ready?: return "Connected."
        case .denied?: return "Keychain access was denied. Cursor usage is not read until you choose Try Again."
        case .notFound?: return "Cursor's Keychain item was not found. Open Cursor and sign in, then try again."
        case .notSignedIn?: return "Sign in to the Cursor app first."
        case .undecryptable?: return "The Keychain key did not unlock Cursor's sign-in. Open Cursor to renew it, then try again."
        case .unavailable?: return "macOS did not complete the Keychain request. Try again."
        case .promptOpen?: return "macOS is still asking whether AI Meter may use \"Cursor Safe Storage\". Answer that dialog to continue."
        case .disabled?: return nil
        case nil: return denied ? "Keychain access was denied. Cursor usage is not read until you choose Try Again." : nil
        }
    }

    private func connect() {
        checking = true
        Task { @MainActor in
            // A dialog still open at the timeout reports its answer and refreshes Cursor when it arrives.
            let result = await CursorSafeStorage.requestAccess(onLateAnswer: { late in
                if outcome == .promptOpen { outcome = late }
                if late == .ready { refresh() }
            })
            outcome = result
            checking = false
            if result == .ready { refresh() }
        }
    }
}

private struct NotificationSettings: View {
    @ObservedObject var alerts: AlertCenter
    @ObservedObject var guidance: GuidanceSettings

    var body: some View {
        Form {
            Section("Notify me about") {
                ForEach(MeterAlert.Kind.allCases) { kind in
                    Toggle(kind.title, isOn: Binding(get: { alerts.enabled.contains(kind) },
                                                    set: { selected in
                                                        if alerts.enabled.contains(kind) != selected { alerts.toggle(kind) }
                                                    }))
                }
            }
            Section("Contextual tips") {
                Toggle("Show contextual tips", isOn: $guidance.enabled)
                Toggle("Use local activity history", isOn: $guidance.useHistory).disabled(!guidance.enabled)
                Text("Uses local aggregate token counts. Prompt text is never read or uploaded.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}

private struct GeneralSettings: View {
    @ObservedObject var store: MeterStore
    @ObservedObject var login: LoginPreference
    @ObservedObject var updater: ReleaseChecker

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(get: { login.enabled }, set: { login.setEnabled($0) }))
                if login.needsApproval {
                    Button("Approve Launch at Login…") { LoginPreference.openSettings() }
                }
            }
            Section("Updates") {
                Toggle("Automatically check for updates", isOn: $updater.automaticChecks)
                Button(updater.checking ? "Checking…" : "Check for Updates…") { updater.check() }
                    .disabled(updater.checking)
            }
            Section("iPhone") {
                Button("Connect iPhone…", action: store.connectPhone)
            }
            Section("Sync & devices") {
                DeviceSyncStatus(sync: store.sync, now: store.now)
                MacPeerQuotaView(sync: store.sync, now: store.now)
            }
            Section("About") {
                LabeledContent("AI Meter", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development build")
                LabeledContent("Build", value: BuildInfo.summary)
                LabeledContent("Built", value: BuildInfo.metadata["built_at"] as? String ?? "unknown")
                Link("Open repository", destination: ReleaseChecker.repository)
            }
        }.formStyle(.grouped)
    }
}
