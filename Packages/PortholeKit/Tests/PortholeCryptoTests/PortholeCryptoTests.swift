import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import PortholeCrypto

@Suite("PortholeCrypto Post-Quantum Security Suite")
struct PortholeCryptoTests {

    @Test("Hybrid signature requires BOTH ML-DSA-65 and Ed25519 to verify")
    func hybridSignatureBothRequired() throws {
        let alice = try HybridIdentity.generate()
        let bob = try HybridIdentity.generate()
        let msg = Data("porthole-hybrid-signature-test".utf8)

        let validSig = try alice.sign(msg)
        #expect(alice.publicKey.verify(signature: validSig, for: msg))
        #expect(!alice.publicKey.verify(signature: validSig, for: Data("tampered".utf8)))

        // Corrupt ML-DSA-65 half while keeping Ed25519 valid
        var badMLDSA = validSig.mldsa65
        badMLDSA[0] ^= 0xFF
        let brokenPQ = HybridSignature(mldsa65: badMLDSA, ed25519: validSig.ed25519)
        #expect(!alice.publicKey.verify(signature: brokenPQ, for: msg))

        // Corrupt Ed25519 half while keeping ML-DSA-65 valid
        var badEd = validSig.ed25519
        badEd[0] ^= 0xFF
        let brokenClassical = HybridSignature(mldsa65: validSig.mldsa65, ed25519: badEd)
        #expect(!alice.publicKey.verify(signature: brokenClassical, for: msg))

        // Mix Alice's ML-DSA-65 signature with Bob's Ed25519 signature over same message
        let bobSig = try bob.sign(msg)
        let mixed1 = HybridSignature(mldsa65: validSig.mldsa65, ed25519: bobSig.ed25519)
        let mixed2 = HybridSignature(mldsa65: bobSig.mldsa65, ed25519: validSig.ed25519)
        #expect(!alice.publicKey.verify(signature: mixed1, for: msg))
        #expect(!alice.publicKey.verify(signature: mixed2, for: msg))
    }

    @Test("Fingerprint matches SPEC §6.2 SHA-256 domain-separated formula and Base32 grouping")
    func fingerprintDerivationAndURI() throws {
        let id = try HybridIdentity.generate()
        var expectedHasher = SHA256()
        expectedHasher.update(data: Data("porthole-id-v1".utf8))
        expectedHasher.update(data: id.publicKey.mldsa65Raw)
        expectedHasher.update(data: id.publicKey.ed25519Raw)
        let expectedBytes = Data(Data(expectedHasher.finalize()).prefix(16))

        #expect(id.publicKey.fingerprintData == expectedBytes)
        #expect(id.publicKey.fingerprint.count == 26)
        #expect(id.publicKey.matchesFingerprint(id.publicKey.displayFingerprint))
        #expect(id.publicKey.displayFingerprint.split(separator: " ").first?.count == 4)

        // Serialization round-trip
        let blob = try id.serializedRepresentation()
        let restored = try HybridIdentity(serializedRepresentation: blob)
        #expect(restored.publicKey == id.publicKey)

        // Pairing URI round-trip
        let uri = try PairingURI(
            host: "my-mac.example.ts.net",
            port: 47800,
            fingerprint: id.publicKey.displayFingerprint,
            code: "042819"
        )
        let parsed = try PairingURI.parse(uri.urlString)
        #expect(parsed.host == "my-mac.example.ts.net")
        #expect(parsed.port == 47800)
        #expect(parsed.fingerprint == id.publicKey.fingerprint)
        #expect(parsed.code == "042819")
    }

    @Test("Handshake first-pairing via code and subsequent pinned reconnect derive matching keys and SAS")
    func handshakeFirstPairAndPinnedReconnect() throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let hostTrust = InMemoryTrustStore()
        let clientTrust = InMemoryTrustStore()
        let codeMgr = PairingCodeManager()
        let snapshot = codeMgr.issueNewCode()

        // 1. First pairing via QR + one-time code
        let clientHS = ClientHandshake(
            identity: clientID,
            expectation: .qr(expectedFingerprint: hostID.publicKey.displayFingerprint, pairingCode: snapshot.digits),
            deviceName: "Gregg's iPhone"
        )
        let hostHS = HostHandshake(
            identity: hostID,
            trustStore: hostTrust,
            pairingCodeManager: codeMgr,
            sessionParams: HandshakeSessionParams(hostDisplayName: "Gregg's MacBook Pro")
        )

        let ch = try clientHS.makeClientHello()
        let hh = try hostHS.receiveClientHelloAndMakeHostHello(ch)
        let ca = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
        let (hf, hostRes) = try hostHS.acceptClientAuth(ca)
        let clientRes = try clientHS.receiveHostFinished(hf)

        #expect(clientRes.sas == hostRes.sas)
        #expect(clientRes.sas.count == 6)
        #expect(clientRes.transcriptHash == hostRes.transcriptHash)
        #expect(!hostRes.wasPreviouslyPinned)
        #expect(hostRes.requiresHostApproval)
        #expect(hostRes.requiresSASConfirmation)
        #expect(clientRes.requiresHostApproval)
        #expect(clientRes.requiresSASConfirmation)
        #expect(!hostHS.isSessionAccepted)
        #expect(try hostTrust.allPeers().isEmpty)

        // Explicit host confirmation is required before peer is pinned or session is accepted
        let pinnedClient = try hostHS.confirmPendingPairing()
        #expect(pinnedClient.name == "Gregg's iPhone")
        #expect(hostHS.isSessionAccepted)
        #expect(try hostTrust.pinnedPeer(fingerprint: clientID.publicKey.fingerprint)?.name == "Gregg's iPhone")

        // Pin host on client side and verify bidirectional encrypted channel
        try clientTrust.pin(PinnedPeer(name: clientRes.sessionParams.hostDisplayName, publicKey: clientRes.hostIdentity))

        let c2sRecords = try clientRes.channel.seal(type: .control, plaintext: Data("hello-host".utf8))
        #expect(try hostRes.channel.open(c2sRecords[0]) == .message(type: .control, plaintext: Data("hello-host".utf8)))

        let s2cRecords = try hostRes.channel.seal(type: .control, plaintext: Data("hello-iphone".utf8))
        #expect(try clientRes.channel.open(s2cRecords[0]) == .message(type: .control, plaintext: Data("hello-iphone".utf8)))

        // 2. Pinned reconnect WITHOUT pairing code
        let pinnedHost = try #require(try clientTrust.pinnedPeer(fingerprint: hostID.publicKey.fingerprint))
        let reconnectClient = ClientHandshake(
            identity: clientID,
            expectation: .pinned(pinnedHost.publicKey),
            deviceName: "Gregg's iPhone"
        )
        let reconnectHost = HostHandshake(
            identity: hostID,
            trustStore: hostTrust,
            pairingCodeManager: nil
        )

        let ch2 = try reconnectClient.makeClientHello()
        let hh2 = try reconnectHost.receiveClientHelloAndMakeHostHello(ch2)
        let ca2 = try reconnectClient.receiveHostHelloAndMakeClientAuth(hh2)
        let (hf2, hostRes2) = try reconnectHost.acceptClientAuth(ca2)
        let clientRes2 = try reconnectClient.receiveHostFinished(hf2)

        #expect(hostRes2.wasPreviouslyPinned)
        #expect(!hostRes2.requiresHostApproval)
        #expect(!clientRes2.requiresHostApproval)
        #expect(reconnectHost.isSessionAccepted)
        #expect(clientRes2.sas == hostRes2.sas)
        // Ephemeral X-Wing ensures fresh session keys on every reconnect
        #expect(clientRes2.transcriptHash != clientRes.transcriptHash)
    }

    @Test("Wrong QR fingerprint fails with fingerprintMismatch before client reveals identity")
    func wrongQRFingerprintRejected() throws {
        let realHost = try HybridIdentity.generate()
        let impostorHost = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let codeMgr = PairingCodeManager()
        let code = codeMgr.issueNewCode().digits

        let clientHS = ClientHandshake(
            identity: clientID,
            expectation: .qr(expectedFingerprint: realHost.publicKey.fingerprint, pairingCode: code),
            deviceName: "Gregg's iPhone"
        )
        let impostorHS = HostHandshake(
            identity: impostorHost,
            trustStore: InMemoryTrustStore(),
            pairingCodeManager: codeMgr
        )

        let ch = try clientHS.makeClientHello()
        let hh = try impostorHS.receiveClientHelloAndMakeHostHello(ch)

        #expect(throws: PortholeCryptoError.fingerprintMismatch(
            expected: realHost.publicKey.fingerprint,
            actual: impostorHost.publicKey.fingerprint
        )) {
            _ = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
        }
    }

    @Test("Tampered HostHello byte fails with badSignature")
    func tamperedHostHelloRejected() throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let codeMgr = PairingCodeManager()
        let code = codeMgr.issueNewCode().digits

        // Test tampering at multiple offsets across HostHello (hostRandom, X-Wing ct, and signature tail)
        for tamperOffset in [5, 100, 1200, -10] {
            let clientHS = ClientHandshake(
                identity: clientID,
                expectation: .qr(expectedFingerprint: hostID.publicKey.fingerprint, pairingCode: code),
                deviceName: "iPhone"
            )
            let hostHS = HostHandshake(
                identity: hostID,
                trustStore: InMemoryTrustStore(),
                pairingCodeManager: codeMgr
            )

            let ch = try clientHS.makeClientHello()
            var hh = try hostHS.receiveClientHelloAndMakeHostHello(ch)
            let idx = tamperOffset >= 0 ? tamperOffset : (hh.count + tamperOffset)
            hh[idx] ^= 0x01

            #expect(throws: PortholeCryptoError.badSignature) {
                _ = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
            }
        }
    }

    @Test("Unknown client without code, wrong/expired/reused pairing codes, and 6th-attempt lockout")
    func pairingPolicyEnforcement() throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let trustStore = InMemoryTrustStore()

        let clock = Mutex<Date>(Date(timeIntervalSince1970: 1_700_000_000))
        let codeMgr = PairingCodeManager(ttl: 600, maxAttempts: 5, now: { clock.withLock { $0 } })

        // Helper to execute handshake and inspect rejection on both host and client
        func attemptHandshake(expectation: ClientExpectation) throws -> Result<Bool, PortholeCryptoError> {
            let cHS = ClientHandshake(identity: clientID, expectation: expectation, deviceName: "TestPhone")
            let hHS = HostHandshake(identity: hostID, trustStore: trustStore, pairingCodeManager: codeMgr, now: { clock.withLock { $0 } })
            let ch = try cHS.makeClientHello()
            let hh = try hHS.receiveClientHelloAndMakeHostHello(ch)
            let ca = try cHS.receiveHostHelloAndMakeClientAuth(hh)
            let step = try hHS.receiveClientAuthAndMakeHostFinished(ca)
            switch step.result {
            case .success:
                _ = try cHS.receiveHostFinished(step.hostFinishedRecord)
                return .success(true)
            case .failure(let hostErr):
                do {
                    _ = try cHS.receiveHostFinished(step.hostFinishedRecord)
                    Issue.record("Expected client to also throw \(hostErr)")
                } catch let clientErr as PortholeCryptoError {
                    #expect(clientErr == hostErr)
                }
                return .failure(hostErr)
            }
        }

        // 1. Unknown client pretending to be pinned (no pairing proof) -> unknownPeer
        let noCodeResult = try attemptHandshake(expectation: .pinned(hostID.publicKey))
        #expect(noCodeResult == .failure(.unknownPeer))

        // 2. Wrong pairing code 5 times -> pairingCodeInvalid, then 6th attempt -> pairingCodeLockedOut
        let liveCode = codeMgr.issueNewCode(overrideDigits: "123456")
        #expect(liveCode.digits == "123456")

        for _ in 1...5 {
            let wrong = try attemptHandshake(expectation: .manual(pairingCode: "999999"))
            #expect(wrong == .failure(.pairingCodeInvalid))
        }
        // 6th attempt even with the RIGHT digits is locked out!
        let sixthAttempt = try attemptHandshake(expectation: .manual(pairingCode: "123456"))
        #expect(sixthAttempt == .failure(.pairingCodeLockedOut))

        // 3. Expired pairing code (> 10 minutes) -> pairingCodeExpired
        _ = codeMgr.issueNewCode(overrideDigits: "654321")
        clock.withLock { $0 = $0.addingTimeInterval(601) }
        let expiredAttempt = try attemptHandshake(expectation: .manual(pairingCode: "654321"))
        #expect(expiredAttempt == .failure(.pairingCodeExpired))

        // 4. Single-use enforcement: valid code works once, reuse fails
        _ = codeMgr.issueNewCode(overrideDigits: "777888")
        let validOnce = try attemptHandshake(expectation: .qr(expectedFingerprint: hostID.publicKey.fingerprint, pairingCode: "777888"))
        #expect(validOnce == .success(true))

        // Different unpinned device trying to reuse "777888" is rejected
        let secondPhone = try HybridIdentity.generate()
        let cHS2 = ClientHandshake(
            identity: secondPhone,
            expectation: .qr(expectedFingerprint: hostID.publicKey.fingerprint, pairingCode: "777888"),
            deviceName: "SecondPhone"
        )
        let hHS2 = HostHandshake(identity: hostID, trustStore: trustStore, pairingCodeManager: codeMgr, now: { clock.withLock { $0 } })
        let ch2 = try cHS2.makeClientHello()
        let hh2 = try hHS2.receiveClientHelloAndMakeHostHello(ch2)
        let ca2 = try cHS2.receiveHostHelloAndMakeClientAuth(hh2)
        let step2 = try hHS2.receiveClientAuthAndMakeHostFinished(ca2)
        #expect(throws: PortholeCryptoError.pairingCodeInvalid) {
            _ = try step2.result.get()
        }
    }

    @Test("SecureChannel record layer: round-trip, tamper -> decryptFailed, replay/reorder -> replay, and automatic rekey")
    func secureChannelSecurityAndRekey() throws {
        let k1 = SymmetricKey(size: .bits256)
        let k2 = SymmetricKey(size: .bits256)
        let clock = Mutex<Date>(Date(timeIntervalSince1970: 1_700_000_000))

        // Inject low maxRecords threshold (8) to exercise the 2^20 boundary logic thoroughly
        let policy = RekeyPolicy(maxRecords: 8, maxInterval: 300)
        let alice = SecureChannel(sendKey: k1, receiveKey: k2, rekeyPolicy: policy, now: { clock.withLock { $0 } })
        let bob = SecureChannel(sendKey: k2, receiveKey: k1, rekeyPolicy: policy, now: { clock.withLock { $0 } })

        // Stream 45 messages across multiple rekey boundaries + 1 time-triggered rekey
        for i in 0..<45 {
            if i == 30 {
                clock.withLock { $0 = $0.addingTimeInterval(305) }
            }
            let payload = Data("record-\(i)".utf8)
            let wireRecords = try alice.seal(type: .control, plaintext: payload)
            var delivered: [Data] = []
            for rec in wireRecords {
                switch try bob.open(rec) {
                case .rekey:
                    break
                case .message(let t, let pt):
                    #expect(t == .control)
                    delivered.append(pt)
                }
            }
            #expect(delivered == [payload])
        }

        #expect(alice.sendRekeyCount >= 5)
        #expect(bob.receiveRekeyCount == alice.sendRekeyCount)

        // Verify tamper detection -> decryptFailed (and channel closes)
        let cA = SecureChannel(sendKey: k1, receiveKey: k2)
        let cB = SecureChannel(sendKey: k2, receiveKey: k1)
        var packet = try cA.seal(type: .video, plaintext: Data(repeating: 0xAB, count: 128))[0]
        packet[packet.count - 5] ^= 0x40
        #expect(throws: PortholeCryptoError.decryptFailed) {
            _ = try cB.open(packet)
        }
        // Subsequent open AND seal on poisoned channel must both fail
        #expect(throws: PortholeCryptoError.channelClosed) {
            _ = try cB.open(packet)
        }
        #expect(throws: PortholeCryptoError.channelClosed) {
            _ = try cB.seal(type: .control, plaintext: Data("after-poison".utf8))
        }

        // Verify inbound rekey limit: sender with high maxRecords sending > receiver's maxRecords without `.rekey` is rejected
        let laxSender = SecureChannel(sendKey: k1, receiveKey: k2, rekeyPolicy: RekeyPolicy(maxRecords: 100, maxInterval: 300))
        let strictReceiver = SecureChannel(sendKey: k2, receiveKey: k1, rekeyPolicy: RekeyPolicy(maxRecords: 3, maxInterval: 300))
        for n in 0..<3 {
            let rec = try laxSender.seal(type: .control, plaintext: Data("ok-\(n)".utf8))[0]
            _ = try strictReceiver.open(rec)
        }
        let fourthWithoutRekey = try laxSender.seal(type: .control, plaintext: Data("missing-rekey".utf8))[0]
        #expect(throws: PortholeCryptoError.invalidWireFormat("Peer exceeded maxRecords without rekey")) {
            _ = try strictReceiver.open(fourthWithoutRekey)
        }

        // Verify replay / reorder detection -> replay
        let rA = SecureChannel(sendKey: k1, receiveKey: k2)
        let rB = SecureChannel(sendKey: k2, receiveKey: k1)
        let p0 = try rA.seal(type: .control, plaintext: Data("zero".utf8))[0]
        let p1 = try rA.seal(type: .control, plaintext: Data("one".utf8))[0]
        let p2 = try rA.seal(type: .control, plaintext: Data("two".utf8))[0]

        _ = try rB.open(p0)
        // Replay p0 when counter 1 is expected
        #expect(throws: PortholeCryptoError.replay(expected: 1, actual: 0)) {
            _ = try rB.open(p0)
        }

        // Reorder: deliver p2 before p1 on fresh channel
        let oA = SecureChannel(sendKey: k1, receiveKey: k2)
        let oB = SecureChannel(sendKey: k2, receiveKey: k1)
        let q0 = try oA.seal(type: .control, plaintext: Data("0".utf8))[0]
        _ = try oA.seal(type: .control, plaintext: Data("1".utf8))[0]
        let q2 = try oA.seal(type: .control, plaintext: Data("2".utf8))[0]
        _ = try oB.open(q0)
        #expect(throws: PortholeCryptoError.replay(expected: 1, actual: 2)) {
            _ = try oB.open(q2)
        }
        _ = p1
        _ = p2
    }

    @Test("JSONFileTrustStore persists and revokes pinned peers")
    func jsonFileTrustStoreRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("porthole-trust-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("trusted-peers.json")

        let store1 = JSONFileTrustStore(fileURL: fileURL)
        let peerKey = try HybridIdentity.generate().publicKey
        let peer = PinnedPeer(name: "Test iPad", publicKey: peerKey)
        try store1.pin(peer)

        let store2 = JSONFileTrustStore(fileURL: fileURL)
        let loaded = try #require(try store2.pinnedPeer(fingerprint: peerKey.displayFingerprint))
        #expect(loaded.name == "Test iPad")
        #expect(loaded.publicKey == peerKey)

        try store2.revoke(fingerprint: peerKey.fingerprint)
        #expect(try store2.allPeers().isEmpty)
    }

    @Test("Manual pairing defers trust-store pinning until SAS confirmation by default")
    func manualPairingDefersPinByDefault() throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let trust = InMemoryTrustStore()
        let codeMgr = PairingCodeManager()
        let code = codeMgr.issueNewCode().digits

        let clientHS = ClientHandshake(
            identity: clientID,
            expectation: .manual(pairingCode: code),
            deviceName: "Manual iPad"
        )
        let hostHS = HostHandshake(
            identity: hostID,
            trustStore: trust,
            pairingCodeManager: codeMgr
        )

        let ch = try clientHS.makeClientHello()
        let hh = try hostHS.receiveClientHelloAndMakeHostHello(ch)
        let ca = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
        let (hf, hostRes) = try hostHS.acceptClientAuth(ca)
        let clientRes = try clientHS.receiveHostFinished(hf)

        #expect(hostRes.requiresSASConfirmation)
        #expect(hostRes.requiresHostApproval)
        #expect(clientRes.requiresSASConfirmation)
        #expect(hostRes.sas == clientRes.sas)
        #expect(!hostHS.isSessionAccepted)
        // Crucial security invariant: peer must NOT be in trustStore yet before host confirmation!
        #expect(try trust.allPeers().isEmpty)
    }

    @Test("QR-mode claim (isManualPairing=false) with valid code is NOT pinned or accepted until host confirms; rejection leaves unpinned")
    func qrModeClaimNotPinnedUntilHostConfirmsAndRejectionNotPinned() throws {
        let hostID = try HybridIdentity.generate()
        let attackerID = try HybridIdentity.generate()
        let trust = InMemoryTrustStore()
        let codeMgr = PairingCodeManager()
        let code = codeMgr.issueNewCode().digits

        // Client claims QR mode (encodes isManualPairing = false in ClientAuthPayload)
        let clientHS = ClientHandshake(
            identity: attackerID,
            expectation: .qr(expectedFingerprint: hostID.publicKey.fingerprint, pairingCode: code),
            deviceName: "Spoofed QR Client"
        )
        let hostHS = HostHandshake(
            identity: hostID,
            trustStore: trust,
            pairingCodeManager: codeMgr
        )

        let ch = try clientHS.makeClientHello()
        let hh = try hostHS.receiveClientHelloAndMakeHostHello(ch)
        let ca = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
        let (hf, hostRes) = try hostHS.acceptClientAuth(ca)
        let clientRes = try clientHS.receiveHostFinished(hf)

        #expect(hostRes.requiresHostApproval)
        #expect(hostRes.requiresSASConfirmation)
        #expect(clientRes.requiresHostApproval)
        #expect(clientRes.requiresSASConfirmation)
        #expect(!clientRes.requiresClientSASConfirmation)
        #expect(!hostHS.isSessionAccepted)
        #expect(hostHS.pendingPairing?.clientIdentity == attackerID.publicKey)
        #expect(try trust.allPeers().isEmpty)

        // Host rejects pending pairing -> not pinned, channel closed, reconnect rejected
        hostHS.rejectPendingPairing()
        #expect(!hostHS.isSessionAccepted)
        #expect(hostHS.pendingPairing == nil)
        #expect(try trust.allPeers().isEmpty)
        #expect(throws: PortholeCryptoError.channelClosed) {
            _ = try hostRes.channel.seal(type: .control, plaintext: Data("denied".utf8))
        }

        let reconnectClient = ClientHandshake(
            identity: attackerID,
            expectation: .pinned(hostID.publicKey),
            deviceName: "Spoofed QR Client"
        )
        let reconnectHost = HostHandshake(identity: hostID, trustStore: trust, pairingCodeManager: nil)
        let ch2 = try reconnectClient.makeClientHello()
        let hh2 = try reconnectHost.receiveClientHelloAndMakeHostHello(ch2)
        let ca2 = try reconnectClient.receiveHostHelloAndMakeClientAuth(hh2)
        let step2 = try reconnectHost.receiveClientAuthAndMakeHostFinished(ca2)
        #expect(throws: PortholeCryptoError.unknownPeer) {
            _ = try step2.result.get()
        }
    }

    @Test("Manual-mode claim (isManualPairing=true) with valid code is NOT pinned or accepted until host confirms; rejection leaves unpinned")
    func manualModeClaimNotPinnedUntilHostConfirmsAndRejectionNotPinned() throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let trust = InMemoryTrustStore()
        let codeMgr = PairingCodeManager()
        let code = codeMgr.issueNewCode().digits

        let clientHS = ClientHandshake(
            identity: clientID,
            expectation: .manual(pairingCode: code),
            deviceName: "Manual iPhone"
        )
        let hostHS = HostHandshake(
            identity: hostID,
            trustStore: trust,
            pairingCodeManager: codeMgr
        )

        let ch = try clientHS.makeClientHello()
        let hh = try hostHS.receiveClientHelloAndMakeHostHello(ch)
        let ca = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
        let (hf, hostRes) = try hostHS.acceptClientAuth(ca)
        let clientRes = try clientHS.receiveHostFinished(hf)

        #expect(hostRes.requiresHostApproval)
        #expect(hostRes.requiresSASConfirmation)
        #expect(clientRes.requiresHostApproval)
        #expect(clientRes.requiresClientSASConfirmation)
        #expect(clientRes.requiresSASConfirmation)
        #expect(!hostHS.isSessionAccepted)
        #expect(try trust.allPeers().isEmpty)

        // Host rejects -> not pinned and channel closed
        hostHS.rejectPendingPairing()
        #expect(!hostHS.isSessionAccepted)
        #expect(try trust.allPeers().isEmpty)
        #expect(throws: PortholeCryptoError.channelClosed) {
            _ = try hostRes.channel.seal(type: .control, plaintext: Data("denied".utf8))
        }
    }

    @Test("Host confirm pins peer for manual pairing and allows pinned reconnect without code")
    func hostConfirmPinsAndAllowsPinnedReconnect() throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let trust = InMemoryTrustStore()
        let codeMgr = PairingCodeManager()
        let code = codeMgr.issueNewCode().digits

        let clientHS = ClientHandshake(
            identity: clientID,
            expectation: .manual(pairingCode: code),
            deviceName: "Approved iPad"
        )
        let hostHS = HostHandshake(
            identity: hostID,
            trustStore: trust,
            pairingCodeManager: codeMgr
        )

        let ch = try clientHS.makeClientHello()
        let hh = try hostHS.receiveClientHelloAndMakeHostHello(ch)
        let ca = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
        let (hf, hostRes) = try hostHS.acceptClientAuth(ca)
        _ = try clientHS.receiveHostFinished(hf)

        #expect(!hostHS.isSessionAccepted)
        #expect(try trust.allPeers().isEmpty)

        let pinned = try hostHS.confirmPendingPairing()
        #expect(pinned.publicKey == clientID.publicKey)
        #expect(hostHS.isSessionAccepted)
        #expect(hostHS.pendingPairing == nil)
        #expect(try trust.pinnedPeer(fingerprint: clientID.publicKey.fingerprint)?.name == "Approved iPad")
        _ = hostRes

        // Reconnect pinned with no pairingCodeManager at all
        let reconnectClient = ClientHandshake(
            identity: clientID,
            expectation: .pinned(hostID.publicKey),
            deviceName: "Approved iPad"
        )
        let reconnectHost = HostHandshake(
            identity: hostID,
            trustStore: trust,
            pairingCodeManager: nil
        )
        let ch2 = try reconnectClient.makeClientHello()
        let hh2 = try reconnectHost.receiveClientHelloAndMakeHostHello(ch2)
        let ca2 = try reconnectClient.receiveHostHelloAndMakeClientAuth(hh2)
        let (hf2, hostRes2) = try reconnectHost.acceptClientAuth(ca2)
        let clientRes2 = try reconnectClient.receiveHostFinished(hf2)

        #expect(hostRes2.wasPreviouslyPinned)
        #expect(!hostRes2.requiresHostApproval)
        #expect(!clientRes2.requiresHostApproval)
        #expect(!clientRes2.requiresSASConfirmation)
        #expect(reconnectHost.isSessionAccepted)
    }

    @Test("Pending approval timeout (60 s) rejects pairing, closes channel, and leaves peer unpinned")
    func pendingApprovalTimeoutRejectsAndDoesNotPin() throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let trust = InMemoryTrustStore()
        let clock = Mutex<Date>(Date(timeIntervalSince1970: 1_700_000_000))
        let codeMgr = PairingCodeManager(now: { clock.withLock { $0 } })
        let code = codeMgr.issueNewCode().digits

        let clientHS = ClientHandshake(
            identity: clientID,
            expectation: .qr(expectedFingerprint: hostID.publicKey.fingerprint, pairingCode: code),
            deviceName: "TimedOut Phone",
            now: { clock.withLock { $0 } }
        )
        let hostHS = HostHandshake(
            identity: hostID,
            trustStore: trust,
            pairingCodeManager: codeMgr,
            approvalTimeout: 60.0,
            now: { clock.withLock { $0 } }
        )

        let ch = try clientHS.makeClientHello()
        let hh = try hostHS.receiveClientHelloAndMakeHostHello(ch)
        let ca = try clientHS.receiveHostHelloAndMakeClientAuth(hh)
        let (hf, hostRes) = try hostHS.acceptClientAuth(ca)
        _ = try clientHS.receiveHostFinished(hf)

        #expect(!hostHS.isSessionAccepted)
        #expect(try trust.allPeers().isEmpty)

        // Advance clock past the 60-second pending approval window
        clock.withLock { $0 = $0.addingTimeInterval(60.0) }

        #expect(throws: PortholeCryptoError.pairingApprovalTimedOut) {
            _ = try hostHS.confirmPendingPairing()
        }
        #expect(!hostHS.isSessionAccepted)
        #expect(try trust.allPeers().isEmpty)
        #expect(throws: PortholeCryptoError.channelClosed) {
            _ = try hostRes.channel.seal(type: .control, plaintext: Data("after-timeout".utf8))
        }
    }
}
