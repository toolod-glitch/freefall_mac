import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Outskill fix (18 Dec 2026): Skydive mode in the app (AppState+Skydive.swift)
/// and updates off in this fork (UpdateController). No microphone, Keychain
/// or network: every test has no Gemini key, so Live is never started.

@MainActor
private func skydiveState(_ suite: String) -> (AppState, UserDefaults) {
    KeychainStore.service = "ai.freefall.skydive-tests"  // never the real keys
    AppState.keyPresence.clear()
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store)
    s.keyIsSaved = { _ in false }
    return (s, store)
}

@MainActor @Test func skydiveModeIsOnByDefaultButChangesNothingUntilApplied() {
    let (s, store) = skydiveState("ai.freefall.app.skydive-default")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.skydive-default") }
    #expect(s.skydiveMode)
    #expect(!s.live && !s.voiceOn, "a new AppState opens no microphone and speaks nothing by itself")
    #expect(!store.bool(forKey: SkydiveMode.appliedKey))
}

@MainActor @Test func turningSkydiveModeOnSpeaksRepliesShowsTheCompanionAndSaysWhyLiveIsOff() {
    let (s, store) = skydiveState("ai.freefall.app.skydive-on")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.skydive-on") }
    s.skydiveMode = false
    s.voiceOn = false
    // showBuddy and drawingOn are left on: they drive the shared overlay,
    // which other suites draw on in parallel.
    s.mode = .background
    s.driveConsent = true
    s.setSkydiveMode(true, startLive: false)
    #expect(s.skydiveMode && s.voiceOn && s.showBuddy && s.drawingOn)
    #expect(s.mode == .drive, "Drive, because the user already allowed it")
    #expect(!s.live, "no Gemini key: push to talk stays")
    #expect(s.skydiveNote?.contains("Gemini key") == true)
    #expect(store.bool(forKey: SkydiveMode.appliedKey))
    #expect(s.skydiveSummary.contains("Gemini key"))
}

@MainActor @Test func skydiveModeNeverSkipsTheDriveConsent() {
    let (s, store) = skydiveState("ai.freefall.app.skydive-consent")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.skydive-consent") }
    s.driveConsent = false
    s.mode = .background
    s.setSkydiveMode(true, startLive: false)
    #expect(s.mode == .background && !s.driveConsent)
    #expect(s.skydivePlan.notes.contains { $0.contains("Allow Drive mode") })
}

@MainActor @Test func turningSkydiveModeOffGoesBackToPushToTalkAndWrittenReplies() {
    let (s, store) = skydiveState("ai.freefall.app.skydive-off")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.skydive-off") }
    s.driveConsent = true
    s.setSkydiveMode(true, startLive: false)
    #expect(s.mode == .drive && s.voiceOn)
    s.setSkydiveMode(false)
    #expect(!s.skydiveMode && !s.voiceOn && s.mode == .background && !s.live)
    #expect(!store.bool(forKey: SkydiveMode.appliedKey))
    #expect(AppState(store: store).skydiveMode == false, "the choice is saved")
}

@MainActor @Test func aLaterLaunchKeepsWhatTheUserChangedByHand() {
    let (s, store) = skydiveState("ai.freefall.app.skydive-launch")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.skydive-launch") }
    s.onboarded = true
    s.skydiveLaunch()  // the first launch applies the settings once
    #expect(s.voiceOn && store.bool(forKey: SkydiveMode.appliedKey))
    s.voiceOn = false  // the user turns spoken replies off
    s.skydiveLaunch()  // the next launch
    #expect(!s.voiceOn && !s.live)
}

@MainActor @Test func theLiveShortcutWithoutAGeminiKeySaysWhyAndOpensNoMicrophone() {
    let (s, store) = skydiveState("ai.freefall.app.skydive-toggle")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.skydive-toggle") }
    s.toggleLive()
    #expect(!s.live && !s.wantsLive)
    #expect(s.overlay.model.state == .error && s.answerIsProblem)
    #expect(s.answer?.contains("Gemini key") == true)
}

@MainActor @Test func theMenuBarSaysLiveWhileLiveListens() {
    let (s, store) = skydiveState("ai.freefall.app.skydive-label")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.skydive-label") }
    #expect(!s.menuBarTitle.hasPrefix("LIVE"))
    s.live = true
    #expect(s.menuBarTitle.hasPrefix("LIVE · "))
    s.live = false
}

// MARK: - Updates off in this fork

@MainActor @Test func thisForkNeverChecksTheOfficialReleases() {
    let suite = "ai.freefall.app.skydive-updates"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }
    #expect(!UpdateCheck.enabled)
    #expect(UpdateCheck.offNote.contains("Outskill GitHub repo"))
    let state = AppState(store: store)
    state.updateDaily = true  // even with the daily check turned on
    let u = UpdateController(state: state, appURL: URL(fileURLWithPath: "/nonexistent/Freefall.app"), current: "0.2.0")
    #expect(!u.updatesEnabled)
    u.dailyTick()
    u.check(.daily)
    #expect(u.phase == .idle)
    #expect(store.object(forKey: "updateLastCheck") == nil, "nothing was asked")
}

// MARK: - Speed setting reaches the brain

/// Outskill fix (18 Dec 2026): the Careful / Fast slider was saved but never
/// sent; the brain now gets it as session.create `speed` (Fast: 0.6 s after a click).
@MainActor @Test func theSpeedSliderBecomesTheWordTheBrainReads() {
    #expect(AppState.speedWord(0) == "careful")
    #expect(AppState.speedWord(0.5) == "normal")
    #expect(AppState.speedWord(1) == "fast")
    #expect(SessionConfig().speed == "normal", "not sent unless the user moved the slider")
}

// MARK: - Drive asks for its consent where it is picked

@MainActor @Test func pickingDriveWithoutConsentAsksAndAllowSwitches() {
    let (s, store) = skydiveState("ai.freefall.app.drive-ask-allow")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.drive-ask-allow") }
    s.driveConsent = false
    s.mode = .background
    var asked = 0
    s.confirmDrive = { asked += 1; return true }
    s.pickMode(.drive)
    #expect(asked == 1 && s.driveConsent && s.mode == .drive)
    s.pickMode(.guide)
    s.pickMode(.drive)  // allowed now: no second question
    #expect(asked == 1 && s.mode == .drive)
}

@MainActor @Test func cancellingTheDriveQuestionChangesNothing() {
    let (s, store) = skydiveState("ai.freefall.app.drive-ask-cancel")
    defer { store.removePersistentDomain(forName: "ai.freefall.app.drive-ask-cancel") }
    s.driveConsent = false
    s.mode = .guide
    var asked = 0
    s.confirmDrive = { asked += 1; return false }
    s.pickMode(.drive)
    #expect(asked == 1 && !s.driveConsent && s.mode == .guide)
    s.pickMode(.background)  // other modes never ask
    #expect(asked == 1 && s.mode == .background)
}
