import CryptoKit
import Foundation
import Security
import Synchronization

public enum ClientExpectation: Equatable, Sendable {
    /// Reconnecting to an already-pinned Mac without a pairing code.
    case pinned(HybridPublicKey)
    /// First-time pairing from a scanned QR (`porthole://pair?...&f=<fingerprint>#c=<code>`).
    case qr(expectedFingerprint: String, pairingCode: String)
    /// Manual pairing by address + 6-digit code; requires user SAS comparison before saving trust.
    case manual(pairingCode: String)
}

public struct HandshakeSessionParams: Codable, Equatable, Sendable {
    public var hostDisplayName: String
    public var protocolVersion: UInt8
    public var heartbeatIntervalSeconds: Double
    public var heartbeatTimeoutSeconds: Double

    public init(
        hostDisplayName: String,
        protocolVersion: UInt8 = 1,
        heartbeatIntervalSeconds: Double = 2.0,
        heartbeatTimeoutSeconds: Double = 15.0
    ) {
        self.hostDisplayName = hostDisplayName
        self.protocolVersion = protocolVersion
        self.heartbeatIntervalSeconds = heartbeatIntervalSeconds
        self.heartbeatTimeoutSeconds = heartbeatTimeoutSeconds
    }
}

public struct ClientViewportHint: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public enum HandshakeRejectReason: String, Codable, Equatable, Sendable {
    case unknownPeer
    case pairingCodeInvalid
    case pairingCodeExpired
    case pairingCodeLockedOut
    case fingerprintMismatch
    case badSignature
    case sasRejected
}

public struct PendingPairing: Equatable, Sendable {
    public let clientIdentity: HybridPublicKey
    public let clientDeviceName: String
    public let sas: String
    public let transcriptHash: Data
    public let createdAt: Date

    public init(
        clientIdentity: HybridPublicKey,
        clientDeviceName: String,
        sas: String,
        transcriptHash: Data,
        createdAt: Date
    ) {
        self.clientIdentity = clientIdentity
        self.clientDeviceName = clientDeviceName
        self.sas = sas
        self.transcriptHash = transcriptHash
        self.createdAt = createdAt
    }
}

public struct ClientHandshakeResult: Sendable {
    public let channel: SecureChannel
    public let hostIdentity: HybridPublicKey
    public let sas: String
    public let transcriptHash: Data
    public let sessionParams: HandshakeSessionParams
    public let requiresHostApproval: Bool
    public let requiresClientSASConfirmation: Bool
    public let requiresSASConfirmation: Bool
}

public struct HostHandshakeResult: Sendable {
    public let channel: SecureChannel
    public let clientIdentity: HybridPublicKey
    public let clientDeviceName: String
    public let clientViewport: ClientViewportHint?
    public let sas: String
    public let transcriptHash: Data
    public let wasPreviouslyPinned: Bool
    public let requiresHostApproval: Bool
    public var requiresSASConfirmation: Bool { requiresHostApproval }
    public let pendingPairing: PendingPairing?
}

/// Internal wire payloads for steps 4 & 5 (carried inside SecureChannel `.handshake` records).
/// Note: `isManualPairing` is retained only as an untrusted client UI hint; the host NEVER consults it for security decisions.
struct ClientAuthPayload: Codable, Sendable {
    var clientIdentity: HybridPublicKey
    var sig: HybridSignature
    var pairingProof: Data?
    var isManualPairing: Bool
    var deviceName: String
    var viewport: ClientViewportHint?
    var confirm: Data
}

struct HostFinishedPayload: Codable, Sendable {
    var accepted: Bool
    var rejectReason: HandshakeRejectReason?
    var requiresHostApproval: Bool
    var sessionParams: HandshakeSessionParams
    var confirm: Data
}

/// True non-copyable one-time X-Wing key (`~Copyable`) on iOS/macOS 26.0+.
struct OneTimeXWingKey: ~Copyable {
    private var privateKey: XWingMLKEM768X25519.PrivateKey
    let publicKeyRaw: Data

    init() throws {
        let generated = try XWingMLKEM768X25519.PrivateKey.generate()
        self.publicKeyRaw = generated.publicKey.rawRepresentation
        self.privateKey = generated
    }

    consuming func decapsulate(_ ciphertext: Data) throws -> SymmetricKey {
        do {
            return try privateKey.decapsulate(ciphertext)
        } catch {
            throw PortholeCryptoError.kemDecapsulationFailed
        }
    }
}

/// Single-use box holding `OneTimeXWingKey` inside the handshake state machine, erasing it immediately on decapsulation.
final class EphemeralXWingBox {
    private var oneTimeKey: OneTimeXWingKey?
    let publicKeyRaw: Data

    init() throws {
        let otk = try OneTimeXWingKey()
        self.publicKeyRaw = otk.publicKeyRaw
        self.oneTimeKey = .some(consume otk)
    }

    func consumeAndDecapsulate(_ ciphertext: Data) throws -> SymmetricKey {
        guard let otk = oneTimeKey.take() else {
            throw PortholeCryptoError.handshakeStateViolation("One-time X-Wing key already consumed")
        }
        return try otk.decapsulate(ciphertext)
    }
}

enum HandshakeWire {
    static let magic = Data("PH1".utf8)
    static let wireVersion: UInt8 = 1
    static let keyScheduleInfo = Data("porthole-v1 keys".utf8)
    static let sasInfo = Data("sas".utf8)
    static let clientAuthLabel = Data("client-auth".utf8)

    struct KeySchedule {
        let c2s: SymmetricKey
        let s2c: SymmetricKey
        let confirmKey: SymmetricKey
        let sas: String
    }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { rawBuf in
            SecRandomCopyBytes(kSecRandomDefault, count, rawBuf.baseAddress!)
        }
        if status == errSecSuccess {
            return data
        }
        return Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    /// Derives `k_c2s`, `k_s2c`, `k_confirm`, `k_sas` (128 bytes total) + 6-digit SAS per SPEC §6.3 step 3.
    static func deriveKeys(sharedSecret: SymmetricKey, transcriptHash th2: Data) -> KeySchedule {
        let expanded = HKDF<SHA384>.deriveKey(
            inputKeyMaterial: sharedSecret,
            salt: th2,
            info: keyScheduleInfo,
            outputByteCount: 128
        )
        var raw = expanded.withUnsafeBytes { Data($0) }
        defer { ZeroizableBuffer.scrub(&raw) }

        let c2s = SymmetricKey(data: raw[0..<32])
        let s2c = SymmetricKey(data: raw[32..<64])
        let confirmKey = SymmetricKey(data: raw[64..<96])
        let sasKey = SymmetricKey(data: raw[96..<128])

        let sasMaterial = HKDF<SHA384>.deriveKey(
            inputKeyMaterial: sasKey,
            salt: Data(),
            info: sasInfo,
            outputByteCount: 8
        )
        let sasUint64: UInt64 = sasMaterial.withUnsafeBytes { ptr in
            var v: UInt64 = 0
            for byte in ptr {
                v = (v << 8) | UInt64(byte)
            }
            return v
        }
        let sas = String(format: "%06llu", sasUint64 % 1_000_000)
        return KeySchedule(c2s: c2s, s2c: s2c, confirmKey: confirmKey, sas: sas)
    }

    static func clientAuthDigest(th2: Data) -> Data {
        var hasher = SHA384()
        hasher.update(data: th2)
        hasher.update(data: clientAuthLabel)
        return Data(hasher.finalize())
    }

    static func computeConfirm(confirmKey: SymmetricKey, th2: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: th2, using: confirmKey))
    }

    static func verifyConfirm(_ tag: Data, confirmKey: SymmetricKey, th2: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: th2, using: confirmKey)
    }

    static func mapRejectReason(_ reason: HandshakeRejectReason?) -> PortholeCryptoError {
        switch reason {
        case .unknownPeer:
            return .unknownPeer
        case .pairingCodeInvalid:
            return .pairingCodeInvalid
        case .pairingCodeExpired:
            return .pairingCodeExpired
        case .pairingCodeLockedOut:
            return .pairingCodeLockedOut
        case .fingerprintMismatch:
            return .fingerprintMismatch(expected: "pinned", actual: "mismatch")
        case .badSignature:
            return .badSignature
        case .sasRejected:
            return .sasUnconfirmed
        case .none:
            return .peerRejected("Host rejected session")
        }
    }
}

/// Client state machine implementing Porthole Wire v1 per SPEC §6.3.
public final class ClientHandshake {
    private enum Phase {
        case initial
        case sentClientHello(clientHelloBytes: Data, ephemeralKey: EphemeralXWingBox)
        case sentClientAuth(
            channel: SecureChannel,
            hostIdentity: HybridPublicKey,
            confirmKey: SymmetricKey,
            sas: String,
            th2: Data
        )
        case completed
        case failed
    }

    private let identity: HybridIdentity
    private let expectation: ClientExpectation
    private let deviceName: String
    private let viewport: ClientViewportHint?
    private let rekeyPolicy: RekeyPolicy
    private let now: @Sendable () -> Date
    private var phase: Phase = .initial

    public init(
        identity: HybridIdentity,
        expectation: ClientExpectation,
        deviceName: String,
        viewport: ClientViewportHint? = nil,
        rekeyPolicy: RekeyPolicy = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.identity = identity
        self.expectation = expectation
        self.deviceName = deviceName
        self.viewport = viewport
        self.rekeyPolicy = rekeyPolicy
        self.now = now
    }

    /// Step 1: Produce `ClientHello { "PH1", version=1, clientRandom[32], ekPub }`.
    public func makeClientHello() throws -> Data {
        guard case .initial = phase else {
            throw PortholeCryptoError.handshakeStateViolation("ClientHello already sent")
        }
        let ekBox = try EphemeralXWingBox()
        let clientRandom = HandshakeWire.randomBytes(32)
        let ekPub = ekBox.publicKeyRaw

        var hello = Data(capacity: 3 + 1 + 32 + 2 + ekPub.count)
        hello.append(HandshakeWire.magic)
        hello.appendUInt8(HandshakeWire.wireVersion)
        hello.append(clientRandom)
        hello.appendUInt16BE(UInt16(ekPub.count))
        hello.append(ekPub)

        phase = .sentClientHello(clientHelloBytes: hello, ephemeralKey: ekBox)
        return hello
    }

    /// Steps 2–4: Verify `HostHello` (signature & fingerprint BEFORE revealing anything), decapsulate X-Wing,
    /// derive keys + SAS, and emit the first encrypted c2s record (`ClientAuth`).
    public func receiveHostHelloAndMakeClientAuth(_ hostHelloBytes: Data) throws -> Data {
        guard case .sentClientHello(let clientHelloBytes, let ekBox) = phase else {
            throw PortholeCryptoError.handshakeStateViolation("Unexpected HostHello")
        }
        phase = .failed

        var reader = WireReader(hostHelloBytes)
        let _ = try reader.readBytes(32, label: "hostRandom")
        let ct = try reader.readLengthPrefixed16(label: "xwingCiphertext")

        // Decode host identity + locate exact boundary of HostHello-without-sig.
        let hostIdentity: HybridPublicKey
        do {
            let mldsaRaw = try reader.readLengthPrefixed16(label: "host.mldsa65Pub")
            let edRaw = try reader.readLengthPrefixed16(label: "host.ed25519Pub")
            hostIdentity = try HybridPublicKey(mldsa65Raw: mldsaRaw, ed25519Raw: edRaw)
        } catch let wireErr as PortholeCryptoError {
            // If lengths themselves are truncated, surface wire format error; if public key bytes were tampered, badSignature.
            if case .invalidWireFormat(let detail) = wireErr, detail.hasPrefix("Truncated") {
                throw wireErr
            }
            throw PortholeCryptoError.badSignature
        } catch {
            throw PortholeCryptoError.badSignature
        }

        let unsignedEndOffset = reader.offset
        let sig: HybridSignature
        do {
            sig = try HybridSignature.decodeWire(from: &reader)
        } catch {
            throw PortholeCryptoError.badSignature
        }
        guard reader.isAtEnd else {
            throw PortholeCryptoError.badSignature
        }

        let hostHelloWithoutSig = hostHelloBytes.prefix(unsignedEndOffset)
        var th2Hasher = SHA384()
        th2Hasher.update(data: clientHelloBytes)
        th2Hasher.update(data: hostHelloWithoutSig)
        let th2 = Data(th2Hasher.finalize())

        // 1. Verify hybrid signature over th2 (both ML-DSA-65 and Ed25519 must pass).
        guard hostIdentity.verify(signature: sig, for: th2) else {
            throw PortholeCryptoError.badSignature
        }

        // 2. Verify host identity / fingerprint BEFORE sending ClientAuth (revealing nothing on mismatch).
        let pairingProof: Data?
        let isManual: Bool
        switch expectation {
        case .pinned(let pinnedKey):
            guard hostIdentity == pinnedKey else {
                throw PortholeCryptoError.fingerprintMismatch(
                    expected: pinnedKey.fingerprint,
                    actual: hostIdentity.fingerprint
                )
            }
            pairingProof = nil
            isManual = false

        case .qr(let expectedFingerprint, let code):
            guard hostIdentity.matchesFingerprint(expectedFingerprint) else {
                throw PortholeCryptoError.fingerprintMismatch(
                    expected: Base32.normalize(expectedFingerprint),
                    actual: hostIdentity.fingerprint
                )
            }
            pairingProof = try PairingCodeManager.computeProof(code: code, transcriptHash: th2)
            isManual = false

        case .manual(let code):
            pairingProof = try PairingCodeManager.computeProof(code: code, transcriptHash: th2)
            isManual = true
        }

        // 3. One-time X-Wing decapsulation (erases key immediately).
        let sharedSecret = try ekBox.consumeAndDecapsulate(ct)
        let keys = HandshakeWire.deriveKeys(sharedSecret: sharedSecret, transcriptHash: th2)

        let channel = SecureChannel(
            sendKey: keys.c2s,
            receiveKey: keys.s2c,
            rekeyPolicy: rekeyPolicy,
            now: now
        )

        // 4. Build and seal ClientAuth (first c2s record, counter = 0).
        let authDigest = HandshakeWire.clientAuthDigest(th2: th2)
        let clientSig = try identity.sign(authDigest)
        let clientConfirm = HandshakeWire.computeConfirm(confirmKey: keys.confirmKey, th2: th2)

        let payload = ClientAuthPayload(
            clientIdentity: identity.publicKey,
            sig: clientSig,
            pairingProof: pairingProof,
            isManualPairing: isManual,
            deviceName: deviceName,
            viewport: viewport,
            confirm: clientConfirm
        )
        let encodedPayload = try JSONEncoder().encode(payload)
        let records = try channel.seal(type: .handshake, plaintext: encodedPayload)
        guard let firstRecord = records.first, records.count == 1 else {
            throw PortholeCryptoError.handshakeStateViolation("Unexpected rekey on counter 0")
        }

        phase = .sentClientAuth(
            channel: channel,
            hostIdentity: hostIdentity,
            confirmKey: keys.confirmKey,
            sas: keys.sas,
            th2: th2
        )
        return firstRecord
    }

    /// Step 5: Open `HostFinished` (first s2c record), verify `confirm = HMAC(k_confirm, th2)`, and return the live `SecureChannel`.
    public func receiveHostFinished(_ encryptedRecord: Data) throws -> ClientHandshakeResult {
        guard case .sentClientAuth(let channel, let hostIdentity, let confirmKey, let sas, let th2) = phase else {
            throw PortholeCryptoError.handshakeStateViolation("Unexpected HostFinished")
        }
        phase = .failed

        let opened = try channel.open(encryptedRecord)
        guard case .message(let recordType, let plaintext) = opened, recordType == .handshake else {
            channel.close()
            throw PortholeCryptoError.invalidWireFormat("Expected handshake record for HostFinished")
        }

        let finished: HostFinishedPayload
        do {
            finished = try JSONDecoder().decode(HostFinishedPayload.self, from: plaintext)
        } catch {
            channel.close()
            throw PortholeCryptoError.invalidWireFormat("Invalid HostFinished JSON")
        }

        guard HandshakeWire.verifyConfirm(finished.confirm, confirmKey: confirmKey, th2: th2) else {
            channel.close()
            throw PortholeCryptoError.confirmationMismatch
        }

        guard finished.accepted else {
            channel.close()
            throw HandshakeWire.mapRejectReason(finished.rejectReason)
        }

        let requiresClientSAS: Bool
        if case .manual = expectation {
            requiresClientSAS = true
        } else {
            requiresClientSAS = false
        }
        let requiresHostApproval = finished.requiresHostApproval

        phase = .completed
        return ClientHandshakeResult(
            channel: channel,
            hostIdentity: hostIdentity,
            sas: sas,
            transcriptHash: th2,
            sessionParams: finished.sessionParams,
            requiresHostApproval: requiresHostApproval,
            requiresClientSASConfirmation: requiresClientSAS,
            requiresSASConfirmation: requiresHostApproval || requiresClientSAS
        )
    }
}

/// Host state machine implementing Porthole Wire v1 per SPEC §6.3.
/// Every first-time (unpinned) peer requires explicit host confirmation via `confirmPendingPairing()` before pinning or session acceptance.
public final class HostHandshake: Sendable {
    public static let defaultApprovalTimeout: TimeInterval = 60.0

    private struct PendingApprovalContext: Sendable {
        let pending: PendingPairing
        let channel: SecureChannel
    }

    private enum Phase: Sendable {
        case initial
        case sentHostHello(
            channel: SecureChannel,
            confirmKey: SymmetricKey,
            sas: String,
            th2: Data
        )
        case awaitingHostApproval(PendingApprovalContext)
        case completed
        case failed
    }

    private let identity: HybridIdentity
    private let trustStore: TrustStore
    private let pairingCodeManager: PairingCodeManager?
    private let sessionParams: HandshakeSessionParams
    private let approvalTimeout: TimeInterval
    private let rekeyPolicy: RekeyPolicy
    private let now: @Sendable () -> Date
    private let phaseMutex: Mutex<Phase> = Mutex(.initial)

    public init(
        identity: HybridIdentity,
        trustStore: TrustStore,
        pairingCodeManager: PairingCodeManager?,
        sessionParams: HandshakeSessionParams = HandshakeSessionParams(hostDisplayName: "Mac"),
        approvalTimeout: TimeInterval = HostHandshake.defaultApprovalTimeout,
        rekeyPolicy: RekeyPolicy = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.identity = identity
        self.trustStore = trustStore
        self.pairingCodeManager = pairingCodeManager
        self.sessionParams = sessionParams
        self.approvalTimeout = approvalTimeout
        self.rekeyPolicy = rekeyPolicy
        self.now = now
    }

    /// True only when the peer was already pinned or the host explicitly approved the pending pairing.
    public var isSessionAccepted: Bool {
        phaseMutex.withLock { phase in
            if case .completed = phase { return true }
            return false
        }
    }

    /// Non-nil while a first-time pairing is waiting for explicit confirmation on the Mac.
    public var pendingPairing: PendingPairing? {
        phaseMutex.withLock { phase in
            if case .awaitingHostApproval(let ctx) = phase {
                return ctx.pending
            }
            return nil
        }
    }

    /// Steps 1–3: Parse `ClientHello`, encapsulate X-Wing shared secret, sign `th2`, derive keys + SAS, emit `HostHello`.
    public func receiveClientHelloAndMakeHostHello(_ clientHelloBytes: Data) throws -> Data {
        let canProceed = phaseMutex.withLock { phase -> Bool in
            guard case .initial = phase else { return false }
            phase = .failed
            return true
        }
        guard canProceed else {
            throw PortholeCryptoError.handshakeStateViolation("ClientHello already processed")
        }

        var reader = WireReader(clientHelloBytes)
        let magic = try reader.readBytes(3, label: "magic")
        guard magic == HandshakeWire.magic else {
            throw PortholeCryptoError.invalidWireFormat("Invalid ClientHello magic")
        }
        let version = try reader.readUInt8(label: "version")
        guard version == HandshakeWire.wireVersion else {
            throw PortholeCryptoError.versionMismatch(version)
        }
        let _ = try reader.readBytes(32, label: "clientRandom")
        let ekPubBytes = try reader.readLengthPrefixed16(label: "ekPub")
        guard reader.isAtEnd else {
            throw PortholeCryptoError.invalidWireFormat("Trailing bytes in ClientHello")
        }

        let ekPub: XWingMLKEM768X25519.PublicKey
        let encap: KEM.EncapsulationResult
        do {
            ekPub = try XWingMLKEM768X25519.PublicKey(rawRepresentation: ekPubBytes)
            encap = try ekPub.encapsulate()
        } catch {
            throw PortholeCryptoError.invalidWireFormat("Invalid X-Wing public key")
        }

        let hostRandom = HandshakeWire.randomBytes(32)
        let pubKeyBytes = try identity.publicKey.wireEncoded()

        var hostHelloWithoutSig = Data(capacity: 32 + 2 + encap.encapsulated.count + pubKeyBytes.count)
        hostHelloWithoutSig.append(hostRandom)
        hostHelloWithoutSig.appendUInt16BE(UInt16(encap.encapsulated.count))
        hostHelloWithoutSig.append(encap.encapsulated)
        hostHelloWithoutSig.append(pubKeyBytes)

        var th2Hasher = SHA384()
        th2Hasher.update(data: clientHelloBytes)
        th2Hasher.update(data: hostHelloWithoutSig)
        let th2 = Data(th2Hasher.finalize())

        let sig = try identity.sign(th2)
        let sigBytes = try sig.wireEncoded()

        var hostHello = Data(capacity: hostHelloWithoutSig.count + sigBytes.count)
        hostHello.append(hostHelloWithoutSig)
        hostHello.append(sigBytes)

        let keys = HandshakeWire.deriveKeys(sharedSecret: encap.sharedSecret, transcriptHash: th2)
        let channel = SecureChannel(
            sendKey: keys.s2c,
            receiveKey: keys.c2s,
            rekeyPolicy: rekeyPolicy,
            now: now
        )

        phaseMutex.withLock {
            $0 = .sentHostHello(
                channel: channel,
                confirmKey: keys.confirmKey,
                sas: keys.sas,
                th2: th2
            )
        }
        return hostHello
    }

    /// Steps 4–5: Open `ClientAuth`, verify signature, `confirm`, and pinned trust or pairing proof.
    /// Returns `(encryptedHostFinishedRecord, outcome)` where `outcome` throws on rejection AFTER sealing a rejection `HostFinished` if needed.
    public struct HostAuthStepOutput: Sendable {
        public let hostFinishedRecord: Data
        public let result: Result<HostHandshakeResult, PortholeCryptoError>
    }

    public func receiveClientAuthAndMakeHostFinished(_ encryptedClientAuth: Data) throws -> HostAuthStepOutput {
        let helloContext: (channel: SecureChannel, confirmKey: SymmetricKey, sas: String, th2: Data)? = phaseMutex.withLock { phase in
            guard case .sentHostHello(let channel, let confirmKey, let sas, let th2) = phase else {
                return nil
            }
            phase = .failed
            return (channel, confirmKey, sas, th2)
        }
        guard let (channel, confirmKey, sas, th2) = helloContext else {
            throw PortholeCryptoError.handshakeStateViolation("Unexpected ClientAuth")
        }

        let opened = try channel.open(encryptedClientAuth)
        guard case .message(let recordType, let plaintext) = opened, recordType == .handshake else {
            channel.close()
            throw PortholeCryptoError.invalidWireFormat("Expected handshake record for ClientAuth")
        }

        let auth: ClientAuthPayload
        do {
            auth = try JSONDecoder().decode(ClientAuthPayload.self, from: plaintext)
        } catch {
            channel.close()
            throw PortholeCryptoError.invalidWireFormat("Invalid ClientAuth JSON")
        }

        // Verify confirmation MAC from client.
        guard HandshakeWire.verifyConfirm(auth.confirm, confirmKey: confirmKey, th2: th2) else {
            channel.close()
            throw PortholeCryptoError.confirmationMismatch
        }

        // Verify client hybrid signature over SHA-384(th2 || "client-auth").
        let expectedDigest = HandshakeWire.clientAuthDigest(th2: th2)
        guard auth.clientIdentity.verify(signature: auth.sig, for: expectedDigest) else {
            let rejectRecord = try makeHostFinishedRecord(
                channel: channel,
                accepted: false,
                rejectReason: .badSignature,
                requiresHostApproval: false,
                confirmKey: confirmKey,
                th2: th2
            )
            channel.close()
            return HostAuthStepOutput(hostFinishedRecord: rejectRecord, result: .failure(.badSignature))
        }

        // Evaluate pinned trust or live pairing proof.
        let clientFP = auth.clientIdentity.fingerprint
        if let pinned = try trustStore.pinnedPeer(fingerprint: clientFP) {
            guard pinned.publicKey == auth.clientIdentity else {
                let rejectRecord = try makeHostFinishedRecord(
                    channel: channel,
                    accepted: false,
                    rejectReason: .fingerprintMismatch,
                    requiresHostApproval: false,
                    confirmKey: confirmKey,
                    th2: th2
                )
                channel.close()
                return HostAuthStepOutput(
                    hostFinishedRecord: rejectRecord,
                    result: .failure(.fingerprintMismatch(expected: pinned.publicKey.fingerprint, actual: clientFP))
                )
            }
            try trustStore.updateLastConnected(fingerprint: clientFP, at: now(), host: nil, port: nil)
            let okRecord = try makeHostFinishedRecord(
                channel: channel,
                accepted: true,
                rejectReason: nil,
                requiresHostApproval: false,
                confirmKey: confirmKey,
                th2: th2
            )
            phaseMutex.withLock { $0 = .completed }
            let hsResult = HostHandshakeResult(
                channel: channel,
                clientIdentity: auth.clientIdentity,
                clientDeviceName: auth.deviceName,
                clientViewport: auth.viewport,
                sas: sas,
                transcriptHash: th2,
                wasPreviouslyPinned: true,
                requiresHostApproval: false,
                pendingPairing: nil
            )
            return HostAuthStepOutput(hostFinishedRecord: okRecord, result: .success(hsResult))
        }

        // Unpinned peer must supply a valid pairing proof.
        guard let proof = auth.pairingProof else {
            let rejectRecord = try makeHostFinishedRecord(
                channel: channel,
                accepted: false,
                rejectReason: .unknownPeer,
                requiresHostApproval: false,
                confirmKey: confirmKey,
                th2: th2
            )
            channel.close()
            return HostAuthStepOutput(hostFinishedRecord: rejectRecord, result: .failure(.unknownPeer))
        }

        guard let codeManager = pairingCodeManager else {
            let rejectRecord = try makeHostFinishedRecord(
                channel: channel,
                accepted: false,
                rejectReason: .unknownPeer,
                requiresHostApproval: false,
                confirmKey: confirmKey,
                th2: th2
            )
            channel.close()
            return HostAuthStepOutput(hostFinishedRecord: rejectRecord, result: .failure(.unknownPeer))
        }

        do {
            try codeManager.verifyAndConsume(proof: proof, transcriptHash: th2)
        } catch let cryptoError as PortholeCryptoError {
            let reason: HandshakeRejectReason
            switch cryptoError {
            case .pairingCodeExpired: reason = .pairingCodeExpired
            case .pairingCodeLockedOut: reason = .pairingCodeLockedOut
            default: reason = .pairingCodeInvalid
            }
            let rejectRecord = try makeHostFinishedRecord(
                channel: channel,
                accepted: false,
                rejectReason: reason,
                requiresHostApproval: false,
                confirmKey: confirmKey,
                th2: th2
            )
            channel.close()
            return HostAuthStepOutput(hostFinishedRecord: rejectRecord, result: .failure(cryptoError))
        }

        // Security invariant: NEVER trust client-reported `auth.isManualPairing`, and NEVER pin here.
        // Every first-time pairing stays unpinned and unaccepted until explicit host approval via `confirmPendingPairing()`.
        let pending = PendingPairing(
            clientIdentity: auth.clientIdentity,
            clientDeviceName: auth.deviceName,
            sas: sas,
            transcriptHash: th2,
            createdAt: now()
        )
        phaseMutex.withLock {
            $0 = .awaitingHostApproval(PendingApprovalContext(pending: pending, channel: channel))
        }

        let okRecord = try makeHostFinishedRecord(
            channel: channel,
            accepted: true,
            rejectReason: nil,
            requiresHostApproval: true,
            confirmKey: confirmKey,
            th2: th2
        )
        let hsResult = HostHandshakeResult(
            channel: channel,
            clientIdentity: auth.clientIdentity,
            clientDeviceName: auth.deviceName,
            clientViewport: auth.viewport,
            sas: sas,
            transcriptHash: th2,
            wasPreviouslyPinned: false,
            requiresHostApproval: true,
            pendingPairing: pending
        )
        return HostAuthStepOutput(hostFinishedRecord: okRecord, result: .success(hsResult))
    }

    /// Explicitly approves a pending first-time pairing on the Mac, pinning the peer in `trustStore`
    /// and marking the session accepted, provided the 60-second approval window has not expired.
    @discardableResult
    public func confirmPendingPairing() throws -> PinnedPeer {
        try phaseMutex.withLock { phase in
            guard case .awaitingHostApproval(let ctx) = phase else {
                throw PortholeCryptoError.handshakeStateViolation("No pending pairing awaiting confirmation")
            }
            let currentTime = now()
            if currentTime.timeIntervalSince(ctx.pending.createdAt) >= approvalTimeout {
                phase = .failed
                ctx.channel.close()
                throw PortholeCryptoError.pairingApprovalTimedOut
            }
            let newPeer = PinnedPeer(
                name: ctx.pending.clientDeviceName,
                publicKey: ctx.pending.clientIdentity,
                pairedAt: currentTime,
                lastConnectedAt: currentTime
            )
            try trustStore.pin(newPeer)
            phase = .completed
            return newPeer
        }
    }

    /// Rejects a pending first-time pairing without pinning the peer, optionally closing the underlying `SecureChannel`.
    public func rejectPendingPairing(closeChannel: Bool = true) {
        let channelToClose: SecureChannel? = phaseMutex.withLock { phase in
            guard case .awaitingHostApproval(let ctx) = phase else {
                return nil
            }
            phase = .failed
            return closeChannel ? ctx.channel : nil
        }
        channelToClose?.close()
    }

    /// Convenience wrapper when caller does not need to transmit a rejection record on failure.
    public func acceptClientAuth(_ encryptedClientAuth: Data) throws -> (Data, HostHandshakeResult) {
        let step = try receiveClientAuthAndMakeHostFinished(encryptedClientAuth)
        switch step.result {
        case .success(let hsResult):
            return (step.hostFinishedRecord, hsResult)
        case .failure(let error):
            throw error
        }
    }

    private func makeHostFinishedRecord(
        channel: SecureChannel,
        accepted: Bool,
        rejectReason: HandshakeRejectReason?,
        requiresHostApproval: Bool,
        confirmKey: SymmetricKey,
        th2: Data
    ) throws -> Data {
        let confirm = HandshakeWire.computeConfirm(confirmKey: confirmKey, th2: th2)
        let payload = HostFinishedPayload(
            accepted: accepted,
            rejectReason: rejectReason,
            requiresHostApproval: requiresHostApproval,
            sessionParams: sessionParams,
            confirm: confirm
        )
        let encoded = try JSONEncoder().encode(payload)
        let records = try channel.seal(type: .handshake, plaintext: encoded)
        guard let first = records.first, records.count == 1 else {
            throw PortholeCryptoError.handshakeStateViolation("Unexpected rekey on HostFinished")
        }
        return first
    }
}
