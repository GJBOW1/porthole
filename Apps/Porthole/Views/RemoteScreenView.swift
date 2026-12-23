import AVFoundation
import CoreMedia
import PortholeProtocol
import SwiftUI
import UIKit

/// Renders either the live hardware-decoded Mac video stream (`AVSampleBufferDisplayLayer`)
/// or the built-in interactive `PracticeMacEngine` desktop, with 1×–5× pinch zoom, pan, cursor overlay,
/// and full-screen touch gestures when the keyboard deck is hidden.
struct RemoteScreenView: View {
    @Bindable var session: ActiveClientSession
    let hapticsEnabled: Bool

    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureBaseZoom: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var gestureBasePan: CGSize = .zero
    @State private var videoAspectRatio: CGFloat = 16.0 / 10.0

    var body: some View {
        GeometryReader { geo in
            let fittedRect = aspectFitRect(in: geo.size, aspect: videoAspectRatio)

            ZStack {
                Color.black

                ZStack(alignment: .topLeading) {
                    if let practice = session.practiceEngine {
                        PracticeDesktopCanvas(engine: practice)
                    } else {
                        SampleBufferLayerRepresentable(session: session) { sampleSize in
                            if sampleSize.width > 0 && sampleSize.height > 0 {
                                videoAspectRatio = sampleSize.width / sampleSize.height
                            }
                        }
                    }

                    // Local crisp Mac arrow cursor driven by 0ms predicted cursor + 30 Hz host reconciliation
                    RemoteCursorMarker()
                        .position(
                            x: fittedRect.width * CGFloat(session.displayCursorX),
                            y: fittedRect.height * CGFloat(session.displayCursorY)
                        )
                        .allowsHitTesting(false)

                    if session.isKeyboardHidden && zoomScale <= 1.02 {
                        FullScreenTouchOverlay(
                            onTapNormalized: { nx, ny in
                                session.movePointerAbsolutePredicted(x: nx, y: ny)
                                session.send(.mouseButton(button: .left, down: true))
                                session.send(.mouseButton(button: .left, down: false))
                                if hapticsEnabled {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                }
                            },
                            onDragBeganNormalized: { nx, ny in
                                session.movePointerAbsolutePredicted(x: nx, y: ny)
                                session.send(.mouseButton(button: .left, down: true))
                                if hapticsEnabled {
                                    UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                                }
                            },
                            onDragMovedNormalized: { nx, ny in
                                session.movePointerAbsolutePredicted(x: nx, y: ny)
                            },
                            onDragEnded: {
                                session.send(.mouseButton(button: .left, down: false))
                            },
                            onTwoFingerScroll: { dx, dy in
                                session.send(.scroll(dx: dx, dy: dy))
                            }
                        )
                    }
                }
                .frame(width: fittedRect.width, height: fittedRect.height)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .scaleEffect(zoomScale)
                .offset(panOffset)
                .contentShape(Rectangle())
                .gesture(pinchZoomGesture(fittedSize: fittedRect.size, containerSize: geo.size))
                .simultaneousGesture(zoomedPanGesture(fittedSize: fittedRect.size, containerSize: geo.size))
                .onTapGesture(count: 2) { tapPoint in
                    // When keyboard is hidden at 1×, FullScreenTouchOverlay owns single-tap Mac clicking;
                    // when zoomed (>1.05×) or when keyboard deck is shown, double-tap toggles 1.0× ↔ 2.2× smart zoom.
                    guard !session.isKeyboardHidden || zoomScale > 1.05 else { return }
                    withAnimation(.spring(duration: 0.24)) {
                        if zoomScale > 1.05 {
                            zoomScale = 1.0
                            gestureBaseZoom = 1.0
                            panOffset = .zero
                            gestureBasePan = .zero
                        } else {
                            let targetScale: CGFloat = 2.2
                            let rawPan = CGSize(
                                width: (fittedRect.width * 0.5 - tapPoint.x) * (targetScale - 1.0),
                                height: (fittedRect.height * 0.5 - tapPoint.y) * (targetScale - 1.0)
                            )
                            let clamped = clampedPan(
                                rawPan,
                                fittedSize: fittedRect.size,
                                containerSize: geo.size,
                                scale: targetScale
                            )
                            zoomScale = targetScale
                            gestureBaseZoom = targetScale
                            panOffset = clamped
                            gestureBasePan = clamped
                        }
                    }
                }

                if zoomScale > 1.05 {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                withAnimation(.spring(duration: 0.22)) {
                                    zoomScale = 1.0
                                    gestureBaseZoom = 1.0
                                    panOffset = .zero
                                    gestureBasePan = .zero
                                }
                            } label: {
                                Text(String(format: "%.1f×", zoomScale))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .padding(8)
                        }
                        Spacer()
                    }
                }
            }
            .clipped()
            .onAppear {
                session.reportViewport(size: geo.size)
            }
            .onChange(of: geo.size) { _, newSize in
                session.reportViewport(size: newSize)
            }
            .onChange(of: session.hostState.activeDisplayID, initial: true) { oldID, newID in
                if session.hostState.activeDisplayWidthPoints > 1 && session.hostState.activeDisplayHeightPoints > 1 {
                    videoAspectRatio = CGFloat(session.hostState.activeDisplayWidthPoints / session.hostState.activeDisplayHeightPoints)
                }
                if oldID != nil && oldID != newID {
                    zoomScale = 1.0
                    gestureBaseZoom = 1.0
                    panOffset = .zero
                    gestureBasePan = .zero
                }
            }
        }
    }

    private func pinchZoomGesture(fittedSize: CGSize, containerSize: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let candidate = gestureBaseZoom * value.magnification
                zoomScale = min(max(candidate, 1.0), 5.0)
                if zoomScale <= 1.01 {
                    panOffset = .zero
                    gestureBasePan = .zero
                } else {
                    panOffset = clampedPan(panOffset, fittedSize: fittedSize, containerSize: containerSize, scale: zoomScale)
                }
            }
            .onEnded { _ in
                gestureBaseZoom = zoomScale
                gestureBasePan = panOffset
            }
    }

    private func zoomedPanGesture(fittedSize: CGSize, containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard zoomScale > 1.02 else { return }
                let raw = CGSize(
                    width: gestureBasePan.width + value.translation.width,
                    height: gestureBasePan.height + value.translation.height
                )
                panOffset = clampedPan(raw, fittedSize: fittedSize, containerSize: containerSize, scale: zoomScale)
            }
            .onEnded { _ in
                gestureBasePan = panOffset
            }
    }

    private func clampedPan(_ candidate: CGSize, fittedSize: CGSize, containerSize: CGSize, scale: CGFloat) -> CGSize {
        let maxX = max(0, (fittedSize.width * scale - containerSize.width) * 0.5)
        let maxY = max(0, (fittedSize.height * scale - containerSize.height) * 0.5)
        return CGSize(
            width: min(max(candidate.width, -maxX), maxX),
            height: min(max(candidate.height, -maxY), maxY)
        )
    }

    private func aspectFitRect(in container: CGSize, aspect: CGFloat) -> CGRect {
        guard container.width > 0, container.height > 0, aspect > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let containerAspect = container.width / container.height
        if containerAspect > aspect {
            let h = container.height
            let w = h * aspect
            return CGRect(x: (container.width - w) * 0.5, y: 0, width: w, height: h)
        } else {
            let w = container.width
            let h = w / aspect
            return CGRect(x: 0, y: (container.height - h) * 0.5, width: w, height: h)
        }
    }
}

private struct RemoteCursorMarker: View {
    var body: some View {
        Image(systemName: "cursorarrow")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
            .offset(x: 4, y: 6)
    }
}

/// Multi-touch UIView for full-screen touch mode (`tap = click`, `drag = drag`, `two-finger = scroll` per SPEC §2.2).
private struct FullScreenTouchOverlay: UIViewRepresentable {
    let onTapNormalized: (Double, Double) -> Void
    let onDragBeganNormalized: (Double, Double) -> Void
    let onDragMovedNormalized: (Double, Double) -> Void
    let onDragEnded: () -> Void
    let onTwoFingerScroll: (Double, Double) -> Void

    final class TouchView: UIView {
        var onTapNormalized: ((Double, Double) -> Void)?
        var onDragBeganNormalized: ((Double, Double) -> Void)?
        var onDragMovedNormalized: ((Double, Double) -> Void)?
        var onDragEnded: (() -> Void)?
        var onTwoFingerScroll: ((Double, Double) -> Void)?

        private var activeTouches: [UITouch: CGPoint] = [:]
        private var startPoint: CGPoint = .zero
        private var maxTouches = 0
        private var isDragging = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches { activeTouches[t] = t.location(in: self) }
            maxTouches = max(maxTouches, activeTouches.count)
            if activeTouches.count == 1, let first = touches.first {
                startPoint = first.location(in: self)
                isDragging = false
            } else if activeTouches.count >= 2 && isDragging {
                isDragging = false
                onDragEnded?()
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if activeTouches.count >= 2 {
                var sumDX: CGFloat = 0
                var sumDY: CGFloat = 0
                var n: CGFloat = 0
                for t in touches {
                    let cur = t.location(in: self)
                    if let prev = activeTouches[t] {
                        sumDX += cur.x - prev.x
                        sumDY += cur.y - prev.y
                        n += 1
                    }
                    activeTouches[t] = cur
                }
                if n > 0 {
                    onTwoFingerScroll?(Double(sumDX / n), Double(sumDY / n))
                }
                return
            }

            guard maxTouches == 1, let t = touches.first else { return }
            let cur = t.location(in: self)
            activeTouches[t] = cur
            let dist = hypot(cur.x - startPoint.x, cur.y - startPoint.y)
            if !isDragging && dist > 6.0 {
                isDragging = true
                let (sx, sy) = normalize(startPoint)
                onDragBeganNormalized?(sx, sy)
            }
            if isDragging {
                let (nx, ny) = normalize(cur)
                onDragMovedNormalized?(nx, ny)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            for t in touches { activeTouches.removeValue(forKey: t) }
            guard activeTouches.isEmpty else { return }
            if isDragging {
                isDragging = false
                onDragEnded?()
            } else if maxTouches == 1 {
                let (nx, ny) = normalize(startPoint)
                onTapNormalized?(nx, ny)
            }
            maxTouches = 0
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.removeAll()
            if isDragging {
                isDragging = false
                onDragEnded?()
            }
            maxTouches = 0
        }

        private func normalize(_ pt: CGPoint) -> (Double, Double) {
            let w = max(1, bounds.width)
            let h = max(1, bounds.height)
            return (
                Double(min(max(pt.x / w, 0), 1)),
                Double(min(max(pt.y / h, 0), 1))
            )
        }
    }

    func makeUIView(context: Context) -> TouchView {
        let v = TouchView()
        bind(v)
        return v
    }

    func updateUIView(_ uiView: TouchView, context: Context) {
        bind(uiView)
    }

    private func bind(_ v: TouchView) {
        v.onTapNormalized = onTapNormalized
        v.onDragBeganNormalized = onDragBeganNormalized
        v.onDragMovedNormalized = onDragMovedNormalized
        v.onDragEnded = onDragEnded
        v.onTwoFingerScroll = onTwoFingerScroll
    }
}

/// UIView backed directly by `AVSampleBufferDisplayLayer`.
private struct SampleBufferLayerRepresentable: UIViewRepresentable {
    let session: ActiveClientSession
    let onFrameSize: (CGSize) -> Void

    final class LayerHostView: UIView {
        override class var layerClass: AnyClass {
            AVSampleBufferDisplayLayer.self
        }

        var sampleLayer: AVSampleBufferDisplayLayer {
            // swiftlint:disable:next force_cast
            layer as! AVSampleBufferDisplayLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            sampleLayer.videoGravity = .resizeAspect
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    func makeUIView(context: Context) -> LayerHostView {
        let view = LayerHostView(frame: .zero)
        session.attachSampleRenderer(view.sampleLayer.sampleBufferRenderer) { sampleSize in
            onFrameSize(sampleSize)
        }
        return view
    }

    func updateUIView(_ uiView: LayerHostView, context: Context) {}
}

/// Interactive built-in Practice Mac desktop rendered natively when trying Porthole without a live Mac.
private struct PracticeDesktopCanvas: View {
    let engine: PracticeMacEngine

    var body: some View {
        ZStack(alignment: .top) {
            // Calm deep navy desktop wallpaper (solid subtle tone, no decorative loud gradients)
            Color(red: 0.09, green: 0.14, blue: 0.24)

            VStack(spacing: 0) {
                // macOS Menu Bar
                HStack(spacing: 12) {
                    Image(systemName: "apple.logo")
                        .font(.caption2)
                    Text(engine.hostState.frontApp?.name ?? "Finder")
                        .font(.caption2.weight(.bold))
                    Text("File")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Edit")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Window")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "wifi")
                        .font(.caption2)
                    Text(Date.now, style: .time)
                        .font(.caption2.monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 22)
                .background(.black.opacity(0.45))

                Spacer(minLength: 8)

                if engine.showingMissionControl {
                    missionControlGrid
                } else if !engine.isWindowClosed && !engine.isWindowMinimized {
                    activeAppWindow
                        .padding(engine.isWindowFullScreen ? 0 : 14)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "macwindow")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.6))
                        Text(engine.isWindowMinimized ? "Window minimized — click or press ⌘N to reopen" : "Window closed — click or type to open Notes")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }

                Spacer(minLength: 8)
            }

            if engine.showingSpotlight {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text(engine.spotlightQuery.isEmpty ? "Spotlight Search" : engine.spotlightQuery)
                        .font(.subheadline)
                        .foregroundStyle(engine.spotlightQuery.isEmpty ? .secondary : .primary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 280)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.top, 46)
                .shadow(radius: 10)
            }

            if let badge = engine.lastActionBadge {
                VStack {
                    Spacer()
                    Text(badge)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.7), in: Capsule())
                        .padding(.bottom, 10)
                }
            }
        }
    }

    private var activeAppWindow: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle().fill(Color.red).frame(width: 9, height: 9)
                Circle().fill(Color.yellow).frame(width: 9, height: 9)
                Circle().fill(Color.green).frame(width: 9, height: 9)
                Spacer()
                Text(windowTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color(uiColor: .secondarySystemBackground))

            Divider()

            ScrollView {
                Text(windowBody + "▍")
                    .font(.system(size: 13, design: engine.frontAppBundleID == "com.apple.Terminal" ? .monospaced : .default))
                    .foregroundStyle(engine.frontAppBundleID == "com.apple.Terminal" ? .green : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .offset(y: -engine.scrollOffsetY)
            }
            .background(engine.frontAppBundleID == "com.apple.Terminal" ? Color.black.opacity(0.92) : Color(uiColor: .systemBackground))
        }
        .clipShape(RoundedRectangle(cornerRadius: engine.isWindowFullScreen ? 0 : 10, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 12, x: 0, y: 5)
    }

    private var missionControlGrid: some View {
        HStack(spacing: 12) {
            ForEach(engine.apps) { app in
                VStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .frame(height: 80)
                        .overlay {
                            Image(systemName: app.bundleID.contains("Safari") ? "safari" : (app.bundleID.contains("Terminal") ? "terminal" : "note.text"))
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                    Text(app.name)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(.horizontal, 20)
    }

    private var windowTitle: String {
        switch engine.frontAppBundleID {
        case "com.apple.Safari": return "Safari — Porthole Security Spec"
        case "com.apple.Terminal": return "bowen@macbook-pro — zsh"
        default: return engine.noteTitle
        }
    }

    private var windowBody: String {
        switch engine.frontAppBundleID {
        case "com.apple.Safari":
            return "Post-Quantum Hybrid Channel Active (X-Wing ML-KEM-768 + X25519 · ML-DSA-65 + Ed25519 · AES-256-GCM)\n\n" + engine.noteBody
        case "com.apple.Terminal":
            return "$ swift run porthole-loopback\nLOOPBACK OK\n$ " + engine.noteBody
        default:
            return engine.noteBody
        }
    }
}
