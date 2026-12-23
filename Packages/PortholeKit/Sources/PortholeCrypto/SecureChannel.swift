import CryptoKit
import Foundation
import Synchronization

public enum RecordType: UInt8, Codable, Equatable, Sendable {
    case handshake = 0x01
    case control = 0x02
    case video = 0x03
    case rekey = 0x04
    case heartbeatPing = 0x05
    case heartbeatPong = 0x06
}

public struct RekeyPolicy: Equatable, Sendable {
    public static let standard = RekeyPolicy(maxRecords: 1 << 20, maxInterval: 300)

    public var maxRecords: UInt64
    public var maxInterval: TimeInterval

    public init(maxRecords: UInt64 = 1 << 20, maxInterval: TimeInterval = 300) {
        self.maxRecords = max(1, maxRecords)
        self.maxInterval = max(0.001, maxInterval)
    }
}

public enum OpenedRecord: Equatable, Sendable {
    case message(type: RecordType, plaintext: Data)
    case rekey
}

/// Record layer implementing SPEC §6.4:
/// - AES-256-GCM per direction
/// - 12-byte nonce = 4 zero bytes || 64-bit BE counter
/// - AAD = recordType (1B) || 64-bit BE counter (8B)
/// - Strict sequential counter enforcement (replays, reorders, drops are fatal)
/// - Automatic rekey every 2^20 records or 5 minutes via a Rekey record, zeroing old key bytes.
public final class SecureChannel: Sendable {
    private static let rekeyInfo = Data("porthole-v1 rekey".utf8)
    private static let headerLength = 9 // 1B type + 8B counter
    private static let gcmTagLength = 16

    private struct DirectionState {
        var keyBytes: Data
        var nextCounter: UInt64
        var recordsInEpoch: UInt64
        var lastRekeyAt: Date
        var rekeyCount: UInt64
        var isPoisoned: Bool
    }

    private let sendState: Mutex<DirectionState>
    private let recvState: Mutex<DirectionState>
    public let rekeyPolicy: RekeyPolicy
    private let now: @Sendable () -> Date

    public init(
        sendKey: SymmetricKey,
        receiveKey: SymmetricKey,
        rekeyPolicy: RekeyPolicy = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let initialTime = now()
        let sendBytes = Self.extractKeyBytes(sendKey)
        let recvBytes = Self.extractKeyBytes(receiveKey)
        self.sendState = Mutex(DirectionState(
            keyBytes: sendBytes,
            nextCounter: 0,
            recordsInEpoch: 0,
            lastRekeyAt: initialTime,
            rekeyCount: 0,
            isPoisoned: false
        ))
        self.recvState = Mutex(DirectionState(
            keyBytes: recvBytes,
            nextCounter: 0,
            recordsInEpoch: 0,
            lastRekeyAt: initialTime,
            rekeyCount: 0,
            isPoisoned: false
        ))
        self.rekeyPolicy = rekeyPolicy
        self.now = now
    }

    deinit {
        close()
    }

    public var sendRekeyCount: UInt64 {
        sendState.withLock { $0.rekeyCount }
    }

    public var receiveRekeyCount: UInt64 {
        recvState.withLock { $0.rekeyCount }
    }

    public var totalRekeyCount: UInt64 {
        sendRekeyCount + receiveRekeyCount
    }

    public var nextSendCounter: UInt64 {
        sendState.withLock { $0.nextCounter }
    }

    public var nextReceiveCounter: UInt64 {
        recvState.withLock { $0.nextCounter }
    }

    /// Zeroes active key buffers and closes the channel permanently.
    public func close() {
        sendState.withLock { state in
            ZeroizableBuffer.scrub(&state.keyBytes)
            state.isPoisoned = true
        }
        recvState.withLock { state in
            ZeroizableBuffer.scrub(&state.keyBytes)
            state.isPoisoned = true
        }
    }

    /// Seals one application/control/video/handshake record.
    /// Returns `[record]` normally, or `[rekeyRecord, record]` when the rekey threshold (2^20 records or 5 min) triggers.
    public func seal(type: RecordType, plaintext: Data) throws -> [Data] {
        let timestamp = now()
        return try sendState.withLock { state in
            guard !state.isPoisoned else {
                throw PortholeCryptoError.channelClosed
            }
            var records: [Data] = []
            if type != .rekey && shouldRekey(state: state, at: timestamp) {
                let rekeyRecord = try Self.sealSingleRecord(type: .rekey, plaintext: Data(), state: &state)
                Self.rotateKey(state: &state, at: timestamp)
                records.append(rekeyRecord)
            }
            let mainRecord = try Self.sealSingleRecord(type: type, plaintext: plaintext, state: &state)
            records.append(mainRecord)
            return records
        }
    }

    /// Explicitly triggers an immediate outbound Rekey record and rotates the send key.
    public func forceRekey() throws -> Data {
        let timestamp = now()
        return try sendState.withLock { state in
            guard !state.isPoisoned else {
                throw PortholeCryptoError.channelClosed
            }
            let record = try Self.sealSingleRecord(type: .rekey, plaintext: Data(), state: &state)
            Self.rotateKey(state: &state, at: timestamp)
            return record
        }
    }

    /// Decrypts and authenticates a single wire record, enforcing strict sequential counters and inbound rekey bounds.
    /// Any counter mismatch, missing rekey, or AEAD failure permanently closes BOTH directions per SPEC §6.4.
    public func open(_ wireRecord: Data) throws -> OpenedRecord {
        let timestamp = now()
        do {
            return try recvState.withLock { state in
                guard !state.isPoisoned else {
                    throw PortholeCryptoError.channelClosed
                }
                guard wireRecord.count >= Self.headerLength + Self.gcmTagLength else {
                    Self.poison(&state)
                    throw PortholeCryptoError.invalidWireFormat("Record shorter than header + GCM tag")
                }

                var reader = WireReader(wireRecord)
                let rawType = try reader.readUInt8(label: "recordType")
                let wireCounter = try reader.readUInt64BE(label: "recordCounter")

                guard wireCounter == state.nextCounter else {
                    let expected = state.nextCounter
                    Self.poison(&state)
                    throw PortholeCryptoError.replay(expected: expected, actual: wireCounter)
                }

                guard let recordType = RecordType(rawValue: rawType) else {
                    Self.poison(&state)
                    throw PortholeCryptoError.decryptFailed
                }

                // Enforce inbound rekey record limit: peer must emit `.rekey` once `maxRecords` is reached.
                if recordType != .rekey && state.recordsInEpoch >= rekeyPolicy.maxRecords {
                    Self.poison(&state)
                    throw PortholeCryptoError.invalidWireFormat("Peer exceeded maxRecords without rekey")
                }

                let headerEnd = wireRecord.startIndex + Self.headerLength
                let aad = Data(wireRecord[wireRecord.startIndex..<headerEnd])
                let bodyAndTag = wireRecord[headerEnd..<wireRecord.endIndex]
                let ciphertextEnd = bodyAndTag.index(bodyAndTag.endIndex, offsetBy: -Self.gcmTagLength)
                let ciphertext = bodyAndTag[bodyAndTag.startIndex..<ciphertextEnd]
                let tag = bodyAndTag[ciphertextEnd..<bodyAndTag.endIndex]

                let nonce = try Self.makeNonce(counter: wireCounter)
                let key = SymmetricKey(data: state.keyBytes)

                let plaintext: Data
                do {
                    let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
                    plaintext = try AES.GCM.open(sealedBox, using: key, authenticating: aad)
                } catch {
                    Self.poison(&state)
                    throw PortholeCryptoError.decryptFailed
                }

                state.nextCounter &+= 1
                state.recordsInEpoch &+= 1

                if recordType == .rekey {
                    guard plaintext.isEmpty else {
                        Self.poison(&state)
                        throw PortholeCryptoError.invalidWireFormat("Non-empty Rekey payload")
                    }
                    Self.rotateKey(state: &state, at: timestamp)
                    return .rekey
                }

                return .message(type: recordType, plaintext: plaintext)
            }
        } catch {
            // Fatal record error poisons both send and receive directions immediately.
            close()
            throw error
        }
    }

    private func shouldRekey(state: DirectionState, at timestamp: Date) -> Bool {
        if state.recordsInEpoch >= rekeyPolicy.maxRecords {
            return true
        }
        if timestamp.timeIntervalSince(state.lastRekeyAt) >= rekeyPolicy.maxInterval {
            return true
        }
        return false
    }

    private static func sealSingleRecord(
        type: RecordType,
        plaintext: Data,
        state: inout DirectionState
    ) throws -> Data {
        let counter = state.nextCounter
        var aad = Data(capacity: headerLength)
        aad.appendUInt8(type.rawValue)
        aad.appendUInt64BE(counter)

        let nonce = try makeNonce(counter: counter)
        let key = SymmetricKey(data: state.keyBytes)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)

        var wire = Data(capacity: headerLength + sealed.ciphertext.count + sealed.tag.count)
        wire.append(aad)
        wire.append(sealed.ciphertext)
        wire.append(sealed.tag)

        state.nextCounter &+= 1
        state.recordsInEpoch &+= 1
        return wire
    }

    private static func rotateKey(state: inout DirectionState, at timestamp: Date) {
        let currentKey = SymmetricKey(data: state.keyBytes)
        let derivedKey = HKDF<SHA384>.deriveKey(
            inputKeyMaterial: currentKey,
            salt: Data(),
            info: rekeyInfo,
            outputByteCount: 32
        )
        let nextKeyBytes = extractKeyBytes(derivedKey)
        ZeroizableBuffer.scrub(&state.keyBytes)
        state.keyBytes = nextKeyBytes
        state.recordsInEpoch = 0
        state.lastRekeyAt = timestamp
        state.rekeyCount &+= 1
    }

    private static func poison(_ state: inout DirectionState) {
        ZeroizableBuffer.scrub(&state.keyBytes)
        state.isPoisoned = true
    }

    private static func makeNonce(counter: UInt64) throws -> AES.GCM.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        bytes.appendUInt64BE(counter)
        return try AES.GCM.Nonce(data: bytes)
    }

    private static func extractKeyBytes(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }
}
