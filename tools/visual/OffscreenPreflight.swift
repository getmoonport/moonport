import AppKit
import CoreGraphics

let display = CGMainDisplayID()
let screen = NSScreen.screens.first {
    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
}
let scale = screen?.backingScaleFactor ?? 0
let awake = display != 0 && CGDisplayIsActive(display) != 0 && CGDisplayIsAsleep(display) == 0
let session = CGSessionCopyCurrentDictionary() as? [String: Any]
let console = session?[kCGSessionOnConsoleKey as String] as? Bool == true
let loggedIn = session?[kCGSessionLoginDoneKey as String] as? Bool == true
let locked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
let permission = CGPreflightScreenCaptureAccess()
print("scale=\(scale) awake=\(awake) console=\(console) logged_in=\(loggedIn) locked=\(locked) permission=\(permission)")
exit(awake && console && loggedIn && !locked && scale == 2 && permission ? 0 : 3)
