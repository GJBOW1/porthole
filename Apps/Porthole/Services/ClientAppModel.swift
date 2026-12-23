import AVFoundation
import CoreMedia
import Foundation
import LocalAuthentication
import Network
import Observation
import PortholeCrypto
import PortholeProtocol
import PortholeTransport
import Synchronization
import UIKit

private final class WeakSampleRendererBox: @unchecked Sendable {
    weak var renderer: AVSampleBufferVideoRenderer?

    init(_ renderer: AVSampleBufferVideoRenderer) {
        self.renderer = renderer
    }
}

@MainActor
@Observable
public final class ActiveClientSession: Identifiable {
    public enum Backing {
        case live(PortholeConnection)
        case practice(PracticeMacEngine)
    }

    public let id = UUID()
    public let title: String
    public let peerFingerprint: String?
    public let sas: String?
    public private(set) var awaitingSASConfirmation: Bool
    public private(set) var waitingForPeerSAS: Bool = false
    public private(set) var hostState: HostStateSnapshot
    public private(set) var connectionError: String?
    public private(set) var displayCursorX: Double = 0.5
    public private(set) var displayCursorY: Double = 0.5
    public var inputMode: SurfaceInputMode
    public var isKeyboardHidden: Bool = false

    public let backing: Backing
    public let decoder = VideoDecoderService()
    public let dictation = SpeechDictationController()
    public var onSessionEnded: ((String?) -> Void)?

    private var cursorPredictor = CursorPredictor(x: 0.5, y: 0.5, widthPoints: 1920, heightPoints: 1080)
    private let latestSampleBox = LockedBox<DisplaySamplePacket?>(nil)
    private let frameSequenceBox = LockedBox<UInt64>(0)
    private let lastReportedSizeBox = LockedBox<CGSize>(.zero)
    private let rendererSinkBox = LockedBox<(@Sendable (DisplaySamplePacket) -> Void)?>(nil)
    private var inputSender: CoalescingInputSender?
    private var receiveTask: Task<Void, Never>?
    private var firstFrameWatchdogTask: Task<Void, Never>?
    private let onConfirmTrustPin: (() -> Void)?
    private var localConfirmedSAS: Bool = false
    private var remoteConfirmedSAS: Bool = false
    private var deferredQuality: StreamQuality?
    private var deferredViewport: (width: Int, height: Int)?

    public init(
        title: String,
        peerFingerprint: String?,
        sas: String?,
        awaitingSASConfirmation: Bool,
        requiresClientSASConfirmation: Bool = false,
        defaultInputMode: SurfaceInputMode,
        backing: Backing,
        onConfirmTrustPin: (() -> Void)? = nil
    ) {
        self.title = title
        self.peerFingerprint = peerFingerprint
        self.sas = sas
        self.awaitingSASConfirmation = awaitingSASConfirmation
        self.inputMode = defaultInputMode
        self.backing = backing
        self.onConfirmTrustPin = onConfirmTrustPin

        if awaitingSASConfirmation && !requiresClientSASConfirmation {
            self.localConfirmedSAS = true
            self.waitingForPeerSAS = true
        }

        switch backing {
        case .practice(let engine):
            let snap = engine.hostState
            self.hostState = snap
            self.cursorPredictor = CursorPredictor(
                x: snap.cursorX,
                y: snap.cursorY,
                widthPoints: snap.activeDisplayWidthPoints,
                heightPoints: snap.activeDisplayHeightPoints
            )
            self.displayCursorX = snap.cursorX
            self.displayCursorY = snap.cursorY
        case .live:
            self.hostState = HostStateSnapshot(frontApp: nil, runningApps: [], cursorX: 0.5, cursorY: 0.5)
        }

        dictation.onCommittedText = { [weak self] committed in
            self?.send(.text(committed))
        }
        dictation.onWisprHold = { [weak self] down in
            self?.send(.hotkeyHold(.wisprFlowPushToTalk, down: down))
        }
        if case .practice = backing { dictation.allowsWisprOnMac = false }

        if case .live(let conn) = backing {
            self.inputSender = CoalescingInputSender { msg in
                try await conn.send(msg)
            }

            let sampleBox = self.latestSampleBox
            let seqBox = self.frameSequenceBox
            let sinkBox = self.rendererSinkBox
            decoder.onDisplaySampleBuffer = { packet in
                sampleBox.set(packet)
                seqBox.withLock { $0 &+= 1 }
                sinkBox.get()?(packet)
            }
            decoder.onNeedsKeyframe = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.send(.requestKeyframe)
                }
            }
            startReceiveLoop(connection: conn)
            if !awaitingSASConfirmation {
                startFirstFrameWatchdog()
            }
        }
    }

    public var isPractice: Bool {
        if case .practice = backing { return true }
        return false
    }

    public var practiceEngine: PracticeMacEngine? {
        if case .practice(let engine) = backing { return engine }
        return nil
    }

    public var activeDisplay: HostDisplayInfo? {
        if let activeID = hostState.activeDisplayID,
           let match = hostState.displays.first(where: { $0.displayID == activeID }) {
            return match
        }
        return hostState.displays.first(where: \.isMain) ?? hostState.displays.first
    }

    /// Connects `AVSampleBufferVideoRenderer` directly to the hardware decode callback (avoiding MainActor frame latency)
    /// and immediately replays the latest decoded sample if one arrived before the view mounted.
    public func attachSampleRenderer(
        _ renderer: AVSampleBufferVideoRenderer,
        onFrameSizeChanged: @escaping @MainActor (CGSize) -> Void
    ) {
        let weakBox = WeakSampleRendererBox(renderer)
        let sizeBox = self.lastReportedSizeBox

        let sink: @Sendable (DisplaySamplePacket) -> Void = { packet in
            if let target = weakBox.renderer {
                if target.status == .failed {
                    target.flush()
                }
                target.enqueue(packet.sampleBuffer)
            }
            let sizeChanged = sizeBox.withLock { last -> Bool in
                if last != packet.size {
                    last = packet.size
                    return true
                }
                return false
            }
            if sizeChanged {
                let newSize = packet.size
                Task { @MainActor in
                    onFrameSizeChanged(newSize)
                }
            }
        }

        rendererSinkBox.set(sink)

        if let cached = latestSampleBox.get() {
            if renderer.status == .failed {
                renderer.flush()
            }
            renderer.enqueue(cached.sampleBuffer)
            lastReportedSizeBox.set(cached.size)
            onFrameSizeChanged(cached.size)
        }
    }

    // MARK: - Instant Predicted Cursor & Trackpad Ballistics

    public func beginLocalPointerGlide() {
        cursorPredictor.beginGlide(at: ProcessInfo.processInfo.systemUptime)
    }

    public func movePointerBallistic(
        rawDX: Double,
        rawDY: Double,
        dtSeconds: Double,
        speed: TrackpadSpeed
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let (dx, dy) = TrackpadBallistics.accelerate(
            dx: rawDX,
            dy: rawDY,
            dtSeconds: dtSeconds,
            speed: speed
        )
        guard dx != 0 || dy != 0 else { return }
        cursorPredictor.moveLocal(dx: dx, dy: dy, at: now)
        displayCursorX = cursorPredictor.x
        displayCursorY = cursorPredictor.y
        send(.pointerMove(dx: dx, dy: dy))
    }

    public func endLocalPointerGlide() {
        cursorPredictor.endGlide(at: ProcessInfo.processInfo.systemUptime)
    }

    public func movePointerAbsolutePredicted(x: Double, y: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        cursorPredictor.setLocalAbsolute(x: x, y: y, at: now)
        displayCursorX = cursorPredictor.x
        displayCursorY = cursorPredictor.y
        send(.pointerAbsolute(x: x, y: y))
    }

    public func selectDisplay(_ displayID: UInt32) {
        let now = ProcessInfo.processInfo.systemUptime
        if let target = hostState.displays.first(where: { $0.displayID == displayID }) {
            hostState.activeDisplayID = displayID
            hostState.activeDisplayWidthPoints = Double(target.widthPoints)
            hostState.activeDisplayHeightPoints = Double(target.heightPoints)
            cursorPredictor.updateDisplaySize(
                widthPoints: Double(target.widthPoints),
                heightPoints: Double(target.heightPoints)
            )
        }
        cursorPredictor.setLocalAbsolute(x: 0.5, y: 0.5, at: now)
        displayCursorX = cursorPredictor.x
        displayCursorY = cursorPredictor.y
        lastReportedSizeBox.set(.zero)
        let preSwitchSeq = frameSequenceBox.get()
        send(.selectDisplay(displayID: displayID))
        startPostSwitchFrameWatchdog(afterSequence: preSwitchSeq)
    }

    /// Activates `app` on the Mac and immediately follows it to whichever monitor hosts its window.
    public func activateApp(_ app: RunningAppInfo) {
        var updatedFront: RunningAppInfo?
        for idx in hostState.runningApps.indices {
            let active = (hostState.runningApps[idx].bundleID == app.bundleID)
            hostState.runningApps[idx].isActive = active
            if active {
                updatedFront = hostState.runningApps[idx]
            }
        }
        if let updatedFront {
            hostState.frontApp = updatedFront
        }

        if let targetDisplayID = app.displayID,
           targetDisplayID != hostState.activeDisplayID,
           let target = hostState.displays.first(where: { $0.displayID == targetDisplayID }) {
            let now = ProcessInfo.processInfo.systemUptime
            hostState.activeDisplayID = targetDisplayID
            hostState.activeDisplayWidthPoints = Double(target.widthPoints)
            hostState.activeDisplayHeightPoints = Double(target.heightPoints)
            cursorPredictor.updateDisplaySize(
                widthPoints: Double(target.widthPoints),
                heightPoints: Double(target.heightPoints)
            )
            cursorPredictor.setLocalAbsolute(x: 0.5, y: 0.5, at: now)
            displayCursorX = cursorPredictor.x
            displayCursorY = cursorPredictor.y
            lastReportedSizeBox.set(.zero)
            let preSwitchSeq = frameSequenceBox.get()
            send(.command(.activateApp(bundleID: app.bundleID)))
            startPostSwitchFrameWatchdog(afterSequence: preSwitchSeq)
            return
        }

        send(.command(.activateApp(bundleID: app.bundleID)))
    }

    // MARK: - Pairing SAS & Session Lifecycle

    public func confirmManualSAS() {
        guard awaitingSASConfirmation, !localConfirmedSAS else { return }
        localConfirmedSAS = true
        waitingForPeerSAS = !remoteConfirmedSAS
        send(.sasConfirmation(confirmed: true))
        maybeCompleteMutualSAS()
    }

    private func maybeCompleteMutualSAS() {
        guard awaitingSASConfirmation, localConfirmedSAS, remoteConfirmedSAS else { return }
        onConfirmTrustPin?()
        waitingForPeerSAS = false
        awaitingSASConfirmation = false
        if let q = deferredQuality {
            deferredQuality = nil
            send(.quality(q))
        }
        if let vp = deferredViewport {
            deferredViewport = nil
            send(.viewport(width: vp.width, height: vp.height))
        }
        send(.requestKeyframe)
        startFirstFrameWatchdog()
    }

    public func rejectManualSAS() {
        dictation.cancel()
        firstFrameWatchdogTask?.cancel()
        firstFrameWatchdogTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        decoder.reset()
        let sender = inputSender
        inputSender = nil
        if case .live(let conn) = backing {
            Task {
                await sender?.shutdown()
                try? await conn.send(.sasConfirmation(confirmed: false))
                try? await conn.send(.bye(reason: "Verification declined"))
                await conn.close()
            }
        }
        onSessionEnded?(nil)
    }

    public func send(_ message: PortholeMessage) {
        switch backing {
        case .practice(let engine):
            engine.handle(message)
            let snap = engine.hostState
            hostState = snap
            cursorPredictor.updateDisplaySize(
                widthPoints: snap.activeDisplayWidthPoints,
                heightPoints: snap.activeDisplayHeightPoints
            )
            displayCursorX = snap.cursorX
            displayCursorY = snap.cursorY
        case .live(let conn):
            if awaitingSASConfirmation {
                switch message {
                case .sasConfirmation, .bye:
                    Task {
                        try? await conn.send(message)
                    }
                    return
                case .quality(let q):
                    deferredQuality = q
                    return
                case .viewport(let w, let h):
                    deferredViewport = (w, h)
                    return
                default:
                    return
                }
            }
            inputSender?.enqueue(message)
        }
    }

    public func reportViewport(size: CGSize) {
        let w = Int(size.width.rounded())
        let h = Int(size.height.rounded())
        guard w > 32, h > 32 else { return }
        send(.viewport(width: w, height: h))
    }

    public func disconnect() {
        dictation.cancel()
        firstFrameWatchdogTask?.cancel()
        firstFrameWatchdogTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        decoder.reset()
        let sender = inputSender
        inputSender = nil
        if case .live(let conn) = backing {
            Task {
                await sender?.shutdown()
                try? await conn.send(.bye(reason: "Client closed session"))
                await conn.close()
            }
        }
        onSessionEnded?(nil)
    }

    private func startFirstFrameWatchdog() {
        startPostSwitchFrameWatchdog(afterSequence: 0)
    }

    private func startPostSwitchFrameWatchdog(afterSequence baselineSeq: UInt64) {
        firstFrameWatchdogTask?.cancel()
        let seqBox = self.frameSequenceBox
        firstFrameWatchdogTask = Task { [weak self] in
            // Re-request a keyframe promptly if the first frame (or post-switch frame) was missed during display wake.
            let delaysNs: [UInt64] = [300_000_000, 600_000_000, 900_000_000, 1_200_000_000]
            for delay in delaysNs {
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled else { return }
                if seqBox.get() > baselineSeq {
                    return
                }
                if !self.awaitingSASConfirmation {
                    self.send(.requestKeyframe)
                }
            }
        }
    }

    private func startReceiveLoop(connection: PortholeConnection) {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            do {
                while !Task.isCancelled {
                    let msg = try await connection.receive()
                    self.handleInbound(msg)
                }
            } catch {
                self.firstFrameWatchdogTask?.cancel()
                self.decoder.reset()
                await self.inputSender?.shutdown()
                await connection.close()
                self.onSessionEnded?(ClientAppModel.friendlyErrorMessage(for: error))
            }
        }
    }

    private func handleInbound(_ message: PortholeMessage) {
        if awaitingSASConfirmation {
            switch message {
            case .sasConfirmation(let ok):
                if ok {
                    remoteConfirmedSAS = true
                    maybeCompleteMutualSAS()
                } else {
                    onSessionEnded?("Connection was declined on your Mac.")
                }
            case .bye(let reason):
                onSessionEnded?(reason)
            default:
                break
            }
            return
        }

        switch message {
        case .videoFormat(let fmt):
            decoder.configure(with: fmt)
        case .videoFrame(let pkt):
            decoder.decode(pkt)
        case .cursorPosition(let cx, let cy):
            hostState.cursorX = cx
            hostState.cursorY = cy
            cursorPredictor.reconcileHostCursor(x: cx, y: cy, at: ProcessInfo.processInfo.systemUptime)
            displayCursorX = cursorPredictor.x
            displayCursorY = cursorPredictor.y
        case .hostState(let snap):
            hostState = snap
            cursorPredictor.updateDisplaySize(
                widthPoints: snap.activeDisplayWidthPoints,
                heightPoints: snap.activeDisplayHeightPoints
            )
            cursorPredictor.reconcileHostCursor(
                x: snap.cursorX,
                y: snap.cursorY,
                at: ProcessInfo.processInfo.systemUptime
            )
            displayCursorX = cursorPredictor.x
            displayCursorY = cursorPredictor.y
        case .hotkeyStatus(.wisprFlowPushToTalk, let status):
            switch status {
            case .ready: dictation.wisprIsReady()
            case .launching: dictation.wisprIsLaunching()
            case .notInstalled: dictation.wisprIsUnavailable(reason: "Wispr Flow isn't installed on the Mac.")
            case .needsAccessibility: dictation.wisprIsUnavailable(reason: "Porthole Host needs Accessibility on the Mac.")
            case .launchFailed: dictation.wisprIsUnavailable(reason: "Wispr Flow didn't start on the Mac.")
            }
        case .sasConfirmation(let ok):
            if !ok {
                onSessionEnded?("Verification code was declined on the Mac.")
            }
        case .bye(let reason):
            onSessionEnded?(reason)
        default:
            break
        }
    }
}

@MainActor
@Observable
public final class ClientAppModel {
    public enum ReachabilityBadge: Equatable, Sendable {
        case onlineWiFi
        case onlineTailscale
        case offline

        public var label: String {
            switch self {
            case .onlineWiFi: return "Online on Wi-Fi"
            case .onlineTailscale: return "Online on Tailscale"
            case .offline: return "Offline"
            }
        }
    }

    public let settings = ClientSettings()
    public let shortcutStore = ShortcutStore()

    public private(set) var pairedMacs: [PinnedPeer] = []
    public private(set) var nearbyMacs: [DiscoveredMac] = []
    public private(set) var activeSession: ActiveClientSession?
    public private(set) var isConnecting: Bool = false
    public private(set) var alertMessage: String?
    public private(set) var isLockedByBiometrics: Bool = false

    private let identityStore: IdentityStore
    private let trustStore: TrustStore
    private var browser: PortholeBrowser?

    public init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Porthole", isDirectory: true)
        #if DEBUG
        let allowUnsignedFallback = true
        let fallbackURL: URL? = support.appendingPathComponent("trusted-macs.json")
        #else
        let allowUnsignedFallback = false
        let fallbackURL: URL? = nil
        #endif
        self.identityStore = KeychainIdentityStore(
            service: "com.greggbowen.porthole.client.identity",
            allowUnsignedProcessFallback: allowUnsignedFallback
        )
        self.trustStore = KeychainTrustStore(
            service: "com.greggbowen.porthole.client.trust",
            fallbackFileURL: fallbackURL
        )
        reloadPairedMacs()
        if settings.faceIDToOpen {
            isLockedByBiometrics = true
        }
        startBonjourDiscovery()
    }

    public func lockIfBiometricsEnabled() {
        if settings.faceIDToOpen {
            isLockedByBiometrics = true
        }
    }

    public func reloadPairedMacs() {
        pairedMacs = (try? trustStore.allPeers()) ?? []
    }

    public func dismissAlert() {
        alertMessage = nil
    }

    public func startBonjourDiscovery() {
        browser?.stop()
        let b = PortholeBrowser { [weak self] results in
            Task { @MainActor [weak self] in
                self?.nearbyMacs = results
            }
        }
        browser = b
        b.start()
    }

    public func reachability(for peer: PinnedPeer) -> ReachabilityBadge {
        if nearbyMacs.contains(where: { $0.fingerprint == peer.publicKey.fingerprint }) {
            return .onlineWiFi
        }
        if let lastHost = peer.lastHost, TailscaleAddressFilter.isTailscaleAddressString(lastHost) {
            return .onlineTailscale
        }
        return .offline
    }

    public var unpairedNearbyMacs: [DiscoveredMac] {
        let pinnedSet = Set(pairedMacs.map(\.publicKey.fingerprint))
        return nearbyMacs.filter { item in
            guard let fp = item.fingerprint else { return true }
            return !pinnedSet.contains(Base32.normalize(fp))
        }
    }

    public func unlockWithBiometricsIfNeeded() async {
        guard isLockedByBiometrics else { return }
        let context = LAContext()
        var authError: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) {
            let ok = (try? await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Unlock Porthole to connect to your Macs"
            )) ?? false
            if ok {
                isLockedByBiometrics = false
            }
        } else {
            isLockedByBiometrics = false
        }
    }

    public func startPracticeMac() {
        let engine = PracticeMacEngine()
        let session = ActiveClientSession(
            title: "Practice Mac",
            peerFingerprint: nil,
            sas: nil,
            awaitingSASConfirmation: false,
            defaultInputMode: settings.keyboardLayout == .ios ? .iosKeyboard : settings.defaultInputMode,
            backing: .practice(engine)
        )
        session.onSessionEnded = { [weak self] message in
            self?.activeSession = nil
            if let message, !message.isEmpty {
                self?.alertMessage = message
            }
        }
        activeSession = session
    }

    public func connectToPairedMac(_ peer: PinnedPeer, viewport: ClientViewportHint? = nil) async {
        guard !isConnecting else { return }
        isConnecting = true
        alertMessage = nil
        defer { isConnecting = false }

        do {
            let identity = try identityStore.loadOrCreateIdentity()
            let deviceName = Self.clientDeviceName()

            let connection: PortholeConnection
            if let nearby = nearbyMacs.first(where: { $0.fingerprint == peer.publicKey.fingerprint }) {
                do {
                    connection = try await PortholeConnection.connect(
                        endpoint: nearby.endpoint,
                        identity: identity,
                        expectation: .pinned(peer.publicKey),
                        deviceName: deviceName,
                        viewport: viewport
                    )
                } catch let bonjourError {
                    if let host = peer.lastHost?.trimmingCharacters(in: .whitespacesAndNewlines),
                       ReconnectFallbackPolicy.shouldRetryViaLastHost(after: bonjourError, lastHost: host) {
                        connection = try await PortholeConnection.connect(
                            host: host,
                            port: peer.lastPort ?? 47800,
                            identity: identity,
                            expectation: .pinned(peer.publicKey),
                            deviceName: deviceName,
                            viewport: viewport
                        )
                    } else {
                        throw bonjourError
                    }
                }
            } else if let host = peer.lastHost?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
                connection = try await PortholeConnection.connect(
                    host: host,
                    port: peer.lastPort ?? 47800,
                    identity: identity,
                    expectation: .pinned(peer.publicKey),
                    deviceName: deviceName,
                    viewport: viewport
                )
            } else {
                alertMessage = "Mac is asleep or off Tailscale."
                return
            }

            try? trustStore.updateLastConnected(
                fingerprint: peer.publicKey.fingerprint,
                at: Date(),
                host: peer.lastHost,
                port: peer.lastPort
            )
            reloadPairedMacs()
            presentLiveSession(
                connection: connection,
                hostForTrust: peer.lastHost,
                portForTrust: peer.lastPort,
                requiresClientSASConfirmation: false,
                autoPin: false
            )
        } catch {
            alertMessage = Self.friendlyErrorMessage(for: error)
        }
    }

    public func pairWithQRString(_ rawQR: String) async throws {
        let uri = try PairingURI.parse(rawQR)
        isConnecting = true
        defer { isConnecting = false }

        let identity = try identityStore.loadOrCreateIdentity()
        let connection = try await PortholeConnection.connect(
            host: uri.host,
            port: uri.port,
            identity: identity,
            expectation: .qr(expectedFingerprint: uri.fingerprint, pairingCode: uri.code),
            deviceName: Self.clientDeviceName()
        )

        if !connection.requiresHostApproval {
            let peer = PinnedPeer(
                name: connection.peerName,
                publicKey: connection.peerIdentity,
                pairedAt: Date(),
                lastConnectedAt: Date(),
                lastHost: uri.host,
                lastPort: uri.port
            )
            try trustStore.pin(peer)
            reloadPairedMacs()
            presentLiveSession(
                connection: connection,
                hostForTrust: uri.host,
                portForTrust: uri.port,
                requiresClientSASConfirmation: false,
                autoPin: false
            )
        } else {
            presentLiveSession(
                connection: connection,
                hostForTrust: uri.host,
                portForTrust: uri.port,
                requiresClientSASConfirmation: false,
                autoPin: true
            )
        }
    }

    public func pairManually(
        hostOrServiceEndpoint: EitherEndpoint,
        code: String
    ) async throws {
        isConnecting = true
        defer { isConnecting = false }

        let identity = try identityStore.loadOrCreateIdentity()
        let connection: PortholeConnection
        var savedHost: String?
        var savedPort: UInt16?

        switch hostOrServiceEndpoint {
        case .hostPort(let host, let port):
            savedHost = host
            savedPort = port
            connection = try await PortholeConnection.connect(
                host: host,
                port: port,
                identity: identity,
                expectation: .manual(pairingCode: code),
                deviceName: Self.clientDeviceName()
            )
        case .bonjour(let discovered):
            connection = try await PortholeConnection.connect(
                endpoint: discovered.endpoint,
                identity: identity,
                expectation: .manual(pairingCode: code),
                deviceName: Self.clientDeviceName()
            )
        }

        presentLiveSession(
            connection: connection,
            hostForTrust: savedHost,
            portForTrust: savedPort,
            requiresClientSASConfirmation: true,
            autoPin: true
        )
    }

    public func forgetMac(_ peer: PinnedPeer) {
        try? trustStore.revoke(fingerprint: peer.publicKey.fingerprint)
        reloadPairedMacs()
    }

    public enum EitherEndpoint {
        case hostPort(host: String, port: UInt16)
        case bonjour(DiscoveredMac)
    }

    private func presentLiveSession(
        connection: PortholeConnection,
        hostForTrust: String?,
        portForTrust: UInt16?,
        requiresClientSASConfirmation: Bool,
        autoPin: Bool
    ) {
        let initialMode: SurfaceInputMode = settings.keyboardLayout == .ios ? .iosKeyboard : settings.defaultInputMode
        let session = ActiveClientSession(
            title: connection.peerName,
            peerFingerprint: connection.peerIdentity.fingerprint,
            sas: connection.sas,
            awaitingSASConfirmation: connection.requiresSASConfirmation,
            requiresClientSASConfirmation: requiresClientSASConfirmation,
            defaultInputMode: initialMode,
            backing: .live(connection),
            onConfirmTrustPin: { [weak self] in
                guard let self, autoPin else { return }
                let peer = PinnedPeer(
                    name: connection.peerName,
                    publicKey: connection.peerIdentity,
                    pairedAt: Date(),
                    lastConnectedAt: Date(),
                    lastHost: hostForTrust,
                    lastPort: portForTrust
                )
                try? self.trustStore.pin(peer)
                self.reloadPairedMacs()
            }
        )
        session.onSessionEnded = { [weak self] message in
            self?.activeSession = nil
            if let message, !message.isEmpty {
                self?.alertMessage = message
            }
        }
        session.send(.quality(settings.streamQuality))
        activeSession = session
    }

    public static func friendlyErrorMessage(for error: Error) -> String {
        if let cryptoErr = error as? PortholeCryptoError {
            switch cryptoErr {
            case .fingerprintMismatch:
                return "This isn't the Mac you paired with."
            case .pairingCodeExpired:
                return "Code expired."
            case .pairingCodeInvalid:
                return "Incorrect 6-digit pairing code."
            case .pairingCodeLockedOut:
                return "Too many attempts — generate a new code on your Mac."
            case .unknownPeer:
                return "This Mac no longer recognizes this device. Pair again with a code."
            default:
                return cryptoErr.localizedDescription
            }
        }
        if let transportErr = error as? PortholeTransportError {
            switch transportErr {
            case .connectionFailed:
                return "Mac is asleep or off Tailscale."
            case .heartbeatTimeout:
                return "Lost connection to your Mac."
            default:
                return transportErr.localizedDescription
            }
        }
        return "Mac is asleep or off Tailscale."
    }

    private static func clientDeviceName() -> String {
        #if os(iOS)
        return UIDevice.current.name
        #else
        return "Porthole Client"
        #endif
    }
}
