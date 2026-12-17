import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
final class PhonePairingWindow: NSObject, NSWindowDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 680),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let hosting = NSHostingView(rootView: AnyView(EmptyView()))

    override init() {
        super.init()
        window.title = "Connect iPhone"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = hosting
        window.sharingType = .none
        window.center()
    }

    func show() {
        if !window.isVisible { hosting.rootView = AnyView(PhonePairingView()) }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { hosting.rootView = AnyView(EmptyView()) }
}

private struct PhonePairingView: View {
    @State private var requestedHost = ""
    @State private var image: NSImage?
    @State private var host: String?
    @State private var pairingText: String?
    @State private var error: String?
    @State private var checking = false
    @State private var generation = UUID()
    @State private var preparation: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Scan with AI Meter on iPhone").font(.title2.bold())
                Text("On your iPhone, open Devices → Scan QR Code. Both devices need to be connected to the same Tailscale account/network.")
                if let image, let host { qrContent(image: image, host: host) }
                else { setupContent }
            }.padding(24)
        }
        .frame(width: 440, height: 680)
        .onDisappear { preparation?.cancel(); clear() }
    }

    private func qrContent(image: NSImage, host: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(nsImage: image).interpolation(.none).resizable().frame(width: 256, height: 256)
                .padding(12).background(.white).frame(maxWidth: .infinity)
                .accessibilityLabel("Private AI Meter pairing QR code")
            Text(host).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Text("This QR code contains your shared sync token. Anyone who can scan it and reach this Tailscale network can read your usage. Keep it private and close this window after pairing.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Hide QR Code") { clear() }
                Button("Copy Private Pairing Code", action: copyCode)
            }
            Text("If the camera is unavailable, paste the private code in Scan QR Code on iPhone. Copying puts the sync token on your clipboard. AI Meter clears it after a minute while running, unless you copy something else.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var setupContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            DisclosureGroup("Advanced options") {
                TextField("HTTPS name · device.tailnet.ts.net", text: $requestedHost)
                    .textFieldStyle(.roundedBorder).disabled(checking)
                Text("Normally discovered automatically. An entered name must match this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if checking { ProgressView("Checking Tailscale and AI Meter…") }
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            Button(checking ? "Checking…" : "Show Pairing QR Code") { preparation = Task { await prepare() } }
                .disabled(checking)
            HStack {
                Button("Open Tailscale") { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Tailscale.app")) }
                Link("Tailscale setup help", destination: URL(string: "https://tailscale.com/docs/features/tailscale-serve")!)
            }
            Text("One-time setup: install Tailscale on iPhone, sign in to the same Tailscale account/network, and allow its VPN connection. On this Mac, enable tailnet HTTPS and Tailscale Serve for AI Meter.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Manual pairing is also available in the iPhone app’s Devices screen.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func copyCode() {
        guard let pairingText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pairingText, forType: .string)
        let change = NSPasteboard.general.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            if NSPasteboard.general.changeCount == change { NSPasteboard.general.clearContents() }
        }
    }

    private func clear() { generation = UUID(); image = nil; host = nil; pairingText = nil }

    @MainActor private func prepare() async {
        clear()
        let requestID = generation
        error = nil
        checking = true
        defer { checking = false }
        do {
            guard let token = SyncConfig.token else { throw PairingSetupFailure.missingToken }
            let host = try await PhonePairingSetup.discover(requestedHost: requestedHost)
            try await PhonePairingSetup.verifyListener(token: token)
            let code = try PhonePairingCode(host: host, token: token)
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(code.encoded.utf8)
            filter.correctionLevel = "M"
            guard let output = filter.outputImage,
                  let cg = CIContext().createCGImage(output, from: output.extent) else { throw PairingSetupFailure.qrUnavailable }
            guard generation == requestID, !Task.isCancelled else { return }
            self.host = host
            pairingText = code.encoded
            image = NSImage(cgImage: cg, size: NSSize(width: output.extent.width, height: output.extent.height))
        } catch {
            guard generation == requestID else { return }
            self.error = (error as? PairingSetupFailure)?.localizedDescription ?? PairingSetupFailure.qrUnavailable.localizedDescription
        }
    }
}
