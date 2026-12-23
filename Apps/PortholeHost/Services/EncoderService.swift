import CoreMedia
import CoreVideo
import Foundation
import PortholeProtocol
import Synchronization
import VideoToolbox

/// Low-latency hardware VideoToolbox encoder (HEVC primary, H.264 fallback).
/// Caches the most recent `CVPixelBuffer` so `requestKeyframe()` immediately re-emits `VideoFormatInfo` + IDR
/// even when the desktop is completely static and `SCStream` is idle.
public final class EncoderService: @unchecked Sendable {
    private let encodeQueue = DispatchQueue(label: "com.greggbowen.porthole.encoder", qos: .userInteractive)

    private var session: VTCompressionSession?
    private var activeCodec: VideoCodecKind = .hevc
    private var currentWidth: Int32 = 0
    private var currentHeight: Int32 = 0
    private var lastSentFormat: VideoFormatInfo?
    private var frameCounter: UInt64 = 0
    private var displayGeneration: UInt64 = 0
    private var deferredKeyframePending: Bool = false
    private var cachedPixelBuffer: CVImageBuffer?
    private var lastEncodedPTS: CMTime = .zero
    private var lastEncodeUptime: TimeInterval = 0

    private let forceKeyframeFlag = Mutex<Bool>(true)
    private let bitrateMutex = Mutex<Int>(StreamQuality.medium.targetBitrateBps)
    private let encodingInFlight = Mutex<Int>(0)

    public var onEncodedFormat: (@Sendable (VideoFormatInfo) -> Void)?
    public var onEncodedFrame: (@Sendable (VideoFramePacket) -> Void)?

    public init() {}

    public func setTargetBitrate(_ bps: Int) {
        let clamped = max(1_000_000, min(25_000_000, bps))
        bitrateMutex.withLock { $0 = clamped }
        encodeQueue.async { [weak self] in
            guard let self, let session = self.session else { return }
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_AverageBitRate,
                value: clamped as CFNumber
            )
        }
    }

    /// Forces the next frame to be an IDR keyframe + format header, and immediately re-encodes
    /// the cached pixel buffer if `SCStream` is currently idle on a static screen.
    public func requestKeyframe() {
        forceKeyframeFlag.withLock { $0 = true }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.lastSentFormat = nil
            let now = ProcessInfo.processInfo.systemUptime
            if let cached = self.cachedPixelBuffer {
                if (now - self.lastEncodeUptime) >= 0.015 {
                    self.reencodeCachedBufferOnQueue(cached, now: now)
                } else if !self.deferredKeyframePending {
                    self.deferredKeyframePending = true
                    let scheduledGen = self.displayGeneration
                    self.encodeQueue.asyncAfter(deadline: .now() + 0.020) { [weak self] in
                        guard let self else { return }
                        self.deferredKeyframePending = false
                        guard self.displayGeneration == scheduledGen,
                              self.forceKeyframeFlag.withLock({ $0 }),
                              let latestCached = self.cachedPixelBuffer
                        else { return }
                        self.reencodeCachedBufferOnQueue(latestCached, now: ProcessInfo.processInfo.systemUptime)
                    }
                }
            }
        }
    }

    private func reencodeCachedBufferOnQueue(_ cached: CVImageBuffer, now: TimeInterval) {
        let syntheticPTS: CMTime
        if lastEncodedPTS.isNumeric {
            syntheticPTS = CMTimeAdd(lastEncodedPTS, CMTime(value: 1_000, timescale: 1_000_000))
        } else {
            syntheticPTS = CMTime(value: Int64(now * 1_000_000), timescale: 1_000_000)
        }
        encodePixelBufferOnQueue(cached, pts: syntheticPTS)
    }

    /// Clears cached frame state when switching displays so pixels from the old monitor aren't re-emitted.
    public func prepareForDisplaySwitch() {
        forceKeyframeFlag.withLock { $0 = true }
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.displayGeneration &+= 1
            self.deferredKeyframePending = false
            self.cachedPixelBuffer = nil
            self.lastSentFormat = nil
        }
    }

    public func encode(_ sample: CapturedFrameSample) {
        // Drop uncompressed capture frames before entering the encoder if hardware has >2 frames already in flight,
        // preventing latency accumulation without breaking the encoder's P-frame reference chain.
        let inFlight = encodingInFlight.withLock { $0 }
        if inFlight > 2 {
            return
        }
        let sb = sample.sampleBuffer
        encodeQueue.async { [weak self] in
            self?.encodeOnQueue(sb)
        }
    }

    public func stop() {
        encodeQueue.sync {
            displayGeneration &+= 1
            deferredKeyframePending = false
            if let session {
                VTCompressionSessionInvalidate(session)
                self.session = nil
            }
            cachedPixelBuffer = nil
            lastSentFormat = nil
            currentWidth = 0
            currentHeight = 0
            lastEncodedPTS = .zero
            lastEncodeUptime = 0
        }
    }

    private func encodeOnQueue(_ sampleBuffer: CMSampleBuffer) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        encodePixelBufferOnQueue(imageBuffer, pts: pts)
    }

    private func encodePixelBufferOnQueue(_ imageBuffer: CVImageBuffer, pts: CMTime) {
        let width = Int32(CVPixelBufferGetWidth(imageBuffer))
        let height = Int32(CVPixelBufferGetHeight(imageBuffer))
        guard width > 0, height > 0 else { return }

        cachedPixelBuffer = imageBuffer
        lastEncodeUptime = ProcessInfo.processInfo.systemUptime

        let monotonicPTS: CMTime
        if pts.isNumeric {
            if lastEncodedPTS.isNumeric && CMTimeCompare(pts, lastEncodedPTS) <= 0 {
                monotonicPTS = CMTimeAdd(lastEncodedPTS, CMTime(value: 1_000, timescale: 1_000_000))
            } else {
                monotonicPTS = pts
            }
        } else {
            monotonicPTS = CMTime(value: Int64(lastEncodeUptime * 1_000_000), timescale: 1_000_000)
        }
        lastEncodedPTS = monotonicPTS

        if session == nil || width != currentWidth || height != currentHeight {
            recreateSession(width: width, height: height)
        }
        guard let session else { return }

        let forceIDR = forceKeyframeFlag.withLock { flag -> Bool in
            let prev = flag
            flag = false
            return prev
        }

        var frameProperties: CFDictionary?
        if forceIDR {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }

        encodingInFlight.withLock { $0 += 1 }
        let generation = self.displayGeneration
        let codec = self.activeCodec
        var infoFlags = VTEncodeInfoFlags()

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: monotonicPTS,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: &infoFlags
        ) { [weak self] cbStatus, _, compressedSampleBuffer in
            guard let self else { return }
            self.encodingInFlight.withLock { $0 = max(0, $0 - 1) }
            guard cbStatus == noErr, let compressedSampleBuffer else { return }
            // Hop onto encodeQueue (async, never sync) so format/counter/generation state is strictly single-threaded.
            self.encodeQueue.async { [weak self] in
                guard let self,
                      self.displayGeneration == generation,
                      self.session != nil
                else { return }
                self.handleCompressedSample(compressedSampleBuffer, codec: codec)
            }
        }

        if status != noErr {
            encodingInFlight.withLock { $0 = max(0, $0 - 1) }
        }
    }

    private func recreateSession(width: Int32, height: Int32) {
        if let existing = session {
            VTCompressionSessionInvalidate(existing)
            session = nil
        }
        lastSentFormat = nil

        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        var created: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )

        if status == noErr, let created {
            activeCodec = .hevc
            configureSession(created, width: width, height: height)
            return
        }

        // Fallback to H.264 if HEVC creation fails
        status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        if status == noErr, let created {
            activeCodec = .h264
            configureSession(created, width: width, height: height)
        }
    }

    private func configureSession(_ s: VTCompressionSession, width: Int32, height: Int32) {
        let bitrate = bitrateMutex.withLock { $0 }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 120 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2.0 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(s)

        self.session = s
        self.currentWidth = width
        self.currentHeight = height
        self.forceKeyframeFlag.withLock { $0 = true }
    }

    private func handleCompressedSample(_ sampleBuffer: CMSampleBuffer, codec: VideoCodecKind) {
        guard
            let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
            let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else {
            return
        }

        let isKeyframe = Self.isSampleKeyframe(sampleBuffer)
        if let formatInfo = extractFormatInfo(from: fmtDesc, codec: codec) {
            if formatInfo != lastSentFormat || (isKeyframe && lastSentFormat == nil) {
                lastSentFormat = formatInfo
                onEncodedFormat?(formatInfo)
            }
        }

        let length = CMBlockBufferGetDataLength(dataBuffer)
        guard length > 0 else { return }
        var avcc = Data(count: length)
        let copyStatus = avcc.withUnsafeMutableBytes { rawBuf in
            CMBlockBufferCopyDataBytes(
                dataBuffer,
                atOffset: 0,
                dataLength: length,
                destination: rawBuf.baseAddress!
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros: Int64
        if pts.isNumeric {
            ptsMicros = Int64(CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value)
        } else {
            ptsMicros = 0
        }

        frameCounter &+= 1
        let packet = VideoFramePacket(
            ptsMicroseconds: ptsMicros,
            isKeyframe: isKeyframe,
            frameID: frameCounter,
            data: avcc
        )
        onEncodedFrame?(packet)
    }

    private func extractFormatInfo(from fmtDesc: CMFormatDescription, codec: VideoCodecKind) -> VideoFormatInfo? {
        let dims = CMVideoFormatDescriptionGetDimensions(fmtDesc)
        var count: Int = 0
        var nalHeaderLen: Int32 = 4

        switch codec {
        case .hevc:
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmtDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalHeaderLen
            ) == noErr, count > 0 else {
                return nil
            }
            var sets: [Data] = []
            for idx in 0..<count {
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
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
            return VideoFormatInfo(
                codec: .hevc,
                width: Int(dims.width),
                height: Int(dims.height),
                parameterSets: sets,
                nalLengthHeaderBytes: Int(nalHeaderLen)
            )

        case .h264:
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmtDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: &nalHeaderLen
            ) == noErr, count > 0 else {
                return nil
            }
            var sets: [Data] = []
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmtDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
            return VideoFormatInfo(
                codec: .h264,
                width: Int(dims.width),
                height: Int(dims.height),
                parameterSets: sets,
                nalLengthHeaderBytes: Int(nalHeaderLen)
            )
        }
    }

    private static func isSampleKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
            let first = attachments.first
        else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        return !notSync
    }
}
