import CryptoKit
import Foundation
import Security
import Synchronization

public struct PairingCodeSnapshot: Equatable, Sendable {
    public let digits: String
    public let createdAt: Date
    public let expiresAt: Date
    public let failedAttempts: Int
    public let maxAttempts: Int
    public let isConsumed: Bool

    public func isExpired(at date: Date) -> Bool {
        date >= expiresAt
    }

    public var isLockedOut: Bool {
        failedAttempts >= maxAttempts
    }

    public func isUsable(at date: Date) -> Bool {
        !isConsumed && !isLockedOut && !isExpired(at: date)
    }

    public func remainingSeconds(at date: Date) -> TimeInterval {
        max(0, expiresAt.timeIntervalSince(date))
    }
}

/// Manages a single active 6-digit pairing code (10-min expiry, 5 max attempts, single-use) per SPEC §6.2.
public final class PairingCodeManager: Sendable {
    public static let defaultTTL: TimeInterval = 600 // 10 minutes
    public static let defaultMaxAttempts: Int = 5

    private struct ActiveCode {
        var digits: String
        var createdAt: Date
        var expiresAt: Date
        var failedAttempts: Int
        var maxAttempts: Int
        var isConsumed: Bool
    }

    private let state: Mutex<ActiveCode?>
    private let ttl: TimeInterval
    private let maxAttempts: Int
    private let now: @Sendable () -> Date

    public init(
        ttl: TimeInterval = PairingCodeManager.defaultTTL,
        maxAttempts: Int = PairingCodeManager.defaultMaxAttempts,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.state = Mutex(nil)
        self.ttl = ttl
        self.maxAttempts = maxAttempts
        self.now = now
    }

    @discardableResult
    public func issueNewCode(overrideDigits: String? = nil) -> PairingCodeSnapshot {
        let digits: String
        if let overrideDigits, Self.isValidSixDigits(overrideDigits) {
            digits = overrideDigits
        } else {
            digits = Self.generateSixDigitCode()
        }
        let issuedAt = now()
        let active = ActiveCode(
            digits: digits,
            createdAt: issuedAt,
            expiresAt: issuedAt.addingTimeInterval(ttl),
            failedAttempts: 0,
            maxAttempts: maxAttempts,
            isConsumed: false
        )
        state.withLock { $0 = active }
        return Self.snapshot(from: active)
    }

    public func currentSnapshot() -> PairingCodeSnapshot? {
        state.withLock { active in
            active.map(Self.snapshot(from:))
        }
    }

    public func clear() {
        state.withLock { $0 = nil }
    }

    /// Computes HMAC-SHA256(HKDF(code), th2) per SPEC §6.3 step 4.
    public static func computeProof(code: String, transcriptHash th2: Data) throws -> Data {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSixDigits(normalized) else {
            throw PortholeCryptoError.pairingCodeInvalid
        }
        let key = deriveCodeKey(code: normalized)
        let mac = HMAC<SHA256>.authenticationCode(for: th2, using: key)
        return Data(mac)
    }

    /// Validates a client's pairing proof against the live code, enforcing single-use, 10-min expiry, and 5-try lockout.
    public func verifyAndConsume(proof: Data, transcriptHash th2: Data) throws {
        let checkTime = now()
        try state.withLock { current in
            guard var active = current else {
                throw PortholeCryptoError.pairingCodeInvalid
            }
            if active.isConsumed {
                throw PortholeCryptoError.pairingCodeInvalid
            }
            if active.failedAttempts >= active.maxAttempts {
                throw PortholeCryptoError.pairingCodeLockedOut
            }
            if checkTime >= active.expiresAt {
                throw PortholeCryptoError.pairingCodeExpired
            }

            let key = Self.deriveCodeKey(code: active.digits)
            let valid = HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: th2, using: key)
            if !valid {
                active.failedAttempts += 1
                current = active
                throw PortholeCryptoError.pairingCodeInvalid
            }

            active.isConsumed = true
            current = active
        }
    }

    public static func isValidSixDigits(_ value: String) -> Bool {
        value.count == 6 && value.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func deriveCodeKey(code: String) -> SymmetricKey {
        HKDF<SHA384>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
            salt: Data("porthole-pairing-v1".utf8),
            info: Data("pairing-code".utf8),
            outputByteCount: 32
        )
    }

    private static func generateSixDigitCode() -> String {
        // Rejection sampling in 0..<1_000_000 to avoid modulo bias.
        let limit: UInt32 = 4_294_000_000 // largest multiple of 1_000_000 <= UInt32.max
        while true {
            var raw: UInt32 = 0
            let status = withUnsafeMutableBytes(of: &raw) { buf in
                SecRandomCopyBytes(kSecRandomDefault, buf.count, buf.baseAddress!)
            }
            let candidate = status == errSecSuccess ? raw : UInt32.random(in: 0...UInt32.max)
            if candidate < limit {
                return String(format: "%06u", candidate % 1_000_000)
            }
        }
    }

    private static func snapshot(from active: ActiveCode) -> PairingCodeSnapshot {
        PairingCodeSnapshot(
            digits: active.digits,
            createdAt: active.createdAt,
            expiresAt: active.expiresAt,
            failedAttempts: active.failedAttempts,
            maxAttempts: active.maxAttempts,
            isConsumed: active.isConsumed
        )
    }
}

/// Parses and formats `porthole://pair?h=<host>&p=<port>&f=<fingerprint>#c=<one-time code>` per SPEC §2.4.
public struct PairingURI: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let fingerprint: String
    public let code: String

    public init(host: String, port: UInt16 = 47800, fingerprint: String, code: String) throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let normFP = Base32.normalize(fingerprint)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw PortholeCryptoError.invalidWireFormat("Empty host in pairing URI")
        }
        guard !normFP.isEmpty else {
            throw PortholeCryptoError.invalidWireFormat("Empty fingerprint in pairing URI")
        }
        guard PairingCodeManager.isValidSixDigits(trimmedCode) else {
            throw PortholeCryptoError.pairingCodeInvalid
        }
        self.host = trimmedHost
        self.port = port
        self.fingerprint = normFP
        self.code = trimmedCode
    }

    public var urlString: String {
        var components = URLComponents()
        components.scheme = "porthole"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "h", value: host),
            URLQueryItem(name: "p", value: String(port)),
            URLQueryItem(name: "f", value: fingerprint)
        ]
        components.fragment = "c=\(code)"
        return components.string ?? "porthole://pair?h=\(host)&p=\(port)&f=\(fingerprint)#c=\(code)"
    }

    public static func parse(_ rawString: String) throws -> PairingURI {
        guard
            let components = URLComponents(string: rawString.trimmingCharacters(in: .whitespacesAndNewlines)),
            components.scheme?.lowercased() == "porthole",
            components.host?.lowercased() == "pair"
        else {
            throw PortholeCryptoError.invalidWireFormat("Not a porthole://pair URI")
        }

        let items = components.queryItems ?? []
        let host = items.first(where: { $0.name == "h" })?.value ?? ""
        let portString = items.first(where: { $0.name == "p" })?.value ?? "47800"
        let fingerprint = items.first(where: { $0.name == "f" })?.value ?? ""

        guard let port = UInt16(portString), port > 0 else {
            throw PortholeCryptoError.invalidWireFormat("Invalid port in pairing URI")
        }

        var code = ""
        if let fragment = components.fragment {
            for pair in fragment.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2, parts[0] == "c" {
                    code = String(parts[1])
                }
            }
        }
        if code.isEmpty, let queryCode = items.first(where: { $0.name == "c" })?.value {
            code = queryCode
        }

        return try PairingURI(host: host, port: port, fingerprint: fingerprint, code: code)
    }
}
