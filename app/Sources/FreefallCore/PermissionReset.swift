import Foundation

/// Outskill fix (17 Dec 2026): clear macOS's saved privacy entry for this app.
///
/// macOS ties Screen Recording, Accessibility, Microphone and Input Monitoring
/// to the app's code signature. After an update, a rebuild, or a second copy
/// with the same bundle id, System Settings can still show the switch ON while
/// macOS refuses it for this copy ("Failed to match existing code requirement"
/// in tccd's log). The page then says "Not allowed" next to a switch that looks
/// on, and turning it off and on again does not help. `tccutil reset SERVICE
/// BUNDLE-ID` removes that entry for this app only (no admin password needed);
/// asking again then adds a fresh entry for the copy that is running.
public enum PermissionReset {
    public static let tool = "/usr/bin/tccutil"

    /// The `tccutil` service for a Privacy & Security pane anchor.
    public static func service(forPane pane: String) -> String? {
        switch pane {
        case "Privacy_Accessibility": "Accessibility"
        case "Privacy_ScreenCapture": "ScreenCapture"
        case "Privacy_Microphone": "Microphone"
        case "Privacy_ListenEvent": "ListenEvent"
        default: nil
        }
    }

    /// `tccutil` arguments that reset one permission for one app, or nil when
    /// the pane is unknown or the bundle id is empty (a bare `tccutil reset
    /// SERVICE` would reset that permission for every app on the Mac).
    public static func arguments(pane: String, bundleID: String?) -> [String]? {
        guard let service = service(forPane: pane),
              let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty
        else { return nil }
        return ["reset", service, id]
    }

    /// One line under a permission that is not allowed yet.
    public static let question = "Switched on in Settings but still Not allowed?"
    /// What the button does, for VoiceOver and the tooltip.
    public static let explanation = "macOS may be keeping the entry of an older copy. Reset removes it for this "
        + "app only and asks again; then switch it on in the list."
}

/// Outskill fix: the name this copy goes by in System Settings' lists
/// (CFBundleDisplayName, e.g. freefall_mac), so hints name what the user sees.
public enum AppIdentity {
    public static func displayName(_ info: [String: Any]?) -> String {
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let v = info?[key] as? String, !v.trimmingCharacters(in: .whitespaces).isEmpty { return v }
        }
        return "Freefall"
    }
    public static var displayName: String { displayName(Bundle.main.infoDictionary) }
}

/// Outskill fix (18 Dec 2026): what a click on "Open Settings" for
/// Accessibility does. Asking macOS with the prompt option shows its own
/// "would like to control this computer" dialog; opening the System Settings
/// page as well left that dialog on screen after the user switched access on
/// in the page (macOS closes it only through its own buttons). So the first
/// request in this process only asks: the dialog's "Open System Settings"
/// opens the page and closes the dialog. Any later click (already asked this
/// run), or an app that is already allowed, opens the page with no dialog.
/// A Reset (PermissionsModel.reset) clears the "asked" mark, so macOS asks
/// once more for the fresh entry.
public enum AccessibilityRequest {
    public enum Action: Equatable, Sendable {
        /// Show macOS's dialog only (no page opened by Freefall).
        case prompt
        /// Open Privacy & Security > Accessibility, no dialog.
        case openPane
    }

    public static func action(trusted: Bool, promptedBefore: Bool) -> Action {
        trusted || promptedBefore ? .openPane : .prompt
    }
}
