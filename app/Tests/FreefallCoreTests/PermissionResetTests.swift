import FreefallCore
import Testing

/// Outskill fix (17 Dec 2026): Reset clears only this app's stale privacy
/// entry (a switch System Settings shows ON for an older copy).
struct PermissionResetTests {
    @Test func eachPaneMapsToItsTccutilService() {
        #expect(PermissionReset.service(forPane: "Privacy_Accessibility") == "Accessibility")
        #expect(PermissionReset.service(forPane: "Privacy_ScreenCapture") == "ScreenCapture")
        #expect(PermissionReset.service(forPane: "Privacy_Microphone") == "Microphone")
        #expect(PermissionReset.service(forPane: "Privacy_ListenEvent") == "ListenEvent")
        #expect(PermissionReset.service(forPane: "Privacy_Camera") == nil)
    }

    @Test func resetNamesThisAppOnly() {
        #expect(PermissionReset.arguments(pane: "Privacy_ScreenCapture", bundleID: "ai.freefall.app")
            == ["reset", "ScreenCapture", "ai.freefall.app"])
        #expect(PermissionReset.arguments(pane: "Privacy_Accessibility", bundleID: " ai.freefall.app\n")
            == ["reset", "Accessibility", "ai.freefall.app"])
    }

    /// `tccutil reset SERVICE` with no bundle id resets it for every app on the Mac.
    @Test func neverResetsForEveryApp() {
        #expect(PermissionReset.arguments(pane: "Privacy_Accessibility", bundleID: nil) == nil)
        #expect(PermissionReset.arguments(pane: "Privacy_Accessibility", bundleID: "") == nil)
        #expect(PermissionReset.arguments(pane: "Privacy_Accessibility", bundleID: "   ") == nil)
        #expect(PermissionReset.arguments(pane: "Privacy_Unknown", bundleID: "ai.freefall.app") == nil)
    }

    @Test func toolIsTheSystemTccutil() {
        #expect(PermissionReset.tool == "/usr/bin/tccutil")
    }

    @Test func hintsNameTheCopyAsSystemSettingsListsIt() {
        #expect(AppIdentity.displayName(["CFBundleDisplayName": "freefall_mac", "CFBundleName": "Freefall"]) == "freefall_mac")
        #expect(AppIdentity.displayName(["CFBundleName": "Freefall"]) == "Freefall")
        #expect(AppIdentity.displayName(["CFBundleDisplayName": "  "]) == "Freefall")
        #expect(AppIdentity.displayName(nil) == "Freefall")
    }
}
