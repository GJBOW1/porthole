import Foundation

/// Deterministic binary wire helpers used by Porthole Wire v1 handshake and records.
public struct WireReader: Sendable {
    private let data: Data
    public private(set) var offset: Int

    public init(_ data: Data) {
        self.data = data
        self.offset = 0
    }

    public var remainingCount: Int {
        data.count - offset
    }

    public var isAtEnd: Bool {
        offset >= data.count
    }

    public mutating func readBytes(_ count: Int, label: String) throws -> Data {
        guard count >= 0, offset + count <= data.count else {
            throw PortholeCryptoError.invalidWireFormat("Truncated \(label)")
        }
        let start = data.startIndex + offset
        let slice = Data(data[start..<(start + count)])
        offset += count
        return slice
    }

    public mutating func readUInt8(label: String) throws -> UInt8 {
        let bytes = try readBytes(1, label: label)
        return bytes[bytes.startIndex]
    }

    public mutating func readUInt16BE(label: String) throws -> UInt16 {
        let bytes = try readBytes(2, label: label)
        let b0 = UInt16(bytes[bytes.startIndex])
        let b1 = UInt16(bytes[bytes.startIndex + 1])
        return (b0 << 8) | b1
    }

    public mutating func readUInt32BE(label: String) throws -> UInt32 {
        let bytes = try readBytes(4, label: label)
        let s = bytes.startIndex
        return (UInt32(bytes[s]) << 24)
            | (UInt32(bytes[s + 1]) << 16)
            | (UInt32(bytes[s + 2]) << 8)
            | UInt32(bytes[s + 3])
    }

    public mutating func readUInt64BE(label: String) throws -> UInt64 {
        let bytes = try readBytes(8, label: label)
        let s = bytes.startIndex
        var result: UInt64 = 0
        for i in 0..<8 {
            result = (result << 8) | UInt64(bytes[s + i])
        }
        return result
    }

    public mutating func readLengthPrefixed16(label: String) throws -> Data {
        let length = Int(try readUInt16BE(label: "\(label).len"))
        return try readBytes(length, label: label)
    }
}

extension Data {
    public mutating func appendUInt8(_ value: UInt8) {
        append(value)
    }

    public mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    public mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    public mutating func appendUInt64BE(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }
}
