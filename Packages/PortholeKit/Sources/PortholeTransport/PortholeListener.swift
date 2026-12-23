import Foundation
import Network
import PortholeCrypto
import Synchronization

public struct PortholeListenerConfiguration: Sendable {
    public static let defaultPort: UInt16 = 47800
    public static let bonjourServiceType = "_porthole._tcp"

    public var port: UInt16
    /// When true, binds exclusively to `127.0.0.1` (used in unit tests and `porthole-loopback`).
    public var loopbackOnly: Bool
    public var advertiseBonjour: Bool
    public var bonjourServiceName: String?
    public var hostFingerprint: String?
    public var tailscaleOnly: Bool
    public var sessionParams: HandshakeSessionParams
    public var approvalTimeoutSeconds: Double
    public var rekeyPolicy: RekeyPolicy
    public var enableHeartbeat: Bool
    public var heartbeatIntervalSeconds: Double
    public var heartbeatTimeoutSeconds: Double

    public init(
        port: UInt16 = PortholeListenerConfiguration.defaultPort,
        loopbackOnly: Bool = false,
        advertiseBonjour: Bool = true,
        bonjourServiceName: String? = nil,
        hostFingerprint: String? = nil,
        tailscaleOnly: Bool = true,
        sessionParams: HandshakeSessionParams = HandshakeSessionParams(hostDisplayName: "Mac"),
        approvalTimeoutSeconds: Double = HostHandshake.defaultApprovalTimeout,
        rekeyPolicy: RekeyPolicy = .standard,
        enableHeartbeat: Bool = true,
        heartbeatIntervalSeconds: Double = 2.0,
        heartbeatTimeoutSeconds: Double = 15.0
    ) {
        self.port = port
        self.loopbackOnly = loopbackOnly
        self.advertiseBonjour = advertiseBonjour
        self.bonjourServiceName = bonjourServiceName
        self.hostFingerprint = hostFingerprint
        self.tailscaleOnly = tailscaleOnly
        var params = sessionParams
        params.heartbeatIntervalSeconds = heartbeatIntervalSeconds
        params.heartbeatTimeoutSeconds = heartbeatTimeoutSeconds
        self.sessionParams = params
        self.approvalTimeoutSeconds = approvalTimeoutSeconds
        self.rekeyPolicy = rekeyPolicy
        self.enableHeartbeat = enableHeartbeat
        self.heartbeatIntervalSeconds = heartbeatIntervalSeconds
        self.heartbeatTimeoutSeconds = heartbeatTimeoutSeconds
    }
}

/// TCP listener advertising `_porthole._tcp` via Bonjour, optionally restricting peers to Tailscale/loopback,
/// and running the Porthole Wire v1 host handshake for accepted connections.
public final class PortholeListener: Sendable {
    private let identity: HybridIdentity
    private let trustStore: TrustStore
    private let pairingCodeManager: PairingCodeManager?
    private let configMutex: Mutex<PortholeListenerConfiguration>
    private let queue = DispatchQueue(label: "com.greggbowen.porthole.listener", qos: .userInteractive)
    private let nwListenerMutex: Mutex<NWListener?> = Mutex(nil)

    private let streamContinuation: AsyncStream<Result<PortholeConnection, Error>>.Continuation
    public let incomingConnections: AsyncStream<Result<PortholeConnection, Error>>

    public init(
        identity: HybridIdentity,
        trustStore: TrustStore,
        pairingCodeManager: PairingCodeManager?,
        configuration: PortholeListenerConfiguration = PortholeListenerConfiguration()
    ) {
        self.identity = identity
        self.trustStore = trustStore
        self.pairingCodeManager = pairingCodeManager
        self.configMutex = Mutex(configuration)

        var cont: AsyncStream<Result<PortholeConnection, Error>>.Continuation!
        self.incomingConnections = AsyncStream { continuation in
            cont = continuation
        }
        self.streamContinuation = cont
    }

    public func setTailscaleOnly(_ enabled: Bool) {
        let cfg = configMutex.withLock { state -> PortholeListenerConfiguration in
            state.tailscaleOnly = enabled
            return state
        }
        nwListenerMutex.withLock { listener in
            guard let listener else { return }
            if enabled || !cfg.advertiseBonjour || cfg.loopbackOnly {
                listener.service = nil
            } else {
                listener.service = makeBonjourService(cfg: cfg)
            }
        }
    }

    public var boundPort: UInt16? {
        nwListenerMutex.withLock { $0?.port?.rawValue }
    }

    /// Starts the TCP listener and returns the bound port (47800 in production, ephemeral loopback port in tests).
    @discardableResult
    public func start() async throws -> UInt16 {
        let cfg = configMutex.withLock { $0 }
        let params = FrameSocket.makeTCPParameters()

        let listener: NWListener
        if cfg.loopbackOnly {
            let nwPort: NWEndpoint.Port = cfg.port == 0 ? .any : (NWEndpoint.Port(rawValue: cfg.port) ?? .any)
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            listener = try NWListener(using: params)
        } else {
            let nwPort: NWEndpoint.Port = cfg.port == 0
                ? NWEndpoint.Port(rawValue: PortholeListenerConfiguration.defaultPort)!
                : NWEndpoint.Port(rawValue: cfg.port)!
            listener = try NWListener(using: params, on: nwPort)
        }

        if cfg.advertiseBonjour && !cfg.loopbackOnly && !cfg.tailscaleOnly {
            listener.service = makeBonjourService(cfg: cfg)
        }

        let readyGate = OnceGate<UInt16>()

        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                let port = listener?.port?.rawValue ?? cfg.port
                readyGate.succeed(port)
            case .failed(let error):
                readyGate.fail(PortholeTransportError.listenerFailed(error.localizedDescription))
            case .cancelled:
                readyGate.fail(PortholeTransportError.connectionClosed)
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] nwConn in
            guard let self else {
                nwConn.cancel()
                return
            }
            self.handleInbound(nwConn)
        }

        nwListenerMutex.withLock { $0 = listener }
        listener.start(queue: queue)

        return try await readyGate.wait()
    }

    public func stop() {
        nwListenerMutex.withLock { listener in
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
        }
        streamContinuation.finish()
    }

    private func makeBonjourService(cfg: PortholeListenerConfiguration) -> NWListener.Service {
        var txtDict: [String: String] = ["v": "1"]
        if let fp = cfg.hostFingerprint ?? Optional(identity.publicKey.fingerprint) {
            txtDict["fp"] = fp
        }
        txtDict["name"] = cfg.sessionParams.hostDisplayName
        let txtRecord = NWTXTRecord(txtDict)
        return NWListener.Service(
            name: cfg.bonjourServiceName ?? cfg.sessionParams.hostDisplayName,
            type: PortholeListenerConfiguration.bonjourServiceType,
            domain: nil,
            txtRecord: txtRecord
        )
    }

    private func handleInbound(_ nwConn: NWConnection) {
        let cfg = configMutex.withLock { $0 }
        if !TailscaleAddressFilter.isAllowed(endpoint: nwConn.endpoint, tailscaleOnly: cfg.tailscaleOnly) {
            nwConn.cancel()
            streamContinuation.yield(.failure(PortholeTransportError.rejectedByAddressFilter("\(nwConn.endpoint)")))
            return
        }

        let identity = self.identity
        let trustStore = self.trustStore
        let pairingCodeManager = self.pairingCodeManager
        let cont = self.streamContinuation

        Task {
            do {
                let conn = try await PortholeConnection.accept(
                    nwConnection: nwConn,
                    identity: identity,
                    trustStore: trustStore,
                    pairingCodeManager: pairingCodeManager,
                    sessionParams: cfg.sessionParams,
                    approvalTimeoutSeconds: cfg.approvalTimeoutSeconds,
                    rekeyPolicy: cfg.rekeyPolicy,
                    enableHeartbeat: cfg.enableHeartbeat
                )
                cont.yield(.success(conn))
            } catch {
                cont.yield(.failure(error))
            }
        }
    }
}
