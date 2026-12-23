import PortholeCrypto
import PortholeTransport
import SwiftUI

struct HomeView: View {
    let appModel: ClientAppModel

    private struct PairingPresentation: Identifiable {
        let id = UUID()
        let tab: PairingSheet.InitialTab
        let nearby: DiscoveredMac?
    }

    @State private var pairingPresentation: PairingPresentation?
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            Group {
                if appModel.isLockedByBiometrics {
                    biometricGateView
                } else {
                    deviceListBody
                }
            }
            .navigationTitle("Porthole")
            .toolbar {
                if !appModel.isLockedByBiometrics {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showingSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("Settings")
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                pairingPresentation = PairingPresentation(tab: .scanQR, nearby: nil)
                            } label: {
                                Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                            }

                            Button {
                                pairingPresentation = PairingPresentation(tab: .manual, nearby: nil)
                            } label: {
                                Label("Enter Address", systemImage: "network")
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("Add Mac")
                    }
                }
            }
            .sheet(item: $pairingPresentation) { item in
                PairingSheet(
                    appModel: appModel,
                    initialTab: item.tab,
                    preselectedNearbyMac: item.nearby
                )
            }
            .sheet(isPresented: $showingSettings) {
                SettingsSheet(appModel: appModel)
            }
            .alert(
                "Connection Notice",
                isPresented: Binding(
                    get: { appModel.alertMessage != nil },
                    set: { if !$0 { appModel.dismissAlert() } }
                )
            ) {
                Button("OK") { appModel.dismissAlert() }
            } message: {
                Text(appModel.alertMessage ?? "")
            }
        }
        .dynamicTypeSize(appModel.settings.textScale.dynamicTypeSize)
        .task {
            await appModel.unlockWithBiometricsIfNeeded()
        }
    }

    private var biometricGateView: some View {
        VStack(spacing: 18) {
            Image(systemName: "faceid")
                .font(.system(size: 48))
                .foregroundStyle(Color.accentColor)
            Text("Porthole is Locked")
                .font(.title3.weight(.semibold))
            Button("Unlock with Face ID") {
                Task { await appModel.unlockWithBiometricsIfNeeded() }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deviceListBody: some View {
        List {
            if appModel.pairedMacs.isEmpty && appModel.unpairedNearbyMacs.isEmpty {
                Section {
                    emptyStateCard
                }
            }

            if !appModel.pairedMacs.isEmpty {
                Section("My Macs") {
                    ForEach(appModel.pairedMacs) { peer in
                        pairedMacRow(peer)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("Forget", role: .destructive) {
                                    appModel.forgetMac(peer)
                                }
                            }
                    }
                }
            }

            if !appModel.unpairedNearbyMacs.isEmpty {
                Section("Nearby") {
                    ForEach(appModel.unpairedNearbyMacs) { mac in
                        HStack(spacing: 12) {
                            Image(systemName: "laptopcomputer")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mac.displayName)
                                    .font(.body.weight(.medium))
                                Text("Same Wi-Fi")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Pair") {
                                pairingPresentation = PairingPresentation(tab: .manual, nearby: mac)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("Try Without a Mac") {
                Button {
                    appModel.startPracticeMac()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Practice Mac")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("Try the fused Mac keyboard and trackpad right here.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .overlay {
            if appModel.isConnecting {
                ZStack {
                    Color.black.opacity(0.25).ignoresSafeArea()
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Securing post-quantum channel…")
                            .font(.caption.weight(.medium))
                    }
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
    }

    private var emptyStateCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "macbook.and.iphone")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor)
            Text("Pair your Mac once by QR code to drive it over Wi-Fi or Tailscale.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                pairingPresentation = PairingPresentation(tab: .scanQR, nearby: nil)
            } label: {
                Label("Scan the Code on Your Mac", systemImage: "qrcode.viewfinder")
                    .fontWeight(.semibold)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private func pairedMacRow(_ peer: PinnedPeer) -> some View {
        let badge = appModel.reachability(for: peer)
        return Button {
            Task { await appModel.connectToPairedMac(peer) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "laptopcomputer")
                    .font(.title3)
                    .foregroundStyle(.primary)
                    .frame(width: 30)

                VStack(alignment: .leading, spacing: 3) {
                    Text(peer.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(dotColor(for: badge))
                            .frame(width: 8, height: 8)
                        Text(badge.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let last = peer.lastConnectedAt {
                            Text("· \(last, style: .relative)")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
        }
    }

    private func dotColor(for badge: ClientAppModel.ReachabilityBadge) -> Color {
        switch badge {
        case .onlineWiFi: return .green
        case .onlineTailscale: return .blue
        case .offline: return .gray
        }
    }
}
