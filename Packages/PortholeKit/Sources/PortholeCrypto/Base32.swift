import Foundation

public enum Base32 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    public static func encode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var output: [UInt8] = []
        output.reserveCapacity((data.count * 8 + 4) / 5)

        var buffer: UInt32 = 0
        var bitsLeft = 0

        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bitsLeft += 8
            while bitsLeft >= 5 {
                bitsLeft -= 5
                let index = Int((buffer >> UInt32(bitsLeft)) & 0x1F)
                output.append(alphabet[index])
            }
        }

        if bitsLeft > 0 {
            let index = Int((buffer << UInt32(5 - bitsLeft)) & 0x1F)
            output.append(alphabet[index])
        }

        return String(decoding: output, as: UTF8.self)
    }

    public static func grouped(_ base32: String, groupSize: Int = 4, separator: String = " ") -> String {
        let normalized = normalize(base32)
        guard groupSize > 0, !normalized.isEmpty else { return normalized }
        var groups: [String] = []
        var index = normalized.startIndex
        while index < normalized.endIndex {
            let end = normalized.index(index, offsetBy: groupSize, limitedBy: normalized.endIndex) ?? normalized.endIndex
            groups.append(String(normalized[index..<end]))
            index = end
        }
        return groups.joined(separator: separator)
    }

    public static func normalize(_ input: String) -> String {
        var chars: [Character] = []
        chars.reserveCapacity(input.count)
        for ch in input.uppercased() {
            if ch == " " || ch == "-" || ch == "=" || ch == "\n" || ch == "\t" {
                continue
            }
            chars.append(ch)
        }
        return String(chars)
    }
}

public enum ZeroizableBuffer {
    /// Overwrites mutable Data bytes before releasing, reducing residual key material in heap buffers.
    public static func scrub(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            memset_s(base, rawBuffer.count, 0, rawBuffer.count)
        }
        data = Data()
    }
}
