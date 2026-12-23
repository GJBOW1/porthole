import Foundation
import Security
import Synchronization

public protocol IdentityStore: Sendable {
    func loadOrCreateIdentity() throws -> HybridIdentity
    func resetIdentity() throws
}

public final class InMemoryIdentityStore: IdentityStore, Sendable {
    private let state: Mutex<HybridIdentity?>
    private let preferSecureEnclave: Bool

    public init(initial: HybridIdentity? = nil, preferSecureEnclave: Bool = false) {
        self.state = Mutex(initial)
        self.preferSecureEnclave = preferSecureEnclave
    }

    public func loadOrCreateIdentity() throws -> HybridIdentity {
        try state.withLock { current in
            if let existing = current {
                return existing
            }
            let created = try HybridIdentity.generate(preferSecureEnclave: preferSecureEnclave)
            current = created
            return created
        }
    }

    public func resetIdentity() throws {
        state.withLock { current in
            current = nil
        }
    }
}

public final class KeychainIdentityStore: IdentityStore, Sendable {
    public let service: String
    public let account: String
    public let preferSecureEnclave: Bool
    private let fallbackCache: Mutex<HybridIdentity?> = Mutex(nil)
    private let allowUnsignedProcessFallback: Bool

    public init(
        service: String = "com.greggbowen.porthole.identity",
        account: String = "local-hybrid-identity-v1",
        preferSecureEnclave: Bool = true,
        allowUnsignedProcessFallback: Bool = false
    ) {
        self.service = service
        self.account = account
        self.preferSecureEnclave = preferSecureEnclave
        self.allowUnsignedProcessFallback = allowUnsignedProcessFallback
    }

    public func loadOrCreateIdentity() throws -> HybridIdentity {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return try HybridIdentity(serializedRepresentation: data)
        }
        if status != errSecItemNotFound {
            if allowUnsignedProcessFallback, status == errSecMissingEntitlement {
                return try loadFromFallback()
            }
            throw PortholeCryptoError.keychainError(status)
        }

        let created = try HybridIdentity.generate(preferSecureEnclave: preferSecureEnclave)
        let encoded = try created.serializedRepresentation()

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecValueData as String: encoded
        ]

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus != errSecSuccess {
            if allowUnsignedProcessFallback, addStatus == errSecMissingEntitlement {
                fallbackCache.withLock { $0 = created }
                return created
            }
            throw PortholeCryptoError.keychainError(addStatus)
        }
        return created
    }

    public func resetIdentity() throws {
        fallbackCache.withLock { $0 = nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
            throw PortholeCryptoError.keychainError(status)
        }
    }

    private func loadFromFallback() throws -> HybridIdentity {
        try fallbackCache.withLock { cached in
            if let existing = cached { return existing }
            let created = try HybridIdentity.generate(preferSecureEnclave: false)
            cached = created
            return created
        }
    }
}

public struct PinnedPeer: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { publicKey.fingerprint }
    public var name: String
    public var publicKey: HybridPublicKey
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    public var lastHost: String?
    public var lastPort: UInt16?

    public init(
        name: String,
        publicKey: HybridPublicKey,
        pairedAt: Date = Date(),
        lastConnectedAt: Date? = nil,
        lastHost: String? = nil,
        lastPort: UInt16? = nil
    ) {
        self.name = name
        self.publicKey = publicKey
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.lastHost = lastHost
        self.lastPort = lastPort
    }
}

public protocol TrustStore: Sendable {
    func pinnedPeer(fingerprint: String) throws -> PinnedPeer?
    func allPeers() throws -> [PinnedPeer]
    func pin(_ peer: PinnedPeer) throws
    func updateLastConnected(fingerprint: String, at date: Date, host: String?, port: UInt16?) throws
    func revoke(fingerprint: String) throws
    func revokeAll() throws
}

public final class InMemoryTrustStore: TrustStore, Sendable {
    private let peers: Mutex<[String: PinnedPeer]>

    public init(initialPeers: [PinnedPeer] = []) {
        var map: [String: PinnedPeer] = [:]
        for peer in initialPeers {
            map[peer.publicKey.fingerprint] = peer
        }
        self.peers = Mutex(map)
    }

    public func pinnedPeer(fingerprint: String) throws -> PinnedPeer? {
        let key = Base32.normalize(fingerprint)
        return peers.withLock { $0[key] }
    }

    public func allPeers() throws -> [PinnedPeer] {
        peers.withLock { map in
            map.values.sorted { $0.pairedAt > $1.pairedAt }
        }
    }

    public func pin(_ peer: PinnedPeer) throws {
        let key = peer.publicKey.fingerprint
        try peers.withLock { map in
            if let existing = map[key], existing.publicKey != peer.publicKey {
                throw PortholeCryptoError.fingerprintMismatch(
                    expected: existing.publicKey.fingerprint,
                    actual: peer.publicKey.fingerprint
                )
            }
            map[key] = peer
        }
    }

    public func updateLastConnected(fingerprint: String, at date: Date, host: String?, port: UInt16?) throws {
        let key = Base32.normalize(fingerprint)
        peers.withLock { map in
            guard var peer = map[key] else { return }
            peer.lastConnectedAt = date
            if let host { peer.lastHost = host }
            if let port { peer.lastPort = port }
            map[key] = peer
        }
    }

    public func revoke(fingerprint: String) throws {
        let key = Base32.normalize(fingerprint)
        _ = peers.withLock { $0.removeValue(forKey: key) }
    }

    public func revokeAll() throws {
        peers.withLock { $0.removeAll() }
    }
}

public final class JSONFileTrustStore: TrustStore, Sendable {
    public let fileURL: URL
    private let mutex = Mutex<Void>(())

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func pinnedPeer(fingerprint: String) throws -> PinnedPeer? {
        let key = Base32.normalize(fingerprint)
        return try mutex.withLock { _ in
            try loadMap()[key]
        }
    }

    public func allPeers() throws -> [PinnedPeer] {
        try mutex.withLock { _ in
            try loadMap().values.sorted { $0.pairedAt > $1.pairedAt }
        }
    }

    public func pin(_ peer: PinnedPeer) throws {
        try mutex.withLock { _ in
            var map = try loadMap()
            let key = peer.publicKey.fingerprint
            if let existing = map[key], existing.publicKey != peer.publicKey {
                throw PortholeCryptoError.fingerprintMismatch(
                    expected: existing.publicKey.fingerprint,
                    actual: peer.publicKey.fingerprint
                )
            }
            map[key] = peer
            try saveMap(map)
        }
    }

    public func updateLastConnected(fingerprint: String, at date: Date, host: String?, port: UInt16?) throws {
        let key = Base32.normalize(fingerprint)
        try mutex.withLock { _ in
            var map = try loadMap()
            guard var peer = map[key] else { return }
            peer.lastConnectedAt = date
            if let host { peer.lastHost = host }
            if let port { peer.lastPort = port }
            map[key] = peer
            try saveMap(map)
        }
    }

    public func revoke(fingerprint: String) throws {
        let key = Base32.normalize(fingerprint)
        try mutex.withLock { _ in
            var map = try loadMap()
            map.removeValue(forKey: key)
            try saveMap(map)
        }
    }

    public func revokeAll() throws {
        try mutex.withLock { _ in
            try saveMap([:])
        }
    }

    private func loadMap() throws -> [String: PinnedPeer] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        let data = try Data(contentsOf: fileURL)
        let list = try JSONDecoder().decode([PinnedPeer].self, from: data)
        var map: [String: PinnedPeer] = [:]
        for peer in list {
            map[peer.publicKey.fingerprint] = peer
        }
        return map
    }

    private func saveMap(_ map: [String: PinnedPeer]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let list = map.values.sorted { $0.pairedAt > $1.pairedAt }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(list)
        #if os(iOS)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        #endif
    }
}

public final class KeychainTrustStore: TrustStore, Sendable {
    public let service: String
    public let account: String
    private let fallbackFileStore: JSONFileTrustStore?
    private let mutex = Mutex<Void>(())

    public init(
        service: String = "com.greggbowen.porthole.trust",
        account: String = "pinned-peers-v1",
        fallbackFileURL: URL? = nil
    ) {
        self.service = service
        self.account = account
        self.fallbackFileStore = fallbackFileURL.map { JSONFileTrustStore(fileURL: $0) }
    }

    public func pinnedPeer(fingerprint: String) throws -> PinnedPeer? {
        let key = Base32.normalize(fingerprint)
        let list = try allPeers()
        return list.first { $0.publicKey.fingerprint == key }
    }

    public func allPeers() throws -> [PinnedPeer] {
        try mutex.withLock { _ in
            try loadPeersUnlocked()
        }
    }

    public func pin(_ peer: PinnedPeer) throws {
        try mutex.withLock { _ in
            var peers = try loadPeersUnlocked()
            if let idx = peers.firstIndex(where: { $0.publicKey.fingerprint == peer.publicKey.fingerprint }) {
                if peers[idx].publicKey != peer.publicKey {
                    throw PortholeCryptoError.fingerprintMismatch(
                        expected: peers[idx].publicKey.fingerprint,
                        actual: peer.publicKey.fingerprint
                    )
                }
                peers[idx] = peer
            } else {
                peers.insert(peer, at: 0)
            }
            try savePeersUnlocked(peers)
        }
    }

    public func updateLastConnected(fingerprint: String, at date: Date, host: String?, port: UInt16?) throws {
        let key = Base32.normalize(fingerprint)
        try mutex.withLock { _ in
            var peers = try loadPeersUnlocked()
            guard let idx = peers.firstIndex(where: { $0.publicKey.fingerprint == key }) else { return }
            peers[idx].lastConnectedAt = date
            if let host { peers[idx].lastHost = host }
            if let port { peers[idx].lastPort = port }
            try savePeersUnlocked(peers)
        }
    }

    public func revoke(fingerprint: String) throws {
        let key = Base32.normalize(fingerprint)
        try mutex.withLock { _ in
            var peers = try loadPeersUnlocked()
            peers.removeAll { $0.publicKey.fingerprint == key }
            try savePeersUnlocked(peers)
        }
    }

    public func revokeAll() throws {
        try mutex.withLock { _ in
            try savePeersUnlocked([])
        }
    }

    private func loadPeersUnlocked() throws -> [PinnedPeer] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return try JSONDecoder().decode([PinnedPeer].self, from: data)
        }
        if status == errSecItemNotFound {
            return []
        }
        if status == errSecMissingEntitlement, let fallback = fallbackFileStore {
            return try fallback.allPeers()
        }
        throw PortholeCryptoError.keychainError(status)
    }

    private func savePeersUnlocked(_ peers: [PinnedPeer]) throws {
        let data = try JSONEncoder().encode(peers)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return
            }
            if addStatus == errSecMissingEntitlement, let fallback = fallbackFileStore {
                try fallback.revokeAll()
                for peer in peers { try fallback.pin(peer) }
                return
            }
            throw PortholeCryptoError.keychainError(addStatus)
        }
        if updateStatus == errSecMissingEntitlement, let fallback = fallbackFileStore {
            try fallback.revokeAll()
            for peer in peers { try fallback.pin(peer) }
            return
        }
        throw PortholeCryptoError.keychainError(updateStatus)
    }
}
