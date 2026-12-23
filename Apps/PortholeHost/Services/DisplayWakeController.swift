import Foundation
import IOKit.pwr_mgt
import Synchronization

/// Wakes sleeping Mac displays when an approved Porthole session connects or switches monitors,
/// and holds a display-idle sleep prevention assertion until the session ends.
public final class DisplayWakeController: Sendable {
    private let assertionMutex = Mutex<IOPMAssertionID?>(nil)

    public init() {}

    deinit {
        releaseAssertion()
    }

    /// Declares local user activity to wake sleeping displays immediately and holds a display-awake assertion.
    public func wakeAndHoldDisplayAwake() {
        var activityID = IOPMAssertionID(0)
        _ = IOPMAssertionDeclareUserActivity(
            "Porthole Remote Session" as CFString,
            kIOPMUserActiveLocal,
            &activityID
        )

        assertionMutex.withLock { current in
            guard current == nil else { return }
            var newID = IOPMAssertionID(0)
            let kr = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Porthole Active Remote Session" as CFString,
                &newID
            )
            if kr == kIOReturnSuccess {
                current = newID
            }
        }
    }

    /// Releases the display-awake assertion so normal macOS display sleep resumes after disconnect.
    public func releaseAssertion() {
        assertionMutex.withLock { current in
            if let id = current {
                _ = IOPMAssertionRelease(id)
                current = nil
            }
        }
    }
}
