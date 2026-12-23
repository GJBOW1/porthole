import CryptoKit
import Foundation
import Testing
@testable import PortholeCrypto
@testable import PortholeProtocol

@Suite("PortholeProtocol Framing & Message Suite")
struct PortholeProtocolTests {

    @Test("FrameDecoder decodes split and merged chunks and rejects >4 MiB frames")
    func frameDecoderSplitMergedAndOversize() throws {
        let payloads: [Data] = [
            Data(),
            Data("short".utf8),
            Data((0..<1500).map { UInt8($0 & 0xFF) }),
            Data(repeating: 0x5A, count: 65_537)
        ]

        var stream = Data()
        for p in payloads {
            stream.append(try FrameCodec.encode(p))
        }

        // 1. Merged: single push decodes all frames at once
        var mergedDecoder = FrameDecoder()
        let mergedOut = try mergedDecoder.push(stream)
        #expect(mergedOut == payloads)
        #expect(mergedDecoder.bufferedByteCount == 0)

        // 2. Split: drip variable tiny chunk sizes (1, 2, 3, 7, 13 bytes) across header and payload boundaries
        var splitDecoder = FrameDecoder()
        var splitOut: [Data] = []
        let stepSizes = [1, 2, 3, 7, 13, 29, 64]
        var cursor = 0
        var stepIdx = 0
        while cursor < stream.count {
            let take = min(stepSizes[stepIdx % stepSizes.count], stream.count - cursor)
            let chunk = Data(stream[cursor..<(cursor + take)])
            splitOut.append(contentsOf: try splitDecoder.push(chunk))
            cursor += take
            stepIdx += 1
        }
        #expect(splitOut == payloads)
        #expect(splitDecoder.bufferedByteCount == 0)

        // 3. Oversize frame (> 4 MiB) rejected on encode AND decode
        #expect(throws: PortholeProtocolError.frameTooLarge(length: FrameCodec.maxFrameBytes + 1, maxAllowed: FrameCodec.maxFrameBytes)) {
            _ = try FrameCodec.encode(Data(count: FrameCodec.maxFrameBytes + 1))
        }

        var oversizeHeader = Data()
        let badLen = UInt32(FrameCodec.maxFrameBytes + 100)
        oversizeHeader.appendUInt32BE(badLen)
        oversizeHeader.append(contentsOf: [1, 2, 3, 4])

        var badDecoder = FrameDecoder()
        #expect(throws: PortholeProtocolError.frameTooLarge(length: Int(badLen), maxAllowed: FrameCodec.maxFrameBytes)) {
            _ = try badDecoder.push(oversizeHeader)
        }
    }

    @Test("All PortholeMessage control and binary video records round-trip through SecureChannel")
    func allMessagesRoundTrip() throws {
        let kA = SymmetricKey(size: .bits256)
        let kB = SymmetricKey(size: .bits256)
        let sender = SecureChannel(sendKey: kA, receiveKey: kB)
        let receiver = SecureChannel(sendKey: kB, receiveKey: kA)
        var decoder = FrameDecoder()

        let sampleMessages: [PortholeMessage] = [
            .videoFormat(VideoFormatInfo(
                codec: .hevc,
                width: 1920,
                height: 1200,
                parameterSets: [Data([0x40, 0x01]), Data([0x42, 0x01]), Data([0x44, 0x01])]
            )),
            .videoFrame(VideoFramePacket(
                ptsMicroseconds: 16_667,
                isKeyframe: true,
                frameID: 42,
                data: Data((0..<4096).map { UInt8($0 & 0xFF) })
            )),
            .frameAck(frameID: 42),
            .requestKeyframe,
            .viewport(width: 1179, height: 1400),
            .pointerMove(dx: 12.5, dy: -4.25),
            .pointerAbsolute(x: 0.42, y: 0.73),
            .mouseButton(button: .left, down: true),
            .mouseButton(button: .right, down: false),
            .scroll(dx: 0, dy: -24.0),
            .key(keyCode: 8, down: true, modifiers: [.command, .shift]),
            .text("Hello from Porthole dictation!"),
            .shortcut(keyCode: 21, modifiers: [.command, .shift]),
            .hotkeyHold(.wisprFlowPushToTalk, down: true),
            .hotkeyHold(.wisprFlowPushToTalk, down: false),
            .hotkeyStatus(.wisprFlowPushToTalk, status: .ready),
            .hotkeyStatus(.wisprFlowPushToTalk, status: .launching),
            .hotkeyStatus(.wisprFlowPushToTalk, status: .notInstalled),
            .hotkeyStatus(.wisprFlowPushToTalk, status: .needsAccessibility),
            .hotkeyStatus(.wisprFlowPushToTalk, status: .launchFailed),
            .command(.closeWindow),
            .command(.minimize),
            .command(.fullScreen),
            .command(.spotlight),
            .command(.missionControl),
            .command(.activateApp(bundleID: "com.apple.Safari")),
            .selectDisplay(displayID: 4),
            .cursorPosition(x: 0.625, y: 0.375),
            .hostState(HostStateSnapshot(
                frontApp: RunningAppInfo(name: "Safari", bundleID: "com.apple.Safari", isActive: true),
                runningApps: [
                    RunningAppInfo(name: "Safari", bundleID: "com.apple.Safari", isActive: true),
                    RunningAppInfo(name: "Notes", bundleID: "com.apple.Notes", isActive: false)
                ],
                cursorX: 0.5,
                cursorY: 0.25,
                displays: [
                    HostDisplayInfo(displayID: 1, name: "Built-in Retina Display", widthPoints: 1147, heightPoints: 745, isMain: false, isBuiltIn: true, isAwake: true),
                    HostDisplayInfo(displayID: 4, name: "LG Ultra HD", widthPoints: 1920, heightPoints: 1080, isMain: true, isBuiltIn: false, isAwake: true)
                ],
                activeDisplayID: 4,
                activeDisplayWidthPoints: 1920,
                activeDisplayHeightPoints: 1080
            )),
            .quality(.high),
            .sasConfirmation(confirmed: true),
            .ping(sequence: 7, timestampNanoseconds: 999_111),
            .pong(sequence: 7, timestampNanoseconds: 999_111),
            .bye(reason: "User disconnected")
        ]

        for msg in sampleMessages {
            let wireFrames = try PortholeRecordCoder.sealToFrames(msg, over: sender)
            var decodedMessages: [PortholeMessage] = []
            for wf in wireFrames {
                for rawRecord in try decoder.push(wf) {
                    if case .message(let recType, let pt) = try receiver.open(rawRecord) {
                        decodedMessages.append(try PortholeRecordCoder.decode(type: recType, plaintext: pt))
                    }
                }
            }
            #expect(decodedMessages == [msg])
        }
    }

    @Test("Left- and right-click down/up pairs encode and decode at the current cursor")
    func mouseClickDownUpPairsRoundTrip() throws {
        let kA = SymmetricKey(size: .bits256)
        let kB = SymmetricKey(size: .bits256)
        let sender = SecureChannel(sendKey: kA, receiveKey: kB)
        let receiver = SecureChannel(sendKey: kB, receiveKey: kA)
        var decoder = FrameDecoder()
        let clicks: [PortholeMessage] = [
            .mouseButton(button: .left, down: true),
            .mouseButton(button: .left, down: false),
            .mouseButton(button: .right, down: true),
            .mouseButton(button: .right, down: false),
        ]
        for msg in clicks {
            let wireFrames = try PortholeRecordCoder.sealToFrames(msg, over: sender)
            var decoded: [PortholeMessage] = []
            for wf in wireFrames {
                for rawRecord in try decoder.push(wf) {
                    if case .message(let recType, let pt) = try receiver.open(rawRecord) {
                        decoded.append(try PortholeRecordCoder.decode(type: recType, plaintext: pt))
                    }
                }
            }
            #expect(decoded == [msg])
        }
    }

    @Test("Legacy HostStateSnapshot JSON without multi-display fields decodes cleanly with safe defaults")
    func legacyHostStateSnapshotDecodesWithDefaults() throws {
        let legacyJSON = Data(#"{"frontApp":null,"runningApps":[],"cursorX":0.25,"cursorY":0.75}"#.utf8)
        let decoded = try JSONDecoder().decode(HostStateSnapshot.self, from: legacyJSON)
        #expect(decoded.cursorX == 0.25)
        #expect(decoded.cursorY == 0.75)
        #expect(decoded.displays.isEmpty)
        #expect(decoded.activeDisplayID == nil)
        #expect(decoded.activeDisplayWidthPoints == 1920)
        #expect(decoded.activeDisplayHeightPoints == 1080)
    }

    @Test("DisplaySelectionPolicy prioritizes preferred display, awake active/main display, and falls back to Built-in Retina")
    func displaySelectionPolicyPriorityAndFallback() {
        let builtIn = HostDisplayInfo(displayID: 1, name: "Built-in Retina Display", widthPoints: 1147, heightPoints: 745, isMain: false, isBuiltIn: true, isAwake: true)
        let lgMainAsleep = HostDisplayInfo(displayID: 4, name: "LG Ultra HD", widthPoints: 1920, heightPoints: 1080, isMain: true, isBuiltIn: false, isAwake: false)
        let odysseyAwake = HostDisplayInfo(displayID: 3, name: "Odyssey G5", widthPoints: 2560, heightPoints: 1440, isMain: false, isBuiltIn: false, isAwake: true)
        let displays = [lgMainAsleep, builtIn, odysseyAwake]

        // 1. Saved preferred display wins if connected
        #expect(DisplaySelectionPolicy.chooseDisplay(available: displays, preferredID: 3, activeWindowDisplayID: 1)?.displayID == 3)

        // 2. Disconnected preferred display falls back to active-window display if awake
        #expect(DisplaySelectionPolicy.chooseDisplay(available: displays, preferredID: 999, activeWindowDisplayID: 1)?.displayID == 1)

        // 3. When external main is asleep and no active window hint, prefers awake Built-in Retina over sleeping external
        #expect(DisplaySelectionPolicy.chooseDisplay(available: displays, preferredID: nil, activeWindowDisplayID: nil)?.displayID == 1)

        // 4. When all displays are asleep (pre-wake), prefers isMain first, then isBuiltIn
        let allAsleep = [
            lgMainAsleep,
            HostDisplayInfo(displayID: 1, name: "Built-in Retina Display", widthPoints: 1147, heightPoints: 745, isMain: false, isBuiltIn: true, isAwake: false),
            HostDisplayInfo(displayID: 3, name: "Odyssey G5", widthPoints: 2560, heightPoints: 1440, isMain: false, isBuiltIn: false, isAwake: false)
        ]
        #expect(DisplaySelectionPolicy.chooseDisplay(available: allAsleep, preferredID: nil, activeWindowDisplayID: nil)?.displayID == 4)

        // 5. Unresponsive external monitor falls back to Built-in Retina first
        #expect(DisplaySelectionPolicy.fallbackDisplay(afterUnresponsiveID: 4, available: allAsleep)?.displayID == 1)
    }

    @Test("TrackpadBallistics scales precision vs fast flicks smoothly and handles degenerate dt safely")
    func trackpadBallisticsCurveAndSafety() {
        let slowMove = TrackpadBallistics.accelerate(dx: 1.0, dy: 0.0, dtSeconds: 0.016, speed: .standard)
        #expect(slowMove.dx >= 1.0 && slowMove.dx <= 1.5)
        #expect(slowMove.dy == 0.0)

        let fastFlick = TrackpadBallistics.accelerate(dx: 24.0, dy: -12.0, dtSeconds: 0.008, speed: .standard)
        #expect(fastFlick.dx / 24.0 > 2.4)
        #expect(fastFlick.dx / 24.0 <= 4.2)

        let slowSetting = TrackpadBallistics.accelerate(dx: 12.0, dy: 0.0, dtSeconds: 0.008, speed: .slow)
        let fastSetting = TrackpadBallistics.accelerate(dx: 12.0, dy: 0.0, dtSeconds: 0.008, speed: .fast)
        #expect(fastSetting.dx > slowSetting.dx)

        for badDT in [0.0, -0.5, 10.0, Double.nan] {
            let res = TrackpadBallistics.accelerate(dx: 5.0, dy: -3.0, dtSeconds: badDT, speed: .standard)
            #expect(res.dx.isFinite && res.dy.isFinite)
            #expect(res.dx > 0 && res.dy < 0)
        }
    }

    @Test("CursorPredictor updates locally at 0ms, blocks rubber-banding during glide, and reconciles after settle")
    func cursorPredictorLocalGlideAndReconciliation() {
        var predictor = CursorPredictor(x: 0.5, y: 0.5, widthPoints: 1920, heightPoints: 1080)
        predictor.beginGlide(at: 10.0)
        predictor.moveLocal(dx: 192.0, dy: -108.0, at: 10.01)
        #expect(abs(predictor.x - 0.6) < 0.0001)
        #expect(abs(predictor.y - 0.4) < 0.0001)

        // Stale host cursor echo arriving mid-glide must NOT snap cursor back to 0.5
        predictor.reconcileHostCursor(x: 0.51, y: 0.49, at: 10.02)
        #expect(abs(predictor.x - 0.6) < 0.0001)

        predictor.endGlide(at: 10.10)
        // Within 120ms post-glide settle window, stale echo is still ignored
        predictor.reconcileHostCursor(x: 0.52, y: 0.48, at: 10.15)
        #expect(abs(predictor.x - 0.6) < 0.0001)

        // After settle window (>120ms), physical Mac mouse movement updates cursor cleanly
        predictor.reconcileHostCursor(x: 0.80, y: 0.20, at: 10.30)
        #expect(abs(predictor.x - 0.80) < 0.0001)
        #expect(abs(predictor.y - 0.20) < 0.0001)
    }

    @Test("AppWindowDisplayResolver picks frontmost main window display, handles straddling/off-Space windows, and ignores helper overlays")
    func appWindowDisplayResolverMultiMonitorCases() throws {
        // 3-monitor layout matching Built-in Retina (left), LG Ultra HD (center main), Odyssey G5 (right)
        let displays = [
            DisplayBoundsBox(displayID: 1, x: -1147, y: 335, width: 1147, height: 745),
            DisplayBoundsBox(displayID: 4, x: 0, y: 0, width: 1920, height: 1080),
            DisplayBoundsBox(displayID: 3, x: 1920, y: -180, width: 2560, height: 1440)
        ]

        // Windows ordered front-to-back as returned by CGWindowListCopyWindowInfo:
        let windows = [
            // PID 100 (Chrome): tiny 28x22 menu-bar / status-item window on main display (layer 25) -> MUST be ignored
            AppWindowCandidate(ownerPID: 100, layer: 25, alpha: 1.0, isOnScreen: true, x: 1700, y: 0, width: 28, height: 22),
            // PID 100 (Chrome): invisible 500x400 helper layer-0 window (alpha 0) on Built-in -> MUST be ignored
            AppWindowCandidate(ownerPID: 100, layer: 0, alpha: 0.0, isOnScreen: true, x: -900, y: 400, width: 500, height: 400),
            // PID 100 (Chrome): frontmost visible browser window on Odyssey G5 (id=3), slightly straddling 40pt onto LG (id=4)
            AppWindowCandidate(ownerPID: 100, layer: 0, alpha: 1.0, isOnScreen: true, x: 1880, y: 100, width: 1400, height: 900),
            // PID 100 (Chrome): older background browser window on Built-in Retina (id=1)
            AppWindowCandidate(ownerPID: 100, layer: 0, alpha: 1.0, isOnScreen: true, x: -1050, y: 380, width: 950, height: 650),

            // PID 200 (Hidden / Full-Screen Space Hermes Agent on Odyssey G5 id=3, preceded by AppKit's unmapped 0,580 500x500 placeholder on main display!)
            AppWindowCandidate(ownerPID: 200, layer: 0, alpha: 1.0, isOnScreen: false, x: 0, y: 580, width: 500, height: 500),
            AppWindowCandidate(ownerPID: 200, layer: 0, alpha: 1.0, isOnScreen: false, x: 2008, y: -72, width: 2472, height: 971),

            // PID 250 (Claude Desktop on Built-in Retina id=1 using layer=-1 for its visible main window, plus an off-screen 0,580 500x500 placeholder on main!)
            AppWindowCandidate(ownerPID: 250, layer: 0, alpha: 1.0, isOnScreen: false, x: 0, y: 580, width: 500, height: 500),
            AppWindowCandidate(ownerPID: 250, layer: -1, alpha: 1.0, isOnScreen: true, x: -1100, y: 360, width: 1050, height: 660),

            // PID 300 (Compact Calculator window 68x90 on LG Ultra HD id=4)
            AppWindowCandidate(ownerPID: 300, layer: 0, alpha: 1.0, isOnScreen: true, x: 400, y: 300, width: 68, height: 90)
        ]

        // 1. Chrome resolves to Odyssey G5 (id=3, where 1360x900 of its frontmost window lives) with cursor clamped inside display 3
        let chromePlacement = try #require(AppWindowDisplayResolver.resolve(forPID: 100, windows: windows, displays: displays))
        #expect(chromePlacement.displayID == 3)
        #expect(chromePlacement.centerX >= 1920 && chromePlacement.centerX <= 1920 + 2560)

        // 2. Hidden / other-Space app skips AppKit's unmapped (0,580 500x500) placeholder and resolves to Odyssey G5 (id=3)
        let hermesPlacement = try #require(AppWindowDisplayResolver.resolve(forPID: 200, windows: windows, displays: displays))
        #expect(hermesPlacement.displayID == 3)

        // 2b. Claude Desktop (layer = -1 on-screen window) resolves to Built-in Retina (id=1), not the off-screen placeholder
        let claudePlacement = try #require(AppWindowDisplayResolver.resolve(forPID: 250, windows: windows, displays: displays))
        #expect(claudePlacement.displayID == 1)

        // 3. Compact Calculator resolves to LG Ultra HD (id=4)
        let calcPlacement = try #require(AppWindowDisplayResolver.resolve(forPID: 300, windows: windows, displays: displays))
        #expect(calcPlacement.displayID == 4)

        // 4. Batch map resolves all four PIDs cleanly
        let map = AppWindowDisplayResolver.resolveAll(forPIDs: [100, 200, 250, 300, 999], windows: windows, displays: displays)
        #expect(map[100] == 3)
        #expect(map[200] == 3)
        #expect(map[250] == 1)
        #expect(map[300] == 4)
        #expect(map[999] == nil)

        // 5. Backward-compatible RunningAppInfo Codable (legacy JSON without displayID + new JSON with displayID)
        let legacyAppJSON = Data(#"{"name":"Safari","bundleID":"com.apple.Safari","isActive":true}"#.utf8)
        let legacyApp = try JSONDecoder().decode(RunningAppInfo.self, from: legacyAppJSON)
        #expect(legacyApp.displayID == nil)

        let displayApp = RunningAppInfo(name: "Safari", bundleID: "com.apple.Safari", isActive: true, displayID: 3)
        let roundTripped = try JSONDecoder().decode(RunningAppInfo.self, from: JSONEncoder().encode(displayApp))
        #expect(roundTripped.displayID == 3)
    }
}
