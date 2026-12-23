import PortholeProtocol
import SwiftUI
import UIKit

/// Compact "hinge bar" separating the Mac screen and the fused keyboard/trackpad surface per SPEC §2.2.
struct CommandBar: View {
    @Bindable var session: ActiveClientSession
    let shortcuts: [UserShortcut]
    let hapticsEnabled: Bool
    let onOpenShortcutEditor: () -> Void
    let onOpenSettings: () -> Void
    let onRequestIOSKeyboard: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // 1. macOS traffic lights acting on front window (⌘W, ⌘M, ⌃⌘F)
                HStack(spacing: 6) {
                    TrafficLightButton(color: .red, symbol: "xmark", accessibility: "Close Window") {
                        tapHaptic()
                        session.send(.command(.closeWindow))
                    }
                    TrafficLightButton(color: .yellow, symbol: "minus", accessibility: "Minimize Window") {
                        tapHaptic()
                        session.send(.command(.minimize))
                    }
                    TrafficLightButton(color: .green, symbol: "arrow.up.left.and.arrow.down.right", accessibility: "Full Screen") {
                        tapHaptic()
                        session.send(.command(.fullScreen))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(.white.opacity(0.08), in: Capsule())

                // 1b. Multi-monitor switcher when the Mac has 2+ displays connected
                if session.hostState.displays.count > 1 {
                    Menu {
                        ForEach(session.hostState.displays) { display in
                            let isSelected = (display.displayID == session.activeDisplay?.displayID)
                            Button {
                                tapHaptic()
                                session.selectDisplay(display.displayID)
                            } label: {
                                Label(
                                    "\(display.name) (\(display.resolutionSummary))",
                                    systemImage: isSelected ? "checkmark" : display.symbolName
                                )
                            }
                        }
                    } label: {
                        let current = session.activeDisplay
                        HStack(spacing: 5) {
                            Image(systemName: current?.symbolName ?? "display.2")
                                .font(.caption)
                            Text(current?.shortLabel ?? "Displays")
                                .font(.caption2.weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.14), in: Capsule())
                    }
                    .accessibilityLabel("Switch Monitor")
                }

                // 2. Front & running app chips from HostState
                ForEach(session.hostState.runningApps) { app in
                    Button {
                        tapHaptic()
                        session.activateApp(app)
                    } label: {
                        Text(app.name)
                            .font(.caption.weight(app.isActive ? .semibold : .regular))
                            .foregroundStyle(app.isActive ? .white : .white.opacity(0.75))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                app.isActive ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }

                // 3. Spotlight & Mission Control
                BarIconButton(symbol: "magnifyingglass", label: "Spotlight") {
                    tapHaptic()
                    session.send(.command(.spotlight))
                }

                BarIconButton(symbol: "rectangle.3.group", label: "Mission Control") {
                    tapHaptic()
                    session.send(.command(.missionControl))
                }

                // 4. User custom shortcut buttons + "+" editor trigger
                ForEach(shortcuts) { sc in
                    Button {
                        tapHaptic()
                        session.send(.shortcut(keyCode: sc.keyCode, modifiers: sc.modifiers))
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: sc.symbolName)
                                .font(.caption)
                            Text(sc.label)
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                BarIconButton(symbol: "plus", label: "New Shortcut") {
                    tapHaptic()
                    onOpenShortcutEditor()
                }

                // 5. Input surface mode picker (Auto / Mouse / Keyboard / iOS Keyboard)
                Menu {
                    ForEach(SurfaceInputMode.allCases, id: \.self) { mode in
                        Button {
                            session.inputMode = mode
                            session.isKeyboardHidden = false
                            if mode == .iosKeyboard {
                                onRequestIOSKeyboard()
                            }
                        } label: {
                            Label(mode.title, systemImage: session.inputMode == mode ? "checkmark" : mode.symbolName)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: session.inputMode.symbolName)
                            .font(.caption)
                        Text(session.inputMode.title)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.12), in: Capsule())
                }

                // 6. Hide / show keyboard toggle (⌄ / ⌃)
                BarIconButton(
                    symbol: session.isKeyboardHidden ? "chevron.up" : "chevron.down",
                    label: session.isKeyboardHidden ? "Show Keyboard" : "Hide Keyboard"
                ) {
                    tapHaptic()
                    withAnimation(.snappy(duration: 0.22)) {
                        session.isKeyboardHidden.toggle()
                    }
                }

                // 7. Session settings & disconnect
                BarIconButton(symbol: "gearshape", label: "Settings") {
                    onOpenSettings()
                }

                Button {
                    tapHaptic()
                    session.disconnect()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.red.opacity(0.9))
                        .padding(.horizontal, 4)
                }
                .accessibilityLabel("Disconnect")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(Color(red: 0.06, green: 0.07, blue: 0.09))
    }

    private func tapHaptic() {
        guard hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

private struct TrafficLightButton: View {
    let color: Color
    let symbol: String
    let accessibility: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: 15, height: 15)
                Image(systemName: symbol)
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.black.opacity(0.65))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
    }
}

private struct BarIconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 28, height: 26)
                .background(.white.opacity(0.09), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
