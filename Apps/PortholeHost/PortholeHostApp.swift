import AppKit
import SwiftUI

@MainActor
final class OnboardingWindowManager {
    static let shared = OnboardingWindowManager()
    private var window: NSWindow?

    func show(permissions: PermissionMonitor, sessionController: SessionController) {
        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(
            rootView: PermissionsOnboardingView(
                permissions: permissions,
                sessionController: sessionController
            )
        )
        let win = NSWindow(contentViewController: hosting)
        win.title = "Porthole Setup"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.center()
        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class PairingApprovalWindowManager: NSObject, NSWindowDelegate {
    static let shared = PairingApprovalWindowManager()
    private var window: NSWindow?
    private weak var activeController: SessionController?

    func update(summary: SessionController.ActiveSessionSummary?, controller: SessionController) {
        self.activeController = controller
        guard let summary, summary.awaitingSASConfirmation else {
            if let win = window {
                win.delegate = nil
                win.orderOut(nil)
                window = nil
            }
            return
        }

        let root = VStack(alignment: .leading, spacing: 12) {
            DeviceApprovalCardView(
                session: summary,
                onReject: { controller.rejectPendingPairing() },
                onApprove: { controller.confirmPendingPairing() }
            )
        }
        .padding(16)
        .frame(width: 360)

        if let existing = window, let hosting = existing.contentViewController as? NSHostingController<AnyView> {
            hosting.rootView = AnyView(root)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(rootView: AnyView(root))
        let win = NSPanel(contentViewController: hosting)
        win.title = "Porthole Device Approval"
        win.styleMask = [.titled, .closable]
        win.level = .floating
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        if activeController?.activeSession?.awaitingSASConfirmation == true {
            activeController?.rejectPendingPairing()
        }
    }
}

@MainActor
final class HostAppDelegate: NSObject, NSApplicationDelegate {
    let sessionController = SessionController()
    let permissionMonitor = PermissionMonitor()

    func applicationDidFinishLaunching(_ notification: Notification) {
        sessionController.onPendingApprovalChanged = { [weak self] summary in
            guard let self else { return }
            PairingApprovalWindowManager.shared.update(
                summary: summary,
                controller: self.sessionController
            )
        }
        sessionController.start()
        permissionMonitor.refresh()
        let seen = UserDefaults.standard.bool(forKey: "hasSeenOnboarding")
        if !seen || !permissionMonitor.allRequiredGranted {
            OnboardingWindowManager.shared.show(
                permissions: permissionMonitor,
                sessionController: sessionController
            )
        }
    }
}

@main
struct PortholeHostApp: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            HostMenuPopoverView(
                controller: appDelegate.sessionController,
                permissions: appDelegate.permissionMonitor,
                openOnboardingWindow: {
                    OnboardingWindowManager.shared.show(
                        permissions: appDelegate.permissionMonitor,
                        sessionController: appDelegate.sessionController
                    )
                }
            )
        } label: {
            Image(
                systemName: appDelegate.sessionController.activeSession != nil
                    ? "dot.radiowaves.left.and.right"
                    : "circle.circle.fill"
            )
            .accessibilityLabel("Porthole Host")
        }
        .menuBarExtraStyle(.window)
    }
}
