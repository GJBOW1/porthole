import Foundation
import PortholeCrypto

public enum PortholeProtocolError: Error, Equatable, LocalizedError, Sendable {
    case frameTooLarge(length: Int, maxAllowed: Int)
    case invalidControlJSON(String)
    case invalidBinaryVideoRecord(String)
    case unexpectedRecordType(RecordType)

    public var errorDescription: String? {
        switch self {
        case .frameTooLarge(let length, let maxAllowed):
            return "Frame length \(length) exceeds maximum \(maxAllowed) bytes"
        case .invalidControlJSON(let detail):
            return "Invalid control message JSON (\(detail))"
        case .invalidBinaryVideoRecord(let detail):
            return "Invalid binary video frame (\(detail))"
        case .unexpectedRecordType(let type):
            return "Unexpected record type (\(type.rawValue))"
        }
    }
}

public enum FrameCodec {
    public static let maxFrameBytes: Int = 4 * 1024 * 1024 // 4 MiB per SPEC §6.3

    public static func encode(_ payload: Data, maxBytes: Int = maxFrameBytes) throws -> Data {
        guard payload.count <= maxBytes else {
            throw PortholeProtocolError.frameTooLarge(length: payload.count, maxAllowed: maxBytes)
        }
        var out = Data(capacity: 4 + payload.count)
        out.appendUInt32BE(UInt32(payload.count))
        out.append(payload)
        return out
    }
}

/// Incremental 4-byte BE length-prefixed frame decoder (max 4 MiB) supporting split and merged TCP chunks.
public struct FrameDecoder: Sendable {
    public let maxFrameBytes: Int
    private var buffer = Data()
    private var readIndex: Int = 0

    public init(maxFrameBytes: Int = FrameCodec.maxFrameBytes) {
        self.maxFrameBytes = maxFrameBytes
    }

    public var bufferedByteCount: Int {
        buffer.count - readIndex
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        readIndex = 0
    }

    public mutating func push(_ chunk: Data) throws -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var frames: [Data] = []
        while bufferedByteCount >= 4 {
            let hStart = buffer.startIndex + readIndex
            let b0 = UInt32(buffer[hStart])
            let b1 = UInt32(buffer[hStart + 1])
            let b2 = UInt32(buffer[hStart + 2])
            let b3 = UInt32(buffer[hStart + 3])
            let length = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)

            if length > maxFrameBytes {
                reset()
                throw PortholeProtocolError.frameTooLarge(length: length, maxAllowed: maxFrameBytes)
            }

            guard bufferedByteCount >= 4 + length else {
                break
            }

            let payloadStart = hStart + 4
            let payloadEnd = payloadStart + length
            let payload = Data(buffer[payloadStart..<payloadEnd])
            frames.append(payload)
            readIndex += 4 + length
        }

        // Compact consumed prefix periodically to keep memory O(active bytes) and amortized O(1).
        if readIndex > 0 && (readIndex == buffer.count || readIndex >= 65_536) {
            if readIndex == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.count <= 262_144)
            } else {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + readIndex))
            }
            readIndex = 0
        }

        return frames
    }
}
