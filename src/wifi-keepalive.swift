import IOKit.pwr_mgt
import Foundation

// Declares "remote" user activity to IOKit power management. Unlike
// kIOPMUserActiveLocal (physical key/mouse/trackpad input, which wakes the
// display), kIOPMUserActiveRemote tells the system there is live remote
// engagement (e.g. an SSH/mosh session) WITHOUT waking the display or lid.
// Calling this periodically keeps background subsystems (notably Wi-Fi
// scanning/roaming) from being throttled by the "user is idle/display is
// asleep" heuristic while the lid stays closed.
var assertionID: IOPMAssertionID = 0
let result = IOPMAssertionDeclareUserActivity(
    "wifi-guardian keepalive" as CFString,
    kIOPMUserActiveRemote,
    &assertionID
)

if result == kIOReturnSuccess {
    print("ok")
} else {
    print("failed: \(result)")
    exit(1)
}
