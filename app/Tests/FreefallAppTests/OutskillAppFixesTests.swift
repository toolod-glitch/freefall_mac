import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// Outskill fixes (17 Dec 2026) in the app: the first-model pick never
/// falls back to Demo, a mode change reaches the brain at once, practice
/// mode is said plainly, NVIDIA can be set up in onboarding, the voice page
/// says when Cloud needs a key, and the disclosure warns about a brain the
/// app did not start.

@MainActor
private func pickedState(_ suite: String) -> AppState {
    KeychainStore.service = "ai.freefall.outskill-tests"  // never the real keys
    AppState.keyPresence.clear()
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    let s = AppState(store: store)
    s.keyIsSaved = { _ in false }
    s.checkCodexSignIn = { done in done() }  // no `codex` process in tests
    s.listOllamaModels = { done in done([]) }  // no network in tests
    s.applyBrainSettings = {}
    return s
}

@MainActor
private func pick(_ s: AppState) {
    var finished = false
    s.pickFirstModel { finished = true }
    let deadline = Date().addingTimeInterval(2)
    while !finished, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    #expect(finished)
}

// MARK: - The Demo trap

@MainActor @Test func aPickedLocalModelIsKeptWhenOllamaIsNotRunningAtTheNextLaunch() {
    let s = pickedState("ai.freefall.app.outskill-local")
    s.listOllamaModels = { done in done(["qwen3-vl:4b-instruct"]) }
    pick(s)
    #expect(s.provider == "Local" && s.providerPickedForMe)
    s.listOllamaModels = { done in done([]) }  // Ollama not running at this launch
    pick(s)
    #expect(s.provider == "Local", "never downgraded to Demo")
    #expect(s.effectiveMode == s.mode && s.practiceNotice == nil)
}

@MainActor @Test func aPickedChatGPTPlanIsKeptWhenTheCodexCheckFindsNothing() {
    let s = pickedState("ai.freefall.app.outskill-chatgpt")
    s.checkCodexSignIn = { [unowned s] done in s.chatgptSignIn = .chatgpt; done() }
    pick(s)
    #expect(s.provider == ChatGPTPlan.providerName)
    s.checkCodexSignIn = { [unowned s] done in s.chatgptSignIn = .missing; done() }
    pick(s)
    #expect(s.provider == ChatGPTPlan.providerName, "never flipped to Demo")
}

@MainActor @Test func aSavedKeyStillUpgradesAPickedLocalModel() {
    let s = pickedState("ai.freefall.app.outskill-upgrade")
    s.listOllamaModels = { done in done(["qwen3-vl:4b-instruct"]) }
    pick(s)
    #expect(s.provider == "Local")
    s.keyIsSaved = { $0 == "OPENROUTER_API_KEY" }
    pick(s)
    #expect(s.provider == "OpenRouter", "a better model found later still replaces the app's pick")
}

@MainActor @Test func theDemoModelSaysPracticeModeEverywhere() {
    let s = onboardingState()
    s.chooseModel("Demo")
    s.mode = .background
    #expect(s.effectiveMode == .dryRun, "the scripted model still never sends input")
    #expect(s.practiceNotice == BrainLaunch.practiceForced)
    #expect(s.menuBarTitle.hasPrefix("Practice mode · "))
    s.chooseModel("NVIDIA")
    #expect(s.practiceNotice == nil && !s.menuBarTitle.hasPrefix("Practice"))
}

// MARK: - A mode change reaches the brain at once

@MainActor @Test func aModeChangeReconnectsAtOnceWithTheNewMode() {
    let s = onboardingState()
    s.autoStartBrain = true
    s.brainURL = "ws://127.0.0.1:8765/v1/session"
    var modes: [InputMode] = []
    s.ensureBrain = { [unowned s] _, _ in modes.append(s.effectiveMode) }  // never answers: no real brain
    s.mode = .background
    s.session = ClientSession(config: SessionConfig())  // an open session
    s.mode = .dryRun
    #expect(modes == [.dryRun], "reconnected without waiting for the next request")
    #expect(s.status == .connecting)
}

@MainActor @Test func aModeChangeWithNothingConnectedStartsNothing() {
    let s = onboardingState()
    var starts = 0
    s.ensureBrain = { _, _ in starts += 1 }
    s.mode = s.mode == .guide ? .background : .guide
    #expect(starts == 0)
}

// MARK: - Setup

@MainActor @Test func nvidiaCanBeSetUpInOnboarding() {
    #expect(OnboardingView.manualProviders.contains { $0.value == "NVIDIA" })
    let s = onboardingState()
    s.chooseModel("NVIDIA")
    #expect(s.provider == "NVIDIA" && s.providerSpec.hasPrefix("nvidia:"))
    #expect(s.keyAccountsForBrain.first == "NVIDIA_API_KEY")
    #expect(s.missingKey == "NVIDIA needs a key. Paste it in Settings > Models.")
}

@MainActor @Test func theVoicePageSaysCloudNeedsAKey() {
    let s = onboardingState()
    s.speechModel = ""
    s.keyIsSaved = { _ in false }
    let note = OnboardingView(state: s, flow: .walked(to: .voice)).speechNote
    #expect(note.contains("No OpenAI key") && note.contains("Parakeet v3") && note.contains("670 MB"))
    s.keyIsSaved = { $0 == "OPENAI_API_KEY" }
    #expect(OnboardingView(state: s, flow: .walked(to: .voice)).speechNote.hasPrefix("Nothing downloads"))
}

@MainActor @Test func theDisclosureWarnsAboutABrainTheAppDidNotStart() {
    let s = onboardingState()
    s.autoStartBrain = true
    s.brainURL = "ws://127.0.0.1:8765/v1/session"
    #expect(!s.usesForeignBrain && !s.disclosureText.contains(Disclosure.foreignBrainLine))
    s.autoStartBrain = false
    #expect(s.usesForeignBrain && s.disclosureText.hasSuffix(Disclosure.foreignBrainLine))
    s.brainReportsSpecs = ["nvidia:nvidia/nemotron-3.5-bolt-e4b"]  // the brain said what it uses
    #expect(!s.disclosureText.contains(Disclosure.foreignBrainLine) && s.disclosureText.contains("NVIDIA"))
}

/// Outskill fix (17 Dec 2026): the "+" hint names the copy the way System
/// Settings lists it, so a renamed build (freefall_mac) is easy to find.
@MainActor
@Test func notListedHintNamesTheRunningCopy() {
    #expect(OnboardingView.notListedHint(appName: "freefall_mac")
        == "If freefall_mac isn't in the list, click + under it and choose freefall_mac in its folder.")
}
