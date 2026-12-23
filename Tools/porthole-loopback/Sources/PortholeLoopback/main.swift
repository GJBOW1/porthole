import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import PortholeCrypto
import PortholeProtocol
import PortholeTransport
import ScreenCaptureKit
import Synchronization
import UniformTypeIdentifiers
import VideoToolbox

@main
struct PortholeLoopbackCLI {
    static func main() async throws {
        let args = Set(CommandLine.arguments.dropFirst())
        let runRealFrame = args.contains("--real-frame")
        try await executeLoopback(runRealFrame: runRealFrame)
    }

    nonisolated static func executeLoopback(runRealFrame: Bool) async throws {
        let hostIdentity = try HybridIdentity.generate()
        let clientIdentity = try HybridIdentity.generate()
        let hostTrust = InMemoryTrustStore()
        let clientTrust = InMemoryTrustStore()
        let codeManager = PairingCodeManager()
        let issuedCode = codeManager.issueNewCode().digits

        // Use maxRecords=250 in loopback benchmark so mid-stream automatic rekeys are exercised and counted.
        let loopbackRekeyPolicy = RekeyPolicy(maxRecords: 250, maxInterval: 300)
        let listenerConfig = PortholeListenerConfiguration(
            port: 0,
            loopbackOnly: true,
            advertiseBonjour: false,
            tailscaleOnly: true,
            sessionParams: HandshakeSessionParams(hostDisplayName: "Loopback-Host"),
            rekeyPolicy: loopbackRekeyPolicy
        )
        let listener = PortholeListener(
            identity: hostIdentity,
            trustStore: hostTrust,
            pairingCodeManager: codeManager,
            configuration: listenerConfig
        )
        let port = try await listener.start()
        defer { listener.stop() }

        let (firstConnStream, firstCont) = AsyncStream.makeStream(of: Result<PortholeConnection, Error>.self)
        let (secondConnStream, secondCont) = AsyncStream.makeStream(of: Result<PortholeConnection, Error>.self)
        let acceptDriver = Task.detached {
            var idx = 0
            for await item in listener.incomingConnections {
                if idx == 0 {
                    firstCont.yield(item)
                    firstCont.finish()
                } else {
                    secondCont.yield(item)
                    secondCont.finish()
                    break
                }
                idx += 1
            }
        }
        defer { acceptDriver.cancel() }

        // 1. Pair first time using 6-digit one-time code
        let pairClient = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: port,
            identity: clientIdentity,
            expectation: .qr(expectedFingerprint: hostIdentity.publicKey.fingerprint, pairingCode: issuedCode),
            deviceName: "Loopback-Client",
            rekeyPolicy: loopbackRekeyPolicy
        )
        var pairHostOpt: PortholeConnection?
        for await item in firstConnStream {
            pairHostOpt = try item.get()
        }
        let pairHost = pairHostOpt!
        let pairHandshakeMs = pairClient.handshakeMilliseconds

        // Host explicitly approves the first-time pairing before trust is pinned on either side
        _ = try await pairHost.confirmPendingPairing()
        let pairApprovalMsg = try await pairClient.receive()
        precondition(pairApprovalMsg == .sasConfirmation(confirmed: true), "Expected host pairing approval")

        try clientTrust.pin(PinnedPeer(name: pairClient.peerName, publicKey: pairClient.peerIdentity))
        await pairClient.close()
        await pairHost.close()

        // 2. Reconnect using pinned identity (no pairing code)
        let pinnedPeer = try clientTrust.pinnedPeer(fingerprint: hostIdentity.publicKey.fingerprint)!

        let clientConn = try await PortholeConnection.connect(
            host: "127.0.0.1",
            port: port,
            identity: clientIdentity,
            expectation: .pinned(pinnedPeer.publicKey),
            deviceName: "Loopback-Client",
            rekeyPolicy: loopbackRekeyPolicy
        )
        var hostConnOpt: PortholeConnection?
        for await item in secondConnStream {
            hostConnOpt = try item.get()
        }
        let hostConn = hostConnOpt!
        let pinnedHandshakeMs = clientConn.handshakeMilliseconds

        // Pre-generate 300 synthetic frames (random 20–200 KB) so RNG work doesn't pollute network throughput timing.
        var rng = SystemRandomNumberGenerator()
        var syntheticFrames: [Data] = []
        syntheticFrames.reserveCapacity(300)
        let patternBlock = Data((0..<4096).map { UInt8(($0 &* 31 &+ 17) & 0xFF) })
        for frameIdx in 0..<300 {
            let size = Int.random(in: 20_480...204_800, using: &rng)
            var buf = Data(capacity: size)
            while buf.count + patternBlock.count <= size {
                buf.append(patternBlock)
            }
            if buf.count < size {
                buf.append(patternBlock.prefix(size - buf.count))
            }
            buf[0] = UInt8(frameIdx & 0xFF)
            syntheticFrames.append(buf)
        }

        let sendTimestampsNs = Mutex<[UInt64: UInt64]>([:])
        let frameRTTsMs = Mutex<[Double]>([])

        let streamStartNs = DispatchTime.now().uptimeNanoseconds

        // Host receives 1000 input events AND 300 frameAcks while streaming 300 synthetic frames
        let hostReceiveTask = Task<Void, Error> {
            var inputsReceived = 0
            var acksReceived = 0
            while inputsReceived < 1000 || acksReceived < 300 {
                let msg = try await hostConn.receive()
                switch msg {
                case .pointerMove, .key, .scroll:
                    inputsReceived += 1
                case .frameAck(let id):
                    let recvNs = DispatchTime.now().uptimeNanoseconds
                    if let sentNs = sendTimestampsNs.withLock({ $0.removeValue(forKey: id) }) {
                        let rtt = Double(recvNs &- sentNs) / 1_000_000.0
                        frameRTTsMs.withLock { $0.append(rtt) }
                    }
                    acksReceived += 1
                default:
                    break
                }
            }
        }

        let hostSendTask = Task<Void, Error> {
            for (idx, frameBytes) in syntheticFrames.enumerated() {
                let frameID = UInt64(idx + 1)
                let nowNs = DispatchTime.now().uptimeNanoseconds
                sendTimestampsNs.withLock { $0[frameID] = nowNs }
                let packet = VideoFramePacket(
                    ptsMicroseconds: Int64(idx) * 16_667,
                    isKeyframe: idx % 60 == 0,
                    frameID: frameID,
                    data: frameBytes
                )
                try await hostConn.send(.videoFrame(packet))
            }
        }

        let clientReceiveTask = Task<Int, Error> {
            var framesGot = 0
            while framesGot < 300 {
                let msg = try await clientConn.receive()
                if case .videoFrame(let pkt) = msg {
                    framesGot += 1
                    try await clientConn.send(.frameAck(frameID: pkt.frameID))
                }
            }
            return framesGot
        }

        let clientInputTask = Task<Void, Error> {
            for i in 0..<1000 {
                switch i % 3 {
                case 0:
                    try await clientConn.send(.pointerMove(dx: Double(i % 11), dy: Double(-(i % 7))))
                case 1:
                    try await clientConn.send(.key(keyCode: UInt16(i % 50), down: (i % 2) == 0, modifiers: []))
                default:
                    try await clientConn.send(.scroll(dx: 0, dy: -8.0))
                }
            }
        }

        try await hostSendTask.value
        try await clientInputTask.value
        let framesDelivered = try await clientReceiveTask.value
        try await hostReceiveTask.value

        let elapsedSec = max(0.000_001, Double(DispatchTime.now().uptimeNanoseconds - streamStartNs) / 1_000_000_000.0)
        precondition(framesDelivered == 300, "Expected 300 frames, got \(framesDelivered)")

        if runRealFrame {
            try await runOptionalRealFramePass(hostConn: hostConn, clientConn: clientConn)
        }

        let clientMetrics = await clientConn.metrics()
        let hostMetrics = await hostConn.metrics()
        let totalWireBytes = hostMetrics.bytesSent + clientMetrics.bytesSent
        let throughputMBps = (Double(totalWireBytes) / (1024.0 * 1024.0)) / elapsedSec
        let totalRekeys = hostConn.channel.sendRekeyCount + clientConn.channel.sendRekeyCount

        let sortedRTTs = frameRTTsMs.withLock { $0.sorted() }
        let p50 = percentile(sortedRTTs, p: 0.50)
        let p99 = percentile(sortedRTTs, p: 0.99)

        await clientConn.close()
        await hostConn.close()

        print(String(format: "pair handshake ms: %.2f", pairHandshakeMs))
        print(String(format: "handshake ms: %.2f", pinnedHandshakeMs))
        print("bytes: \(totalWireBytes)")
        print(String(format: "throughput MB/s: %.2f", throughputMBps))
        print(String(format: "p50 frame RTT: %.2f ms", p50))
        print(String(format: "p99 frame RTT: %.2f ms", p99))
        print("rekeys done: \(totalRekeys)")
        print("LOOPBACK OK")
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let clamped = min(1.0, max(0.0, p))
        let index = min(sorted.count - 1, Int(Double(sorted.count - 1) * clamped))
        return sorted[index]
    }

    /// Optional `--real-frame` path: NEVER requests Screen Recording permission.
    /// Only checks `CGPreflightScreenCaptureAccess()` and skips cleanly if false.
    private static func runOptionalRealFramePass(
        hostConn: PortholeConnection,
        clientConn: PortholeConnection
    ) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            print("screen recording not granted; skipped")
            return
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = shareable.displays.first else {
            print("no active display available; skipped")
            return
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = min(1920, display.width)
        config.height = min(1200, display.height)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = false

        let sampleBuffer = try await SCScreenshotManager.captureSampleBuffer(
            contentFilter: filter,
            configuration: config
        )
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            throw LoopbackRealFrameError.captureFailed("Missing CVImageBuffer")
        }

        let (formatInfo, framePacket) = try OneShotHEVCCodec.encodeSingleFrame(pixelBuffer: imageBuffer)
        try await hostConn.send(.videoFormat(formatInfo))
        try await hostConn.send(.videoFrame(framePacket))

        var receivedFormat: VideoFormatInfo?
        var receivedFrame: VideoFramePacket?
        while receivedFormat == nil || receivedFrame == nil {
            let msg = try await clientConn.receive()
            switch msg {
            case .videoFormat(let fmt):
                receivedFormat = fmt
            case .videoFrame(let pkt):
                receivedFrame = pkt
            default:
                break
            }
        }

        let decodedCGImage = try OneShotHEVCCodec.decodeSingleFrame(
            format: receivedFormat!,
            packet: receivedFrame!
        )

        let outputURL = resolveRepoRoot().appendingPathComponent("docs/loopback-frame.png")
        try writePNG(image: decodedCGImage, to: outputURL)
        print("real-frame saved: \(outputURL.path) (\(decodedCGImage.width)x\(decodedCGImage.height))")
    }

    private static func resolveRepoRoot() -> URL {
        var candidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<5 {
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("docs/SPEC.md").path) {
                return candidate
            }
            candidate.deleteLastPathComponent()
        }
        var sourceCandidate = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 {
            sourceCandidate.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: sourceCandidate.appendingPathComponent("docs/SPEC.md").path) {
                return sourceCandidate
            }
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    private static func writePNG(image: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw LoopbackRealFrameError.pngWriteFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw LoopbackRealFrameError.pngWriteFailed
        }
    }
}

enum LoopbackRealFrameError: Error, LocalizedError {
    case captureFailed(String)
    case encodeFailed(String)
    case decodeFailed(String)
    case pngWriteFailed

    var errorDescription: String? {
        switch self {
        case .captureFailed(let s): return "Capture failed: \(s)"
        case .encodeFailed(let s): return "HEVC encode failed: \(s)"
        case .decodeFailed(let s): return "HEVC decode failed: \(s)"
        case .pngWriteFailed: return "Failed writing PNG"
        }
    }
}

enum OneShotHEVCCodec {
    static func encodeSingleFrame(pixelBuffer: CVImageBuffer) throws -> (VideoFormatInfo, VideoFramePacket) {
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))

        let outputBox = Mutex<(VideoFormatInfo, VideoFramePacket)?>(nil)

        var session: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw LoopbackRealFrameError.encodeFailed("VTCompressionSessionCreate status=\(status)")
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(session)

        let frameProps: [CFString: Any] = [
            kVTEncodeFrameOptionKey_ForceKeyFrame: true
        ]
        var flagsOut = VTEncodeInfoFlags()
        let encStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: 0, timescale: 1_000_000),
            duration: .invalid,
            frameProperties: frameProps as CFDictionary,
            infoFlagsOut: &flagsOut
        ) { cbStatus, _, sampleBuffer in
            guard
                cbStatus == noErr,
                let sampleBuffer,
                let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
                let dataBuf = CMSampleBufferGetDataBuffer(sampleBuffer)
            else {
                return
            }

            var paramCount: Int = 0
            var nalHeaderLen: Int32 = 4
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmtDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &paramCount,
                nalUnitHeaderLengthOut: &nalHeaderLen
            )
            var paramSets: [Data] = []
            for idx in 0..<paramCount {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fmtDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    paramSets.append(Data(bytes: ptr, count: size))
                }
            }

            let totalLen = CMBlockBufferGetDataLength(dataBuf)
            var avcc = Data(count: totalLen)
            _ = avcc.withUnsafeMutableBytes { rawBuf in
                CMBlockBufferCopyDataBytes(
                    dataBuf,
                    atOffset: 0,
                    dataLength: totalLen,
                    destination: rawBuf.baseAddress!
                )
            }

            let fmt = VideoFormatInfo(
                codec: .hevc,
                width: Int(width),
                height: Int(height),
                parameterSets: paramSets,
                nalLengthHeaderBytes: Int(nalHeaderLen)
            )
            let pkt = VideoFramePacket(ptsMicroseconds: 0, isKeyframe: true, frameID: 9999, data: avcc)
            outputBox.withLock { $0 = (fmt, pkt) }
        }
        guard encStatus == noErr else {
            throw LoopbackRealFrameError.encodeFailed("Encode status=\(encStatus)")
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)

        guard let encoded = outputBox.withLock({ $0 }) else {
            throw LoopbackRealFrameError.encodeFailed("No compressed sample produced")
        }
        return encoded
    }

    static func decodeSingleFrame(format: VideoFormatInfo, packet: VideoFramePacket) throws -> CGImage {
        var fmtDesc: CMFormatDescription?
        let status: OSStatus = format.parameterSets.withUnsafeContiguousParameterSetPointers { pointers, sizes in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: format.parameterSets.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(format.nalLengthHeaderBytes),
                extensions: nil,
                formatDescriptionOut: &fmtDesc
            )
        }
        guard status == noErr, let fmtDesc else {
            throw LoopbackRealFrameError.decodeFailed("CMVideoFormatDescription status=\(status)")
        }

        var decompSession: VTDecompressionSession?
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA
        ]
        let dsStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fmtDesc,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &decompSession
        )
        guard dsStatus == noErr, let decompSession else {
            throw LoopbackRealFrameError.decodeFailed("VTDecompressionSessionCreate status=\(dsStatus)")
        }
        defer { VTDecompressionSessionInvalidate(decompSession) }

        var blockBuffer: CMBlockBuffer?
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: packet.data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: packet.data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard bbStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw LoopbackRealFrameError.decodeFailed("CMBlockBufferCreate status=\(bbStatus)")
        }
        _ = packet.data.withUnsafeBytes { rawBuf in
            CMBlockBufferReplaceDataBytes(
                with: rawBuf.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: packet.data.count
            )
        }

        var sampleSize = packet.data.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: packet.ptsMicroseconds, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleBuf: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmtDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuf
        )
        guard sbStatus == noErr, let sampleBuf else {
            throw LoopbackRealFrameError.decodeFailed("CMSampleBufferCreateReady status=\(sbStatus)")
        }

        let cgImageBox = Mutex<CGImage?>(nil)
        var infoFlags = VTDecodeInfoFlags()
        let decStatus = VTDecompressionSessionDecodeFrame(
            decompSession,
            sampleBuffer: sampleBuf,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else { return }
            let ciImage = CIImage(cvImageBuffer: imageBuffer)
            let context = CIContext()
            if let cg = context.createCGImage(ciImage, from: ciImage.extent) {
                cgImageBox.withLock { $0 = cg }
            }
        }
        guard decStatus == noErr else {
            throw LoopbackRealFrameError.decodeFailed("DecodeFrame status=\(decStatus)")
        }
        VTDecompressionSessionWaitForAsynchronousFrames(decompSession)

        guard let cgImage = cgImageBox.withLock({ $0 }) else {
            throw LoopbackRealFrameError.decodeFailed("No decoded CGImage produced")
        }
        return cgImage
    }
}

extension Array where Element == Data {
    func withUnsafeContiguousParameterSetPointers<R>(
        _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> R
    ) -> R {
        let sizes = self.map(\.count)
        var flat = Data()
        for item in self { flat.append(item) }
        return flat.withUnsafeBytes { rawBuf in
            let base = rawBuf.bindMemory(to: UInt8.self).baseAddress!
            var pointers: [UnsafePointer<UInt8>] = []
            var offset = 0
            for sz in sizes {
                pointers.append(base.advanced(by: offset))
                offset += sz
            }
            return pointers.withUnsafeBufferPointer { ptrBuf in
                sizes.withUnsafeBufferPointer { sizeBuf in
                    body(ptrBuf.baseAddress!, sizeBuf.baseAddress!)
                }
            }
        }
    }
}
