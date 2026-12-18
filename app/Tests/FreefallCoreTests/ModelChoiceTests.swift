import Foundation
import Testing
@testable import FreefallCore

/// Regression: an install left on the Demo model planned and never acted, with
/// one small line to say so, while a Codex CLI signed in with ChatGPT sat unused.
@Suite struct ModelChoiceTests {
    let noKeys: (String) -> Bool = { _ in false }

    @Test func demoSaysPlainlyThatItNeverActs() {
        #expect(ModelChoice.demoNotice.contains("Demo model"))
        #expect(ModelChoice.demoNotice.contains("never clicks or types"))
        #expect(ModelChoice.needsRealModel(provider: "Demo", keySaved: { _ in true }))
    }

    @Test func demoWithCodexSignedInOffersTheChatGPTPlan() {
        let offer = ModelChoice.offer(provider: "Demo", chatgpt: .chatgpt, keySaved: noKeys)
        #expect(offer?.provider == ChatGPTPlan.providerName)
        #expect(offer?.title == "Use my ChatGPT plan")
        #expect(offer?.note.contains("never clicks or types") == true)
    }

    @Test func chatGPTPlanIsOfferedOnlyWithAChatGPTSignIn() {
        for state in [ChatGPTPlan.SignIn.unchecked, .missing, .apiKey, .signedOut, .unknown] {
            let offer = ModelChoice.offer(provider: "Demo", chatgpt: state, keySaved: noKeys)
            #expect(offer != nil, "\(state)")
            #expect(offer?.provider == nil, "\(state)")
            #expect(offer?.title == "Pick a real model", "\(state)")
        }
    }

    @Test func demoWithASavedKeyOffersThatProvider() {
        let offer = ModelChoice.offer(provider: "Demo", chatgpt: .missing, keySaved: { $0 == "GEMINI_API_KEY" })
        #expect(offer?.provider == "Gemini")
        #expect(offer?.title == "Use Gemini")
    }

    @Test func missingKeyWithCodexSignedInOffersTheChatGPTPlan() {
        let offer = ModelChoice.offer(provider: "OpenAI", chatgpt: .chatgpt, keySaved: noKeys)
        #expect(offer?.provider == ChatGPTPlan.providerName)
        #expect(offer?.note.contains("OpenAI needs a key") == true)
    }

    @Test func missingKeyWithoutCodexPointsAtSettings() {
        let offer = ModelChoice.offer(provider: "OpenAI", chatgpt: .signedOut, keySaved: noKeys)
        #expect(offer != nil)
        #expect(offer?.provider == nil)
        #expect(offer?.note.contains("Settings > Models") == true)
    }

    @Test func aWorkingModelGetsNoOffer() {
        #expect(ModelChoice.offer(provider: "OpenAI", chatgpt: .chatgpt, keySaved: { $0 == "OPENAI_API_KEY" }) == nil)
        #expect(ModelChoice.offer(provider: ChatGPTPlan.providerName, chatgpt: .chatgpt, keySaved: noKeys) == nil)
        #expect(ModelChoice.offer(provider: "Local", chatgpt: .missing, keySaved: noKeys) == nil)
    }

    @Test func savingAKeyLeavesTheDemoModel() {
        #expect(ModelChoice.providerAfterSavingKey(current: "Demo", account: "ANTHROPIC_API_KEY") == "Anthropic")
        #expect(ModelChoice.providerAfterSavingKey(current: "Demo", account: "OPENAI_API_KEY") == "OpenAI")
        // A real provider the user picked is kept (the OpenAI key also serves voice).
        #expect(ModelChoice.providerAfterSavingKey(current: "Gemini", account: "OPENAI_API_KEY") == nil)
        #expect(ModelChoice.providerAfterSavingKey(current: "Demo", account: "NOT_A_KEY") == nil)
    }

    @Test func turningTheChatGPTPlanOffNeverGoesBackToDemo() {
        #expect(ModelChoice.providerAfterChatGPTOff(previous: "Demo") == ModelChoice.defaultProvider)
        #expect(ModelChoice.providerAfterChatGPTOff(previous: nil) == ModelChoice.defaultProvider)
        #expect(ModelChoice.providerAfterChatGPTOff(previous: ChatGPTPlan.providerName) == ModelChoice.defaultProvider)
        #expect(ModelChoice.providerAfterChatGPTOff(previous: "Anthropic") == "Anthropic")
        #expect(ModelChoice.providerAfterChatGPTOff(previous: "gone") == ModelChoice.defaultProvider)
    }
}

// MARK: - Outskill fixes (17 Dec 2026)

/// Outskill fixes (17 Dec 2026, a real first install): the Demo trap, a
/// clear practice mode, NVIDIA keys in the app, and NVIDIA named in the
/// disclosure.
@Suite struct OutskillFixesTests {
    // MARK: The Demo trap

    @Test func anAutomaticPickNeverMovesARealModelToDemo() {
        for real in ["Local", "OpenRouter", "NVIDIA", ChatGPTPlan.providerName] {
            #expect(!ModelChoice.autoPickMayReplace(current: real, with: "Demo"), "\(real) -> Demo")
            #expect(ModelChoice.autoPickMayReplace(current: "Demo", with: real), "Demo -> \(real) is an upgrade")
        }
        #expect(ModelChoice.autoPickMayReplace(current: "Local", with: "OpenRouter"))
        #expect(ModelChoice.autoPickMayReplace(current: "Demo", with: "Demo"))
    }

    @Test func onlyKeyedProvidersAndDemoAreJudgedBySavedKeysAlone() {
        #expect(ModelChoice.judgedByKeys(provider: "Demo"))
        #expect(ModelChoice.judgedByKeys(provider: "OpenRouter"))
        #expect(ModelChoice.judgedByKeys(provider: "NVIDIA"))
        #expect(!ModelChoice.judgedByKeys(provider: "Local"), "needs Ollama's answer")
        #expect(!ModelChoice.judgedByKeys(provider: ChatGPTPlan.providerName), "needs the Codex check")
    }

    /// The safety stays: the scripted model still never sends input.
    @Test func demoStillRunsAsADryRunAndSaysSoPlainly() {
        for requested in [InputMode.background, .drive, .dryRun] {
            #expect(BrainLaunch.effectiveMode(requested: requested, provider: "Demo", driveConsent: true) == .dryRun)
            #expect(BrainLaunch.practiceNotice(requested: requested, provider: "Demo", driveConsent: true)
                == "Practice mode — nothing is clicked. Pick a real model to act.")
        }
        #expect(BrainLaunch.practiceNotice(requested: .guide, provider: "Demo", driveConsent: false) == nil, "Guide never acts")
    }

    @Test func aChosenDryRunIsPracticeModeAndARealModeIsNot() {
        #expect(BrainLaunch.practiceNotice(requested: .dryRun, provider: "NVIDIA", driveConsent: false)
            == BrainLaunch.practiceChosen)
        #expect(BrainLaunch.practiceChosen.hasPrefix("Practice mode — nothing is clicked."))
        for mode in [InputMode.background, .drive, .guide] {
            #expect(BrainLaunch.practiceNotice(requested: mode, provider: "NVIDIA", driveConsent: true) == nil)
        }
    }

    // MARK: NVIDIA in the app

    @Test func nvidiaIsAProviderWithAKeyInTheKeychain() {
        let p = BrainLaunch.provider(named: "NVIDIA")
        #expect(p.name == "NVIDIA" && p.vendor == "nvidia" && p.keyAccount == "NVIDIA_API_KEY")
        #expect(p.defaultModel == "nvidia/nemotron-3.5-super-vl-120b-a12b")
        #expect(p.keyHint == "Free key: build.nvidia.com (starts with nvapi-)")
        #expect(!p.scripted)
        #expect(BrainLaunch.spec(provider: "NVIDIA", model: "") == "nvidia:nvidia/nemotron-3.5-super-vl-120b-a12b")
        #expect(BrainLaunch.brainKeyAccounts(provider: "NVIDIA", liveProvider: "gemini-live:x").first == "NVIDIA_API_KEY")
        // Reaches the brain the app starts as NVIDIA_API_KEY, and an inherited one never does.
        let env = BrainLaunch.childEnvironment(base: ["NVIDIA_API_KEY": "inherited"], keys: ["NVIDIA_API_KEY": "nvapi-from-keychain"])
        #expect(env["NVIDIA_API_KEY"] == "nvapi-from-keychain" && env["FREEFALL_APP_KEYS"] == "NVIDIA_API_KEY")
        #expect(BrainLaunch.childEnvironment(base: ["NVIDIA_API_KEY": "inherited"], keys: [:])["NVIDIA_API_KEY"] == nil)
    }

    @Test func keyHintsNameTheExactPage() {
        func page(_ name: String) -> String? { BrainLaunch.provider(named: name).keyPage?.absoluteString }
        #expect(page("NVIDIA") == "https://build.nvidia.com")
        #expect(page("Gemini") == "https://aistudio.google.com/apikey")
        #expect(page("OpenRouter") == "https://openrouter.ai/keys")
        #expect(page("OpenAI") == "https://platform.openai.com/api-keys")
        #expect(page("Local") == nil && page("Demo") == nil && page(ChatGPTPlan.providerName) == nil)
        #expect(BrainLaunch.provider(named: "Gemini").keyHint.contains("aistudio.google.com/apikey"))
        #expect(BrainLaunch.provider(named: "OpenRouter").keyHint.contains("openrouter.ai/keys"))
    }

    @Test func nvidiaKeysAreRedactedFromReports() {
        let key = "nvapi-" + String(repeating: "Ab3_", count: 8)  // synthetic, built at runtime
        let out = BrainLaunch.redact("401 for \(key) at integrate.api.nvidia.com", secrets: [])
        #expect(!out.contains(key) && out.contains("[redacted]"))
    }

    // MARK: NVIDIA's key check

    @Test func nvidiaIsCheckedWithAGetOnItsModelsListAndTheKeyAsBearer() throws {
        let r = try #require(KeyCheck.request(provider: "NVIDIA", key: " nvapi-test \n"))
        #expect(r.httpMethod == "GET" && r.httpBody == nil)
        #expect(r.url?.absoluteString == "https://integrate.api.nvidia.com/v1/models")
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer nvapi-test")
        #expect(KeyCheck.vendor(provider: "NVIDIA") == "nvidia")
    }

    /// NVIDIA's models list answers 200 to any key (or none): a 2xx proves
    /// only the address, so the verdict says the shape was checked, not the key.
    /// A stub network that counts the requests it was sent.
    final class Stub: @unchecked Sendable {
        let status: Int?
        var sent = 0
        init(_ status: Int?) { self.status = status }
        func send(_ request: URLRequest) async -> Int? {
            sent += 1
            return status
        }
    }

    @Test func aNvidiaAnswerSavesTheKeyAsShapeOnly() async {
        let answers = Stub(200)
        let ok = await KeyCheck.check(provider: "NVIDIA", key: "nvapi-abc", send: answers.send)
        #expect(ok == .shapeOnly)
        #expect(ok.saves && answers.sent == 1)
        #expect(!ok.message.contains("checked and saved"))
        let refused = await KeyCheck.check(provider: "NVIDIA", key: "nvapi-abc", send: Stub(401).send)
        #expect(refused == .refused)
        // Other companies keep their real check.
        let openAI = await KeyCheck.check(provider: "OpenAI", key: "sk-x", send: Stub(200).send)
        #expect(openAI == .valid)
    }

    @Test func aKeyThatIsNotAnNvidiaKeyIsNeverSent() async {
        let answers = Stub(200)
        let v = await KeyCheck.check(provider: "NVIDIA", key: "sk-or-v1-something", send: answers.send)
        #expect(v == .wrongShape)
        #expect(!v.saves && answers.sent == 0)
    }

    // MARK: Who receives data

    @Test func nvidiaIsNamedInTheDisclosure() {
        #expect(Disclosure.company(vendor: "nvidia") == "NVIDIA")
        #expect(Disclosure.recipient(spec: "nvidia:nvidia/nemotron-3.5-super-vl-120b-a12b") == "NVIDIA")
        #expect(Disclosure.recipient(spec: "openrouter:nvidia/nemotron-nano-12b-v2-vl") == "OpenRouter (NVIDIA model)")
        #expect(Disclosure.recipients(provider: "NVIDIA", model: "nvidia/nemotron-3.5-super-vl-120b-a12b",
                                      liveProvider: nil, openAIKey: false) == ["NVIDIA"])
        // A brain that reports NVIDIA while the app says Local: NVIDIA is named.
        #expect(Disclosure.recipients(provider: "Local", liveProvider: nil, openAIKey: false,
                                      brainSpecs: ["nvidia:nvidia/nemotron-3.5-bolt-e4b", "local"]) == ["NVIDIA"])
        #expect(Disclosure.menuBarTitle(capture: .screen, targetApp: nil, recipients: ["NVIDIA"]) == "Screen → NVIDIA")
    }
}
