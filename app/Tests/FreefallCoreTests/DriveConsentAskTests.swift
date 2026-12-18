import FreefallCore
import Testing

/// Outskill fix (18 Dec 2026): a Drive click without the Drive consent asks
/// for it instead of being ignored in silence.
@Suite struct DriveConsentAskTests {
    @Test func driveWithoutConsentAsksFirst() {
        for current in [InputMode.dryRun, .background, .guide] {
            #expect(ModePick.outcome(picked: .drive, current: current, driveAllowed: false) == .askDriveConsent)
        }
    }

    @Test func driveWithConsentAndEveryOtherModeSwitchAtOnce() {
        #expect(ModePick.outcome(picked: .drive, current: .background, driveAllowed: true) == .switchTo(.drive))
        for m in [InputMode.dryRun, .background, .guide] {
            #expect(ModePick.outcome(picked: m, current: .drive, driveAllowed: false) == .switchTo(m))
        }
        #expect(ModePick.outcome(picked: .guide, current: .guide, driveAllowed: false) == .nothing)
    }

    @Test func onlyAllowGivesTheConsentAndDrive() {
        #expect(ModePick.afterAsking(allowed: true)! == (true, .drive))
        #expect(ModePick.afterAsking(allowed: false) == nil)
        #expect(ModePick.driveDetail.contains("real mouse and keyboard") && ModePick.driveDetail.contains("Esc twice"))
    }
}
