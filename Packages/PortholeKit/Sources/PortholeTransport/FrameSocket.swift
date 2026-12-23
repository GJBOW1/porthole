import Foundation
import Network
import PortholeCrypto
import PortholeProtocol
import Synchronization

public enum PortholeTransportError: Error, LocalizedError, Sendable {
    case connectionClosed
    case connectionFailed(String)
    case heartbeatTimeout
    case rejectedByAddressFilter(String)
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .connectionClosed:
            return "Connection closed"
        case .connectionFailed(let detail):
            return "Mac is asleep, unreachable, or off Tailscale (\(detail))"
        case .heartbeatTimeout:
            return "Connection timed out after 15 seconds without a response"
        case .rejectedByAddressFilter(let peer):
            return "Rejected non-Tailscale connection from \(peer)"
        case .listenerFailed(let detail):
            return "Failed to start network listener (\(detail))"
        }
    }
}

public enum ReconnectFallbackPolicy {
    /// Returns true when a failed Bonjour reconnect attempt should automatically fall back to the peer's saved IP/Tailscale host.
    /// Never retries after a cryptographic identity or trust rejection.
    public static func shouldRetryViaLastHost(after error: Error, lastHost: String?) -> Bool {
        guard let host = lastHost?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return false
        }
        if error is PortholeCryptoError {
            return false
        }
        return true
    }
}

/// Framed async wrapper over `NWConnection` preserving leftover decoded frames across handshake -> session.
actor FrameSocket {
    enum ReceiveChunkDisposition: Equatable, Sendable {
        case data(Data)
        case eof
        case retry
        case failed(String)

        static func classify(content: Data?, isComplete: Bool, errorDescription: String?) -> ReceiveChunkDisposition {
            if let errorDescription {
                return .failed(errorDescription)
            }
            if let content, !content.isEmpty {
                return .data(content)
            }
            if isComplete {
                return .eof
            }
            return .retry
        }
    }

    nonisolated let nwConnection: NWConnection
    private let queue: DispatchQueue
    private var decoder = FrameDecoder()
    private var pendingFrames: [Data] = []
    private var readIndex: Int = 0
    private var isEOF = false
    private var sawFinalRead = false
    private(set) var bytesSent: UInt64 = 0
    private(set) var bytesReceived: UInt64 = 0

    init(connection: NWConnection, label: String = "com.greggbowen.porthole.socket") {
        self.nwConnection = connection
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    static func makeTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = false
        return params
    }

    func startAndWaitReady(timeoutSeconds: Double = 10.0) async throws {
        let gate = OnceGate<Void>()
        nwConnection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                gate.succeed(())
            case .failed(let err):
                gate.fail(PortholeTransportError.connectionFailed(err.localizedDescription))
            case .cancelled:
                gate.fail(PortholeTransportError.connectionClosed)
            default:
                break
            }
        }
        nwConnection.start(queue: queue)

        let timeoutTask = Task {
            try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            gate.fail(PortholeTransportError.connectionFailed("Connect timed out"))
            self.nwConnection.cancel()
        }
        defer { timeoutTask.cancel() }

        try await gate.wait()
    }

    func sendFrame(_ payload: Data) async throws {
        let wire = try FrameCodec.encode(payload)
        try await sendRawBytes(wire)
    }

    func sendRawFrames(_ wireFrames: [Data]) async throws {
        guard !wireFrames.isEmpty else { return }
        if wireFrames.count == 1 {
            try await sendRawBytes(wireFrames[0])
            return
        }
        var combined = Data(capacity: wireFrames.reduce(0) { $0 + $1.count })
        for frame in wireFrames {
            combined.append(frame)
        }
        try await sendRawBytes(combined)
    }

    private func sendRawBytes(_ data: Data) async throws {
        let byteCount = UInt64(data.count)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            nwConnection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: PortholeTransportError.connectionFailed(error.localizedDescription))
                } else {
                    cont.resume(returning: ())
                }
            })
        }
        bytesSent &+= byteCount
    }

    func receiveFrame() async throws -> Data {
        while readIndex >= pendingFrames.count {
            pendingFrames.removeAll(keepingCapacity: true)
            readIndex = 0
            if isEOF {
                throw PortholeTransportError.connectionClosed
            }
            let chunk = try await receiveChunk()
            if chunk.isEmpty {
                isEOF = true
                throw PortholeTransportError.connectionClosed
            }
            bytesReceived &+= UInt64(chunk.count)
            let decoded = try decoder.push(chunk)
            if !decoded.isEmpty {
                pendingFrames = decoded
                readIndex = 0
            }
        }

        let frame = pendingFrames[readIndex]
        readIndex += 1
        if readIndex >= pendingFrames.count {
            pendingFrames.removeAll(keepingCapacity: true)
            readIndex = 0
        }
        return frame
    }

    func close() {
        isEOF = true
        sawFinalRead = true
        nwConnection.stateUpdateHandler = nil
        nwConnection.cancel()
    }

    private func receiveChunk() async throws -> Data {
        while !isEOF && !sawFinalRead {
            let (disposition, completed): (ReceiveChunkDisposition, Bool) = await withCheckedContinuation { cont in
                nwConnection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { content, _, isComplete, error in
                    let classified = ReceiveChunkDisposition.classify(
                        content: content,
                        isComplete: isComplete,
                        errorDescription: error?.localizedDescription
                    )
                    cont.resume(returning: (classified, isComplete))
                }
            }
            switch disposition {
            case .data(let bytes):
                if completed {
                    sawFinalRead = true
                }
                return bytes
            case .eof:
                sawFinalRead = true
                return Data()
            case .retry:
                await Task.yield()
                continue
            case .failed(let detail):
                throw PortholeTransportError.connectionFailed(detail)
            }
        }
        return Data()
    }
}

/// Thread-safe one-shot async continuation gate.
final class OnceGate<Value: Sendable>: Sendable {
    private enum State {
        case waiting([CheckedContinuation<Value, Error>])
        case resolved(Result<Value, Error>)
    }

    private let state = Mutex<State>(.waiting([]))

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Result<Value, Error>? = state.withLock { current in
                switch current {
                case .waiting(var list):
                    list.append(cont)
                    current = .waiting(list)
                    return nil
                case .resolved(let res):
                    return res
                }
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }
    }

    func succeed(_ value: Value) {
        resolve(.success(value))
    }

    func fail(_ error: Error) {
        resolve(.failure(error))
    }

    private func resolve(_ result: Result<Value, Error>) {
        let waiters: [CheckedContinuation<Value, Error>] = state.withLock { current in
            switch current {
            case .waiting(let list):
                current = .resolved(result)
                return list
            case .resolved:
                return []
            }
        }
        for cont in waiters {
            cont.resume(with: result)
        }
    }
}
