import SwiftUI

@main
struct PortholeApp: App {
    @State private var appModel = ClientAppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ZStack {
                if let session = appModel.activeSession {
                    SessionView(session: session, appModel: appModel)
                        .transition(.opacity)
                } else {
                    HomeView(appModel: appModel)
                }

                if appModel.isLockedByBiometrics && appModel.activeSession != nil {
                    ZStack {
                        Color(uiColor: .systemBackground).ignoresSafeArea()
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
                    }
                }
            }
            .animation(.snappy(duration: 0.2), value: appModel.activeSession?.id)
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .background:
                    appModel.lockIfBiometricsEnabled()
                case .active:
                    if appModel.isLockedByBiometrics {
                        Task { await appModel.unlockWithBiometricsIfNeeded() }
                    }
                default:
                    break
                }
            }
        }
    }
}
