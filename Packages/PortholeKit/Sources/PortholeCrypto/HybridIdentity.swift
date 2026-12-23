import CryptoKit
import Foundation
import Security

public struct HybridSignature: Codable, Equatable, Sendable {
    public let mldsa65: Data
    public let ed25519: Data

    public init(mldsa65: Data, ed25519: Data) {
        self.mldsa65 = mldsa65
        self.ed25519 = ed25519
    }

    public func wireEncoded() throws -> Data {
        guard mldsa65.count <= Int(UInt16.max), ed25519.count <= Int(UInt16.max) else {
            throw PortholeCryptoError.invalidWireFormat("Signature component exceeds UInt16 length")
        }
        var out = Data(capacity: 4 + mldsa65.count + ed25519.count)
        out.appendUInt16BE(UInt16(mldsa65.count))
        out.append(mldsa65)
        out.appendUInt16BE(UInt16(ed25519.count))
        out.append(ed25519)
        return out
    }

    public static func decodeWire(from reader: inout WireReader) throws -> HybridSignature {
        let mldsa = try reader.readLengthPrefixed16(label: "mldsa65Sig")
        let ed = try reader.readLengthPrefixed16(label: "ed25519Sig")
        return HybridSignature(mldsa65: mldsa, ed25519: ed)
    }
}

public struct HybridPublicKey: Codable, Equatable, Hashable, Sendable {
    public static let domainPrefix = Data("porthole-id-v1".utf8)

    public let mldsa65Raw: Data
    public let ed25519Raw: Data

    public init(mldsa65Raw: Data, ed25519Raw: Data) throws {
        _ = try MLDSA65.PublicKey(rawRepresentation: mldsa65Raw)
        _ = try Curve25519.Signing.PublicKey(rawRepresentation: ed25519Raw)
        self.mldsa65Raw = mldsa65Raw
        self.ed25519Raw = ed25519Raw
    }

    /// First 16 bytes of SHA-256("porthole-id-v1" || mldsaPub || ed25519Pub) per SPEC §6.2.
    public var fingerprintData: Data {
        var hasher = SHA256()
        hasher.update(data: Self.domainPrefix)
        hasher.update(data: mldsa65Raw)
        hasher.update(data: ed25519Raw)
        let digest = Data(hasher.finalize())
        return Data(digest.prefix(16))
    }

    /// Compact unpadded uppercase Base32 fingerprint (26 chars for 128 bits).
    public var fingerprint: String {
        Base32.encode(fingerprintData)
    }

    /// Base32 fingerprint formatted in groups of 4 characters per SPEC §6.2.
    public var displayFingerprint: String {
        Base32.grouped(fingerprint, groupSize: 4, separator: " ")
    }

    public func matchesFingerprint(_ candidate: String) -> Bool {
        Base32.normalize(candidate) == fingerprint
    }

    /// Valid ONLY if both ML-DSA-65 and Ed25519 signatures verify over `message`.
    public func verify(signature: HybridSignature, for message: Data) -> Bool {
        guard
            let mldsaKey = try? MLDSA65.PublicKey(rawRepresentation: mldsa65Raw),
            let edKey = try? Curve25519.Signing.PublicKey(rawRepresentation: ed25519Raw)
        else {
            return false
        }
        let pqValid = mldsaKey.isValidSignature(signature.mldsa65, for: message)
        let classicalValid = edKey.isValidSignature(signature.ed25519, for: message)
        return pqValid && classicalValid
    }

    public func wireEncoded() throws -> Data {
        guard mldsa65Raw.count <= Int(UInt16.max), ed25519Raw.count <= Int(UInt16.max) else {
            throw PortholeCryptoError.invalidWireFormat("Public key exceeds UInt16 length")
        }
        var out = Data(capacity: 4 + mldsa65Raw.count + ed25519Raw.count)
        out.appendUInt16BE(UInt16(mldsa65Raw.count))
        out.append(mldsa65Raw)
        out.appendUInt16BE(UInt16(ed25519Raw.count))
        out.append(ed25519Raw)
        return out
    }

    public static func decodeWire(from reader: inout WireReader) throws -> HybridPublicKey {
        let mldsaRaw = try reader.readLengthPrefixed16(label: "mldsa65Pub")
        let edRaw = try reader.readLengthPrefixed16(label: "ed25519Pub")
        do {
            return try HybridPublicKey(mldsa65Raw: mldsaRaw, ed25519Raw: edRaw)
        } catch {
            throw PortholeCryptoError.invalidWireFormat("Invalid hybrid public key bytes")
        }
    }
}

public struct HybridIdentity: Sendable {
    private enum MLDSABacking: Sendable {
        case software(MLDSA65.PrivateKey)
        case secureEnclave(SecureEnclave.MLDSA65.PrivateKey)
    }

    private struct StoredEnvelope: Codable {
        var isSecureEnclave: Bool
        var mldsaData: Data
        var ed25519Raw: Data
    }

    private let mldsaBacking: MLDSABacking
    private let ed25519Key: Curve25519.Signing.PrivateKey
    public let publicKey: HybridPublicKey

    public var isSecureEnclaveBacked: Bool {
        switch mldsaBacking {
        case .software: return false
        case .secureEnclave: return true
        }
    }

    public init(preferSecureEnclave: Bool = false) throws {
        let ed = Curve25519.Signing.PrivateKey()
        if preferSecureEnclave, SecureEnclave.isAvailable {
            if let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                [],
                nil
            ), let seKey = try? SecureEnclave.MLDSA65.PrivateKey(accessControl: access) {
                self.mldsaBacking = .secureEnclave(seKey)
                self.ed25519Key = ed
                self.publicKey = try HybridPublicKey(
                    mldsa65Raw: seKey.publicKey.rawRepresentation,
                    ed25519Raw: ed.publicKey.rawRepresentation
                )
                return
            }
        }
        let mldsa = try MLDSA65.PrivateKey()
        self.mldsaBacking = .software(mldsa)
        self.ed25519Key = ed
        self.publicKey = try HybridPublicKey(
            mldsa65Raw: mldsa.publicKey.rawRepresentation,
            ed25519Raw: ed.publicKey.rawRepresentation
        )
    }

    public static func generate(preferSecureEnclave: Bool = false) throws -> HybridIdentity {
        try HybridIdentity(preferSecureEnclave: preferSecureEnclave)
    }

    public init(serializedRepresentation data: Data) throws {
        let envelope: StoredEnvelope
        do {
            envelope = try JSONDecoder().decode(StoredEnvelope.self, from: data)
        } catch {
            throw PortholeCryptoError.invalidWireFormat("Corrupt stored identity")
        }
        let ed = try Curve25519.Signing.PrivateKey(rawRepresentation: envelope.ed25519Raw)
        if envelope.isSecureEnclave {
            let seKey = try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: envelope.mldsaData)
            self.mldsaBacking = .secureEnclave(seKey)
            self.ed25519Key = ed
            self.publicKey = try HybridPublicKey(
                mldsa65Raw: seKey.publicKey.rawRepresentation,
                ed25519Raw: ed.publicKey.rawRepresentation
            )
        } else {
            let swKey = try MLDSA65.PrivateKey(seedRepresentation: envelope.mldsaData, publicKey: nil)
            self.mldsaBacking = .software(swKey)
            self.ed25519Key = ed
            self.publicKey = try HybridPublicKey(
                mldsa65Raw: swKey.publicKey.rawRepresentation,
                ed25519Raw: ed.publicKey.rawRepresentation
            )
        }
    }

    public func serializedRepresentation() throws -> Data {
        let envelope: StoredEnvelope
        switch mldsaBacking {
        case .software(let swKey):
            envelope = StoredEnvelope(
                isSecureEnclave: false,
                mldsaData: swKey.seedRepresentation,
                ed25519Raw: ed25519Key.rawRepresentation
            )
        case .secureEnclave(let seKey):
            envelope = StoredEnvelope(
                isSecureEnclave: true,
                mldsaData: seKey.dataRepresentation,
                ed25519Raw: ed25519Key.rawRepresentation
            )
        }
        return try JSONEncoder().encode(envelope)
    }

    public func sign(_ message: Data) throws -> HybridSignature {
        let mldsaSig: Data
        switch mldsaBacking {
        case .software(let swKey):
            mldsaSig = try swKey.signature(for: message)
        case .secureEnclave(let seKey):
            mldsaSig = try seKey.signature(for: message)
        }
        let edSig = try ed25519Key.signature(for: message)
        return HybridSignature(mldsa65: mldsaSig, ed25519: edSig)
    }
}
