import PortholeProtocol
import SwiftUI

struct SettingsSheet: View {
    let appModel: ClientAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var settings = appModel.settings

        NavigationStack {
            Form {
                Section("Input & Keyboard") {
                    Picker("Keyboard Layout", selection: $settings.keyboardLayout) {
                        ForEach(KeyboardLayoutStyle.allCases, id: \.self) { style in
                            Text(style.title).tag(style)
                        }
                    }

                    Picker("Default Surface Mode", selection: $settings.defaultInputMode) {
                        ForEach(SurfaceInputMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    Picker("Trackpad Speed", selection: $settings.trackpadSpeed) {
                        ForEach(TrackpadSpeed.allCases, id: \.self) { speed in
                            Text(speed.title).tag(speed)
                        }
                    }

                    Toggle("Haptics", isOn: $settings.hapticsEnabled)
                }

                Section {
                    Toggle("Use Wispr Flow on Mac", isOn: $settings.useWisprFlowOnMac)
                } header: {
                    Text("Dictation")
                } footer: {
                    Text(settings.useWisprFlowOnMac
                        ? "Hold the mic key to talk through Wispr Flow on your Mac; tap it to keep listening, tap again to stop. Wispr hears through the Mac's mic, so away from the Mac tap iPhone Mic in the banner, or type with Wispr's iPhone keyboard. Porthole opens Wispr on the Mac if needed."
                        : "Hold the mic key to talk and release to type on your Mac. Tap it for hands-free; it sends after a pause. Speech is recognized on this iPhone.")
                }

                Section("Display & Stream") {
                    Picker("Video Quality", selection: $settings.streamQuality) {
                        ForEach(StreamQuality.allCases, id: \.self) { q in
                            Text(q.displayTitle).tag(q)
                        }
                    }
                    .onChange(of: settings.streamQuality) { _, newValue in
                        appModel.activeSession?.send(.quality(newValue))
                    }

                    Picker("Text Size", selection: $settings.textScale) {
                        ForEach(ChromeTextScale.allCases, id: \.self) { scale in
                            Text(scale.title).tag(scale)
                        }
                    }
                }

                Section("Security") {
                    Toggle("Require Face ID to Open", isOn: $settings.faceIDToOpen)
                }

                if !appModel.shortcutStore.shortcuts.isEmpty {
                    Section("Custom Shortcut Buttons") {
                        ForEach(appModel.shortcutStore.shortcuts) { sc in
                            HStack {
                                Image(systemName: sc.symbolName)
                                    .frame(width: 24)
                                Text(sc.label)
                                Spacer()
                                Text(sc.appDisplayName ?? "Every App")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .onDelete { offsets in
                            let current = appModel.shortcutStore.shortcuts
                            for idx in offsets {
                                appModel.shortcutStore.remove(id: current[idx].id)
                            }
                        }
                    }
                }

                if !appModel.pairedMacs.isEmpty {
                    Section("Paired Macs") {
                        ForEach(appModel.pairedMacs) { peer in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.name)
                                    Text(peer.publicKey.displayFingerprint)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Forget This Mac", role: .destructive) {
                                    appModel.forgetMac(peer)
                                }
                                .font(.caption.weight(.medium))
                            }
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
