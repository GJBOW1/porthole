import PortholeCrypto
import PortholeProtocol
import SwiftUI

struct HostMenuPopoverView: View {
    @Bindable var controller: SessionController
    let permissions: PermissionMonitor
    let openOnboardingWindow: () -> Void

    @State private var showingPairingCard: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusHeader

            if !permissions.allRequiredGranted {
                missingPermissionBanner
            }

            if let session = controller.activeSession, session.awaitingSASConfirmation {
                DeviceApprovalCardView(
                    session: session,
                    onReject: { controller.rejectPendingPairing() },
                    onApprove: { controller.confirmPendingPairing() }
                )
            }

            Divider()

            pairingSection

            Divider()

            pairedDevicesSection

            Divider()

            controlsSection

            Divider()

            footerButtons
        }
        .padding(16)
        .frame(width: 340)
        .onAppear {
            controller.refreshLoginItemStatus()
            controller.refreshDisplays()
            permissions.refresh()
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text("Porthole Host")
                    .font(.headline)
                Text(controller.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if controller.activeSession != nil {
                Button("Disconnect") {
                    controller.disconnectCurrentClient()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
        }
    }

    private var statusDotColor: Color {
        if controller.activeSession != nil { return .blue }
        if controller.listenerReady { return .green }
        return .orange
    }

    private var missingPermissionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Permissions needed to stream and control this Mac.")
                .font(.caption)
            Spacer()
            Button("Set Up") {
                openOnboardingWindow()
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var pairingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        showingPairingCard.toggle()
                        if showingPairingCard {
                            let needsFresh = controller.activePairingCode.map { !$0.isUsable(at: Date()) } ?? true
                            if needsFresh {
                                controller.generateNewPairingCode()
                            }
                        }
                    }
                } label: {
                    Label(
                        showingPairingCard ? "Hide Pairing Code" : "Pair New Device…",
                        systemImage: "qrcode"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }

            if showingPairingCard {
                pairingCardBody
            }
        }
    }

    private var pairingCardBody: some View {
        VStack(spacing: 10) {
            if let snap = controller.activePairingCode, snap.isUsable(at: Date()), controller.pairingRemainingSeconds > 0 {
                if let qrImage = controller.makeQRCodeImage(size: 168) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 168, height: 168)
                        .padding(10)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                Text(formattedSixDigits(snap.digits))
                    .font(.system(size: 28, weight: .bold, design: .monospaced))
                    .kerning(2)

                HStack(spacing: 8) {
                    Label(formatCountdown(controller.pairingRemainingSeconds), systemImage: "timer")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("New Code") {
                        controller.generateNewPairingCode()
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                }

                Text(controller.displayFingerprint)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            } else {
                VStack(spacing: 8) {
                    Text("Pairing code expired or used")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Generate New Code") {
                        controller.generateNewPairingCode()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var pairedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Paired Devices")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if controller.pairedPeers.isEmpty {
                Text("No paired devices yet. Scan the QR code from Porthole on your iPhone or iPad.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            } else {
                ForEach(controller.pairedPeers) { peer in
                    HStack(spacing: 8) {
                        Image(systemName: "iphone")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(peer.name)
                                .font(.subheadline.weight(.medium))
                            Text(String(peer.publicKey.displayFingerprint.prefix(14)) + "…")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button("Revoke", role: .destructive) {
                            controller.revokePeer(fingerprint: peer.publicKey.fingerprint)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(
                "Open at Login",
                isOn: Binding(
                    get: { controller.openAtLoginEnabled },
                    set: { controller.toggleOpenAtLogin($0) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle("Privacy Curtain", isOn: $controller.privacyCurtainEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)

            Toggle("Lock Mac When Session Ends", isOn: $controller.lockWhenSessionEnds)
                .toggleStyle(.switch)
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 3) {
                Toggle("Allow connections from local Wi-Fi", isOn: $controller.allowLocalWiFiConnections)
                    .toggleStyle(.switch)
                    .controlSize(.small)

                Text("Off by default (Tailscale only). Needed for local Wi-Fi connections and Nearby Wi-Fi discovery.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if controller.availableDisplays.count > 1 {
                HStack {
                    Text("Display")
                        .font(.subheadline)
                    Spacer()
                    Picker(
                        "Display",
                        selection: Binding<UInt32>(
                            get: {
                                if let id = controller.preferredDisplayID,
                                   controller.availableDisplays.contains(where: { $0.displayID == id }) {
                                    return id
                                }
                                return 0
                            },
                            set: { newVal in
                                controller.preferredDisplayID = (newVal == 0) ? nil : newVal
                            }
                        )
                    ) {
                        Text("Auto (Primary)").tag(UInt32(0))
                        ForEach(controller.availableDisplays) { display in
                            Text("\(display.name) (\(display.resolutionSummary))")
                                .tag(display.displayID)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 185)
                    .controlSize(.small)
                }
            }

            HStack {
                Text("Quality Cap")
                    .font(.subheadline)
                Spacer()
                Picker("Quality Cap", selection: $controller.qualityCap) {
                    ForEach(StreamQuality.allCases, id: \.self) { q in
                        Text(q.displayTitle).tag(q)
                    }
                }
                .labelsHidden()
                .frame(width: 155)
                .controlSize(.small)
            }
        }
        .font(.subheadline)
    }

    private var footerButtons: some View {
        HStack {
            Button {
                openOnboardingWindow()
            } label: {
                Label("Permissions…", systemImage: permissions.allRequiredGranted ? "checkmark.shield" : "exclamationmark.shield")
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)

            Spacer()

            Button("Quit Porthole") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.medium))
        }
    }

    private func formattedSixDigits(_ code: String) -> String {
        guard code.count == 6 else { return code }
        let idx = code.index(code.startIndex, offsetBy: 3)
        return "\(code[..<idx]) \(code[idx...])"
    }

    private func formatCountdown(_ seconds: Int) -> String {
        let m = max(0, seconds) / 60
        let s = max(0, seconds) % 60
        return String(format: "%d:%02d left", m, s)
    }
}

struct DeviceApprovalCardView: View {
    let session: SessionController.ActiveSessionSummary
    let onReject: () -> Void
    let onApprove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Allow this device?", systemImage: "checkmark.shield.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(session.approvalRemainingSeconds)s")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(session.deviceName)
                    .font(.subheadline.weight(.medium))
                Text(session.displayFingerprint)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Text("Confirm \(session.deviceName) shows this 6-digit code:")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(formattedSixDigits(session.sas))
                .font(.system(size: 26, weight: .bold, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 4)

            HStack {
                Button("Don't Allow", role: .cancel) {
                    onReject()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .tint(.secondary)

                Spacer()

                Button("Codes Match — Allow") {
                    onApprove()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onExitCommand {
            onReject()
        }
    }

    private func formattedSixDigits(_ code: String) -> String {
        guard code.count == 6 else { return code }
        let idx = code.index(code.startIndex, offsetBy: 3)
        return "\(code[..<idx]) \(code[idx...])"
    }
}
