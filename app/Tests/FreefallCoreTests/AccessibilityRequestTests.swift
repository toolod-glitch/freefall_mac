import FreefallCore
import Testing

/// Outskill fix (18 Dec 2026): macOS's Accessibility dialog stayed on screen
/// after access was given, because Freefall showed it and opened the
/// System Settings page too. Now it is the dialog or the page, never both.
@Suite struct AccessibilityRequestTests {
    @Test func theFirstRequestOnlyShowsMacOSsDialog() {
        #expect(AccessibilityRequest.action(trusted: false, promptedBefore: false) == .prompt)
    }

    @Test func aLaterClickOpensThePageWithoutAnotherDialog() {
        #expect(AccessibilityRequest.action(trusted: false, promptedBefore: true) == .openPane)
    }

    @Test func anAllowedAppNeverSeesTheDialog() {
        #expect(AccessibilityRequest.action(trusted: true, promptedBefore: false) == .openPane)
        #expect(AccessibilityRequest.action(trusted: true, promptedBefore: true) == .openPane)
    }

    /// Reset clears the mark (PermissionsModel.reset), so the fresh entry is asked for once.
    @Test func afterAResetItAsksOnceMore() {
        var prompted = true
        prompted = false  // what Reset does
        #expect(AccessibilityRequest.action(trusted: false, promptedBefore: prompted) == .prompt)
        prompted = true
        #expect(AccessibilityRequest.action(trusted: false, promptedBefore: prompted) == .openPane)
    }
}
