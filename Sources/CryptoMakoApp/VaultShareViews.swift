import SwiftUI
import UIKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import LocalAuthentication
import PhotosUI
import UniformTypeIdentifiers
import Vision
import VisionKit
import CryptoMakoShared

// MARK: - Helpers

/// Face ID / Touch ID / device passcode before showing vault secrets. Fails closed: no passcode, no sheet.
enum DeviceOwnerCheck {
    static func authenticate(reason: String) async -> Result<Void, Error> {
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return .failure(ExplainedError("Set a device passcode in Settings to share a vault. CryptoMako asks for Face ID, Touch ID or the passcode before showing vault secrets."))
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .success(()) : .failure(ExplainedError("Authentication failed."))
        } catch {
            return .failure(error)
        }
    }
}

/// Copies to this device only (no Universal Clipboard) and clears after 60 s.
enum ExpiringPasteboard {
    static let lifetime: TimeInterval = 60

    static func copy(_ text: String) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(lifetime)]
        )
    }
}

enum QRCode {
    /// QR image for `text`, error correction M (shared spec).
    static func image(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return UIImage(cgImage: cg)
    }

    /// QR strings found in a picked photo (Vision).
    static func strings(in image: CGImage) -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue)
    }
}

struct SharedVault: Identifiable, Equatable {
    let id = UUID()
    let payload: VaultSharePayload
}

// MARK: - Share Vault sheet

struct ShareVaultView: View {
    let payload: VaultSharePayload
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSecret = false
    @State private var showPassword = false
    @State private var copied: String?

    static let warning = "Anyone who sees this code or these details has full access to this vault and its bucket: they can read, change and delete everything in it. Share it only with people you trust, in person."

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(Self.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                Section {
                    if let image = QRCode.image(for: payload.text) {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 320)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .accessibilityLabel("Vault QR code")
                    }
                } footer: {
                    Text("Scan with Scan Vault QR in Add Vault on another device. The code always holds every detail, including the secret key and password.")
                }
                Section("Details") {
                    row("Vault name", payload.name)
                    row("Endpoint", payload.endpoint)
                    row("Region", payload.region)
                    row("Bucket", payload.bucket)
                    row("Prefix", payload.prefix.isEmpty ? "(bucket root)" : payload.prefix, copyValue: payload.prefix)
                    row("Path-style addressing", payload.pathStyle ? "Yes" : "No", copyValue: nil)
                    row("Access key ID", payload.accessKeyId)
                    row("Secret access key", payload.secretAccessKey, hidden: !showSecret, reveal: $showSecret)
                    row("Vault password", payload.vaultPassword, hidden: !showPassword, reveal: $showPassword)
                }
                Section {
                    Text(payload.text)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.disabled)
                        .lineLimit(3)
                        .truncationMode(.middle)
                    Button {
                        copy("Vault code", payload.text)
                    } label: {
                        Label("Copy Vault Code", systemImage: "doc.on.doc")
                    }
                } header: {
                    Text("Vault code")
                } footer: {
                    Text("Paste it in Add Vault on another device. Copies stay on this device and are cleared from the clipboard after 60 seconds.")
                }
            }
            .navigationTitle("Share Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if let copied {
                    Text("\(copied) copied (cleared in 60 s)")
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.thinMaterial, in: Capsule())
                        .padding(.bottom, 12)
                }
            }
        }
        .overlay {
            // Hide secrets from the app switcher snapshot and while another app is on top.
            if scenePhase != .active {
                ZStack {
                    Rectangle().fill(.regularMaterial)
                    Label("Hidden while CryptoMako is in the background", systemImage: "eye.slash")
                        .foregroundStyle(.secondary)
                }
                .ignoresSafeArea()
            }
        }
    }

    @ViewBuilder
    private func row(_ label: String, _ value: String, copyValue: String?? = .none, hidden: Bool = false, reveal: Binding<Bool>? = nil) -> some View {
        let toCopy: String? = copyValue ?? value
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(hidden ? String(repeating: "•", count: 12) : value)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.disabled)
                    .lineLimit(hidden ? 1 : 4)
            }
            Spacer(minLength: 4)
            if let reveal {
                Button {
                    reveal.wrappedValue.toggle()
                } label: {
                    Image(systemName: reveal.wrappedValue ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(reveal.wrappedValue ? "Hide \(label)" : "Show \(label)")
            }
            if let toCopy {
                Button {
                    copy(label, toCopy)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Copy \(label)")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func copy(_ label: String, _ value: String) {
        ExpiringPasteboard.copy(value)
        copied = label
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copied == label { copied = nil }
        }
    }
}

// MARK: - Scan Vault QR

struct ScanVaultQRView: View {
    let onPayload: (VaultSharePayload) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var lastRejected: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var cameraState: CameraState = .checking

    enum CameraState { case checking, dataScanner, avFoundation, denied, unavailable }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    switch cameraState {
                    case .checking:
                        ProgressView().tint(.white)
                    case .dataScanner:
                        DataScannerQRView(onString: handle)
                    case .avFoundation:
                        AVQRScannerView(onString: handle)
                    case .denied:
                        cameraMessage("CryptoMako can't use the camera. Allow it in Settings, or choose a photo of the code or paste the vault code below.", settings: true)
                    case .unavailable:
                        cameraMessage("No camera is available. Choose a photo of the code or paste the vault code below.", settings: false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack(spacing: 12) {
                    if let error {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("Point the camera at the QR code from Share Vault on another device.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 12) {
                        PhotosPicker(selection: $photoItem, matching: .images) {
                            Label("Choose Photo", systemImage: "photo")
                        }
                        .buttonStyle(.bordered)
                        PasteButton(payloadType: String.self) { strings in
                            Task { @MainActor in handle(strings.first ?? "") }
                        }
                        .labelStyle(.titleAndIcon)
                    }
                }
                .padding()
            }
            .navigationTitle("Scan Vault QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { cameraState = await Self.resolveCamera() }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task { await scanPhoto(item) }
            }
        }
    }

    private func cameraMessage(_ text: String, settings: Bool) -> some View {
        VStack(spacing: 12) {
            Text(text)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            if settings, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("Open Settings") { UIApplication.shared.open(url) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding()
    }

    @MainActor
    private func handle(_ text: String) {
        do {
            let payload = try VaultSharePayload.decode(text)
            onPayload(payload)
            dismiss()
        } catch {
            // The camera reports the same code many times a second; keep one message.
            guard text != lastRejected else { return }
            lastRejected = text
            self.error = error.localizedDescription
        }
    }

    private func scanPhoto(_ item: PhotosPickerItem) async {
        defer { photoItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let cg = UIImage(data: data)?.cgImage
        else {
            error = "Couldn't open that photo."
            return
        }
        let found = await Task.detached { QRCode.strings(in: cg) }.value
        guard !found.isEmpty else {
            error = "No QR code found in that photo."
            return
        }
        lastRejected = nil
        if let good = found.first(where: { (try? VaultSharePayload.decode($0)) != nil }) {
            handle(good)
        } else {
            handle(found[0])
        }
    }

    @MainActor
    static func resolveCamera() async -> CameraState {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted: return .denied
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if !granted { return .denied }
        default: break
        }
        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable { return .dataScanner }
        if AVCaptureDevice.default(for: .video) != nil { return .avFoundation }
        return .unavailable
    }
}

/// VisionKit live scanner, QR only.
struct DataScannerQRView: UIViewControllerRepresentable {
    let onString: @MainActor (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onString: onString) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        vc.delegate = context.coordinator
        DispatchQueue.main.async { try? vc.startScanning() }
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) {
        vc.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onString: @MainActor (String) -> Void
        init(onString: @escaping @MainActor (String) -> Void) { self.onString = onString }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            report(addedItems)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            report([item])
        }

        private func report(_ items: [RecognizedItem]) {
            for item in items {
                if case .barcode(let code) = item, let text = code.payloadStringValue {
                    MainActor.assumeIsolated { onString(text) }
                    return
                }
            }
        }
    }
}

/// AVFoundation fallback for devices without VisionKit's live scanner.
struct AVQRScannerView: UIViewControllerRepresentable {
    let onString: @MainActor (String) -> Void

    func makeUIViewController(context: Context) -> AVQRScannerController {
        let vc = AVQRScannerController()
        vc.onString = onString
        return vc
    }

    func updateUIViewController(_ vc: AVQRScannerController, context: Context) {}
}

final class AVQRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onString: (@MainActor (String) -> Void)?
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input)
        else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
        if let connection = preview?.connection, let scene = view.window?.windowScene {
            let angle: CGFloat
            switch scene.interfaceOrientation {
            case .landscapeLeft: angle = 180
            case .landscapeRight: angle = 0
            case .portraitUpsideDown: angle = 270
            default: angle = 90
            }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { if !session.isRunning { session.startRunning() } }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { if session.isRunning { session.stopRunning() } }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let code = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first(where: { $0.type == .qr }),
              let text = code.stringValue
        else { return }
        MainActor.assumeIsolated { onString?(text) }
    }
}
