import Foundation
import PortholeCrypto

public enum VideoCodecKind: String, Codable, Equatable, Sendable {
    case hevc
    case h264
}

public struct VideoFormatInfo: Codable, Equatable, Sendable {
    public var codec: VideoCodecKind
    public var width: Int
    public var height: Int
    /// Parameter sets in codec order: `[vps, sps, pps]` for HEVC or `[sps, pps]` for H.264.
    public var parameterSets: [Data]
    public var nalLengthHeaderBytes: Int

    public init(
        codec: VideoCodecKind,
        width: Int,
        height: Int,
        parameterSets: [Data],
        nalLengthHeaderBytes: Int = 4
    ) {
        self.codec = codec
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
        self.nalLengthHeaderBytes = nalLengthHeaderBytes
    }
}

public struct VideoFramePacket: Equatable, Sendable {
    /// Presentation timestamp in microseconds (`CMTimeScale` 1_000_000).
    public var ptsMicroseconds: Int64
    public var isKeyframe: Bool
    public var frameID: UInt64
    /// Length-prefixed AVCC/HVCC NAL payload.
    public var data: Data

    public init(ptsMicroseconds: Int64, isKeyframe: Bool, frameID: UInt64 = 0, data: Data) {
        self.ptsMicroseconds = ptsMicroseconds
        self.isKeyframe = isKeyframe
        self.frameID = frameID
        self.data = data
    }

    // Binary wire layout inside a `.video` record:
    // [8B ptsMicroseconds BE] [1B flags (bit0=isKeyframe)] [8B frameID BE] [AVCC bytes...]
    private static let binaryHeaderSize = 17

    public func binaryEncoded() -> Data {
        var out = Data(capacity: Self.binaryHeaderSize + data.count)
        out.appendUInt64BE(UInt64(bitPattern: ptsMicroseconds))
        out.appendUInt8(isKeyframe ? 0x01 : 0x00)
        out.appendUInt64BE(frameID)
        out.append(data)
        return out
    }

    public static func decodeBinary(_ raw: Data) throws -> VideoFramePacket {
        guard raw.count >= binaryHeaderSize else {
            throw PortholeProtocolError.invalidBinaryVideoRecord("Shorter than \(binaryHeaderSize)-byte video header")
        }
        var reader = WireReader(raw)
        let ptsBits = try reader.readUInt64BE(label: "pts")
        let flags = try reader.readUInt8(label: "flags")
        let frameID = try reader.readUInt64BE(label: "frameID")
        let payload = try reader.readBytes(reader.remainingCount, label: "videoData")
        return VideoFramePacket(
            ptsMicroseconds: Int64(bitPattern: ptsBits),
            isKeyframe: (flags & 0x01) != 0,
            frameID: frameID,
            data: payload
        )
    }
}

public enum MouseButtonKind: String, Codable, Equatable, Sendable {
    case left
    case right
    case middle
}

/// A hotkey the host holds down on the client's behalf while the client's button is held.
public enum HotkeyHoldKind: String, Codable, Equatable, Hashable, Sendable {
    /// Wispr Flow push-to-talk on the Mac (host picks the real keys; default Fn/Globe).
    case wisprFlowPushToTalk
}

/// Host → client: whether the host could act on a `hotkeyHold`.
public enum HotkeyHoldStatus: String, Codable, Equatable, Hashable, Sendable {
    /// The hotkey is held; the target app is running.
    case ready
    /// The target app wasn't running; the host is opening it.
    case launching
    /// The target app isn't installed on the Mac.
    case notInstalled
    /// Porthole Host lacks Accessibility permission, so it can't post the hotkey.
    case needsAccessibility
    /// The app was found but didn't start in time.
    case launchFailed
}

public struct KeyModifiers: OptionSet, Codable, Equatable, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let shift    = KeyModifiers(rawValue: 1 << 0)
    public static let control  = KeyModifiers(rawValue: 1 << 1)
    public static let option   = KeyModifiers(rawValue: 1 << 2)
    public static let command  = KeyModifiers(rawValue: 1 << 3)
    public static let function = KeyModifiers(rawValue: 1 << 4)
    public static let capsLock = KeyModifiers(rawValue: 1 << 5)
}

public enum HostCommand: Codable, Equatable, Hashable, Sendable {
    case closeWindow
    case minimize
    case fullScreen
    case spotlight
    case missionControl
    case activateApp(bundleID: String)
}

public struct RunningAppInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { bundleID }
    public var name: String
    public var bundleID: String
    public var isActive: Bool
    public var displayID: UInt32?

    public init(name: String, bundleID: String, isActive: Bool = false, displayID: UInt32? = nil) {
        self.name = name
        self.bundleID = bundleID
        self.isActive = isActive
        self.displayID = displayID
    }
}

public struct HostStateSnapshot: Codable, Equatable, Sendable {
    public var frontApp: RunningAppInfo?
    public var runningApps: [RunningAppInfo]
    public var cursorX: Double
    public var cursorY: Double
    public var displays: [HostDisplayInfo]
    public var activeDisplayID: UInt32?
    public var activeDisplayWidthPoints: Double
    public var activeDisplayHeightPoints: Double

    public init(
        frontApp: RunningAppInfo?,
        runningApps: [RunningAppInfo],
        cursorX: Double,
        cursorY: Double,
        displays: [HostDisplayInfo] = [],
        activeDisplayID: UInt32? = nil,
        activeDisplayWidthPoints: Double = 1920,
        activeDisplayHeightPoints: Double = 1080
    ) {
        self.frontApp = frontApp
        self.runningApps = runningApps
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.displays = displays
        self.activeDisplayID = activeDisplayID
        self.activeDisplayWidthPoints = activeDisplayWidthPoints
        self.activeDisplayHeightPoints = activeDisplayHeightPoints
    }

    private enum CodingKeys: String, CodingKey {
        case frontApp
        case runningApps
        case cursorX
        case cursorY
        case displays
        case activeDisplayID
        case activeDisplayWidthPoints
        case activeDisplayHeightPoints
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.frontApp = try c.decodeIfPresent(RunningAppInfo.self, forKey: .frontApp)
        self.runningApps = try c.decodeIfPresent([RunningAppInfo].self, forKey: .runningApps) ?? []
        self.cursorX = try c.decode(Double.self, forKey: .cursorX)
        self.cursorY = try c.decode(Double.self, forKey: .cursorY)
        self.displays = try c.decodeIfPresent([HostDisplayInfo].self, forKey: .displays) ?? []
        self.activeDisplayID = try c.decodeIfPresent(UInt32.self, forKey: .activeDisplayID)
        self.activeDisplayWidthPoints = try c.decodeIfPresent(Double.self, forKey: .activeDisplayWidthPoints) ?? 1920
        self.activeDisplayHeightPoints = try c.decodeIfPresent(Double.self, forKey: .activeDisplayHeightPoints) ?? 1080
    }
}

public enum StreamQuality: String, Codable, CaseIterable, Equatable, Sendable {
    case auto
    case low
    case medium
    case high

    public var targetBitrateBps: Int {
        switch self {
        case .low: return 3_000_000
        case .medium: return 8_000_000
        case .high: return 16_000_000
        case .auto: return 8_000_000
        }
    }

    public var displayTitle: String {
        switch self {
        case .auto: return "Auto"
        case .low: return "Low (3 Mbps)"
        case .medium: return "Medium (8 Mbps)"
        case .high: return "High (16 Mbps)"
        }
    }
}

/// Protocol messages carried inside `SecureChannel`.
/// `videoFrame` uses compact binary encoding on `.video` records; all control messages use `Codable` JSON on `.control` records,
/// and `ping`/`pong` can ride on `.heartbeatPing`/`.heartbeatPong` or `.control`.
public enum PortholeMessage: Equatable, Sendable {
    case videoFormat(VideoFormatInfo)
    case videoFrame(VideoFramePacket)
    case frameAck(frameID: UInt64)
    case requestKeyframe
    case viewport(width: Int, height: Int)
    case pointerMove(dx: Double, dy: Double)
    case pointerAbsolute(x: Double, y: Double)
    case mouseButton(button: MouseButtonKind, down: Bool)
    case scroll(dx: Double, dy: Double)
    case key(keyCode: UInt16, down: Bool, modifiers: KeyModifiers)
    case text(String)
    case shortcut(keyCode: UInt16, modifiers: KeyModifiers)
    /// `down: true` = begin holding the hotkey on the Mac; `down: false` = release it.
    case hotkeyHold(HotkeyHoldKind, down: Bool)
    case hotkeyStatus(HotkeyHoldKind, status: HotkeyHoldStatus)
    case command(HostCommand)
    case selectDisplay(displayID: UInt32)
    case cursorPosition(x: Double, y: Double)
    case hostState(HostStateSnapshot)
    case quality(StreamQuality)
    case sasConfirmation(confirmed: Bool)
    case ping(sequence: UInt64, timestampNanoseconds: UInt64)
    case pong(sequence: UInt64, timestampNanoseconds: UInt64)
    case bye(reason: String?)
}

private enum ControlEnvelope: Codable {
    case videoFormat(VideoFormatInfo)
    case frameAck(frameID: UInt64)
    case requestKeyframe
    case viewport(width: Int, height: Int)
    case pointerMove(dx: Double, dy: Double)
    case pointerAbsolute(x: Double, y: Double)
    case mouseButton(button: MouseButtonKind, down: Bool)
    case scroll(dx: Double, dy: Double)
    case key(keyCode: UInt16, down: Bool, modifiers: KeyModifiers)
    case text(String)
    case shortcut(keyCode: UInt16, modifiers: KeyModifiers)
    case hotkeyHold(HotkeyHoldKind, down: Bool)
    case hotkeyStatus(HotkeyHoldKind, status: HotkeyHoldStatus)
    case command(HostCommand)
    case selectDisplay(displayID: UInt32)
    case cursorPosition(x: Double, y: Double)
    case hostState(HostStateSnapshot)
    case quality(StreamQuality)
    case sasConfirmation(confirmed: Bool)
    case ping(sequence: UInt64, timestampNanoseconds: UInt64)
    case pong(sequence: UInt64, timestampNanoseconds: UInt64)
    case bye(reason: String?)
}

private struct HeartbeatPayload: Codable {
    var sequence: UInt64
    var timestampNanoseconds: UInt64
}

public enum PortholeRecordCoder {
    public static func encode(_ message: PortholeMessage) throws -> (RecordType, Data) {
        switch message {
        case .videoFrame(let frame):
            return (.video, frame.binaryEncoded())

        case .ping(let seq, let ts):
            let hb = try JSONEncoder().encode(HeartbeatPayload(sequence: seq, timestampNanoseconds: ts))
            return (.heartbeatPing, hb)

        case .pong(let seq, let ts):
            let hb = try JSONEncoder().encode(HeartbeatPayload(sequence: seq, timestampNanoseconds: ts))
            return (.heartbeatPong, hb)

        case .videoFormat(let fmt):
            return (.control, try encodeControl(.videoFormat(fmt)))
        case .frameAck(let id):
            return (.control, try encodeControl(.frameAck(frameID: id)))
        case .requestKeyframe:
            return (.control, try encodeControl(.requestKeyframe))
        case .viewport(let w, let h):
            return (.control, try encodeControl(.viewport(width: w, height: h)))
        case .pointerMove(let dx, let dy):
            return (.control, try encodeControl(.pointerMove(dx: dx, dy: dy)))
        case .pointerAbsolute(let x, let y):
            return (.control, try encodeControl(.pointerAbsolute(x: x, y: y)))
        case .mouseButton(let btn, let down):
            return (.control, try encodeControl(.mouseButton(button: btn, down: down)))
        case .scroll(let dx, let dy):
            return (.control, try encodeControl(.scroll(dx: dx, dy: dy)))
        case .key(let code, let down, let mods):
            return (.control, try encodeControl(.key(keyCode: code, down: down, modifiers: mods)))
        case .text(let str):
            return (.control, try encodeControl(.text(str)))
        case .shortcut(let code, let mods):
            return (.control, try encodeControl(.shortcut(keyCode: code, modifiers: mods)))
        case .hotkeyHold(let kind, let down):
            return (.control, try encodeControl(.hotkeyHold(kind, down: down)))
        case .hotkeyStatus(let kind, let status):
            return (.control, try encodeControl(.hotkeyStatus(kind, status: status)))
        case .command(let cmd):
            return (.control, try encodeControl(.command(cmd)))
        case .selectDisplay(let id):
            return (.control, try encodeControl(.selectDisplay(displayID: id)))
        case .cursorPosition(let x, let y):
            return (.control, try encodeControl(.cursorPosition(x: x, y: y)))
        case .hostState(let state):
            return (.control, try encodeControl(.hostState(state)))
        case .quality(let q):
            return (.control, try encodeControl(.quality(q)))
        case .sasConfirmation(let ok):
            return (.control, try encodeControl(.sasConfirmation(confirmed: ok)))
        case .bye(let reason):
            return (.control, try encodeControl(.bye(reason: reason)))
        }
    }

    public static func decode(type: RecordType, plaintext: Data) throws -> PortholeMessage {
        switch type {
        case .video:
            return .videoFrame(try VideoFramePacket.decodeBinary(plaintext))

        case .heartbeatPing:
            let hb = try decodeHeartbeat(plaintext)
            return .ping(sequence: hb.sequence, timestampNanoseconds: hb.timestampNanoseconds)

        case .heartbeatPong:
            let hb = try decodeHeartbeat(plaintext)
            return .pong(sequence: hb.sequence, timestampNanoseconds: hb.timestampNanoseconds)

        case .control:
            let env: ControlEnvelope
            do {
                env = try JSONDecoder().decode(ControlEnvelope.self, from: plaintext)
            } catch {
                throw PortholeProtocolError.invalidControlJSON(error.localizedDescription)
            }
            switch env {
            case .videoFormat(let fmt): return .videoFormat(fmt)
            case .frameAck(let id): return .frameAck(frameID: id)
            case .requestKeyframe: return .requestKeyframe
            case .viewport(let w, let h): return .viewport(width: w, height: h)
            case .pointerMove(let dx, let dy): return .pointerMove(dx: dx, dy: dy)
            case .pointerAbsolute(let x, let y): return .pointerAbsolute(x: x, y: y)
            case .mouseButton(let btn, let down): return .mouseButton(button: btn, down: down)
            case .scroll(let dx, let dy): return .scroll(dx: dx, dy: dy)
            case .key(let c, let down, let mods): return .key(keyCode: c, down: down, modifiers: mods)
            case .text(let s): return .text(s)
            case .shortcut(let c, let mods): return .shortcut(keyCode: c, modifiers: mods)
            case .hotkeyHold(let kind, let down): return .hotkeyHold(kind, down: down)
            case .hotkeyStatus(let kind, let status): return .hotkeyStatus(kind, status: status)
            case .command(let cmd): return .command(cmd)
            case .selectDisplay(let id): return .selectDisplay(displayID: id)
            case .cursorPosition(let x, let y): return .cursorPosition(x: x, y: y)
            case .hostState(let state): return .hostState(state)
            case .quality(let q): return .quality(q)
            case .sasConfirmation(let ok): return .sasConfirmation(confirmed: ok)
            case .ping(let s, let t): return .ping(sequence: s, timestampNanoseconds: t)
            case .pong(let s, let t): return .pong(sequence: s, timestampNanoseconds: t)
            case .bye(let r): return .bye(reason: r)
            }

        default:
            throw PortholeProtocolError.unexpectedRecordType(type)
        }
    }

    /// Seals and length-prefixes a `PortholeMessage` into wire frames ready for TCP transmission.
    public static func sealToFrames(_ message: PortholeMessage, over channel: SecureChannel) throws -> [Data] {
        let (recordType, plaintext) = try encode(message)
        let records = try channel.seal(type: recordType, plaintext: plaintext)
        return try records.map { try FrameCodec.encode($0) }
    }

    private static func encodeControl(_ env: ControlEnvelope) throws -> Data {
        try JSONEncoder().encode(env)
    }

    private static func decodeHeartbeat(_ data: Data) throws -> HeartbeatPayload {
        do {
            return try JSONDecoder().decode(HeartbeatPayload.self, from: data)
        } catch {
            throw PortholeProtocolError.invalidControlJSON("Invalid heartbeat payload")
        }
    }
}
