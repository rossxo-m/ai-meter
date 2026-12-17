import AVFoundation
import SwiftUI
import UIKit

struct ScanPairingView: View {
    let store: PeerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var permission = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var review = PairingReviewState()
    @State private var pastedCode = ""
    @State private var message: String?
    @State private var scanning = true
    @State private var connecting = false
    @State private var showPaste = false

    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 20) {
                if let code = review.code {
                    Text("Connect to this computer?").font(.title2.bold())
                    Text(code.host).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    Text("Only connect if you opened Connect iPhone on this computer. AI Meter reads usage snapshots over Tailscale HTTPS.")
                    Button(connecting ? "Connecting…" : "Connect") { Task { await connect(code) } }
                        .buttonStyle(.borderedProminent).disabled(connecting)
                    Button("Scan Again") { reset() }.disabled(connecting)
                } else if permission == .authorized, scanning {
                    Text("On your computer, open AI Meter → Connect iPhone → Show Pairing QR Code.")
                    let generation = review.generation
                    QRCodeCamera(onCode: { accept($0, generation: generation) }, onFailure: {
                        guard generation == review.generation, review.accepting else { return }
                        message = $0; scanning = false
                    })
                        .id(generation).frame(minHeight: 240, maxHeight: 360).clipShape(RoundedRectangle(cornerRadius: 16))
                        .accessibilityLabel("Camera scanning for an AI Meter pairing QR code")
                    Text("Scanning previews the device before connecting.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if permission == .denied || permission == .restricted {
                    Text("Camera access is unavailable. Allow Camera for AI Meter in Settings, or paste a pairing code below.")
                    if permission == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open Settings", destination: url)
                    }
                } else if permission == .notDetermined {
                    ProgressView("Requesting camera access…")
                }
                if let message {
                    Text(message).foregroundStyle(.orange)
                    if review.code == nil { Button("Try Again") { reset() } }
                }
                if review.code == nil {
                    DisclosureGroup("Paste pairing code instead", isExpanded: $showPaste) {
                        VStack(alignment: .leading, spacing: 10) {
                            SecureField("ai-meter://pair/v1?…", text: $pastedCode)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("Review Pairing Code") {
                                if !review.accepting && review.code == nil {
                                    review = PairingReviewState()
                                    message = nil
                                }
                                accept(pastedCode, generation: review.generation)
                                pastedCode = ""
                            }
                                .disabled(pastedCode.isEmpty)
                            Text("Pasting never connects automatically.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }.padding(.top, 8)
                    }
                }
                Spacer()
            }
            .padding() }.navigationTitle("Scan QR Code")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(connecting) } }
        }
        .interactiveDismissDisabled(connecting)
        .task {
            await updatePermission()
            if permission == .denied || permission == .restricted || !scanning { showPaste = true }
        }
        .onChange(of: permission) { _, next in
            if next == .denied || next == .restricted { showPaste = true }
        }
        .onChange(of: scanning) { _, active in
            if !active && review.code == nil { showPaste = true }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { review.clear(); pastedCode = ""; scanning = false }
            else { Task { await updatePermission(); reset() } }
        }
        .onDisappear { review.clear(); pastedCode = ""; scanning = false }
    }

    @MainActor private func updatePermission() async {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        permission = AVCaptureDevice.authorizationStatus(for: .video)
    }

    private func reset() { review = PairingReviewState(); message = nil; scanning = true }

    private func accept(_ text: String, generation: UUID) {
        guard review.receive(text, generation: generation) else { return }
        scanning = false
        message = review.error
    }

    @MainActor private func connect(_ code: PhonePairingCode) async {
        guard !connecting else { return }
        connecting = true
        message = nil
        defer { connecting = false }
        do {
            try await store.add(host: code.host, token: code.token)
            review.clear()
            dismiss()
        } catch {
            message = (error as? PeerFailure)?.localizedDescription ?? "Unable to connect. Check Tailscale on both devices and try again."
        }
    }
}

private struct QRCodeCamera: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onFailure: (String) -> Void
    func makeUIViewController(context: Context) -> QRCodeCameraController {
        QRCodeCameraController(onCode: onCode, onFailure: onFailure)
    }
    func updateUIViewController(_ uiViewController: QRCodeCameraController, context: Context) {}
    static func dismantleUIViewController(_ controller: QRCodeCameraController, coordinator: ()) { controller.stop() }
}

private final class QRCodeCameraController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "AIMeterPhone.pairing-camera")
    private var preview: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var received = false
    private let onCode: (String) -> Void
    private let onFailure: (String) -> Void
    private let lifecycle = CameraLifecycle()

    init(onCode: @escaping (String) -> Void, onFailure: @escaping (String) -> Void) {
        self.onCode = onCode
        self.onFailure = onFailure
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        self.preview = preview
        queue.async { [self] in configure() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview ?? 90
        if let connection = preview?.connection, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    private func configure() {
        guard !lifecycle.stopped else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera) else {
            fail("No camera is available. Use manual pairing in Devices on this iPhone.")
            return
        }
        let metadata = AVCaptureMetadataOutput()
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(metadata) else {
            session.commitConfiguration()
            fail("The camera could not start. Close other camera apps, try again, or use manual pairing.")
            return
        }
        session.addInput(input)
        session.addOutput(metadata)
        guard metadata.availableMetadataObjectTypes.contains(.qr) else {
            session.commitConfiguration()
            fail("QR scanning is unavailable. Use manual pairing in Devices.")
            return
        }
        metadata.setMetadataObjectsDelegate(self, queue: .main)
        metadata.metadataObjectTypes = [.qr]
        session.commitConfiguration()
        guard !lifecycle.stopped else { return }
        session.startRunning()
        if !session.isRunning { fail("The camera could not start. Try again or use manual pairing."); return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.lifecycle.stopped, let preview = self.preview else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: preview)
            self.rotationCoordinator = coordinator
            self.rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async {
                    guard let connection = self?.preview?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !received, !lifecycle.stopped,
              let value = metadataObjects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first else { return }
        received = true
        stop()
        onCode(value)
    }

    func stop() {
        lifecycle.stop()
        rotationObservation?.invalidate()
        rotationObservation = nil
        rotationCoordinator = nil
        queue.async { [session] in if session.isRunning { session.stopRunning() } }
    }
    private func fail(_ message: String) {
        DispatchQueue.main.async { [self] in guard !lifecycle.stopped else { return }; onFailure(message) }
    }
}

/// Dismantling may arrive while camera configuration is queued; do not restart a dismissed camera.
private final class CameraLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var stopped: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func stop() { lock.lock(); value = true; lock.unlock() }
}
