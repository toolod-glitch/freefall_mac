import Foundation

/// Outskill fix (18 Dec 2026): a click on the Drive segment (menu-bar popover
/// and Settings > General) while Drive is not allowed used to be ignored in
/// silence, with only a hover tooltip, so it looked as if Freefall had closed.
/// Now it asks right there; only an explicit Allow gives the Drive consent
/// and switches to Drive. Cancel (or Esc) leaves everything as it was.
public enum ModePick {
    public enum Outcome: Equatable, Sendable {
        /// Switch to this mode at once.
        case switchTo(InputMode)
        /// Drive is not allowed yet: ask for the Drive consent first.
        case askDriveConsent
        /// Already in this mode.
        case nothing
    }

    public static func outcome(picked: InputMode, current: InputMode, driveAllowed: Bool) -> Outcome {
        if picked == current { return .nothing }
        if picked == .drive && !driveAllowed { return .askDriveConsent }
        return .switchTo(picked)
    }

    /// After the question: the consent and mode to set, or nil to change nothing.
    public static func afterAsking(allowed: Bool) -> (driveConsent: Bool, mode: InputMode)? {
        allowed ? (true, .drive) : nil
    }

    public static let driveQuestion = "Allow Drive?"
    public static let driveDetail = "Drive uses your real mouse and keyboard. Press Esc twice to stop. "
        + "You can turn this off again in Settings > Safety."
    public static let allowButton = "Allow"
    public static let cancelButton = "Cancel"
    /// The Drive segment's tooltip while Drive is not allowed.
    public static let driveNotAllowedHelp = "Drive uses your real mouse and keyboard. Click to allow it."
}
