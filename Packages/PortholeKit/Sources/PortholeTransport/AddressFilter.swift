import Darwin
import Foundation
import Network

public enum TailscaleAddressFilter {
    /// Checks whether a peer endpoint is allowed.
    /// When `tailscaleOnly` is true, permits ONLY:
    /// - Loopback (`127.0.0.0/8`, `::1`, `::ffff:127.0.0.0/104`)
    /// - Tailscale IPv4 (`100.64.0.0/10`)
    /// - Tailscale IPv6 (`fd7a:115c:a1e0::/48`)
    public static func isAllowed(endpoint: NWEndpoint, tailscaleOnly: Bool) -> Bool {
        guard tailscaleOnly else { return true }
        switch endpoint {
        case .hostPort(let host, _):
            return isAllowedHost(host)
        default:
            return false
        }
    }

    public static func isAllowedHost(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let v4):
            let bytes = [UInt8](v4.rawValue)
            return isAllowedIPv4Bytes(bytes)
        case .ipv6(let v6):
            let bytes = [UInt8](v6.rawValue)
            return isAllowedIPv6Bytes(bytes)
        case .name(let name, _):
            return isAllowedAddressString(name)
        @unknown default:
            return false
        }
    }

    public static func isTailscaleHost(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let v4):
            return isTailscaleIPv4Bytes([UInt8](v4.rawValue))
        case .ipv6(let v6):
            return isTailscaleIPv6Bytes([UInt8](v6.rawValue))
        case .name(let name, _):
            if name.lowercased().hasSuffix(".ts.net") { return true }
            return isTailscaleAddressString(name)
        @unknown default:
            return false
        }
    }

    public static func isAllowedAddressString(_ raw: String) -> Bool {
        let cleaned = stripScopeID(raw)
        if cleaned.lowercased() == "localhost" { return true }
        var addr4 = in_addr()
        if inet_pton(AF_INET, cleaned, &addr4) == 1 {
            let bytes = withUnsafeBytes(of: &addr4.s_addr) { Array($0) }
            return isAllowedIPv4Bytes(bytes)
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, cleaned, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            return isAllowedIPv6Bytes(bytes)
        }
        return false
    }

    public static func isTailscaleAddressString(_ raw: String) -> Bool {
        let cleaned = stripScopeID(raw)
        if cleaned.lowercased().hasSuffix(".ts.net") { return true }
        var addr4 = in_addr()
        if inet_pton(AF_INET, cleaned, &addr4) == 1 {
            let bytes = withUnsafeBytes(of: &addr4.s_addr) { Array($0) }
            return isTailscaleIPv4Bytes(bytes)
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, cleaned, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            return isTailscaleIPv6Bytes(bytes)
        }
        return false
    }

    public static func isAllowedIPv4Bytes(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        // Loopback 127.0.0.0/8
        if bytes[0] == 127 { return true }
        return isTailscaleIPv4Bytes(bytes)
    }

    public static func isTailscaleIPv4Bytes(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        // 100.64.0.0/10 => byte0 == 100, top 2 bits of byte1 == 0b01 (64...127)
        return bytes[0] == 100 && (bytes[1] & 0xC0) == 64
    }

    public static func isAllowedIPv6Bytes(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // ::1 loopback
        if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            return true
        }
        // IPv4-mapped ::ffff:a.b.c.d
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isAllowedIPv4Bytes(Array(bytes[12..<16]))
        }
        return isTailscaleIPv6Bytes(bytes)
    }

    public static func isTailscaleIPv6Bytes(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // IPv4-mapped Tailscale ::ffff:100.64.x.y
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isTailscaleIPv4Bytes(Array(bytes[12..<16]))
        }
        // fd7a:115c:a1e0::/48
        return bytes[0] == 0xFD
            && bytes[1] == 0x7A
            && bytes[2] == 0x11
            && bytes[3] == 0x5C
            && bytes[4] == 0xA1
            && bytes[5] == 0xE0
    }

    private static func stripScopeID(_ address: String) -> String {
        if let pct = address.firstIndex(of: "%") {
            return String(address[..<pct])
        }
        return address
    }
}
