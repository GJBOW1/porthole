import Foundation
import Security

public enum PortholeCryptoError: Error, Equatable, LocalizedError, Sendable {
    case fingerprintMismatch(expected: String, actual: String)
    case badSignature
    case unknownPeer
    case pairingCodeInvalid
    case pairingCodeExpired
    case pairingCodeLockedOut
    case replay(expected: UInt64, actual: UInt64)
    case decryptFailed
    case versionMismatch(UInt8)
    case invalidWireFormat(String)
    case handshakeStateViolation(String)
    case confirmationMismatch
    case peerRejected(String)
    case kemDecapsulationFailed
    case channelClosed
    case sasUnconfirmed
    case pairingApprovalTimedOut
    case keychainError(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .fingerprintMismatch:
            return "This isn't the Mac you paired with"
        case .badSignature:
            return "Security signature verification failed"
        case .unknownPeer:
            return "This device isn't paired yet"
        case .pairingCodeInvalid:
            return "Incorrect pairing code"
        case .pairingCodeExpired:
            return "Code expired"
        case .pairingCodeLockedOut:
            return "Too many tries — generate a new code on your Mac"
        case .replay:
            return "Out-of-order or replayed packet detected"
        case .decryptFailed:
            return "Encrypted packet failed verification"
        case .versionMismatch(let version):
            return "Unsupported protocol version (\(version))"
        case .invalidWireFormat(let detail):
            return "Malformed protocol message (\(detail))"
        case .handshakeStateViolation(let detail):
            return "Invalid handshake state (\(detail))"
        case .confirmationMismatch:
            return "Key confirmation failed"
        case .peerRejected(let reason):
            return reason
        case .kemDecapsulationFailed:
            return "Post-quantum key exchange failed"
        case .channelClosed:
            return "Secure channel closed due to a prior error"
        case .sasUnconfirmed:
            return "Device approval was declined or not yet confirmed on the Mac"
        case .pairingApprovalTimedOut:
            return "Approval timed out on your Mac"
        case .keychainError(let status):
            return "Keychain error (\(status))"
        }
    }
}
