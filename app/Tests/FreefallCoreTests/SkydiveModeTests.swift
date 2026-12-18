import FreefallCore
import Testing

/// Outskill fix (18 Dec 2026): Skydive mode's rules (FreefallCore/SkydiveMode.swift).
@Suite struct SkydiveModeTests {
    let talk = Shortcut.defaultTalk

    @Test func withAGeminiKeyAndDriveAllowedEverythingIsOn() {
        let p = SkydiveMode.plan(geminiKey: true, localSpeech: nil, voiceLocal: false, driveConsent: true, talk: talk)
        #expect(p.live && p.drive && p.speakReplies && p.showCompanion && p.drawing)
        #expect(p.notes.isEmpty)
        #expect(SkydiveMode.summary(p, liveOn: true).contains("Live is listening"))
        #expect(SkydiveMode.liveProvider == "gemini-live:gemini-live-1")
    }

    @Test func withoutAGeminiKeyPushToTalkStaysAndSaysWhy() {
        let p = SkydiveMode.plan(geminiKey: false, localSpeech: nil, voiceLocal: false, driveConsent: true, talk: talk)
        #expect(!p.live && p.drive && p.speakReplies)
        #expect(p.notes.count == 1)
        #expect(p.notes[0].contains("Gemini key") && p.notes[0].contains("aistudio.google.com"))
        #expect(p.notes[0].contains("hold \(talk.display) to talk"))
    }

    @Test func driveIsNeverOnWithoutTheDriveConsent() {
        let p = SkydiveMode.plan(geminiKey: true, localSpeech: nil, voiceLocal: false, driveConsent: false, talk: talk)
        #expect(p.live && !p.drive)
        #expect(p.notes.count == 1 && p.notes[0].contains("Allow Drive mode") && p.notes[0].contains("Settings > Safety"))
    }

    @Test func aVoiceThatStaysOnThisMacKeepsLiveOffAndNamesTheSetting() {
        let model = SkydiveMode.plan(geminiKey: true, localSpeech: "Parakeet v3", voiceLocal: false, driveConsent: true, talk: talk)
        #expect(!model.live && model.notes[0].contains("Parakeet v3") && model.notes[0].contains("Cloud"))
        let server = SkydiveMode.plan(geminiKey: true, localSpeech: nil, voiceLocal: true, driveConsent: true, talk: talk)
        #expect(!server.live && server.notes[0].contains("Voice stays on this Mac"))
        // The key comes first: with neither, the missing key is what to fix.
        let both = SkydiveMode.liveProblem(geminiKey: false, localSpeech: "Parakeet v3", voiceLocal: true, talk: talk)
        #expect(both?.contains("Gemini key") == true)
    }

    @Test func theLiveShortcutClashesWithNoFreefallOrMacOSShortcut() {
        let live = SkydiveMode.liveShortcut
        #expect(live.display == "⌃⇧L")
        #expect(live == Shortcut("control+shift+l"))
        #expect(live != Shortcut.defaultTalk && live != SystemShortcuts.fallbackTalk && live != Shortcut.defaultOpen)
        #expect(ShortcutRules.conflict(live) == nil)
        #expect(SkydiveMode.shortcutProblem(talk: .defaultTalk, stop: nil, open: .defaultOpen) == nil)
        #expect(SkydiveMode.shortcutProblem(talk: SystemShortcuts.fallbackTalk, stop: nil, open: nil) == nil)
        // A user who picked ⌃⇧L for one of their own shortcuts keeps it; Live gets no shortcut.
        #expect(SkydiveMode.shortcutProblem(talk: .defaultTalk, stop: live, open: nil)?.contains("Settings > Shortcuts") == true)
    }

    /// Outskill fix (18 Dec 2026): a finished download keeps Live on in Skydive
    /// mode with a Gemini key (the brain uses the model for push to talk by
    /// itself); otherwise it becomes the picked speech to text, as before.
    @Test func aDownloadedModelIsPickedOnlyWhenLiveCannotCarryTheVoice() {
        #expect(!SkydiveMode.pickDownloadedModel(skydiveMode: true, geminiKey: true))
        #expect(SkydiveMode.pickDownloadedModel(skydiveMode: true, geminiKey: false))
        #expect(SkydiveMode.pickDownloadedModel(skydiveMode: false, geminiKey: true))
        #expect(SkydiveMode.pickDownloadedModel(skydiveMode: false, geminiKey: false))
    }

    @Test func theOneClickSpeechOfferShowsOnlyWhilePushToTalkHasNoSpeechToText() {
        let m = LocalSpeechModel.named(LocalSpeechModel.defaultID)!
        let offer = SkydiveMode.speechOffer(openAIKey: false, modelState: .missing, picked: nil, model: m)
        #expect(offer?.contains("Download Parakeet v3 (670 MB, once)") == true)
        #expect(offer?.contains("no OpenAI key") == true)
        #expect(SkydiveMode.speechOffer(openAIKey: false, modelState: .failed("x"), picked: nil, model: m) != nil)
        #expect(SkydiveMode.speechOffer(openAIKey: true, modelState: .missing, picked: nil, model: m) == nil)
        #expect(SkydiveMode.speechOffer(openAIKey: false, modelState: .ready, picked: nil, model: m) == nil)
        #expect(SkydiveMode.speechOffer(openAIKey: false, modelState: .checking, picked: nil, model: m) == nil)
        #expect(SkydiveMode.speechOffer(openAIKey: false, modelState: .downloading(0.4), picked: nil, model: m) == nil)
        #expect(SkydiveMode.speechOffer(openAIKey: false, modelState: .missing, picked: "whisper:small", model: m) == nil)
    }
}
