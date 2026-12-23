import SwiftUI

struct PermissionsOnboardingView: View {
    let permissions: PermissionMonitor
    let sessionController: SessionController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Set Up Porthole Host", systemImage: "macwindow.on.rectangle")
                    .font(.title2.weight(.semibold))
                Text("Grant these macOS permissions once so your paired iPhone or iPad can view and control this Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 12) {
                PermissionCard(
                    title: "Screen Recording",
                    subtitle: "Streams your Mac display over the post-quantum channel.",
                    systemImage: "rectangle.dashed.badge.record",
                    isGranted: permissions.hasScreenRecording,
                    buttonTitle: "Open Screen Recording",
                    action: { permissions.requestScreenRecording() }
                )

                PermissionCard(
                    title: "Accessibility",
                    subtitle: "Lets your phone move the pointer, click, scroll, and type.",
                    systemImage: "cursorarrow.click.2",
                    isGranted: permissions.hasAccessibility,
                    buttonTitle: "Open Accessibility",
                    action: { permissions.requestAccessibility() }
                )

                PermissionCard(
                    title: "Local Network",
                    subtitle: sessionController.listenerReady
                        ? (sessionController.tailscaleOnly
                            ? "Listening on port \(sessionController.boundPort) (Tailscale only; enable local Wi-Fi in the menu bar for Nearby discovery)."
                            : "Advertising _porthole._tcp on port \(sessionController.boundPort).")
                        : "macOS prompts automatically when the Porthole listener starts.",
                    systemImage: "network",
                    isGranted: sessionController.listenerReady,
                    buttonTitle: "Open Local Network",
                    action: { permissions.openLocalNetworkSettings() }
                )
            }

            HStack {
                Label("Re-checking automatically every second", systemImage: "arrow.trianglehead.2.clockwise")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") {
                    UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!permissions.allRequiredGranted && !UserDefaults.standard.bool(forKey: "hasSeenOnboarding"))
                if !permissions.allRequiredGranted {
                    Button("Continue Later") {
                        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

private struct PermissionCard: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let isGranted: Bool
    let buttonTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(isGranted ? .green : .accentColor)
                .frame(width: 34, height: 34)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                    if isGranted {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.subheadline)
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            if isGranted {
                Text("Ready")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.green.opacity(0.12), in: Capsule())
            } else {
                Button(buttonTitle, action: action)
                    .controlSize(.small)
                    .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
