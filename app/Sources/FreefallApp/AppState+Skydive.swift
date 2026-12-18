import FreefallClient
import FreefallCore
import AppKit
import Foundation

/// Outskill fix (18 Dec 2026): Skydive mode, applied (rules: FreefallCore/SkydiveMode.swift).
///
/// The switch (onboarding's Voice page and Settings > General, default on)
/// turns on spoken replies, the companion and drawings, Drive mode when the
/// user already allowed Drive (never skipping that consent), and Gemini Live
/// as the Live model. Live itself starts at launch and when onboarding
/// finishes, through `setLive`, so the disclosure and microphone checks run as
/// usual. ⌃⇧L turns Live on and off from any app. Whatever stays off is said
/// in plain words (`skydiveNote`).
extension AppState {
    /// The menu-bar and popover label while Live listens.
    static let liveLabel = "LIVE"

    /// Outskill fix (18 Dec 2026): a speech model finished downloading (a
    /// Download button in onboarding or Settings). It becomes the picked
    /// speech to text only when Live cannot carry the voice anyway
    /// (`SkydiveMode.pickDownloadedModel`); otherwise the brain uses it for
    /// push to talk by itself and Live stays on.
    func useDownloadedSpeech(_ id: String) {
        guard SkydiveMode.pickDownloadedModel(skydiveMode: skydiveMode,
                                              geminiKey: keyIsSaved(SkydiveMode.geminiKeyAccount)) else { return }
        speechModel = id
    }

    /// What Skydive mode can turn on now.
    var skydivePlan: SkydiveMode.Plan {
        SkydiveMode.plan(geminiKey: keyIsSaved(SkydiveMode.geminiKeyAccount),
                         localSpeech: LocalSpeechModel.named(speechModel)?.name,
                         voiceLocal: voiceLocal || (speechModel.isEmpty && voiceStaysLocal),
                         driveConsent: driveConsent, talk: companion.talk)
    }

    /// Why Live cannot start now (nil = it can).
    var liveProblem: String? {
        SkydiveMode.liveProblem(geminiKey: keyIsSaved(SkydiveMode.geminiKeyAccount),
                                localSpeech: LocalSpeechModel.named(speechModel)?.name,
                                voiceLocal: voiceLocal || (speechModel.isEmpty && voiceStaysLocal),
                                talk: companion.talk)
    }

    /// The one line under the switch.
    var skydiveSummary: String {
        skydiveMode ? SkydiveMode.summary(skydivePlan, liveOn: live)
            : "Off: hold \(companion.talk.display) to talk, answers are written, and the mode stays as you set it."
    }

    /// The switch. On: apply the settings now and, once set up, start Live
    /// (`startLive: false` while onboarding is still open). Off: Live ends,
    /// replies are written only, and Drive goes back to Background.
    func setSkydiveMode(_ on: Bool, startLive: Bool = true) {
        if on {
            skydiveMode = true
            applySkydiveMode()
            if startLive && onboarded { startSkydiveLive() }
        } else {
            skydiveMode = false
            defaults.set(false, forKey: SkydiveMode.appliedKey)  // on again applies the settings again
            skydiveNote = nil
            if live { setLive(false) }
            voiceOn = false
            if mode == .drive { mode = .background }
        }
    }

    /// Spoken replies, the companion and drawings on; Drive when allowed;
    /// Gemini Live as the Live model when its key is saved. Recorded as
    /// applied, so a later launch keeps what the user changes by hand.
    @discardableResult
    func applySkydiveMode() -> SkydiveMode.Plan {
        let p = skydivePlan
        defaults.set(true, forKey: SkydiveMode.appliedKey)
        if p.speakReplies && !voiceOn { voiceOn = true }
        if p.showCompanion && !showBuddy { showBuddy = true }
        if p.drawing && !drawingOn { drawingOn = true }
        if p.drive && mode != .drive { mode = .drive }  // only with the Drive consent (plan.drive)
        if p.live && liveProvider != SkydiveMode.liveProvider { liveProvider = SkydiveMode.liveProvider }
        skydiveNote = p.notes.first
        return p
    }

    /// Live on when it can be; otherwise push to talk stays and the note says why.
    func startSkydiveLive() {
        let p = skydivePlan
        skydiveNote = p.notes.first
        guard skydiveMode, p.live, !live else { return }
        setLive(true)
    }

    /// At launch (after the first connect) and when onboarding finishes.
    func skydiveLaunch() {
        guard skydiveMode, onboarded else { return }
        if !defaults.bool(forKey: SkydiveMode.appliedKey) { applySkydiveMode() }
        startSkydiveLive()
    }

    /// ⌃⇧L: Live on or off from any app. When Live cannot start, the
    /// companion says why in plain words and push to talk stays.
    func toggleLive() {
        if live {
            setLive(false)
            return
        }
        if let why = liveProblem {
            skydiveNote = why
            notify(CompanionNotice(short: "Live is off", full: why), state: .error)
            return
        }
        setLive(true)
    }
}

// MARK: - Drive asks for its consent where it is picked

/// Outskill fix (18 Dec 2026): a click on Drive while Drive is not allowed
/// asks right there (FreefallCore/DriveConsentAsk.swift) instead of doing
/// nothing. Only an explicit Allow gives the consent and switches to Drive.
extension AppState {
    func pickMode(_ m: InputMode) {
        switch ModePick.outcome(picked: m, current: mode, driveAllowed: driveConsent) {
        case .switchTo(let next):
            mode = next
        case .askDriveConsent:
            guard let after = ModePick.afterAsking(allowed: confirmDrive()) else { return }  // Cancel: nothing changes
            driveConsent = after.driveConsent
            mode = after.mode
        case .nothing:
            break
        }
    }

    /// The question, as a dialog. Allow has no key (Return does nothing) and
    /// Esc answers Cancel: only a click on Allow gives the consent.
    static func askDriveConsent() -> Bool {
        let a = NSAlert()
        a.messageText = ModePick.driveQuestion
        a.informativeText = ModePick.driveDetail
        a.alertStyle = .warning
        let allow = a.addButton(withTitle: ModePick.allowButton)
        a.addButton(withTitle: ModePick.cancelButton)  // NSAlert gives a Cancel button the Esc key
        allow.keyEquivalent = ""
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }
}
