import SwiftUI

/// Main session surface implementing SPEC §2.2 & §2.3:
/// - Fold-aware split (`DeviceLayout`: 55/45 iPhone, 65/35 iPad, exact 50/50 midline when aspect is 0.8...1.25 with zero controls crossing the fold)
/// - Full-screen touch mode when keyboard is hidden
/// - SAS 6-digit verification modal on first manual pairing before trust is saved.
struct SessionView: View {
    @Bindable var session: ActiveClientSession
    let appModel: ClientAppModel

    @State private var showingShortcutEditor = false
    @State private var showingSettings = false

    var body: some View {
        GeometryReader { geo in
            let layout = DeviceLayout(containerSize: geo.size)
            let visibleShortcuts = appModel.shortcutStore.visibleShortcuts(
                frontAppBundleID: session.hostState.frontApp?.bundleID
            )

            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    // Top pane: Mac screen (stays continuously mounted across keyboard hide/show so video never flashes black)
                    RemoteScreenView(
                        session: session,
                        hapticsEnabled: appModel.settings.hapticsEnabled
                    )
                    .frame(
                        width: geo.size.width,
                        height: session.isKeyboardHidden ? nil : layout.screenHeight
                    )
                    .frame(maxHeight: session.isKeyboardHidden ? .infinity : layout.screenHeight)

                    if session.isKeyboardHidden {
                        CommandBar(
                            session: session,
                            shortcuts: visibleShortcuts,
                            hapticsEnabled: appModel.settings.hapticsEnabled,
                            onOpenShortcutEditor: { showingShortcutEditor = true },
                            onOpenSettings: { showingSettings = true },
                            onRequestIOSKeyboard: {}
                        )
                    } else {
                        // Bottom pane: Command bar + Fused Mac keyboard/trackpad (strictly below midline when folded)
                        VStack(spacing: 0) {
                            CommandBar(
                                session: session,
                                shortcuts: visibleShortcuts,
                                hapticsEnabled: appModel.settings.hapticsEnabled,
                                onOpenShortcutEditor: { showingShortcutEditor = true },
                                onOpenSettings: { showingSettings = true },
                                onRequestIOSKeyboard: {}
                            )

                            MacKeyboardSurface(
                                session: session,
                                compactPhoneLayout: layout.usesCompactPhoneKeyLayer,
                                trackpadSpeed: appModel.settings.trackpadSpeed,
                                hapticsEnabled: appModel.settings.hapticsEnabled,
                                recordingHandler: nil
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(width: geo.size.width, height: layout.bottomDeckHeight)
                    }
                }

                if session.awaitingSASConfirmation, let sas = session.sas {
                    manualSASComparisonOverlay(sas: sas)
                }
            }
        }
        .statusBarHidden(true)
        .dynamicTypeSize(appModel.settings.textScale.dynamicTypeSize)
        .sheet(isPresented: $showingShortcutEditor) {
            ShortcutEditorSheet(
                session: session,
                shortcutStore: appModel.shortcutStore,
                hapticsEnabled: appModel.settings.hapticsEnabled
            )
        }
        .sheet(isPresented: $showingSettings) {
            SettingsSheet(appModel: appModel)
        }
    }

    private func manualSASComparisonOverlay(sas: String) -> some View {
        ZStack {
            Color.black.opacity(0.75).ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.blue)

                Text("Confirm on your Mac")
                    .font(.title3.weight(.semibold))

                Text(
                    session.waitingForPeerSAS
                        ? "Make sure your Mac shows this 6-digit verification code, then click Allow on your Mac."
                        : "Make sure both screens show this 6-digit verification code, approve on your Mac, and tap Codes Match."
                )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Text(formattedSixDigits(sas))
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .kerning(3)
                    .padding(.vertical, 6)

                if session.waitingForPeerSAS {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Waiting for approval on your Mac…")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Button("Cancel", role: .destructive) {
                        session.rejectManualSAS()
                    }
                    .buttonStyle(.bordered)
                } else {
                    HStack(spacing: 12) {
                        Button("Cancel", role: .destructive) {
                            session.rejectManualSAS()
                        }
                        .buttonStyle(.bordered)

                        Button("Codes Match") {
                            session.confirmManualSAS()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding()
        }
    }

    private func formattedSixDigits(_ code: String) -> String {
        guard code.count == 6 else { return code }
        let mid = code.index(code.startIndex, offsetBy: 3)
        return "\(code[..<mid]) \(code[mid...])"
    }
}
