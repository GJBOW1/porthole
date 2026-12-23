import PortholeProtocol
import SwiftUI
import UIKit

/// Fused full Mac keyboard + multi-touch trackpad surface on a dark concentric deck per SPEC §2.2 & §7.
struct MacKeyboardSurface: View {
    @Bindable var session: ActiveClientSession
    let compactPhoneLayout: Bool
    var trackpadSpeed: TrackpadSpeed = .standard
    let hapticsEnabled: Bool
    let recordingHandler: ((UInt16, KeyModifiers) -> Void)?

    @State private var showingNumbersLayer: Bool = false
    @State private var latchedModifiers: KeyModifiers = []
    @State private var lockedModifiers: KeyModifiers = []
    @State private var lastModifierTapTime: [KeyModifiers: TimeInterval] = [:]
    @State private var poppedKeyID: String? = nil
    @State private var isSlidingTrackpad: Bool = false
    @State private var isDraggingHold: Bool = false
    @State private var lastTrackpadSwipeEndTime: TimeInterval = 0
    @Environment(\.openURL) private var openURL

    private let deckCornerRadius: CGFloat = 18
    private let keyCornerRadius: CGFloat = 7

    var activeModifiers: KeyModifiers {
        latchedModifiers.union(lockedModifiers)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(red: 0.07, green: 0.08, blue: 0.11)

            if session.inputMode == .iosKeyboard && recordingHandler == nil {
                iosSystemKeyboardSurface
            } else {
                macDeckWithTrackpadOverlay
            }

            if session.dictation.isRecording || session.dictation.statusMessage != nil {
                dictationBanner
                    .padding(.top, 6)
            }
        }
        // Keep hardware-like key labels immune to Dynamic Type scaling per SPEC §7
        .dynamicTypeSize(.medium)
    }

    private var macDeckWithTrackpadOverlay: some View {
        GeometryReader { geo in
            let rows = compactPhoneLayout
                ? MacKeyCatalog.compactPhoneRows(showingNumbersLayer: showingNumbersLayer)
                : MacKeyCatalog.fullMacRows()
            let keyFadeOpacity: Double = {
                if session.inputMode == .mouse { return 0.18 }
                if isSlidingTrackpad || isDraggingHold { return 0.22 }
                return 1.0
            }()

            ZStack {
                VStack(spacing: 5) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        keyRow(row, totalWidth: geo.size.width - 12)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .opacity(keyFadeOpacity)
                .animation(.easeOut(duration: 0.12), value: keyFadeOpacity)

                // Multi-touch overlay handling 1-finger glide, hold-drag, 2-finger scroll, 2-finger right-click,
                // swipe-down-to-hide, and delegating stationary taps to hit-tested keys!
                MultiTouchSurfaceOverlay(
                    mode: recordingHandler != nil ? .keyboard : session.inputMode,
                    onTapAtPoint: { point in
                        handleTap(at: point, in: geo.size, rows: rows)
                    },
                    onPointerGlideBegan: {
                        isSlidingTrackpad = true
                        session.beginLocalPointerGlide()
                    },
                    onPointerDelta: { dx, dy, dt in
                        if !isSlidingTrackpad {
                            isSlidingTrackpad = true
                            session.beginLocalPointerGlide()
                        }
                        session.movePointerBallistic(
                            rawDX: dx,
                            rawDY: dy,
                            dtSeconds: dt,
                            speed: trackpadSpeed
                        )
                    },
                    onPointerGlideEnded: {
                        isSlidingTrackpad = false
                        session.endLocalPointerGlide()
                        lastTrackpadSwipeEndTime = ProcessInfo.processInfo.systemUptime
                    },
                    onHoldDragBegan: { point in
                        // Check if user is holding the green mic key for push-to-talk!
                        if let hit = hitTestKey(at: point, in: geo.size, rows: rows), case .mouseClick = hit.spec.role {
                            return false   // holding a click key does nothing special
                        }
                        if let hit = hitTestKey(at: point, in: geo.size, rows: rows), hit.spec.role == .microphone {
                            session.dictation.beginPushToTalk()   // the controller plays the start/stop haptics
                            return false
                        }
                        isDraggingHold = true
                        session.beginLocalPointerGlide()
                        if hapticsEnabled { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
                        session.send(.mouseButton(button: .left, down: true))
                        return true
                    },
                    onHoldDragEnded: { wasPointerDrag in
                        if wasPointerDrag {
                            isDraggingHold = false
                            session.endLocalPointerGlide()
                            session.send(.mouseButton(button: .left, down: false))
                        } else {
                            session.dictation.endPushToTalk()
                        }
                    },
                    onTwoFingerScroll: { dx, dy in
                        session.send(.scroll(dx: dx, dy: dy))
                    },
                    onTwoFingerRightClick: {
                        if hapticsEnabled { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                        session.send(.mouseButton(button: .right, down: true))
                        session.send(.mouseButton(button: .right, down: false))
                    },
                    onSwipeDownHideKeyboard: {
                        guard recordingHandler == nil else { return }
                        withAnimation(.snappy(duration: 0.22)) {
                            session.isKeyboardHidden = true
                        }
                    }
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: deckCornerRadius, style: .continuous))
    }

    private func keyRow(_ row: [MacKeySpec], totalWidth: CGFloat) -> some View {
        let spacing: CGFloat = 4
        let totalUnits = row.reduce(0.0) { $0 + $1.relativeWidth }
        let usableW = max(10, totalWidth - spacing * CGFloat(max(0, row.count - 1)))

        return HStack(spacing: spacing) {
            ForEach(row) { spec in
                let w = usableW * CGFloat(spec.relativeWidth / totalUnits)
                keyCapView(spec)
                    .frame(width: max(18, w))
                    .frame(maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func keyCapView(_ spec: MacKeySpec) -> some View {
        let isPopped = (poppedKeyID == spec.id)

        switch spec.role {
        case .microphone:
            let active = session.dictation.isRecording
            RoundedRectangle(cornerRadius: keyCornerRadius, style: .continuous)
                .fill(active ? Color.green : Color.green.opacity(0.82))
                .overlay {
                    Image(systemName: active ? "waveform" : "mic.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .scaleEffect(isPopped ? 1.08 : 1.0)

        case .mouseClick(let button):
            let isLeft = (button == .left)
            RoundedRectangle(cornerRadius: keyCornerRadius, style: .continuous)
                .fill(isPopped ? Color.accentColor.opacity(0.7) : Color.accentColor.opacity(0.32))
                .overlay {
                    VStack(spacing: 1) {
                        Image(systemName: isLeft ? "cursorarrow.click" : "contextualmenu.and.cursorarrow")
                            .font(.system(size: compactPhoneLayout ? 11 : 12, weight: .semibold))
                        if !compactPhoneLayout {
                            Text(isLeft ? "left" : "right")
                                .font(.system(size: 9, weight: .medium))
                        }
                    }
                    .foregroundStyle(.white)
                }
                .scaleEffect(isPopped ? 1.08 : 1.0)
                .accessibilityLabel(isLeft ? "Left Click" : "Right Click")

        case .arrowCluster:
            HStack(spacing: 2) {
                miniArrowCap("◀")
                VStack(spacing: 2) {
                    miniArrowCap("▲")
                    miniArrowCap("▼")
                }
                miniArrowCap("▶")
            }

        case .modifier(let label, let symbol, let flag, _):
            let isLocked = lockedModifiers.contains(flag)
            let isLatched = latchedModifiers.contains(flag)
            RoundedRectangle(cornerRadius: keyCornerRadius, style: .continuous)
                .fill((isLocked || isLatched) ? Color.accentColor.opacity(0.88) : Color.white.opacity(0.11))
                .overlay {
                    VStack(spacing: 1) {
                        Image(systemName: isLocked ? "lock.fill" : symbol)
                            .font(.system(size: 10, weight: .semibold))
                        if !compactPhoneLayout {
                            Text(label)
                                .font(.system(size: 9, weight: .medium))
                        }
                    }
                    .foregroundStyle(.white)
                }
                .scaleEffect(isPopped ? 1.08 : 1.0)

        case .layerToggle(let label):
            RoundedRectangle(cornerRadius: keyCornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.14))
                .overlay {
                    Text(label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .scaleEffect(isPopped ? 1.08 : 1.0)

        case .action(let label, let symbol, _):
            RoundedRectangle(cornerRadius: keyCornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.11))
                .overlay {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                    } else {
                        Text(label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white)
                    }
                }
                .scaleEffect(isPopped ? 1.08 : 1.0)

        case .character(let primary, let shifted, _):
            let showShifted = activeModifiers.contains(.shift) || activeModifiers.contains(.capsLock)
            RoundedRectangle(cornerRadius: keyCornerRadius, style: .continuous)
                .fill(isPopped ? Color.white.opacity(0.34) : Color.white.opacity(0.15))
                .overlay {
                    Text(showShifted ? (shifted ?? primary.uppercased()) : primary)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(.white)
                }
                .scaleEffect(isPopped ? 1.12 : 1.0)
                .offset(y: isPopped ? -4 : 0)
        }
    }

    private func miniArrowCap(_ glyph: String) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.white.opacity(0.12))
            .overlay {
                Text(glyph)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
            }
    }

    private var iosSystemKeyboardSurface: some View {
        VStack(spacing: 8) {
            HStack {
                Label("iOS System Keyboard + Trackpad Deck", systemImage: "globe")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Button("Mac Keys") {
                    session.inputMode = .auto
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .tint(.white)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            IOSKeyboardResponderField(
                onInsertText: { typedText in
                    session.send(.text(typedText))
                },
                onBackspace: {
                    session.send(.key(keyCode: 51, down: true, modifiers: []))
                    session.send(.key(keyCode: 51, down: false, modifiers: []))
                },
                onReturn: {
                    session.send(.key(keyCode: 36, down: true, modifiers: []))
                    session.send(.key(keyCode: 36, down: false, modifiers: []))
                },
                onLeftClick: { sendClick(.left) },
                onRightClick: { sendClick(.right) },
                hapticsEnabled: hapticsEnabled
            )
            .frame(height: 36)
            .padding(.horizontal, 14)

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay {
                        Text("Trackpad — slide to move, tap to click, two fingers to scroll")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.35))
                    }

                MultiTouchSurfaceOverlay(
                    mode: .mouse,
                    onTapAtPoint: { _ in
                        if hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                        session.send(.mouseButton(button: .left, down: true))
                        session.send(.mouseButton(button: .left, down: false))
                    },
                    onPointerGlideBegan: {
                        session.beginLocalPointerGlide()
                    },
                    onPointerDelta: { dx, dy, dt in
                        session.movePointerBallistic(
                            rawDX: dx,
                            rawDY: dy,
                            dtSeconds: dt,
                            speed: trackpadSpeed
                        )
                    },
                    onPointerGlideEnded: {
                        session.endLocalPointerGlide()
                    },
                    onHoldDragBegan: { _ in
                        session.beginLocalPointerGlide()
                        if hapticsEnabled { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
                        session.send(.mouseButton(button: .left, down: true))
                        return true
                    },
                    onHoldDragEnded: { _ in
                        session.endLocalPointerGlide()
                        session.send(.mouseButton(button: .left, down: false))
                    },
                    onTwoFingerScroll: { dx, dy in
                        session.send(.scroll(dx: dx, dy: dy))
                    },
                    onTwoFingerRightClick: {
                        if hapticsEnabled { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                        session.send(.mouseButton(button: .right, down: true))
                        session.send(.mouseButton(button: .right, down: false))
                    },
                    onSwipeDownHideKeyboard: {
                        withAnimation(.snappy(duration: 0.22)) {
                            session.isKeyboardHidden = true
                        }
                    }
                )
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
    }


    private func sendClick(_ button: MouseButtonKind) {
        if hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        session.send(.mouseButton(button: button, down: true))
        session.send(.mouseButton(button: button, down: false))
    }

    private var dictationBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: session.dictation.isRecording ? "mic.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(session.dictation.isRecording ? .green : .orange)
                .font(.title3)

            Text(session.dictation.bannerText)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(1)

            Spacer()

            if session.dictation.isRecording && session.dictation.isUsingWisprOnMac {
                Button("iPhone Mic") {
                    session.dictation.switchToPhoneMic()
                }
                .font(.caption2)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityHint("Listen with this iPhone instead of the Mac's microphone")
            } else if session.dictation.isRecording && session.dictation.canSwitchBackToWispr {
                Button("Use Mac") {
                    session.dictation.switchBackToWispr()
                }
                .font(.caption2)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityHint("Use Wispr Flow on the Mac for the next dictation")
            }

            if session.dictation.isRecording {
                Button("Done") {
                    session.dictation.stopAndCommit()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.mini)
            } else if session.dictation.needsOpenSettings {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            } else {
                Button("Dismiss") {
                    session.dictation.cancel()
                }
                .font(.caption2)
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal, 14)
    }

    private struct HitResult {
        var spec: MacKeySpec
        var localFractionX: CGFloat
        var localFractionY: CGFloat
    }

    private func hitTestKey(at point: CGPoint, in size: CGSize, rows: [[MacKeySpec]]) -> HitResult? {
        let padX: CGFloat = 6
        let padY: CGFloat = 6
        let rowSpacing: CGFloat = 5
        let colSpacing: CGFloat = 4
        let innerH = max(1, size.height - padY * 2 - rowSpacing * CGFloat(max(0, rows.count - 1)))
        let rowH = innerH / CGFloat(max(1, rows.count))

        let relY = point.y - padY
        guard relY >= 0 else { return nil }
        let rowIdx = min(rows.count - 1, max(0, Int(relY / (rowH + rowSpacing))))
        let rowTop = CGFloat(rowIdx) * (rowH + rowSpacing)
        let fracY = min(1, max(0, (relY - rowTop) / max(1, rowH)))

        let row = rows[rowIdx]
        let totalUnits = row.reduce(0.0) { $0 + $1.relativeWidth }
        let innerW = max(1, size.width - padX * 2 - colSpacing * CGFloat(max(0, row.count - 1)))

        var xCursor = padX
        for spec in row {
            let w = innerW * CGFloat(spec.relativeWidth / totalUnits)
            if point.x <= xCursor + w + colSpacing * 0.5 {
                let fracX = min(1, max(0, (point.x - xCursor) / max(1, w)))
                return HitResult(spec: spec, localFractionX: fracX, localFractionY: fracY)
            }
            xCursor += w + colSpacing
        }
        if let last = row.last {
            return HitResult(spec: last, localFractionX: 0.5, localFractionY: fracY)
        }
        return nil
    }

    private func handleTap(at point: CGPoint, in size: CGSize, rows: [[MacKeySpec]]) {
        let now = ProcessInfo.processInfo.systemUptime

        // Left/Right Click keys always click with their own button at the current cursor,
        // even right after a trackpad glide (which would otherwise turn any tap into a left click).
        if recordingHandler == nil,
           let hit = hitTestKey(at: point, in: size, rows: rows),
           case .mouseClick(let button) = hit.spec.role {
            triggerPop(id: hit.spec.id)
            sendClick(button)   // sendClick plays the haptic
            lastTrackpadSwipeEndTime = 0
            return
        }

        // SPEC §2.2: In Mouse mode, or immediately after a trackpad glide (within 0.65s), a stationary tap clicks where the pointer is!
        if recordingHandler == nil {
            if session.inputMode == .mouse || (session.inputMode == .auto && (now - lastTrackpadSwipeEndTime) < 0.65) {
                if hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                session.send(.mouseButton(button: .left, down: true))
                session.send(.mouseButton(button: .left, down: false))
                lastTrackpadSwipeEndTime = 0
                return
            }
        }

        guard let hit = hitTestKey(at: point, in: size, rows: rows) else { return }
        triggerPop(id: hit.spec.id)
        if hit.spec.role != .microphone, hapticsEnabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() }

        switch hit.spec.role {
        case .microphone:
            session.dictation.toggleHandsFree()

        case .mouseClick:
            break   // handled above (not while recording a shortcut)

        case .layerToggle:
            showingNumbersLayer.toggle()

        case .modifier(_, _, let flag, _):
            toggleModifier(flag, at: now)

        case .arrowCluster:
            let code: UInt16
            if hit.localFractionX < 0.33 {
                code = 123 // Left
            } else if hit.localFractionX > 0.67 {
                code = 124 // Right
            } else if hit.localFractionY < 0.5 {
                code = 126 // Up
            } else {
                code = 125 // Down
            }
            emitKeyTap(keyCode: code)

        case .action(_, _, let keyCode):
            emitKeyTap(keyCode: keyCode)

        case .character(_, _, let keyCode):
            emitKeyTap(keyCode: keyCode)
        }
    }

    private func toggleModifier(_ flag: KeyModifiers, at now: TimeInterval) {
        if lockedModifiers.contains(flag) {
            lockedModifiers.remove(flag)
            latchedModifiers.remove(flag)
            return
        }
        if let prev = lastModifierTapTime[flag], (now - prev) < 0.38 {
            // Double-tap locks modifier!
            latchedModifiers.remove(flag)
            lockedModifiers.insert(flag)
            lastModifierTapTime[flag] = nil
            return
        }
        lastModifierTapTime[flag] = now
        if latchedModifiers.contains(flag) {
            latchedModifiers.remove(flag)
        } else {
            latchedModifiers.insert(flag)
        }
    }

    private func emitKeyTap(keyCode: UInt16) {
        let mods = activeModifiers
        latchedModifiers = []

        if let recorder = recordingHandler {
            recorder(keyCode, mods)
            return
        }

        session.send(.key(keyCode: keyCode, down: true, modifiers: mods))
        session.send(.key(keyCode: keyCode, down: false, modifiers: mods))
    }

    private func triggerPop(id: String) {
        poppedKeyID = id
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 110_000_000)
            if poppedKeyID == id {
                poppedKeyID = nil
            }
        }
    }
}

/// Multi-touch UIView handling fused keyboard taps, 1-finger trackpad slide, hold-to-drag,
/// 2-finger scroll, 2-finger tap right-click, and swipe-down keyboard hide.
private struct MultiTouchSurfaceOverlay: UIViewRepresentable {
    let mode: SurfaceInputMode
    let onTapAtPoint: (CGPoint) -> Void
    let onPointerGlideBegan: () -> Void
    let onPointerDelta: (Double, Double, Double) -> Void
    let onPointerGlideEnded: () -> Void
    let onHoldDragBegan: (CGPoint) -> Bool
    let onHoldDragEnded: (Bool) -> Void
    let onTwoFingerScroll: (Double, Double) -> Void
    let onTwoFingerRightClick: () -> Void
    let onSwipeDownHideKeyboard: () -> Void

    final class TouchPadView: UIView {
        var mode: SurfaceInputMode = .auto
        var onTapAtPoint: ((CGPoint) -> Void)?
        var onPointerGlideBegan: (() -> Void)?
        var onPointerDelta: ((Double, Double, Double) -> Void)?
        var onPointerGlideEnded: (() -> Void)?
        var onHoldDragBegan: ((CGPoint) -> Bool)?
        var onHoldDragEnded: ((Bool) -> Void)?
        var onTwoFingerScroll: ((Double, Double) -> Void)?
        var onTwoFingerRightClick: (() -> Void)?
        var onSwipeDownHideKeyboard: (() -> Void)?

        private var activeTouches: [UITouch: CGPoint] = [:]
        private var touchTimestamps: [UITouch: TimeInterval] = [:]
        private var startPoint: CGPoint = .zero
        private var touchStartTime: TimeInterval = 0
        private var maxTouchCount: Int = 0
        private var didSlideSingleFinger = false
        private var canTriggerTopHideSwipe = false
        private var didTriggerHideSwipe = false
        private var didScrollTwoFingers = false
        private var isHoldActive = false
        private var holdIsPointerDrag = false
        private var holdTimer: Timer?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches {
                activeTouches[t] = t.preciseLocation(in: self)
                touchTimestamps[t] = t.timestamp
            }
            maxTouchCount = max(maxTouchCount, activeTouches.count)

            if activeTouches.count == 1, let first = touches.first {
                let pt = first.preciseLocation(in: self)
                startPoint = pt
                touchStartTime = ProcessInfo.processInfo.systemUptime
                didSlideSingleFinger = false
                canTriggerTopHideSwipe = (pt.y < 28)
                didTriggerHideSwipe = false
                didScrollTwoFingers = false
                scheduleHoldTimer(at: pt)
            } else if activeTouches.count >= 2 {
                cancelHoldTimer()
                canTriggerTopHideSwipe = false
                endSingleFingerGlideIfNeeded()
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if activeTouches.count >= 2 {
                cancelHoldTimer()
                canTriggerTopHideSwipe = false
                endSingleFingerGlideIfNeeded()
                var sumDX: CGFloat = 0
                var sumDY: CGFloat = 0
                var movedCount: CGFloat = 0
                for t in touches {
                    let cur = t.preciseLocation(in: self)
                    if let prev = activeTouches[t] {
                        sumDX += (cur.x - prev.x)
                        sumDY += (cur.y - prev.y)
                        movedCount += 1
                    }
                    activeTouches[t] = cur
                    touchTimestamps[t] = t.timestamp
                }
                if movedCount > 0 {
                    let avgDX = sumDX / movedCount
                    let avgDY = sumDY / movedCount
                    if hypot(avgDX, avgDY) > 0.6 {
                        didScrollTwoFingers = true
                        onTwoFingerScroll?(Double(avgDX), Double(avgDY))
                    }
                }
                return
            }

            guard let touch = touches.first, let prev = activeTouches[touch] else { return }
            let cur = touch.preciseLocation(in: self)
            let prevTS = touchTimestamps[touch] ?? (touch.timestamp - (1.0 / 120.0))
            let dt = touch.timestamp - prevTS
            activeTouches[touch] = cur
            touchTimestamps[touch] = touch.timestamp

            let totalDist = hypot(cur.x - startPoint.x, cur.y - startPoint.y)
            let dx = cur.x - prev.x
            let dy = cur.y - prev.y

            if isHoldActive {
                if holdIsPointerDrag {
                    onPointerDelta?(Double(dx), Double(dy), dt)
                }
                return
            }

            guard mode != .keyboard else { return }

            if didTriggerHideSwipe {
                return
            }

            if canTriggerTopHideSwipe {
                if abs(cur.x - startPoint.x) >= 26 || (cur.y - startPoint.y) < -6 {
                    canTriggerTopHideSwipe = false
                } else if (cur.y - startPoint.y) > 42 {
                    canTriggerTopHideSwipe = false
                    didTriggerHideSwipe = true
                    cancelHoldTimer()
                    endSingleFingerGlideIfNeeded()
                    onSwipeDownHideKeyboard?()
                    return
                }
            }

            let slideThreshold: CGFloat = (mode == .mouse) ? 1.5 : 5.5
            if !didSlideSingleFinger && totalDist > slideThreshold {
                cancelHoldTimer()
                didSlideSingleFinger = true
                onPointerGlideBegan?()
            }

            if didSlideSingleFinger {
                onPointerDelta?(Double(dx), Double(dy), dt)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches {
                activeTouches.removeValue(forKey: t)
                touchTimestamps.removeValue(forKey: t)
            }

            guard activeTouches.isEmpty else { return }
            cancelHoldTimer()

            let elapsed = ProcessInfo.processInfo.systemUptime - touchStartTime

            if isHoldActive {
                let wasDrag = holdIsPointerDrag
                isHoldActive = false
                holdIsPointerDrag = false
                onHoldDragEnded?(wasDrag)
            } else if didSlideSingleFinger {
                endSingleFingerGlideIfNeeded()
            } else if !didTriggerHideSwipe && maxTouchCount == 2 && !didScrollTwoFingers && elapsed < 0.35 {
                onTwoFingerRightClick?()
            } else if !didTriggerHideSwipe && maxTouchCount == 1 {
                onTapAtPoint?(startPoint)
            }

            resetGestureState()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.removeAll()
            touchTimestamps.removeAll()
            cancelHoldTimer()
            if isHoldActive {
                let wasDrag = holdIsPointerDrag
                isHoldActive = false
                holdIsPointerDrag = false
                onHoldDragEnded?(wasDrag)
            } else {
                endSingleFingerGlideIfNeeded()
            }
            resetGestureState()
        }

        private func endSingleFingerGlideIfNeeded() {
            guard didSlideSingleFinger else { return }
            didSlideSingleFinger = false
            onPointerGlideEnded?()
        }

        private func scheduleHoldTimer(at point: CGPoint) {
            cancelHoldTimer()
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.34, repeats: false) { [weak self] _ in
                guard let self, self.activeTouches.count == 1, !self.didSlideSingleFinger else { return }
                self.isHoldActive = true
                self.holdIsPointerDrag = self.onHoldDragBegan?(point) ?? true
            }
        }

        private func cancelHoldTimer() {
            holdTimer?.invalidate()
            holdTimer = nil
        }

        private func resetGestureState() {
            maxTouchCount = 0
            didSlideSingleFinger = false
            canTriggerTopHideSwipe = false
            didTriggerHideSwipe = false
            didScrollTwoFingers = false
        }
    }

    func makeUIView(context: Context) -> TouchPadView {
        let view = TouchPadView()
        applyCallbacks(to: view)
        return view
    }

    func updateUIView(_ uiView: TouchPadView, context: Context) {
        applyCallbacks(to: uiView)
    }

    private func applyCallbacks(to view: TouchPadView) {
        view.mode = mode
        view.onTapAtPoint = onTapAtPoint
        view.onPointerGlideBegan = onPointerGlideBegan
        view.onPointerDelta = onPointerDelta
        view.onPointerGlideEnded = onPointerGlideEnded
        view.onHoldDragBegan = onHoldDragBegan
        view.onHoldDragEnded = onHoldDragEnded
        view.onTwoFingerScroll = onTwoFingerScroll
        view.onTwoFingerRightClick = onTwoFingerRightClick
        view.onSwipeDownHideKeyboard = onSwipeDownHideKeyboard
    }
}

/// Bridges the system iOS keyboard (`UITextField`) to Unicode `.text` and backspace/return events.
/// The input accessory carries Left Click and Right Click so a click can be sent
/// at the current remote cursor without dismissing the keyboard.
private struct IOSKeyboardResponderField: UIViewRepresentable {
    let onInsertText: (String) -> Void
    let onBackspace: () -> Void
    let onReturn: () -> Void
    let onLeftClick: () -> Void
    let onRightClick: () -> Void
    let hapticsEnabled: Bool

    final class ProxyTextField: UITextField, UITextFieldDelegate {
        var onInsertText: ((String) -> Void)?
        var onBackspace: (() -> Void)?
        var onReturn: (() -> Void)?
        var onLeftClick: (() -> Void)?
        var onRightClick: (() -> Void)?
        var hapticsEnabled: Bool = true

        func installClickAccessoryIfNeeded() {
            guard inputAccessoryView == nil else { return }
            let bar = ClickAccessoryBar()
            bar.onLeft = { [weak self] in self?.onLeftClick?() }
            bar.onRight = { [weak self] in self?.onRightClick?() }
            inputAccessoryView = bar
        }

        override func deleteBackward() {
            onBackspace?()
        }

        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            if string == "\n" {
                onReturn?()
                return false
            }
            if string.isEmpty {
                onBackspace?()
                return false
            }
            onInsertText?(string)
            return false
        }
    }

    func makeUIView(context: Context) -> ProxyTextField {
        let tf = ProxyTextField()
        tf.delegate = tf
        tf.placeholder = "Tap here to type with iOS Keyboard…"
        tf.textColor = .white
        tf.tintColor = .systemBlue
        tf.backgroundColor = UIColor.white.withAlphaComponent(0.1)
        tf.layer.cornerRadius = 8
        tf.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 1))
        tf.leftViewMode = .always
        tf.autocorrectionType = .default
        // Default keyboard type and not secure, so third-party keyboards (e.g. Wispr Flow's
        // iPhone keyboard) are allowed; their inserted text arrives via shouldChangeCharactersIn.
        tf.keyboardType = .default
        tf.returnKeyType = .default
        tf.onInsertText = onInsertText
        tf.onBackspace = onBackspace
        tf.onReturn = onReturn
        tf.onLeftClick = onLeftClick
        tf.onRightClick = onRightClick
        tf.hapticsEnabled = hapticsEnabled
        tf.installClickAccessoryIfNeeded()
        DispatchQueue.main.async {
            tf.becomeFirstResponder()
        }
        return tf
    }

    func updateUIView(_ uiView: ProxyTextField, context: Context) {
        uiView.onInsertText = onInsertText
        uiView.onBackspace = onBackspace
        uiView.onReturn = onReturn
        uiView.onLeftClick = onLeftClick
        uiView.onRightClick = onRightClick
        uiView.hapticsEnabled = hapticsEnabled
        uiView.installClickAccessoryIfNeeded()
    }
}

/// Compact accessory above the iOS keyboard: Left Click and Right Click.
private final class ClickAccessoryBar: UIInputView {
    var onLeft: (() -> Void)?
    var onRight: (() -> Void)?

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .keyboard)
        autoresizingMask = [.flexibleWidth]
        let left = Self.makeButton(title: "Left Click", symbol: "cursorarrow.click")
        let right = Self.makeButton(title: "Right Click", symbol: "contextualmenu.and.cursorarrow")
        left.addAction(UIAction { [weak self] _ in self?.onLeft?() }, for: .touchUpInside)
        right.addAction(UIAction { [weak self] _ in self?.onRight?() }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [left, right])
        stack.axis = .horizontal
        stack.spacing = 10
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static func makeButton(title: String, symbol: String) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol)
        config.title = title
        config.imagePadding = 6
        config.imagePlacement = .leading
        config.baseForegroundColor = .label
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
        let titleFont = UIFont.preferredFont(forTextStyle: .subheadline)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: titleFont.pointSize, weight: .semibold)
            return outgoing
        }
        let button = UIButton(configuration: config)
        button.accessibilityLabel = title
        return button
    }
}
