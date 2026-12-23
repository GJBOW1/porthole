import AVFoundation
import OSLog
import PortholeTransport
import SwiftUI
import UIKit

private let scannerLog = Logger(subsystem: "com.greggbowen.porthole", category: "QRScanner")

/// QR + manual address/code pairing sheet per SPEC §2.4.
struct PairingSheet: View {
    public enum InitialTab: Hashable {
        case scanQR
        case manual
    }

    let appModel: ClientAppModel
    let preselectedNearbyMac: DiscoveredMac?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: InitialTab
    @State private var hostInput: String = ""
    @State private var portInput: String = "47800"
    @State private var codeInput: String = ""
    @State private var errorBanner: String? = nil
    @State private var isSubmitting: Bool = false
    @State private var cameraAccess: CameraAccess = CameraAccess.current
    @State private var scannerError: String? = nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    init(
        appModel: ClientAppModel,
        initialTab: InitialTab = .scanQR,
        preselectedNearbyMac: DiscoveredMac? = nil
    ) {
        self.appModel = appModel
        self.preselectedNearbyMac = preselectedNearbyMac
        self._selectedTab = State(initialValue: preselectedNearbyMac != nil ? .manual : initialTab)
        if let nearby = preselectedNearbyMac {
            self._hostInput = State(initialValue: nearby.displayName)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if preselectedNearbyMac == nil {
                    Picker("Pairing Method", selection: $selectedTab) {
                        Text("Scan QR").tag(InitialTab.scanQR)
                        Text("Enter Address").tag(InitialTab.manual)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                }

                if let errorBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                        Text(errorBanner)
                            .font(.subheadline)
                        Spacer()
                    }
                    .padding(12)
                    .background(.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal)
                }

                if selectedTab == .scanQR && preselectedNearbyMac == nil {
                    qrScannerSection
                } else {
                    manualAddressSection
                }

                Spacer()
            }
            .padding(.top, 12)
            .navigationTitle(preselectedNearbyMac.map { "Pair \($0.displayName)" } ?? "Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task(id: selectedTab) {
                if selectedTab == .scanQR { await requestCameraIfNeeded() }
            }
            .onChange(of: scenePhase) { _, phase in
                // Coming back from Settings: pick up a newly granted permission.
                if phase == .active { cameraAccess = CameraAccess.current }
            }
        }
    }

    private func requestCameraIfNeeded() async {
        cameraAccess = CameraAccess.current
        guard cameraAccess == .notDetermined else { return }
        scannerLog.info("Requesting camera access")
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        scannerLog.info("Camera access granted=\(granted, privacy: .public)")
        cameraAccess = CameraAccess.current
    }

    @ViewBuilder
    private var qrScannerSection: some View {
        if !QRCameraViewController.hasCamera {
            scannerFallback(
                symbol: "qrcode.viewfinder",
                title: "This device can't scan QR codes.",
                detail: "Pair with your Mac's address and 6-digit code instead.",
                showsSettings: false
            )
        } else {
            switch cameraAccess {
            case .notDetermined:
                ProgressView("Asking for camera access…")
                    .frame(maxWidth: .infinity, minHeight: 240)
            case .denied, .restricted:
                scannerFallback(
                    symbol: "camera.fill",
                    title: "Porthole needs the camera to scan the code.",
                    detail: cameraAccess == .restricted
                        ? "Camera access is restricted on this iPhone. You can pair with the address and code instead."
                        : "Turn on Camera for Porthole in Settings, or pair with the address and code instead.",
                    showsSettings: cameraAccess == .denied
                )
            case .authorized:
                if let scannerError {
                    scannerFallback(
                        symbol: "exclamationmark.triangle",
                        title: "The camera couldn't start.",
                        detail: scannerError,
                        showsSettings: false
                    )
                } else {
                    QRCameraRepresentable(
                        onScannedURI: { scannedPayload in
                            guard !isSubmitting else { return }
                            submitQR(scannedPayload)
                        },
                        onFailure: { message in scannerError = message }
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 360)
                    .padding(.horizontal)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(.white.opacity(0.25), lineWidth: 1)
                            .padding(.horizontal)
                    )

                    Text("Open Porthole in your Mac's menu bar, click Pair New Device, then confirm on your Mac after scanning.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
        }
    }

    private func scannerFallback(symbol: String, title: String, detail: String, showsSettings: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if showsSettings {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(.borderedProminent)
            }
            Button("Enter Address Instead") {
                selectedTab = .manual
            }
            .buttonStyle(.bordered)
        }
        .padding(28)
    }

    private var manualAddressSection: some View {
        Form {
            if let nearby = preselectedNearbyMac {
                Section("Nearby Mac") {
                    LabeledContent("Name", value: nearby.displayName)
                }
            } else {
                Section("Mac Address") {
                    TextField("my-mac.tailnet-name.ts.net or 100.x.x.x", text: $hostInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    TextField("Port", text: $portInput)
                        .keyboardType(.numberPad)
                }
            }

            Section {
                TextField("6-digit code", text: $codeInput)
                    .keyboardType(.numberPad)
                    .font(.system(.title3, design: .monospaced))
            } header: {
                Text("One-Time Pairing Code")
            } footer: {
                Text("You'll confirm a 6-digit verification code on both screens and approve on your Mac before trust is saved.")
            }

            Section {
                Button {
                    submitManual()
                } label: {
                    HStack {
                        Spacer()
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Text("Connect & Verify")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                }
                .disabled(isSubmitting || codeInput.trimmingCharacters(in: .whitespaces).count != 6 || (preselectedNearbyMac == nil && hostInput.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
    }

    private func submitQR(_ raw: String) {
        isSubmitting = true
        errorBanner = nil
        Task {
            do {
                try await appModel.pairWithQRString(raw)
                dismiss()
            } catch {
                errorBanner = ClientAppModel.friendlyErrorMessage(for: error)
                isSubmitting = false
            }
        }
    }

    private func submitManual() {
        isSubmitting = true
        errorBanner = nil
        let cleanCode = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(portInput) ?? 47800

        Task {
            do {
                if let nearby = preselectedNearbyMac {
                    try await appModel.pairManually(hostOrServiceEndpoint: .bonjour(nearby), code: cleanCode)
                } else {
                    let cleanHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    try await appModel.pairManually(
                        hostOrServiceEndpoint: .hostPort(host: cleanHost, port: port),
                        code: cleanCode
                    )
                }
                dismiss()
            } catch {
                errorBanner = ClientAppModel.friendlyErrorMessage(for: error)
                isSubmitting = false
            }
        }
    }
}

/// Camera permission state for the QR scanner.
private enum CameraAccess: Equatable {
    case notDetermined, authorized, denied, restricted

    static var current: CameraAccess {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }
}

/// Live camera preview + QR detection for `porthole://pair` codes.
///
/// The first fix used VisionKit's `DataScannerViewController` as a child of a
/// host controller. `startScanning()` succeeded (device log, 9:20:34 AM ET),
/// but the preview stayed black: the host's bounds were still zero in
/// `viewDidLoad`, there was no `viewDidLayoutSubviews` resize, and the
/// scanner's internal preview layer never got a non-zero frame. This
/// implementation owns the `AVCaptureVideoPreviewLayer`, sizes it whenever
/// the view lays out, and starts the session on a background queue after
/// the camera input is attached and the view has a real size.
private struct QRCameraRepresentable: UIViewControllerRepresentable {
    let onScannedURI: (String) -> Void
    let onFailure: (String) -> Void

    func makeUIViewController(context: Context) -> QRCameraViewController {
        let vc = QRCameraViewController()
        vc.onScannedURI = onScannedURI
        vc.onFailure = onFailure
        return vc
    }

    func updateUIViewController(_ uiViewController: QRCameraViewController, context: Context) {
        uiViewController.onScannedURI = onScannedURI
        uiViewController.onFailure = onFailure
    }
}

final class QRCameraViewController: UIViewController {
    static var hasCamera: Bool {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
            || AVCaptureDevice.default(for: .video) != nil
    }

    var onScannedURI: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer { (view as! QRPreviewView).previewLayer }
    private let sessionQueue = DispatchQueue(label: "com.greggbowen.porthole.qr-camera")
    private var hasConfigured = false
    private var hasDelivered = false
    private var hasReportedFailure = false
    private var wantsRunning = false
    private var lastLoggedBounds: CGRect = .null
    private let metadataDelegate = MetadataDelegate()

    override func loadView() {
        view = QRPreviewView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.layer.cornerRadius = 18
        view.layer.cornerCurve = .continuous
        view.layer.masksToBounds = true

        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateVideoOrientation()
        if view.bounds != lastLoggedBounds {
            lastLoggedBounds = view.bounds
            scannerLog.info("Preview laid out bounds=\(self.view.bounds.debugDescription, privacy: .public) layer=\(self.previewLayer.frame.debugDescription, privacy: .public) running=\(self.session.isRunning)")
        }
        if wantsRunning { startSessionIfNeeded() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        wantsRunning = true
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        scannerLog.info("viewDidAppear auth=\(String(describing: status.rawValue), privacy: .public) bounds=\(self.view.bounds.debugDescription, privacy: .public)")
        startSessionIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        wantsRunning = false
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func startSessionIfNeeded() {
        guard wantsRunning else { return }
        guard view.bounds.width > 1, view.bounds.height > 1 else {
            scannerLog.info("Deferring camera start; bounds still \(self.view.bounds.debugDescription, privacy: .public)")
            return
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.hasConfigured {
                do {
                    try self.configureSession()
                    self.hasConfigured = true
                } catch {
                    scannerLog.error("Session configuration failed: \(String(describing: error), privacy: .public)")
                    self.reportFailure("The camera couldn't start. Pair with the address and code instead.")
                    return
                }
            }
            guard self.wantsRunning else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            let running = self.session.isRunning
            scannerLog.info("Capture session startRunning; isRunning=\(running)")
            DispatchQueue.main.async { [weak self] in self?.updateVideoOrientation() }
            if !running {
                self.reportFailure("The camera is already in use. Close other camera apps and try again, or pair with the address and code.")
            }
        }
    }

    private func configureSession() throws {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .authorized else {
            throw CameraStartError.notAuthorized
        }
        session.beginConfiguration()
        if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video) else {
            session.commitConfiguration()
            throw CameraStartError.noCamera
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw CameraStartError.cannotAddInput
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CameraStartError.cannotAddOutput
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(metadataDelegate, queue: .main)
        metadataDelegate.handler = { [weak self] payload in self?.handleScannedPayload(payload) }
        if output.availableMetadataObjectTypes.contains(.qr) {
            output.metadataObjectTypes = [.qr]
        }

        session.commitConfiguration()
        scannerLog.info("Session configured device=\(device.localizedName, privacy: .public)")
    }

    private func updateVideoOrientation() {
        guard let connection = previewLayer.connection else { return }
        let angle: CGFloat
        switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeRight: angle = 0
        case .landscapeLeft: angle = 180
        case .portraitUpsideDown: angle = 270
        default: angle = 90
        }
        if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
            connection.videoRotationAngle = angle
        }
    }

    private func reportFailure(_ message: String) {
        guard !hasReportedFailure else { return }
        hasReportedFailure = true
        DispatchQueue.main.async { [weak self] in
            self?.onFailure?(message)
        }
    }

    private func handleScannedPayload(_ payload: String) {
        guard !hasDelivered else { return }
        hasDelivered = true
        wantsRunning = false
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
        scannerLog.info("Scanned pairing QR")
        onScannedURI?(payload)
    }

    /// Isolated from the main-actor view controller so the AVFoundation
    /// delegate conformance is legal under Swift 6.
    private final class MetadataDelegate: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        var handler: ((String) -> Void)?

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            for object in metadataObjects {
                guard let code = object as? AVMetadataMachineReadableCodeObject,
                      code.type == .qr,
                      let payload = code.stringValue,
                      payload.lowercased().hasPrefix("porthole://pair") else { continue }
                handler?(payload)
                return
            }
        }
    }
}

/// A view whose backing layer *is* the preview layer, so it always matches the view's bounds.
final class QRPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

private enum CameraStartError: Error {
    case notAuthorized, noCamera, cannotAddInput, cannotAddOutput
}
