import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import PortholeProtocol
import VideoToolbox

public struct DisplaySamplePacket: @unchecked Sendable {
    public let sampleBuffer: CMSampleBuffer
    public let size: CGSize
}

/// Decodes inbound HEVC / H.264 AVCC frames via `VTDecompressionSession` and produces
/// display-immediately `CMSampleBuffer`s to feed `AVSampleBufferDisplayLayer`.
public final class VideoDecoderService: @unchecked Sendable {
    private let decodeQueue = DispatchQueue(label: "com.greggbowen.porthole.decoder", qos: .userInteractive)
    private var formatDescription: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?
    private var activeFormat: VideoFormatInfo?

    public var onDisplaySampleBuffer: (@Sendable (DisplaySamplePacket) -> Void)?
    public var onNeedsKeyframe: (@Sendable () -> Void)?

    public init() {}

    public func configure(with format: VideoFormatInfo) {
        decodeQueue.async { [weak self] in
            self?.configureOnQueue(format)
        }
    }

    public func decode(_ packet: VideoFramePacket) {
        decodeQueue.async { [weak self] in
            self?.decodeOnQueue(packet)
        }
    }

    public func reset() {
        decodeQueue.sync {
            if let session = decompressionSession {
                VTDecompressionSessionInvalidate(session)
                decompressionSession = nil
            }
            formatDescription = nil
            activeFormat = nil
        }
    }

    private func configureOnQueue(_ format: VideoFormatInfo) {
        guard format != activeFormat else { return }
        if let existing = decompressionSession {
            VTDecompressionSessionInvalidate(existing)
            decompressionSession = nil
        }

        var desc: CMFormatDescription?
        let status: OSStatus = withContiguousParameterPointers(format.parameterSets) { ptrs, sizes in
            switch format.codec {
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: format.parameterSets.count,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: Int32(format.nalLengthHeaderBytes),
                    extensions: nil,
                    formatDescriptionOut: &desc
                )
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: format.parameterSets.count,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: Int32(format.nalLengthHeaderBytes),
                    formatDescriptionOut: &desc
                )
            }
        }

        guard status == noErr, let videoDesc = desc else {
            onNeedsKeyframe?()
            return
        }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: videoDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let newSession else {
            onNeedsKeyframe?()
            return
        }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        self.formatDescription = videoDesc
        self.decompressionSession = newSession
        self.activeFormat = format
    }

    private func decodeOnQueue(_ packet: VideoFramePacket) {
        guard let fmtDesc = formatDescription, let session = decompressionSession else {
            onNeedsKeyframe?()
            return
        }
        guard !packet.data.isEmpty else { return }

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
        guard bbStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = packet.data.withUnsafeBytes { rawBuf in
            CMBlockBufferReplaceDataBytes(
                with: rawBuf.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: packet.data.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sampleSize = packet.data.count
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: packet.ptsMicroseconds, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )

        var compressedSample: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmtDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &compressedSample
        )
        guard sbStatus == noErr, let compressedSample else { return }

        var infoFlags = VTDecodeInfoFlags()
        let decStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: compressedSample,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, imageBuffer, presentationTimeStamp, _ in
            guard let self else { return }
            guard status == noErr, let imageBuffer else {
                self.onNeedsKeyframe?()
                return
            }
            if let displaySB = Self.makeDisplaySampleBuffer(pixelBuffer: imageBuffer, pts: presentationTimeStamp) {
                let size = CGSize(
                    width: CVPixelBufferGetWidth(imageBuffer),
                    height: CVPixelBufferGetHeight(imageBuffer)
                )
                self.onDisplaySampleBuffer?(DisplaySamplePacket(sampleBuffer: displaySB, size: size))
            }
        }

        if decStatus != noErr {
            onNeedsKeyframe?()
        }
    }

    private static func makeDisplaySampleBuffer(pixelBuffer: CVImageBuffer, pts: CMTime) -> CMSampleBuffer? {
        var unclmpDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &unclmpDesc
        ) == noErr, let unclmpDesc else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var outSB: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: unclmpDesc,
            sampleTiming: &timing,
            sampleBufferOut: &outSB
        ) == noErr, let outSB else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(outSB, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return outSB
    }

    private func withContiguousParameterPointers<R>(
        _ sets: [Data],
        _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> R
    ) -> R {
        let sizes = sets.map(\.count)
        var flat = Data()
        for item in sets { flat.append(item) }
        return flat.withUnsafeBytes { rawBuf in
            let base = rawBuf.bindMemory(to: UInt8.self).baseAddress!
            var ptrs: [UnsafePointer<UInt8>] = []
            var offset = 0
            for sz in sizes {
                ptrs.append(base.advanced(by: offset))
                offset += sz
            }
            return ptrs.withUnsafeBufferPointer { ptrBuf in
                sizes.withUnsafeBufferPointer { sizeBuf in
                    body(ptrBuf.baseAddress!, sizeBuf.baseAddress!)
                }
            }
        }
    }
}
