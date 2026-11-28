import CoreGraphics
import Foundation

/// Whether the Mac's screen is locked. While it is, real (HID) keyboard and mouse events go to the lock screen
/// (typed text would land in the password field), so UseMac refuses real input and foreground bursts with
/// `SCREEN_LOCKED` before sending anything. Background steps (Accessibility actions, `setValue`, events posted
/// to a pid) and the browser tools keep working: people lock the screen and leave agents working.
public enum ScreenLockMonitor {
    public static let errorCode = "SCREEN_LOCKED"

    /// Reads the current GUI session. Not locked when there is no session information (XCTest, CI, SSH).
    public static func isScreenLocked() -> Bool {
        isLocked(session: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    /// Locked when the session says its screen is locked, or when it is not on the console (another user's
    /// session is in front, after fast user switching). A nil dictionary means not locked.
    public static func isLocked(session: [String: Any]?) -> Bool {
        guard let session else { return false }
        if flag(session["CGSSessionScreenIsLocked"]) == true { return true }
        if let onConsole = flag(session["kCGSSessionOnConsoleKey"]), !onConsole { return true }
        return false
    }

    /// The session dictionary holds CFBoolean or CFNumber values, which bridge as Bool or NSNumber.
    static func flag(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    /// The refusal for a step that would post real input.
    static func inputRefusalMessage(input: String) -> String {
        "The Mac's screen is locked, so UseMac did not send real \(input): it would have gone to the lock screen. \(nextSteps)"
    }

    /// The refusal for a foreground burst.
    static let burstRefusalMessage = "The Mac's screen is locked, so UseMac did not bring the app to the front or send real input. \(nextSteps)"

    /// A native capture that failed while the screen is locked.
    static let captureFailedMessage = "The capture failed while the Mac's screen is locked. Use observe, background steps or the browser_* tools, or wait until the user unlocks the Mac."

    private static let nextSteps = "Use background steps (setValue, axAction, click on an element with AXPress) or the browser_* tools, or wait until the user unlocks the Mac. Never try to unlock it or type a password."
}
