import Foundation
import Synchronization
import Testing
@testable import PortholeCrypto
@testable import PortholeProtocol
@testable import PortholeTransport

@Suite("PortholeTransport Loopback & Filter Suite")
struct PortholeTransportTests {

    @Test("Tailscale address filter defaults ON in PortholeListenerConfiguration and permits only Tailscale + loopback")
    func tailscaleAddressFilterCases() {
        #expect(PortholeListenerConfiguration().tailscaleOnly == true)

        // Allowed
        #expect(TailscaleAddressFilter.isAllowedAddressString("127.0.0.1"))
        #expect(TailscaleAddressFilter.isAllowedAddressString("::1"))
        #expect(TailscaleAddressFilter.isAllowedAddressString("100.64.0.1"))
        #expect(TailscaleAddressFilter.isAllowedAddressString("100.100.100.100"))
        #expect(TailscaleAddressFilter.isAllowedAddressString("100.127.255.254"))
        #expect(TailscaleAddressFilter.isAllowedAddressString("fd7a:115c:a1e0::1"))
        #expect(TailscaleAddressFilter.isAllowedAddressString("fd7a:115c:a1e0:ab12:4843:cd96:6258:b240"))

        // Rejected
        #expect(!TailscaleAddressFilter.isAllowedAddressString("100.63.255.255"))
        #expect(!TailscaleAddressFilter.isAllowedAddressString("100.128.0.1"))
        #expect(!TailscaleAddressFilter.isAllowedAddressString("192.168.1.42"))
        #expect(!TailscaleAddressFilter.isAllowedAddressString("10.0.0.5"))
        #expect(!TailscaleAddressFilter.isAllowedAddressString("8.8.8.8"))
        #expect(!TailscaleAddressFilter.isAllowedAddressString("fe80::1"))
        #expect(!TailscaleAddressFilter.isAllowedAddressString("fd7a:115c:a1e1::1"))
    }

    @Test("Real NWListener + NWConnection loopback: PQ handshake, 1000 input messages, and 512 KB video frame")
    func loopbackEndToEndThroughputAndLatency() async throws {
        let hostIdentity = try HybridIdentity.generate()
        let clientIdentity = try HybridIdentity.generate()
        let hostTrust = InMemoryTrustStore()
        let codeManager = PairingCodeManager()
        let code = codeManager.issueNewCode().digits

        let listenerConfig = PortholeListenerConfiguration(
            port: 0,
            loopbackOnly: true,
            advertiseBonjour: false,
            tailscaleOnly: true,
            sessionParams: HandshakeSessionParams(hostDisplayName: "Loopback Mac")
        )
        let listener = PortholeListener(
            identity: hostIdentity,
            trustStore: hostTrust,
            pairingCodeManager: codeManager,
            configuration: listenerConfig
        )
        let boundPort = try await listener.start()
        defer { listener.stop() }
        #expect(boundPort > 0)

        let hostTask = Task<PortholeConnection, Error> {
            var iterator = listener.incomingConnections.makeAsyncIterator()
            guard let next = await iterator.next() else {
                throw PortholeTransportError.connectionClosed
            }
            return try next.get()
        }

        let clientConn = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: boundPort,
            identity: clientIdentity,
            expectation: .qr(expectedFingerprint: hostIdentity.publicKey.fingerprint, pairingCode: code),
            deviceName: "Loopback iPhone",
            viewport: ClientViewportHint(width: 1179, height: 1400)
        )
        let hostConn = try await hostTask.value

        #expect(clientConn.sas == hostConn.sas)
        #expect(hostConn.peerViewport == ClientViewportHint(width: 1179, height: 1400))
        #expect(hostConn.requiresHostApproval)
        #expect(!hostConn.isApproved)
        #expect(try hostTrust.allPeers().isEmpty)

        // Host explicitly approves first-time pairing before any session traffic flows
        _ = try await hostConn.confirmPendingPairing()
        #expect(hostConn.isApproved)
        let confirmMsg = try await clientConn.receive()
        #expect(confirmMsg == .sasConfirmation(confirmed: true))

        // Exchange 1000 input messages (client -> host) and measure total + per-message round-trip
        let inputStartNs = DispatchTime.now().uptimeNanoseconds

        let hostReceiverTask = Task<Int, Error> {
            var count = 0
            while count < 1000 {
                let msg = try await hostConn.receive()
                if case .pointerMove = msg {
                    count += 1
                }
            }
            // Send 512 KB fake video frame back to client
            let fakeFrameBytes = Data((0..<(512 * 1024)).map { UInt8($0 & 0xFF) })
            try await hostConn.send(.videoFrame(VideoFramePacket(
                ptsMicroseconds: 33_333,
                isKeyframe: true,
                frameID: 1,
                data: fakeFrameBytes
            )))
            return count
        }

        for i in 0..<1000 {
            try await clientConn.send(.pointerMove(dx: Double(i % 7), dy: Double(i % 5)))
        }

        let receivedVideo = try await clientConn.receive()
        let roundTripMs = Double(DispatchTime.now().uptimeNanoseconds - inputStartNs) / 1_000_000.0
        let hostCount = try await hostReceiverTask.value

        #expect(hostCount == 1000)
        guard case .videoFrame(let packet) = receivedVideo else {
            Issue.record("Expected 512 KB videoFrame from host")
            await clientConn.close()
            await hostConn.close()
            return
        }
        #expect(packet.data.count == 512 * 1024)
        #expect(packet.isKeyframe)

        let metrics = await clientConn.metrics()
        print(String(
            format: "[PortholeTransportTests] Loopback port=%u handshake=%.2f ms, 1000 inputs + 512 KB frame round-trip=%.2f ms (sent=%llu B, recv=%llu B)",
            boundPort,
            metrics.handshakeMilliseconds,
            roundTripMs,
            metrics.bytesSent,
            metrics.bytesReceived
        ))

        await clientConn.close()
        await hostConn.close()
    }

    @Test("Heartbeat timeout disconnects idle peer when unresponsive")
    func heartbeatTimeoutDisconnects() async throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let hostTrust = InMemoryTrustStore(initialPeers: [PinnedPeer(name: "Phone", publicKey: clientID.publicKey)])

        let cfg = PortholeListenerConfiguration(
            port: 0,
            loopbackOnly: true,
            advertiseBonjour: false,
            enableHeartbeat: true,
            heartbeatIntervalSeconds: 0.25,
            heartbeatTimeoutSeconds: 1.1
        )
        let listener = PortholeListener(
            identity: hostID,
            trustStore: hostTrust,
            pairingCodeManager: nil,
            configuration: cfg
        )
        let port = try await listener.start()
        defer { listener.stop() }

        let hostTask = Task<PortholeConnection, Error> {
            var it = listener.incomingConnections.makeAsyncIterator()
            return try await it.next()!.get()
        }

        // Client disables heartbeat AND never calls receive() (so it never replies Pong)
        let silentClient = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: port,
            identity: clientID,
            expectation: .pinned(hostID.publicKey),
            deviceName: "Phone",
            enableHeartbeat: false
        )
        let hostConn = try await hostTask.value

        await #expect(throws: PortholeTransportError.self) {
            _ = try await hostConn.receive()
        }

        await silentClient.close()
        await hostConn.close()
    }

    @Test("Session layer with MockInputInjector: zero input or media before host approval for both QR and manual claims")
    func sessionLayerBlocksInputAndMediaUntilHostApproves() async throws {
        let hostID = try HybridIdentity.generate()
        let qrClientID = try HybridIdentity.generate()
        let manualClientID = try HybridIdentity.generate()
        let hostTrust = InMemoryTrustStore()
        let codeMgr = PairingCodeManager()
        let mockInjector = MockInputInjector()

        let listener = PortholeListener(
            identity: hostID,
            trustStore: hostTrust,
            pairingCodeManager: codeMgr,
            configuration: PortholeListenerConfiguration(
                port: 0,
                loopbackOnly: true,
                advertiseBonjour: false
            )
        )
        let port = try await listener.start()
        defer { listener.stop() }

        let (connStream, connCont) = AsyncStream.makeStream(of: PortholeConnection.self)
        let forwardTask = Task {
            for await item in listener.incomingConnections {
                if let conn = try? item.get() {
                    connCont.yield(conn)
                }
            }
            connCont.finish()
        }
        defer { forwardTask.cancel() }
        var hostConnIterator = connStream.makeAsyncIterator()

        // 1. Client claiming QR mode (isManualPairing=false) attempts pre-approval input + self-confirmed SAS, then host rejects
        let qrCode = codeMgr.issueNewCode().digits
        let qrClient = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: port,
            identity: qrClientID,
            expectation: .qr(expectedFingerprint: hostID.publicKey.fingerprint, pairingCode: qrCode),
            deviceName: "Untrusted QR Phone"
        )
        let qrHostConn = try #require(await hostConnIterator.next())

        #expect(qrHostConn.requiresHostApproval)
        #expect(!qrHostConn.isApproved)
        #expect(try hostTrust.allPeers().isEmpty)

        // Host cannot send media or hostState before confirming pending pairing
        await #expect(throws: PortholeCryptoError.sasUnconfirmed) {
            try await qrHostConn.send(.hostState(HostStateSnapshot(frontApp: nil, runningApps: [], cursorX: 0.5, cursorY: 0.5)))
        }
        await #expect(throws: PortholeCryptoError.sasUnconfirmed) {
            try await qrHostConn.send(.videoFrame(VideoFramePacket(ptsMicroseconds: 0, isKeyframe: true, frameID: 1, data: Data([0x00, 0x01]))))
        }

        // Even directly invoking HostSessionInputGate with synthetic messages while unapproved injects nothing
        #expect(!HostSessionInputGate.dispatchIfApproved(.pointerMove(dx: 50, dy: 50), from: qrHostConn, into: mockInjector))
        #expect(!HostSessionInputGate.dispatchIfApproved(.text("blocked"), from: qrHostConn, into: mockInjector))
        #expect(mockInjector.recordedEvents.isEmpty)

        // Client blasts input + fake sasConfirmation(true) over the wire before host approves
        try await qrClient.send(.pointerMove(dx: 99, dy: -42))
        try await qrClient.send(.key(keyCode: 36, down: true, modifiers: []))
        try await qrClient.send(.text("rm -rf"))
        try await qrClient.send(.command(.spotlight))
        try await qrClient.send(.sasConfirmation(confirmed: true))

        // Host receive drops all pre-approval input messages and only surfaces `.sasConfirmation`
        let surfaced = try await qrHostConn.receive()
        #expect(surfaced == .sasConfirmation(confirmed: true))
        #expect(!qrHostConn.isApproved)
        #expect(try hostTrust.allPeers().isEmpty)
        #expect(mockInjector.recordedEvents.isEmpty)

        // Host rejects -> client receives rejection, trustStore stays empty, MockInputInjector stays empty
        await qrHostConn.rejectPendingPairing()
        let rejectNotice = try await qrClient.receive()
        #expect(rejectNotice == .sasConfirmation(confirmed: false))
        #expect(try hostTrust.allPeers().isEmpty)
        #expect(mockInjector.recordedEvents.isEmpty)
        await qrClient.close()

        // 2. Client claiming manual mode sends pre-approval input (dropped), host approves -> pinned & post-approval input injected
        let manualCode = codeMgr.issueNewCode().digits
        let manualClient = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: port,
            identity: manualClientID,
            expectation: .manual(pairingCode: manualCode),
            deviceName: "Approved Manual Phone"
        )
        let manualHostConn = try #require(await hostConnIterator.next())
        #expect(!manualHostConn.isApproved)
        #expect(try hostTrust.allPeers().isEmpty)

        let hostPump = Task {
            while !Task.isCancelled {
                do {
                    let msg = try await manualHostConn.receive()
                    _ = HostSessionInputGate.dispatchIfApproved(msg, from: manualHostConn, into: mockInjector)
                    if msg == .command(.minimize) {
                        break
                    }
                } catch {
                    break
                }
            }
        }

        // Pre-approval input sent over TCP must be dropped
        try await manualClient.send(.text("dropped-before-approval"))
        try await manualClient.send(.mouseButton(button: .left, down: true))
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(mockInjector.recordedEvents.isEmpty)
        #expect(try hostTrust.allPeers().isEmpty)

        // Host approves -> peer is pinned, client receives confirmation, and post-approval input IS injected
        let pinned = try await manualHostConn.confirmPendingPairing()
        #expect(pinned.publicKey == manualClientID.publicKey)
        #expect(manualHostConn.isApproved)
        #expect(try hostTrust.pinnedPeer(fingerprint: manualClientID.publicKey.fingerprint) != nil)

        let approvedMsg = try await manualClient.receive()
        #expect(approvedMsg == .sasConfirmation(confirmed: true))

        try await manualClient.send(.text("typed-after-approval"))
        try await manualClient.send(.pointerMove(dx: 12, dy: -8))
        try await manualClient.send(.command(.minimize))
        await hostPump.value

        #expect(mockInjector.recordedEvents == [
            .text("typed-after-approval"),
            .moveRelative(dx: 12, dy: -8),
            .command(.minimize)
        ])

        await manualClient.close()
        await manualHostConn.close()

        // 3. Subsequent pinned reconnect needs no code and is immediately approved
        let reconnectClient = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: port,
            identity: manualClientID,
            expectation: .pinned(hostID.publicKey),
            deviceName: "Approved Manual Phone"
        )
        let reconnectHost = try #require(await hostConnIterator.next())
        #expect(reconnectHost.wasPreviouslyPinned)
        #expect(!reconnectHost.requiresHostApproval)
        #expect(reconnectHost.isApproved)

        await reconnectClient.close()
        await reconnectHost.close()
    }

    @Test("Transport pending approval timeout auto-rejects, closes connection, and leaves peer unpinned")
    func transportPendingApprovalTimeoutAutoRejects() async throws {
        let hostID = try HybridIdentity.generate()
        let clientID = try HybridIdentity.generate()
        let hostTrust = InMemoryTrustStore()
        let codeMgr = PairingCodeManager()
        let code = codeMgr.issueNewCode().digits

        let listener = PortholeListener(
            identity: hostID,
            trustStore: hostTrust,
            pairingCodeManager: codeMgr,
            configuration: PortholeListenerConfiguration(
                port: 0,
                loopbackOnly: true,
                advertiseBonjour: false,
                approvalTimeoutSeconds: 0.2
            )
        )
        let port = try await listener.start()
        defer { listener.stop() }

        let hostTask = Task<PortholeConnection, Error> {
            var it = listener.incomingConnections.makeAsyncIterator()
            return try await it.next()!.get()
        }

        let clientConn = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: port,
            identity: clientID,
            expectation: .qr(expectedFingerprint: hostID.publicKey.fingerprint, pairingCode: code),
            deviceName: "Unapproved Phone"
        )
        let hostConn = try await hostTask.value
        #expect(!hostConn.isApproved)

        // Do not call confirmPendingPairing; wait for the 0.2s approval watchdog to reject and close
        let msg = try await clientConn.receive()
        #expect(msg == .sasConfirmation(confirmed: false))

        await #expect(throws: Error.self) {
            _ = try await clientConn.receive()
        }
        #expect(!hostConn.isApproved)
        #expect(try hostTrust.allPeers().isEmpty)

        await clientConn.close()
        await hostConn.close()
    }

    @Test("Hotkey-hold begin/end reach the host injector in order, and left/right clicks map to button down/up")
    func hotkeyHoldAndClicksDispatchToInjector() {
        let injector = MockInputInjector()
        let messages: [PortholeMessage] = [
            .hotkeyHold(.wisprFlowPushToTalk, down: true),
            .hotkeyHold(.wisprFlowPushToTalk, down: false),
            .mouseButton(button: .left, down: true),
            .mouseButton(button: .left, down: false),
            .mouseButton(button: .right, down: true),
            .mouseButton(button: .right, down: false),
        ]
        for m in messages {
            #expect(HostSessionInputGate.dispatch(m, into: injector))
        }
        #expect(injector.recordedEvents == [
            .hotkeyHold(.wisprFlowPushToTalk, true),
            .hotkeyHold(.wisprFlowPushToTalk, false),
            .button(.left, true),
            .button(.left, false),
            .button(.right, true),
            .button(.right, false),
        ])
        // Non-input messages are not injected.
        #expect(!HostSessionInputGate.dispatch(.requestKeyframe, into: injector))
        #expect(injector.recordedEvents.count == 6)
    }

    @Test("CoalescingInputSender merges rapid pointer/scroll deltas while a send is in flight and flushes before clicks")
    func CoalescingAndFrameQueue_coalescingInputSenderOrdering() async throws {
        let sentMutex = Synchronization.Mutex<[PortholeMessage]>([])
        let releaseFirstSend = OnceGate<Void>()
        let firstSendStarted = OnceGate<Void>()

        let sender = CoalescingInputSender { msg in
            let isFirst = sentMutex.withLock { list -> Bool in
                list.append(msg)
                return list.count == 1
            }
            if isFirst {
                firstSendStarted.succeed(())
                try await releaseFirstSend.wait()
            }
        }

        // Kick off first send and hold it in flight
        sender.enqueue(.pointerMove(dx: 1.0, dy: 1.0))
        try await firstSendStarted.wait()

        // Enqueue 10 rapid pointer deltas, then a click pair, then 5 rapid scroll deltas
        for _ in 0..<10 {
            sender.enqueue(.pointerMove(dx: 2.5, dy: -1.0))
        }
        sender.enqueue(.mouseButton(button: .left, down: true))
        sender.enqueue(.mouseButton(button: .left, down: false))
        for _ in 0..<5 {
            sender.enqueue(.scroll(dx: 0.0, dy: -6.0))
        }

        releaseFirstSend.succeed(())
        await sender.flushAndWait()
        await sender.shutdown()

        let recorded = sentMutex.withLock { $0 }
        #expect(recorded == [
            .pointerMove(dx: 1.0, dy: 1.0),
            .pointerMove(dx: 25.0, dy: -10.0),
            .mouseButton(button: .left, down: true),
            .mouseButton(button: .left, down: false),
            .scroll(dx: 0.0, dy: -30.0)
        ])
    }

    @Test("CoalescingInputSender overwrites consecutive pointerAbsolute drag positions while preserving click order")
    func CoalescingAndFrameQueue_coalescingPointerAbsoluteDrag() async throws {
        let sentMutex = Synchronization.Mutex<[PortholeMessage]>([])
        let releaseFirstSend = OnceGate<Void>()
        let firstSendStarted = OnceGate<Void>()

        let sender = CoalescingInputSender { msg in
            let isFirst = sentMutex.withLock { list -> Bool in
                list.append(msg)
                return list.count == 1
            }
            if isFirst {
                firstSendStarted.succeed(())
                try await releaseFirstSend.wait()
            }
        }

        sender.enqueue(.mouseButton(button: .left, down: true))
        try await firstSendStarted.wait()

        // Simulate 120 Hz full-screen drag positions arriving while initial mouseDown is on the wire
        sender.enqueue(.pointerAbsolute(x: 0.10, y: 0.20))
        sender.enqueue(.pointerAbsolute(x: 0.25, y: 0.35))
        sender.enqueue(.pointerAbsolute(x: 0.60, y: 0.75))
        sender.enqueue(.mouseButton(button: .left, down: false))

        releaseFirstSend.succeed(())
        await sender.flushAndWait()
        await sender.shutdown()

        let recorded = sentMutex.withLock { $0 }
        #expect(recorded == [
            .mouseButton(button: .left, down: true),
            .pointerAbsolute(x: 0.60, y: 0.75),
            .mouseButton(button: .left, down: false)
        ])
    }

    @Test("LatestFrameQueue never drops VideoFormatInfo, drops superseded P-frames, and requests keyframe if IDR superseded")
    func CoalescingAndFrameQueue_latestFrameQueueBackpressure() async throws {
        let sentMutex = Synchronization.Mutex<[PortholeMessage]>([])
        let droppedKeyframeCount = Synchronization.Mutex<Int>(0)
        let releaseFirstSend = OnceGate<Void>()
        let firstSendStarted = OnceGate<Void>()

        let fmt1 = VideoFormatInfo(codec: .hevc, width: 1920, height: 1080, parameterSets: [Data([1])])
        let fmt2 = VideoFormatInfo(codec: .hevc, width: 2560, height: 1440, parameterSets: [Data([2])])

        let queue = LatestFrameQueue(
            onDroppedKeyframe: {
                droppedKeyframeCount.withLock { $0 += 1 }
            },
            sendHandler: { msg in
                let isFirst = sentMutex.withLock { list -> Bool in
                    list.append(msg)
                    return list.count == 1
                }
                if isFirst {
                    firstSendStarted.succeed(())
                    try await releaseFirstSend.wait()
                }
            }
        )

        queue.enqueueFormat(fmt1)
        try await firstSendStarted.wait()

        // While fmt1 is sending on TCP, encoder produces IDR #1, then P #2 and P #3, then display switches to fmt2 + IDR #4
        queue.enqueueFrame(VideoFramePacket(ptsMicroseconds: 1000, isKeyframe: true, frameID: 1, data: Data([0xAA])))
        queue.enqueueFrame(VideoFramePacket(ptsMicroseconds: 2000, isKeyframe: false, frameID: 2, data: Data([0xBB])))
        queue.enqueueFrame(VideoFramePacket(ptsMicroseconds: 3000, isKeyframe: false, frameID: 3, data: Data([0xCC])))
        queue.enqueueFormat(fmt2)
        let idr4 = VideoFramePacket(ptsMicroseconds: 4000, isKeyframe: true, frameID: 4, data: Data([0xDD]))
        queue.enqueueFrame(idr4)

        releaseFirstSend.succeed(())
        await queue.flushAndWait()
        await queue.shutdown()

        let sent = sentMutex.withLock { $0 }
        let keyframeRequests = droppedKeyframeCount.withLock { $0 }

        #expect(keyframeRequests >= 1)
        #expect(sent.contains(.videoFormat(fmt1)))
        #expect(sent.contains(.videoFormat(fmt2)))
        #expect(sent.last == .videoFrame(idr4))
        #expect(!sent.contains(where: {
            if case .videoFrame(let p) = $0 { return p.frameID == 2 }
            return false
        }))
    }

    @Test("FrameSocket ReceiveChunkDisposition retries empty non-EOF callbacks instead of falsely closing")
    func CoalescingAndFrameQueue_receiveChunkDispositionRetriesNonEOFEmptyCallbacks() {
        // Non-EOF empty or nil callbacks (e.g., Network.framework metadata/context wakeups) must retry, not report EOF
        #expect(FrameSocket.ReceiveChunkDisposition.classify(
            content: nil,
            isComplete: false,
            errorDescription: nil
        ) == .retry)
        #expect(FrameSocket.ReceiveChunkDisposition.classify(
            content: Data(),
            isComplete: false,
            errorDescription: nil
        ) == .retry)

        // True TCP FIN (isComplete == true with no remaining bytes) reports EOF
        #expect(FrameSocket.ReceiveChunkDisposition.classify(
            content: nil,
            isComplete: true,
            errorDescription: nil
        ) == .eof)
        #expect(FrameSocket.ReceiveChunkDisposition.classify(
            content: Data(),
            isComplete: true,
            errorDescription: nil
        ) == .eof)

        // Data arriving alongside FIN still delivers the final payload bytes first
        #expect(FrameSocket.ReceiveChunkDisposition.classify(
            content: Data([0x50, 0x48, 0x31]),
            isComplete: true,
            errorDescription: nil
        ) == .data(Data([0x50, 0x48, 0x31])))

        // Explicit transport error surfaces failure even if bytes were present
        #expect(FrameSocket.ReceiveChunkDisposition.classify(
            content: Data([0x01]),
            isComplete: false,
            errorDescription: "Connection reset by peer"
        ) == .failed("Connection reset by peer"))
    }

    @Test("ReconnectFallbackPolicy retries saved host on Bonjour transport drop but never on cryptographic rejection")
    func CoalescingAndFrameQueue_reconnectFallbackPolicyHonorsSecurityErrors() {
        #expect(ReconnectFallbackPolicy.shouldRetryViaLastHost(
            after: PortholeTransportError.connectionClosed,
            lastHost: "100.64.0.42"
        ))
        #expect(ReconnectFallbackPolicy.shouldRetryViaLastHost(
            after: PortholeTransportError.connectionFailed("No route to host"),
            lastHost: "100.64.0.42"
        ))
        #expect(!ReconnectFallbackPolicy.shouldRetryViaLastHost(
            after: PortholeTransportError.connectionClosed,
            lastHost: nil
        ))
        #expect(!ReconnectFallbackPolicy.shouldRetryViaLastHost(
            after: PortholeTransportError.connectionClosed,
            lastHost: "   "
        ))
        #expect(!ReconnectFallbackPolicy.shouldRetryViaLastHost(
            after: PortholeCryptoError.fingerprintMismatch(expected: "AAA", actual: "BBB"),
            lastHost: "100.64.0.42"
        ))
        #expect(!ReconnectFallbackPolicy.shouldRetryViaLastHost(
            after: PortholeCryptoError.unknownPeer,
            lastHost: "100.64.0.42"
        ))
        #expect(!ReconnectFallbackPolicy.shouldRetryViaLastHost(
            after: PortholeCryptoError.badSignature,
            lastHost: "100.64.0.42"
        ))
    }
}
