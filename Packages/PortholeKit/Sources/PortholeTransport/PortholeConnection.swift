import Foundation
import Network
import PortholeCrypto
import PortholeProtocol
import Synchronization

public struct TransportMetrics: Equatable, Sendable {
    public var handshakeMilliseconds: Double
    public var bytesSent: UInt64
    public var bytesReceived: UInt64
    public var rekeysDone: UInt64
    public var latestRTTMilliseconds: Double

    public init(
        handshakeMilliseconds: Double,
        bytesSent: UInt64,
        bytesReceived: UInt64,
        rekeysDone: UInt64,
        latestRTTMilliseconds: Double
    ) {
        self.handshakeMilliseconds = handshakeMilliseconds
        self.bytesSent = bytesSent
        self.bytesReceived = bytesReceived
        self.rekeysDone = rekeysDone
        self.latestRTTMilliseconds = latestRTTMilliseconds
    }
}

/// Authenticated, post-quantum encrypted Porthole connection over Network.framework TCP.
/// Runs Porthole Wire v1 handshake, then provides full-duplex async `send` / `receive` with 2 s heartbeat and 15 s timeout.
public final class PortholeConnection: Sendable {
    private struct ActivityTracker {
        var lastInboundNanoseconds: UInt64
        var pingSequence: UInt64 = 0
        var latestRTTMilliseconds: Double = 0
        var isClosed: Bool = false
        var timedOut: Bool = false
    }

    private enum HostApprovalState: Sendable {
        case approved
        case pending(HostHandshake)
        case rejected
    }

    private let socket: FrameSocket
    public let channel: SecureChannel
    public let peerIdentity: HybridPublicKey
    public let peerName: String
    public let peerViewport: ClientViewportHint?
    public let sas: String
    public let requiresHostApproval: Bool
    public let requiresClientSASConfirmation: Bool
    public let requiresSASConfirmation: Bool
    public let wasPreviouslyPinned: Bool
    public let handshakeMilliseconds: Double
    public let remoteEndpoint: NWEndpoint

    private let tracker: Mutex<ActivityTracker>
    private let approvalState: Mutex<HostApprovalState>
    private let sendMutex = AsyncSerializer()
    private let heartbeatTask: Mutex<Task<Void, Never>?> = Mutex(nil)
    private let approvalWatchdogTask: Mutex<Task<Void, Never>?> = Mutex(nil)

    private init(
        socket: FrameSocket,
        channel: SecureChannel,
        peerIdentity: HybridPublicKey,
        peerName: String,
        peerViewport: ClientViewportHint?,
        sas: String,
        requiresHostApproval: Bool,
        requiresClientSASConfirmation: Bool,
        requiresSASConfirmation: Bool,
        wasPreviouslyPinned: Bool,
        initialApprovalState: HostApprovalState,
        approvalTimeoutSeconds: Double?,
        handshakeMilliseconds: Double,
        heartbeatIntervalSeconds: Double,
        heartbeatTimeoutSeconds: Double,
        enableHeartbeat: Bool
    ) {
        self.socket = socket
        self.channel = channel
        self.peerIdentity = peerIdentity
        self.peerName = peerName
        self.peerViewport = peerViewport
        self.sas = sas
        self.requiresHostApproval = requiresHostApproval
        self.requiresClientSASConfirmation = requiresClientSASConfirmation
        self.requiresSASConfirmation = requiresSASConfirmation
        self.wasPreviouslyPinned = wasPreviouslyPinned
        self.handshakeMilliseconds = handshakeMilliseconds
        self.remoteEndpoint = socket.nwConnection.endpoint
        self.tracker = Mutex(ActivityTracker(lastInboundNanoseconds: DispatchTime.now().uptimeNanoseconds))
        self.approvalState = Mutex(initialApprovalState)

        if enableHeartbeat {
            startHeartbeatLoop(
                intervalSeconds: heartbeatIntervalSeconds,
                timeoutSeconds: heartbeatTimeoutSeconds
            )
        }
        if case .pending = initialApprovalState, let approvalTimeoutSeconds {
            startApprovalWatchdog(timeoutSeconds: approvalTimeoutSeconds)
        }
    }

    deinit {
        heartbeatTask.withLock { $0?.cancel() }
        approvalWatchdogTask.withLock { $0?.cancel() }
    }

    /// True when this connection is authorized to exchange media, host state, and input.
    /// On the host, unpinned peers start with `isApproved == false` until `confirmPendingPairing()` succeeds.
    public var isApproved: Bool {
        approvalState.withLock { state in
            if case .approved = state { return true }
            return false
        }
    }

    /// Dial a Porthole host, complete the Porthole Wire v1 client handshake, and return the live encrypted connection.
    public static func connect(
        host: String,
        port: UInt16 = 47800,
        identity: HybridIdentity,
        expectation: ClientExpectation,
        deviceName: String,
        viewport: ClientViewportHint? = nil,
        rekeyPolicy: RekeyPolicy = .standard,
        enableHeartbeat: Bool = true,
        connectTimeoutSeconds: Double = 10.0
    ) async throws -> PortholeConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw PortholeCryptoError.invalidWireFormat("Invalid port \(port)")
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        return try await connect(
            endpoint: endpoint,
            identity: identity,
            expectation: expectation,
            deviceName: deviceName,
            viewport: viewport,
            rekeyPolicy: rekeyPolicy,
            enableHeartbeat: enableHeartbeat,
            connectTimeoutSeconds: connectTimeoutSeconds
        )
    }

    public static func connect(
        endpoint: NWEndpoint,
        identity: HybridIdentity,
        expectation: ClientExpectation,
        deviceName: String,
        viewport: ClientViewportHint? = nil,
        rekeyPolicy: RekeyPolicy = .standard,
        enableHeartbeat: Bool = true,
        connectTimeoutSeconds: Double = 10.0
    ) async throws -> PortholeConnection {
        let nwConn = NWConnection(to: endpoint, using: FrameSocket.makeTCPParameters())
        let socket = FrameSocket(connection: nwConn, label: "com.greggbowen.porthole.client")
        let hsWatchdog = Task {
            try await Task.sleep(nanoseconds: UInt64(max(1.0, connectTimeoutSeconds) * 1_000_000_000))
            await socket.close()
        }
        defer { hsWatchdog.cancel() }
        do {
            try await socket.startAndWaitReady(timeoutSeconds: connectTimeoutSeconds)
            let startNs = DispatchTime.now().uptimeNanoseconds

            let hs = ClientHandshake(
                identity: identity,
                expectation: expectation,
                deviceName: deviceName,
                viewport: viewport,
                rekeyPolicy: rekeyPolicy
            )
            let clientHello = try hs.makeClientHello()
            try await socket.sendFrame(clientHello)

            let hostHello = try await socket.receiveFrame()
            let clientAuthRecord = try hs.receiveHostHelloAndMakeClientAuth(hostHello)
            try await socket.sendFrame(clientAuthRecord)

            let hostFinishedRecord = try await socket.receiveFrame()
            let result = try hs.receiveHostFinished(hostFinishedRecord)

            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            return PortholeConnection(
                socket: socket,
                channel: result.channel,
                peerIdentity: result.hostIdentity,
                peerName: result.sessionParams.hostDisplayName,
                peerViewport: viewport,
                sas: result.sas,
                requiresHostApproval: result.requiresHostApproval,
                requiresClientSASConfirmation: result.requiresClientSASConfirmation,
                requiresSASConfirmation: result.requiresSASConfirmation,
                wasPreviouslyPinned: {
                    if case .pinned = expectation { return true }
                    return false
                }(),
                initialApprovalState: .approved,
                approvalTimeoutSeconds: nil,
                handshakeMilliseconds: elapsedMs,
                heartbeatIntervalSeconds: result.sessionParams.heartbeatIntervalSeconds,
                heartbeatTimeoutSeconds: result.sessionParams.heartbeatTimeoutSeconds,
                enableHeartbeat: enableHeartbeat
            )
        } catch {
            await socket.close()
            throw error
        }
    }

    /// Accept an inbound `NWConnection` on the host, verify peer via Porthole Wire v1, and return the connection.
    /// Unpinned peers remain unpinned and unapproved (`isApproved == false`) until `confirmPendingPairing()` is called on the host.
    public static func accept(
        nwConnection: NWConnection,
        identity: HybridIdentity,
        trustStore: TrustStore,
        pairingCodeManager: PairingCodeManager?,
        sessionParams: HandshakeSessionParams = HandshakeSessionParams(hostDisplayName: "Mac"),
        approvalTimeoutSeconds: Double = HostHandshake.defaultApprovalTimeout,
        rekeyPolicy: RekeyPolicy = .standard,
        enableHeartbeat: Bool = true,
        handshakeTimeoutSeconds: Double = 10.0
    ) async throws -> PortholeConnection {
        let socket = FrameSocket(connection: nwConnection, label: "com.greggbowen.porthole.host.conn")
        let hsWatchdog = Task {
            try await Task.sleep(nanoseconds: UInt64(max(1.0, handshakeTimeoutSeconds) * 1_000_000_000))
            await socket.close()
        }
        defer { hsWatchdog.cancel() }
        do {
            try await socket.startAndWaitReady(timeoutSeconds: handshakeTimeoutSeconds)
            let startNs = DispatchTime.now().uptimeNanoseconds

            let hs = HostHandshake(
                identity: identity,
                trustStore: trustStore,
                pairingCodeManager: pairingCodeManager,
                sessionParams: sessionParams,
                approvalTimeout: approvalTimeoutSeconds,
                rekeyPolicy: rekeyPolicy
            )

            let clientHello = try await socket.receiveFrame()
            let hostHello = try hs.receiveClientHelloAndMakeHostHello(clientHello)
            try await socket.sendFrame(hostHello)

            let clientAuthRecord = try await socket.receiveFrame()
            let step = try hs.receiveClientAuthAndMakeHostFinished(clientAuthRecord)
            try await socket.sendFrame(step.hostFinishedRecord)

            let hsResult: HostHandshakeResult
            switch step.result {
            case .success(let ok):
                hsResult = ok
            case .failure(let err):
                await socket.close()
                throw err
            }

            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            let initialApproval: HostApprovalState = hsResult.requiresHostApproval ? .pending(hs) : .approved
            return PortholeConnection(
                socket: socket,
                channel: hsResult.channel,
                peerIdentity: hsResult.clientIdentity,
                peerName: hsResult.clientDeviceName,
                peerViewport: hsResult.clientViewport,
                sas: hsResult.sas,
                requiresHostApproval: hsResult.requiresHostApproval,
                requiresClientSASConfirmation: false,
                requiresSASConfirmation: hsResult.requiresSASConfirmation,
                wasPreviouslyPinned: hsResult.wasPreviouslyPinned,
                initialApprovalState: initialApproval,
                approvalTimeoutSeconds: hsResult.requiresHostApproval ? approvalTimeoutSeconds : nil,
                handshakeMilliseconds: elapsedMs,
                heartbeatIntervalSeconds: sessionParams.heartbeatIntervalSeconds,
                heartbeatTimeoutSeconds: sessionParams.heartbeatTimeoutSeconds,
                enableHeartbeat: enableHeartbeat
            )
        } catch {
            await socket.close()
            throw error
        }
    }

    /// Explicitly approves a pending first-time pairing on the host, pinning the peer in `trustStore`,
    /// unlocking session traffic, and notifying the client over the encrypted channel.
    @discardableResult
    public func confirmPendingPairing(sendConfirmation: Bool = true) async throws -> PinnedPeer {
        let outcome: Result<PinnedPeer, PortholeCryptoError> = approvalState.withLock { state in
            switch state {
            case .pending(let hs):
                do {
                    let peer = try hs.confirmPendingPairing()
                    state = .approved
                    return .success(peer)
                } catch let err as PortholeCryptoError {
                    state = .rejected
                    return .failure(err)
                } catch {
                    state = .rejected
                    return .failure(.peerRejected(error.localizedDescription))
                }
            case .approved:
                return .failure(.handshakeStateViolation("Pairing already confirmed"))
            case .rejected:
                return .failure(.pairingApprovalTimedOut)
            }
        }

        approvalWatchdogTask.withLock { task in
            task?.cancel()
            task = nil
        }

        switch outcome {
        case .success(let peer):
            if sendConfirmation {
                try await sendInternal(.sasConfirmation(confirmed: true), allowWhileUnapproved: true)
            }
            return peer
        case .failure(let error):
            await close()
            throw error
        }
    }

    /// Rejects a pending first-time pairing on the host without pinning, notifies the client, and closes the connection.
    public func rejectPendingPairing() async {
        let pendingHS: HostHandshake? = approvalState.withLock { state in
            if case .pending(let hs) = state {
                state = .rejected
                return hs
            }
            return nil
        }
        approvalWatchdogTask.withLock { task in
            task?.cancel()
            task = nil
        }
        if let pendingHS {
            try? await sendInternal(.sasConfirmation(confirmed: false), allowWhileUnapproved: true)
            pendingHS.rejectPendingPairing(closeChannel: false)
        }
        await close()
    }

    /// Encrypts and transmits a `PortholeMessage` in strict counter order.
    public func send(_ message: PortholeMessage) async throws {
        try await sendInternal(message, allowWhileUnapproved: false)
    }

    private func sendInternal(_ message: PortholeMessage, allowWhileUnapproved: Bool) async throws {
        if !allowWhileUnapproved && !isApproved {
            switch message {
            case .ping, .pong, .sasConfirmation, .bye:
                break
            default:
                throw PortholeCryptoError.sasUnconfirmed
            }
        }
        try await sendMutex.run {
            let wireFrames = try PortholeRecordCoder.sealToFrames(message, over: self.channel)
            try await self.socket.sendRawFrames(wireFrames)
        }
    }

    /// Receives and decrypts the next application `PortholeMessage`, transparently processing `.rekey` and heartbeat records.
    public func receive() async throws -> PortholeMessage {
        while true {
            let timedOut = tracker.withLock { $0.timedOut }
            if timedOut {
                throw PortholeTransportError.heartbeatTimeout
            }

            let wireRecord: Data
            do {
                wireRecord = try await socket.receiveFrame()
            } catch {
                let didTimeout = tracker.withLock { $0.timedOut }
                if didTimeout {
                    throw PortholeTransportError.heartbeatTimeout
                }
                throw error
            }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            tracker.withLock { $0.lastInboundNanoseconds = nowNs }

            let opened = try channel.open(wireRecord)
            switch opened {
            case .rekey:
                continue

            case .message(let recordType, let plaintext):
                let decoded = try PortholeRecordCoder.decode(type: recordType, plaintext: plaintext)
                switch decoded {
                case .ping(let seq, let ts):
                    // Reply automatically with Pong so peer's heartbeat stays alive.
                    try? await send(.pong(sequence: seq, timestampNanoseconds: ts))
                    continue

                case .pong(_, let echoTs):
                    let rttMs = Double(DispatchTime.now().uptimeNanoseconds &- echoTs) / 1_000_000.0
                    if rttMs >= 0 && rttMs < 60_000 {
                        tracker.withLock { $0.latestRTTMilliseconds = rttMs }
                    }
                    continue

                case .sasConfirmation, .bye:
                    return decoded

                default:
                    // Drop any pre-approval input/media/control frames sent before the host approves a new peer.
                    guard isApproved else { continue }
                    return decoded
                }
            }
        }
    }

    public func metrics() async -> TransportMetrics {
        let sent = await socket.bytesSent
        let received = await socket.bytesReceived
        let rtt = tracker.withLock { $0.latestRTTMilliseconds }
        return TransportMetrics(
            handshakeMilliseconds: handshakeMilliseconds,
            bytesSent: sent,
            bytesReceived: received,
            rekeysDone: channel.totalRekeyCount,
            latestRTTMilliseconds: rtt
        )
    }

    public func close() async {
        let alreadyClosed = tracker.withLock { state -> Bool in
            if state.isClosed { return true }
            state.isClosed = true
            return false
        }
        guard !alreadyClosed else { return }
        let orphanedHandshake: HostHandshake? = approvalState.withLock { state in
            if case .pending(let hs) = state {
                state = .rejected
                return hs
            }
            return nil
        }
        orphanedHandshake?.rejectPendingPairing(closeChannel: false)
        approvalWatchdogTask.withLock { task in
            task?.cancel()
            task = nil
        }
        heartbeatTask.withLock { task in
            task?.cancel()
            task = nil
        }
        channel.close()
        await socket.close()
    }

    private func startApprovalWatchdog(timeoutSeconds: Double) {
        let timeoutNs = UInt64(max(0.02, timeoutSeconds) * 1_000_000_000)
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard let self, !Task.isCancelled else { return }
            let timedOutPending: Bool = self.approvalState.withLock { state in
                if case .pending = state {
                    return true
                }
                return false
            }
            if timedOutPending {
                await self.rejectPendingPairing()
            }
        }
        approvalWatchdogTask.withLock { $0 = task }
    }

    private func startHeartbeatLoop(intervalSeconds: Double, timeoutSeconds: Double) {
        let intervalNs = UInt64(max(0.2, intervalSeconds) * 1_000_000_000)
        let timeoutNs = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)

        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard let self, !Task.isCancelled else { return }

                let nowNs = DispatchTime.now().uptimeNanoseconds
                let action: (shouldCloseForTimeout: Bool, nextPingSeq: UInt64?) = self.tracker.withLock { state in
                    if state.isClosed { return (false, nil) }
                    if nowNs &- state.lastInboundNanoseconds >= timeoutNs {
                        state.timedOut = true
                        state.isClosed = true
                        return (true, nil)
                    }
                    state.pingSequence &+= 1
                    return (false, state.pingSequence)
                }

                if action.shouldCloseForTimeout {
                    self.channel.close()
                    await self.socket.close()
                    return
                }

                if let seq = action.nextPingSeq {
                    try? await self.send(.ping(sequence: seq, timestampNanoseconds: nowNs))
                }
            }
        }
        heartbeatTask.withLock { $0 = task }
    }
}

/// Serializes outbound seal+send operations so record counters hit the TCP stream strictly in order.
actor AsyncSerializer {
    private var tail: Task<Void, Never>?

    func run<T: Sendable>(_ operation: @Sendable @escaping () async throws -> T) async throws -> T {
        let previous = tail
        let gate = OnceGate<Void>()
        tail = Task {
            try? await gate.wait()
        }
        defer {
            gate.succeed(())
        }
        if let previous {
            await previous.value
        }
        return try await operation()
    }
}
