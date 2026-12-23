import AppKit
import CoreImage
import Darwin
import Foundation
import Observation
import PortholeCrypto
import PortholeProtocol
import PortholeTransport
import ServiceManagement
import Synchronization

@MainActor
@Observable
public final class SessionController {
    public struct ActiveSessionSummary: Equatable, Sendable {
        public var deviceName: String
        public var fingerprint: String
        public var displayFingerprint: String
        public var sas: String
        public var awaitingSASConfirmation: Bool
        public var approvalRemainingSeconds: Int
        public var isTailscalePeer: Bool
    }

    public static let pendingApprovalTimeoutSeconds: Double = HostHandshake.defaultApprovalTimeout

    public private(set) var hostFingerprint: String = ""
    public private(set) var displayFingerprint: String = ""
    public private(set) var boundPort: UInt16 = PortholeListenerConfiguration.defaultPort
    public private(set) var listenerReady: Bool = false
    public private(set) var statusText: String = "Starting listener…"
    public private(set) var lastError: String?
    public private(set) var pairedPeers: [PinnedPeer] = []
    public private(set) var activePairingCode: PairingCodeSnapshot?
    public private(set) var pairingRemainingSeconds: Int = 0
    public private(set) var activeSession: ActiveSessionSummary?
    public private(set) var openAtLoginEnabled: Bool = false
    public private(set) var availableDisplays: [HostDisplayInfo] = []
    public private(set) var streamingDisplayID: UInt32?

    /// `nil` means Auto (active window / primary display with Built-in Retina fallback); non-nil pins a preferred display ID.
    public var preferredDisplayID: UInt32? {
        didSet {
            let stored = Int(preferredDisplayID ?? 0)
            UserDefaults.standard.set(stored, forKey: "preferredDisplayID")
            guard oldValue != preferredDisplayID else { return }
            requestDisplaySwitch()
        }
    }

    public var privacyCurtainEnabled: Bool {
        didSet {
            UserDefaults.standard.set(privacyCurtainEnabled, forKey: "privacyCurtainEnabled")
            syncPrivacyCurtainState()
        }
    }

    public var lockWhenSessionEnds: Bool {
        didSet {
            UserDefaults.standard.set(lockWhenSessionEnds, forKey: "lockWhenSessionEnds")
        }
    }

    public var tailscaleOnly: Bool {
        didSet {
            UserDefaults.standard.set(tailscaleOnly, forKey: "tailscaleOnly")
            listener?.setTailscaleOnly(tailscaleOnly)
            refreshStatusLine()
        }
    }

    /// Inverse binding for the host setting "Allow connections from local Wi-Fi" (off by default).
    public var allowLocalWiFiConnections: Bool {
        get { !tailscaleOnly }
        set { tailscaleOnly = !newValue }
    }

    public var qualityCap: StreamQuality {
        didSet {
            UserDefaults.standard.set(qualityCap.rawValue, forKey: "qualityCap")
            applyEffectiveBitrate()
        }
    }

    private let identityStore: IdentityStore
    private let trustStore: TrustStore
    private let pairingCodeManager = PairingCodeManager()
    private let captureService = CaptureService()
    private let encoderService = EncoderService()
    private let inputInjector: InputInjecting
    private let displayWakeController = DisplayWakeController()
    private let frameQueueBox = LockedBox<LatestFrameQueue?>(nil)
    /// Wispr Flow push-to-talk: true while the phone's mic key is held (or latched).
    private var wisprHoldWanted = false
    private var wisprLaunchTask: Task<Void, Never>?
    private let hostStatePublisher = HostStatePublisher()
    private let curtainController = PrivacyCurtainController()
    private let approvalTimeoutSeconds: Double
    private var screenParametersObserver: NSObjectProtocol?

    public var onPendingApprovalChanged: ((ActiveSessionSummary?) -> Void)?

    private var identity: HybridIdentity?
    private var listener: PortholeListener?
    private var acceptTask: Task<Void, Never>?
    private var sessionReceiveTask: Task<Void, Never>?
    private var approvalTimeoutTask: Task<Void, Never>?
    private var adaptiveBitrateTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var activeConnection: PortholeConnection?
    private var sessionWasAuthorized: Bool = false
    private var clientRequestedQuality: StreamQuality = .auto
    private var measuredRTTMilliseconds: Double = 0
    private var clientConfirmedSAS: Bool = false
    private var hostConfirmedSAS: Bool = false
    private var cursorEchoInFlight: Bool = false
    private var pendingCursorEcho: (Double, Double)?
    private var displaySwitchInFlight: Bool = false
    private var displaySwitchPending: Bool = false
    private var pendingDisplayWarpPoint: CGPoint?
    private var appActivationTask: Task<Void, Never>?

    public init(
        identityStore: IdentityStore? = nil,
        trustStore: TrustStore? = nil,
        inputInjector: InputInjecting = CGEventInputInjector(),
        approvalTimeoutSeconds: Double = SessionController.pendingApprovalTimeoutSeconds
    ) {
        UserDefaults.standard.register(defaults: [
            "tailscaleOnly": true
        ])

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("PortholeHost", isDirectory: true)
        #if DEBUG
        let allowUnsignedFallback = true
        let fallbackURL: URL? = appSupport.appendingPathComponent("trusted-peers.json")
        #else
        let allowUnsignedFallback = false
        let fallbackURL: URL? = nil
        #endif
        self.identityStore = identityStore ?? KeychainIdentityStore(
            service: "com.greggbowen.porthole.host.identity",
            allowUnsignedProcessFallback: allowUnsignedFallback
        )
        self.trustStore = trustStore ?? KeychainTrustStore(
            service: "com.greggbowen.porthole.host.trust",
            fallbackFileURL: fallbackURL
        )
        self.inputInjector = inputInjector
        self.approvalTimeoutSeconds = approvalTimeoutSeconds

        let savedDisplayInt = UserDefaults.standard.integer(forKey: "preferredDisplayID")
        self.preferredDisplayID = savedDisplayInt > 0 ? UInt32(savedDisplayInt) : nil
        self.privacyCurtainEnabled = UserDefaults.standard.bool(forKey: "privacyCurtainEnabled")
        self.lockWhenSessionEnds = UserDefaults.standard.bool(forKey: "lockWhenSessionEnds")
        self.tailscaleOnly = UserDefaults.standard.bool(forKey: "tailscaleOnly")
        let savedQuality = UserDefaults.standard.string(forKey: "qualityCap") ?? StreamQuality.high.rawValue
        self.qualityCap = StreamQuality(rawValue: savedQuality) ?? .high

        refreshLoginItemStatus()
        refreshDisplays()
        wirePipelines()
        observeScreenParameterChanges()
    }

    public func refreshDisplays() {
        availableDisplays = CaptureService.currentConnectedDisplays()
        streamingDisplayID = captureService.activeDisplayID
    }

    private func observeScreenParameterChanges() {
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshDisplays()
                if self.sessionWasAuthorized {
                    self.hostStatePublisher.publishNow()
                }
            }
        }
    }

    public func start() {
        guard listener == nil else { return }
        do {
            let loaded = try identityStore.loadOrCreateIdentity()
            self.identity = loaded
            self.hostFingerprint = loaded.publicKey.fingerprint
            self.displayFingerprint = loaded.publicKey.displayFingerprint
            self.pairedPeers = (try? trustStore.allPeers()) ?? []
        } catch {
            self.lastError = error.localizedDescription
            self.statusText = "Identity error"
            return
        }

        guard let identity else { return }
        let hostName = Self.cleanHostDisplayName()
        let config = PortholeListenerConfiguration(
            port: PortholeListenerConfiguration.defaultPort,
            loopbackOnly: false,
            advertiseBonjour: true,
            bonjourServiceName: hostName,
            hostFingerprint: identity.publicKey.fingerprint,
            tailscaleOnly: tailscaleOnly,
            sessionParams: HandshakeSessionParams(hostDisplayName: hostName),
            approvalTimeoutSeconds: approvalTimeoutSeconds
        )

        let newListener = PortholeListener(
            identity: identity,
            trustStore: trustStore,
            pairingCodeManager: pairingCodeManager,
            configuration: config
        )
        self.listener = newListener

        acceptTask = Task { [weak self] in
            guard let self else { return }
            do {
                let port = try await newListener.start()
                self.boundPort = port
                self.listenerReady = true
                self.lastError = nil
                self.refreshStatusLine()

                for await item in newListener.incomingConnections {
                    switch item {
                    case .success(let conn):
                        await self.activateSession(with: conn)
                    case .failure(let err):
                        self.lastError = err.localizedDescription
                    }
                }
            } catch {
                self.listenerReady = false
                self.lastError = error.localizedDescription
                self.statusText = "Port 47800 unavailable"
            }
        }
    }

    public func generateNewPairingCode() {
        let snapshot = pairingCodeManager.issueNewCode()
        activePairingCode = snapshot
        pairingRemainingSeconds = Int(snapshot.remainingSeconds(at: Date()).rounded(.up))

        countdownTask?.cancel()
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let snap = self.pairingCodeManager.currentSnapshot() else { break }
                self.activePairingCode = snap
                let rem = Int(snap.remainingSeconds(at: Date()).rounded(.up))
                self.pairingRemainingSeconds = rem
                if rem <= 0 || snap.isConsumed || snap.isLockedOut {
                    break
                }
            }
        }
    }

    public var currentPairingURIString: String? {
        guard let snap = activePairingCode, snap.isUsable(at: Date()), !hostFingerprint.isEmpty else {
            return nil
        }
        let host = Self.preferredReachableHost()
        return (try? PairingURI(host: host, port: boundPort, fingerprint: hostFingerprint, code: snap.digits))?.urlString
    }

    public func makeQRCodeImage(size: CGFloat = 180) -> NSImage? {
        guard let uri = currentPairingURIString,
              let filter = CIFilter(name: "CIQRCodeGenerator")
        else { return nil }
        filter.setValue(Data(uri.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = max(1.0, floor(size / output.extent.width))
        let transformed = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: transformed)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    public func confirmPendingPairing() {
        guard activeSession?.awaitingSASConfirmation == true, let conn = activeConnection else { return }
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil

        Task { [weak self] in
            guard let self, self.activeConnection === conn else { return }
            do {
                _ = try await conn.confirmPendingPairing(sendConfirmation: true)
                self.hostConfirmedSAS = true
                self.pairedPeers = (try? self.trustStore.allPeers()) ?? []
                if var summary = self.activeSession {
                    summary.awaitingSASConfirmation = false
                    summary.approvalRemainingSeconds = 0
                    self.activeSession = summary
                }
                self.onPendingApprovalChanged?(nil)
                self.refreshStatusLine()
                await self.beginMediaAndInput(for: conn)
            } catch {
                self.lastError = error.localizedDescription
                self.onPendingApprovalChanged?(nil)
                await self.endActiveSession(lockIfConfigured: false)
            }
        }
    }

    public func rejectPendingPairing() {
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil
        onPendingApprovalChanged?(nil)
        if let conn = activeConnection {
            Task { [weak self] in
                await conn.rejectPendingPairing()
                await self?.endActiveSession(lockIfConfigured: false)
            }
        }
    }

    public func confirmManualSAS() {
        confirmPendingPairing()
    }

    public func rejectManualSAS() {
        rejectPendingPairing()
    }

    public func revokePeer(fingerprint: String) {
        try? trustStore.revoke(fingerprint: fingerprint)
        pairedPeers = (try? trustStore.allPeers()) ?? []
        if activeSession?.fingerprint == Base32.normalize(fingerprint) {
            Task { await endActiveSession(lockIfConfigured: false) }
        }
    }

    public func toggleOpenAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastError = "Login item update failed: \(error.localizedDescription)"
        }
        refreshLoginItemStatus()
    }

    public func refreshLoginItemStatus() {
        openAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    public func disconnectCurrentClient() {
        Task {
            if let conn = activeConnection {
                try? await conn.send(.bye(reason: "Disconnected from Mac"))
            }
            await endActiveSession(lockIfConfigured: lockWhenSessionEnds)
        }
    }

    private func wirePipelines() {
        curtainController.onWindowIDsChanged = { [weak self] ids in
            guard let self else { return }
            Task {
                await self.captureService.updateExcludedWindows(ids)
            }
        }

        let injector = self.inputInjector
        let encoder = self.encoderService
        let queueBox = self.frameQueueBox

        captureService.onActiveDisplayChanged = { [weak self] displayID, bounds in
            injector.updateActiveBounds(bounds)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.streamingDisplayID = displayID
                self.refreshDisplays()
                if self.sessionWasAuthorized {
                    self.hostStatePublisher.publishNow()
                }
            }
        }

        captureService.onVideoSample = { sample in
            encoder.encode(sample)
        }

        encoderService.onEncodedFormat = { format in
            queueBox.get()?.enqueueFormat(format)
        }

        encoderService.onEncodedFrame = { packet in
            queueBox.get()?.enqueueFrame(packet)
        }

        hostStatePublisher.activeCropProvider = { [weak self] in
            self?.captureService.activeCaptureRectInPoints ?? CGDisplayBounds(CGMainDisplayID())
        }

        hostStatePublisher.activeDisplayIDProvider = { [weak self] in
            self?.captureService.activeDisplayID
        }

        hostStatePublisher.onSnapshot = { [weak self] snapshot in
            guard let self,
                  self.sessionWasAuthorized,
                  let conn = self.activeConnection,
                  conn.isApproved
            else { return }
            Task {
                try? await conn.send(.hostState(snapshot))
            }
        }

        hostStatePublisher.onCursorMoved = { [weak self] cx, cy in
            self?.enqueueCoalescedCursorEcho(x: cx, y: cy)
        }
    }

    private func enqueueCoalescedCursorEcho(x: Double, y: Double) {
        guard sessionWasAuthorized, let conn = activeConnection, conn.isApproved else { return }
        pendingCursorEcho = (x, y)
        guard !cursorEchoInFlight else { return }
        cursorEchoInFlight = true
        Task { @MainActor [weak self] in
            defer { self?.cursorEchoInFlight = false }
            while let self,
                  self.sessionWasAuthorized,
                  let active = self.activeConnection,
                  active === conn,
                  active.isApproved,
                  let next = self.pendingCursorEcho {
                self.pendingCursorEcho = nil
                try? await active.send(.cursorPosition(x: next.0, y: next.1))
            }
        }
    }

    private func activateSession(with connection: PortholeConnection) async {
        if activeConnection != nil {
            await endActiveSession(lockIfConfigured: false)
        }

        let requiresApproval = connection.requiresHostApproval || !connection.wasPreviouslyPinned
        pairedPeers = (try? trustStore.allPeers()) ?? []
        activePairingCode = pairingCodeManager.currentSnapshot()
        activeConnection = connection
        sessionWasAuthorized = !requiresApproval
        clientRequestedQuality = .auto
        measuredRTTMilliseconds = 0
        clientConfirmedSAS = !requiresApproval
        hostConfirmedSAS = !requiresApproval

        let isTS: Bool = {
            if case .hostPort(let host, _) = connection.remoteEndpoint {
                return TailscaleAddressFilter.isTailscaleHost(host)
            }
            return false
        }()

        let initialRemaining = requiresApproval ? max(1, Int(approvalTimeoutSeconds.rounded(.up))) : 0
        let summary = ActiveSessionSummary(
            deviceName: connection.peerName,
            fingerprint: connection.peerIdentity.fingerprint,
            displayFingerprint: connection.peerIdentity.displayFingerprint,
            sas: connection.sas,
            awaitingSASConfirmation: requiresApproval,
            approvalRemainingSeconds: initialRemaining,
            isTailscalePeer: isTS
        )
        activeSession = summary
        refreshStatusLine()

        if requiresApproval {
            onPendingApprovalChanged?(summary)
            startApprovalCountdown(for: connection)
        } else {
            onPendingApprovalChanged?(nil)
            await beginMediaAndInput(for: connection)
        }

        let injector = self.inputInjector
        sessionReceiveTask = Task.detached(priority: .userInteractive) { [weak self] in
            do {
                while !Task.isCancelled {
                    let msg = try await connection.receive()
                    guard !Task.isCancelled else { break }
                    // Fast path: dispatch approved HID events off MainActor for lowest input latency
                    if connection.isApproved {
                        if case .hotkeyHold = msg {
                            // Wispr Flow launch/hold coordinates on MainActor
                        } else if case .command(.activateApp) = msg {
                            // App activation + automatic monitor follow coordinates on MainActor
                        } else if HostSessionInputGate.dispatchIfApproved(msg, from: connection, into: injector) {
                            continue
                        }
                    }
                    guard let self else { return }
                    await self.handleInboundMessage(msg, from: connection)
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                await self.handleReceiveDisconnect(for: connection)
            }
        }
    }

    private func handleReceiveDisconnect(for connection: PortholeConnection) async {
        guard activeConnection === connection else { return }
        await endActiveSession(lockIfConfigured: lockWhenSessionEnds)
    }

    private func startApprovalCountdown(for connection: PortholeConnection) {
        approvalTimeoutTask?.cancel()
        let deadline = Date().addingTimeInterval(approvalTimeoutSeconds)
        approvalTimeoutTask = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    break
                }
                let sleepSlice = min(1.0, max(0.05, remaining))
                try? await Task.sleep(nanoseconds: UInt64(sleepSlice * 1_000_000_000))
                guard let self, !Task.isCancelled, self.activeConnection === connection else { return }
                if var summary = self.activeSession, summary.awaitingSASConfirmation {
                    summary.approvalRemainingSeconds = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
                    self.activeSession = summary
                    self.onPendingApprovalChanged?(summary)
                } else {
                    return
                }
            }
            guard let self, !Task.isCancelled, self.activeConnection === connection else { return }
            if self.activeSession?.awaitingSASConfirmation == true {
                self.lastError = "Device approval timed out after \(Int(self.approvalTimeoutSeconds)) seconds"
                self.onPendingApprovalChanged?(nil)
                await connection.rejectPendingPairing()
                await self.endActiveSession(lockIfConfigured: false)
            }
        }
    }

    private func beginMediaAndInput(for connection: PortholeConnection) async {
        // Hard security gate: never wake displays or start capture, video, host-state, or input until host approval completes.
        guard activeConnection === connection, connection.isApproved, hostConfirmedSAS else { return }
        sessionWasAuthorized = true
        adaptiveBitrateTask?.cancel()

        // Wake sleeping displays immediately and prevent idle display sleep for the duration of the session.
        displayWakeController.wakeAndHoldDisplayAwake()

        let oldQueue = frameQueueBox.withLock { current -> LatestFrameQueue? in
            let prev = current
            current = nil
            return prev
        }
        if let oldQueue {
            await oldQueue.shutdown()
        }

        let encoder = self.encoderService
        let newQueue = LatestFrameQueue(
            onDroppedKeyframe: { [weak encoder] in
                encoder?.requestKeyframe()
            },
            sendHandler: { msg in
                try await connection.send(msg)
            }
        )
        frameQueueBox.set(newQueue)

        self.adaptiveBitrateTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, let conn = self.activeConnection else { break }
                let m = await conn.metrics()
                self.measuredRTTMilliseconds = m.latestRTTMilliseconds
                if self.clientRequestedQuality == .auto || self.qualityCap == .auto {
                    self.applyEffectiveBitrate()
                }
            }
        }

        syncPrivacyCurtainState()
        applyEffectiveBitrate()
        encoderService.requestKeyframe()

        if CGPreflightScreenCaptureAccess() {
            do {
                let chosenID = try await captureService.start(
                    preferredDisplayID: preferredDisplayID,
                    excludedWindowIDs: curtainController.activeWindowIDs
                )
                streamingDisplayID = chosenID
                inputInjector.updateActiveBounds(captureService.activeCaptureRectInPoints)
                refreshDisplays()
            } catch {
                lastError = "Screen capture failed: \(error.localizedDescription)"
            }
        } else {
            lastError = "Grant Screen Recording permission to stream video"
        }

        hostStatePublisher.start()
        hostStatePublisher.publishNow()
    }

    private func requestDisplaySwitch() {
        displaySwitchPending = true
        guard !displaySwitchInFlight else { return }
        displaySwitchInFlight = true
        Task { @MainActor [weak self] in
            defer { self?.displaySwitchInFlight = false }
            while let self, self.displaySwitchPending {
                self.displaySwitchPending = false
                await self.applyPreferredDisplayChange(self.preferredDisplayID)
            }
        }
    }

    private func applyPreferredDisplayChange(_ targetID: UInt32?) async {
        guard sessionWasAuthorized, let conn = activeConnection, conn.isApproved else {
            pendingDisplayWarpPoint = nil
            refreshDisplays()
            return
        }
        let customWarpPoint = pendingDisplayWarpPoint
        pendingDisplayWarpPoint = nil

        displayWakeController.wakeAndHoldDisplayAwake()
        encoderService.prepareForDisplaySwitch()

        if let targetID {
            do {
                let rect = try await captureService.selectDisplay(displayID: targetID)
                streamingDisplayID = targetID
                if let cgInjector = inputInjector as? CGEventInputInjector {
                    let destination = customWarpPoint ?? CGPoint(x: rect.midX, y: rect.midY)
                    cgInjector.warpPointer(to: destination, within: rect)
                } else {
                    inputInjector.updateActiveBounds(rect)
                }
                encoderService.requestKeyframe()
                refreshDisplays()
                hostStatePublisher.publishNow()
            } catch {
                lastError = "Display switch failed: \(error.localizedDescription)"
            }
        } else if CGPreflightScreenCaptureAccess() {
            do {
                let chosenID = try await captureService.start(
                    preferredDisplayID: nil,
                    excludedWindowIDs: curtainController.activeWindowIDs
                )
                streamingDisplayID = chosenID
                let rect = captureService.activeCaptureRectInPoints
                if let cgInjector = inputInjector as? CGEventInputInjector {
                    let destination = customWarpPoint ?? CGPoint(x: rect.midX, y: rect.midY)
                    cgInjector.warpPointer(to: destination, within: rect)
                } else {
                    inputInjector.updateActiveBounds(rect)
                }
                encoderService.requestKeyframe()
                refreshDisplays()
                hostStatePublisher.publishNow()
            } catch {
                lastError = "Display switch failed: \(error.localizedDescription)"
            }
        }
    }

    private func switchToDisplayForApp(displayID: UInt32, warpPoint: CGPoint) {
        pendingDisplayWarpPoint = warpPoint
        if preferredDisplayID == displayID {
            requestDisplaySwitch()
        } else {
            preferredDisplayID = displayID
        }
    }

    private func handleActivateAppAndFollowDisplay(bundleID: String) {
        appActivationTask?.cancel()
        displayWakeController.wakeAndHoldDisplayAwake()

        let matches = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let runningApp = matches.first(where: { $0.activationPolicy == .regular }) ?? matches.first

        // 1. Immediately switch to the monitor hosting this app's window (even before WindowServer finishes raising it)
        let displays = CaptureService.currentConnectedDisplays()
        let currentStreamID = captureService.activeDisplayID ?? streamingDisplayID
        if let pid = runningApp?.processIdentifier,
           let placement = CaptureService.locateAppWindow(forPID: pid, among: displays, requireOnScreen: false) {
            let warpTarget = CGPoint(x: placement.centerX, y: placement.centerY)
            if placement.displayID != currentStreamID {
                switchToDisplayForApp(displayID: placement.displayID, warpPoint: warpTarget)
            } else if let cgInjector = inputInjector as? CGEventInputInjector {
                let winRect = CGRect(
                    x: placement.windowX,
                    y: placement.windowY,
                    width: placement.windowWidth,
                    height: placement.windowHeight
                )
                if !winRect.contains(cgInjector.currentPointerPosition()) {
                    cgInjector.warpPointer(to: warpTarget, within: captureService.activeCaptureRectInPoints)
                }
            }
        }

        // 2. Unhide + kick immediate activation, then authoritatively open/activate via NSWorkspace (handles LSUIElement host, minimized windows, and Full-Screen Spaces)
        if runningApp?.isHidden == true {
            runningApp?.unhide()
        }
        _ = runningApp?.activate()

        let appURL = runningApp?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        appActivationTask = Task { @MainActor [weak self] in
            if let appURL {
                _ = await Self.openAppInForeground(at: appURL)
            }
            guard let self, !Task.isCancelled, self.sessionWasAuthorized else { return }
            self.encoderService.requestKeyframe()
            self.hostStatePublisher.publishNow()

            // 3. Re-verify after WindowServer finishes raising/unminimizing/Space-switching the window
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled, self.sessionWasAuthorized else { return }

            let refreshedMatches = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            let activeApp = refreshedMatches.first(where: { $0.activationPolicy == .regular }) ?? refreshedMatches.first
            let refreshedDisplays = CaptureService.currentConnectedDisplays()
            if let pid = activeApp?.processIdentifier,
               let postPlacement = CaptureService.locateAppWindow(forPID: pid, among: refreshedDisplays, requireOnScreen: true) {
                let activeStreamID = self.captureService.activeDisplayID ?? self.streamingDisplayID
                let postWarp = CGPoint(x: postPlacement.centerX, y: postPlacement.centerY)
                if postPlacement.displayID != activeStreamID {
                    self.switchToDisplayForApp(displayID: postPlacement.displayID, warpPoint: postWarp)
                } else if let cgInjector = self.inputInjector as? CGEventInputInjector {
                    let winRect = CGRect(
                        x: postPlacement.windowX,
                        y: postPlacement.windowY,
                        width: postPlacement.windowWidth,
                        height: postPlacement.windowHeight
                    )
                    if !winRect.contains(cgInjector.currentPointerPosition()) {
                        cgInjector.warpPointer(to: postWarp, within: self.captureService.activeCaptureRectInPoints)
                    }
                }
            }
            self.encoderService.requestKeyframe()
            self.hostStatePublisher.publishNow()
        }
    }

    nonisolated private static func openAppInForeground(at url: URL) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                cont.resume(returning: error == nil)
            }
        }
    }

    // MARK: - Wispr Flow push-to-talk

    nonisolated static let wisprBundleID = "com.electron.wispr-flow"
    nonisolated static let wisprWarmUpSeconds: Double = 1

    nonisolated static func wisprOverlayIsUp() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains {
            ($0[kCGWindowOwnerName as String] as? String) == "Wispr Flow"
                && ($0[kCGWindowName as String] as? String) == "Status"
        }
    }

    private func handleWisprHold(down: Bool, connection: PortholeConnection) {
        wisprHoldWanted = down
        guard down else {
            wisprLaunchTask?.cancel()
            wisprLaunchTask = nil
            inputInjector.setHotkeyHold(.wisprFlowPushToTalk, isDown: false)
            return
        }
        guard AXIsProcessTrusted() else {
            sendWisprStatus(.needsAccessibility, to: connection)
            return
        }
        let bundleID = Self.wisprBundleID
        if !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            inputInjector.setHotkeyHold(.wisprFlowPushToTalk, isDown: true)
            sendWisprStatus(.ready, to: connection)
            return
        }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            sendWisprStatus(.notInstalled, to: connection)
            return
        }
        guard wisprLaunchTask == nil else { return }
        sendWisprStatus(.launching, to: connection)
        wisprLaunchTask = Task { @MainActor [weak self] in
            let opened = await Self.openAppInBackground(at: appURL)
            var running = false
            if opened {
                for _ in 0..<80 {
                    if Task.isCancelled { return }
                    if Self.wisprOverlayIsUp() { running = true; break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                if !running { running = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }
            }
            guard let self, !Task.isCancelled else { return }
            guard running else {
                self.wisprLaunchTask = nil
                self.sendWisprStatus(.launchFailed, to: connection)
                return
            }
            try? await Task.sleep(for: .seconds(Self.wisprWarmUpSeconds))
            self.wisprLaunchTask = nil
            guard !Task.isCancelled, self.wisprHoldWanted, self.activeConnection === connection else { return }
            self.inputInjector.setHotkeyHold(.wisprFlowPushToTalk, isDown: true)
            self.sendWisprStatus(.ready, to: connection)
        }
    }

    private func sendWisprStatus(_ status: HotkeyHoldStatus, to connection: PortholeConnection) {
        Task { try? await connection.send(.hotkeyStatus(.wisprFlowPushToTalk, status: status)) }
    }

    nonisolated private static func openAppInBackground(at url: URL) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                cont.resume(returning: error == nil)
            }
        }
    }

    private func handleInboundMessage(_ message: PortholeMessage, from connection: PortholeConnection) async {
        guard activeConnection === connection else { return }

        // Gate ALL inbound messages on host-side approval for every first-time pairing, regardless of client mode claim.
        if !sessionWasAuthorized || !connection.isApproved || (activeSession?.awaitingSASConfirmation ?? true) {
            switch message {
            case .sasConfirmation(let ok):
                if ok {
                    clientConfirmedSAS = true
                } else {
                    await connection.rejectPendingPairing()
                    await endActiveSession(lockIfConfigured: false)
                }
            case .bye:
                await connection.rejectPendingPairing()
                await endActiveSession(lockIfConfigured: false)
            default:
                break
            }
            return
        }

        if case .hotkeyHold(.wisprFlowPushToTalk, let down) = message {
            handleWisprHold(down: down, connection: connection)
            return
        }

        if case .command(.activateApp(let bundleID)) = message {
            handleActivateAppAndFollowDisplay(bundleID: bundleID)
            return
        }

        if HostSessionInputGate.dispatchIfApproved(message, from: connection, into: inputInjector) {
            return
        }

        switch message {
        case .requestKeyframe:
            encoderService.requestKeyframe()
        case .viewport:
            // Full uncropped display is streamed; ensure client immediately receives a keyframe on view mount/resize.
            encoderService.requestKeyframe()
        case .selectDisplay(let displayID):
            if preferredDisplayID == displayID {
                requestDisplaySwitch()
            } else {
                preferredDisplayID = displayID
            }
        case .quality(let q):
            clientRequestedQuality = q
            applyEffectiveBitrate()
        case .sasConfirmation(let ok):
            if ok {
                clientConfirmedSAS = true
                if connection.wasPreviouslyPinned {
                    try? await connection.send(.sasConfirmation(confirmed: true))
                }
            } else {
                if !connection.wasPreviouslyPinned {
                    try? trustStore.revoke(fingerprint: connection.peerIdentity.fingerprint)
                    pairedPeers = (try? trustStore.allPeers()) ?? []
                }
                await endActiveSession(lockIfConfigured: false)
            }
        case .bye:
            await endActiveSession(lockIfConfigured: lockWhenSessionEnds)
        default:
            break
        }
    }

    public func endActiveSession(lockIfConfigured: Bool) async {
        wisprHoldWanted = false
        wisprLaunchTask?.cancel()
        wisprLaunchTask = nil
        appActivationTask?.cancel()
        appActivationTask = nil
        pendingDisplayWarpPoint = nil
        let shouldLock = (activeConnection != nil) && sessionWasAuthorized && lockIfConfigured
        sessionWasAuthorized = false
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil
        onPendingApprovalChanged?(nil)
        sessionReceiveTask?.cancel()
        sessionReceiveTask = nil
        adaptiveBitrateTask?.cancel()
        adaptiveBitrateTask = nil
        pendingCursorEcho = nil
        cursorEchoInFlight = false
        displaySwitchPending = false

        let oldQueue = frameQueueBox.withLock { current -> LatestFrameQueue? in
            let prev = current
            current = nil
            return prev
        }
        if let oldQueue {
            await oldQueue.shutdown()
        }

        let conn = activeConnection
        activeConnection = nil
        activeSession = nil
        streamingDisplayID = nil

        hostStatePublisher.stop()
        await captureService.stop()
        encoderService.stop()
        curtainController.hide()
        inputInjector.releaseAllHeldInputs()
        displayWakeController.releaseAssertion()

        if let conn {
            await conn.close()
        }

        if shouldLock {
            inputInjector.triggerShortcut(keyCode: 12, modifiers: [.control, .command])
        }

        refreshStatusLine()
    }

    private func syncPrivacyCurtainState() {
        let shouldShow = privacyCurtainEnabled && activeSession != nil && !(activeSession?.awaitingSASConfirmation ?? true)
        if shouldShow {
            curtainController.show()
        } else {
            curtainController.hide()
        }
    }

    private func applyEffectiveBitrate() {
        let capBps = effectiveBitrate(for: qualityCap)
        let requestedBps = effectiveBitrate(for: clientRequestedQuality)
        encoderService.setTargetBitrate(min(capBps, requestedBps))
    }

    private func effectiveBitrate(for quality: StreamQuality) -> Int {
        guard quality == .auto else { return quality.targetBitrateBps }
        let rtt = measuredRTTMilliseconds
        if rtt <= 0 || rtt < 12.0 {
            return 16_000_000
        } else if rtt < 40.0 {
            return 8_000_000
        } else {
            return 3_000_000
        }
    }

    private func refreshStatusLine() {
        if let activeSession {
            if activeSession.awaitingSASConfirmation {
                statusText = "Allow \(activeSession.deviceName)? (\(activeSession.approvalRemainingSeconds)s)"
            } else {
                let transport = activeSession.isTailscalePeer ? "Tailscale" : "Wi-Fi"
                statusText = "1 device connected (\(activeSession.deviceName) · \(transport))"
            }
            return
        }
        if !listenerReady {
            statusText = "Starting listener…"
            return
        }
        if tailscaleOnly {
            statusText = "Ready on Tailscale only"
        } else {
            statusText = Self.localTailscaleIPv4() != nil
                ? "Ready on Wi-Fi and Tailscale"
                : "Ready on Wi-Fi"
        }
    }

    public static func cleanHostDisplayName() -> String {
        if let localized = Host.current().localizedName, !localized.isEmpty {
            return localized
        }
        return ProcessInfo.processInfo.hostName
    }

    public static func preferredReachableHost() -> String {
        if let tsIP = localTailscaleIPv4() {
            return tsIP
        }
        let raw = ProcessInfo.processInfo.hostName
        return raw.isEmpty ? "127.0.0.1" : raw
    }

    public static func localTailscaleIPv4() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let interface = current.pointee
            if let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let bytes = withUnsafeBytes(of: &sin.sin_addr) { Array($0) }
                if TailscaleAddressFilter.isTailscaleIPv4Bytes(bytes) {
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let count = buffer.firstIndex(of: 0) ?? buffer.count
                        let utf8 = buffer[..<count].map { UInt8(bitPattern: $0) }
                        return String(decoding: utf8, as: UTF8.self)
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return nil
    }
}
