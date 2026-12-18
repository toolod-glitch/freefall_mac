import FreefallClient
import FreefallCore
import SwiftUI

/// Step 3, Voice: the talk shortcut, then speech to text. The on-device
/// models are the installer from Settings > Voice (`SpeechModels`): size,
/// installed state, the recommended default, download progress and Cancel.
/// Nothing downloads until the user picks a model, and nothing is bundled in
/// the DMG; every file is checked against its SHA-256 by the brain before it
/// counts. Continuing with no model is fine: speech then goes to the cloud,
/// or the user types instead.
extension OnboardingView {
    @ViewBuilder var voiceStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("Hold").font(.system(.title3, weight: .semibold)).foregroundStyle(OB.ink)
                if state.companion.talk == .defaultTalk {
                    OBKeycap(text: "⌃ control")
                    Text("+").font(.title3).foregroundStyle(OB.ink2)
                    OBKeycap(text: "space")
                } else {
                    OBKeycap(text: state.companion.talk.display)
                }
                Text("to talk, in any app.").font(.system(.title3, weight: .semibold)).foregroundStyle(OB.ink)
            }
            .accessibilityElement(children: .ignore)
            .obLabel("Hold \(state.companion.talk.words) to talk, in any app. Change it in Settings > Shortcuts.")

            // Outskill fix (18 Dec 2026): Skydive mode, one switch, on by default.
            // Live itself starts when setup finishes (AppState.skydiveLaunch).
            OBSwitch(title: "Skydive mode",
                     detail: "Talk freely while it watches and acts: Live voice (Gemini Live), Drive mode once you allow it, "
                         + "spoken replies and the companion. \(SkydiveMode.liveShortcut.display) turns Live on or off from any app.",
                     isOn: Binding(get: { state.skydiveMode }, set: { state.setSkydiveMode($0, startLive: false) }),
                     hint: "Turns Live voice, Drive mode, spoken replies and the companion on or off together.")
            if state.skydiveMode, let note = state.skydivePlan.notes.first {
                Text(note).font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }

            speechModelList

            OBSwitch(title: "Also speak replies",
                     detail: (state.skydiveMode ? "On with Skydive mode. " : "Off by default. ")
                         + "Answers are always written on screen; this reads them out loud too.",
                     isOn: $state.voiceOn, hint: "Turns spoken replies on or off. Answers stay written on screen either way.")
            if state.voiceOn {
                HStack(spacing: 12) {
                    OBSegments(label: "Reply voice", options: [(SpeechSettings.Engine.system, "On this Mac"), (.openai, "OpenAI")],
                               selection: Binding(get: { state.voiceEngine }, set: { e in
                                   state.voiceEngine = e
                                   state.voiceName = ""
                               }))
                    Button { state.playTestReply() } label: {
                        Label("Play a test reply", systemImage: "speaker.wave.2.fill").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(OBSecondaryButton())
                    .obControl("Play a test reply", hint: "Speaks one sample line in the chosen voice. No microphone needed.")
                }
                Text(voiceNote).font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if !isStatic { speech.refresh() }
            // Outskill fix (18 Dec 2026): Skydive mode is on by default, so its
            // settings show here (spoken replies on) before the user moves on.
            if !isStatic, state.skydiveMode, !state.defaults.bool(forKey: SkydiveMode.appliedKey) {
                state.applySkydiveMode()
            }
            preferOnDeviceSpeech()
        }
        // Outskill fix: once the installer reports the recommended model ready, use it (see below).
        .onChange(of: speech.state(LocalSpeechModel.defaultID)) { _, _ in preferOnDeviceSpeech() }
    }

    /// Outskill fix (17 Dec 2026): Cloud speech to text needs an OpenAI key.
    /// With none saved, voice silently fell back, so the recommended
    /// on-device model is picked when it is already downloaded (nothing is
    /// downloaded without a click), unless the user chose Cloud here.
    var cloudSpeechNeedsKey: Bool { !state.keyIsSaved("OPENAI_API_KEY") }

    func preferOnDeviceSpeech() {
        // Outskill fix (18 Dec 2026): with Skydive mode on and a Gemini key, Live
        // carries the voice, and on-device speech would keep Live off.
        guard !(state.skydiveMode && state.keyIsSaved(SkydiveMode.geminiKeyAccount)) else { return }
        guard !isStatic, !cloudChosen, cloudSpeechNeedsKey, state.speechModel.isEmpty,
              speech.state(LocalSpeechModel.defaultID) == .ready else { return }
        state.speechModel = LocalSpeechModel.defaultID
    }

    var voiceNote: String {
        if state.voiceEngine == .system { return "Spoken on this Mac. Nothing leaves it." }
        return state.keyIsSaved("OPENAI_API_KEY")
            ? "Each reply's text goes to OpenAI." : "Needs an OpenAI key. Until then it speaks on this Mac."
    }

    // MARK: Speech to text

    @ViewBuilder var speechModelList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Speech to text").font(.system(.headline)).foregroundStyle(OB.ink)
                .obLabel("Speech to text").accessibilityAddTraits(.isHeader)
            if !speech.available {
                Text("On-device speech needs Python 3.12 or 3.13 in this brain. You can still use the cloud, or set it up later in Settings > Voice.")
                    .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            } else if speech.needsRuntime {
                Text("On-device speech is not part of this brain. Freefall.dmg includes it. You can still use the cloud.")
                    .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(Array(LocalSpeechModel.all.enumerated()), id: \.element.id) { i, m in
                    if i > 0 { Rectangle().fill(OB.line).frame(height: 1).padding(.leading, 14) }
                    speechRow(m)
                }
                Rectangle().fill(OB.line).frame(height: 1).padding(.leading, 14)
                cloudRow
            }
            .background(RoundedRectangle(cornerRadius: 14).fill(OB.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(OB.line, lineWidth: 1))
            Text(speechNote).font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Outskill fix (18 Dec 2026): a model already on this Mac that the brain
    /// uses for push to talk by itself while Cloud has no key (none picked).
    var autoSpeechModel: LocalSpeechModel? {
        guard state.speechModel.isEmpty, cloudSpeechNeedsKey else { return nil }
        return LocalSpeechModel.all.first { speech.state($0.id) == .ready }
    }

    var speechNote: String {
        if let m = autoSpeechModel {
            return "No OpenAI key is saved, so push to talk uses \(m.name) on this Mac, with no key. Live voice still works."
        }
        // Outskill fix: with no OpenAI key, say that Cloud cannot run and what to do.
        if state.speechModel.isEmpty && cloudSpeechNeedsKey {
            let m = LocalSpeechModel.named(LocalSpeechModel.defaultID)
            return "No OpenAI key is saved, so Cloud speech to text cannot run. Download \(m?.name ?? "a model") "
                + "(\(m?.size ?? "once")) to keep push to talk on this Mac, or save an OpenAI key in Settings > Models."
        }
        return state.speechModel.isEmpty
            ? "Nothing downloads until you pick a model. You can continue without one and pick it later in Settings > Voice."
            : "Your voice stays on this Mac, so Live mode stays off. The text of what you say still goes to your model."
    }

    func speechRow(_ m: LocalSpeechModel) -> some View {
        let s = speech.state(m.id)
        let inUse = state.speechModel == m.id && s == .ready
        return HStack(spacing: 12) {
            Image(systemName: inUse ? "checkmark.circle.fill" : "waveform")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(inUse ? OB.accentText : OB.ink2)
                .frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(m.name).font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                    Text(m.isDefault ? "Recommended · \(m.size)" : m.size).font(.callout).foregroundStyle(OB.ink2)
                }
                if case .downloading(let p) = s {
                    HStack(spacing: 8) {
                        OBProgressBar(value: p).frame(width: 180)
                        Text("Downloading \(Int(p * 100))%").font(.callout.monospacedDigit()).foregroundStyle(OB.ink2)
                    }
                } else if case .failed(let why) = s {
                    Text(why).font(.callout).foregroundStyle(OB.ink).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(m.note).font(.callout).foregroundStyle(OB.ink2).lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            speechAction(m, s, inUse: inUse)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder func speechAction(_ m: LocalSpeechModel, _ s: SpeechModelState, inUse: Bool) -> some View {
        switch s {
        case .checking, .unavailable:
            if speech.available && !speech.needsRuntime && !isStatic { ProgressView().controlSize(.small) }
        case .missing, .failed:
            // Outskill fix: with no OpenAI key, the recommended model is the main button.
            Button(s == .missing ? "Download" : "Try again") { download(m) }
                .buttonStyle(m.isDefault && cloudSpeechNeedsKey && state.speechModel.isEmpty
                             ? AnyButtonStyle(OBPrimaryButton()) : AnyButtonStyle(OBSecondaryButton()))
                .disabled(speech.working != nil || speech.needsRuntime || !speech.available)
                .obControl("Download \(m.name)", hint: "Downloads \(m.size) once from Hugging Face, checks every file, then keeps your voice on this Mac")
        case .downloading:
            Button("Cancel") { speech.cancel() }
                .buttonStyle(OBSecondaryButton())
                .obControl("Cancel download", hint: "Stops the \(m.name) download. Nothing half-downloaded is kept.")
        case .ready:
            if inUse {
                OBStatusTag(on: true, onText: "In use").obLabel("\(m.name): in use")
            } else {
                Button("Use") { state.speechModel = m.id }
                    .buttonStyle(OBSecondaryButton())
                    .obControl("Use \(m.name)", hint: "Already on this Mac. Turns your speech into text here.")
            }
        }
    }

    func download(_ m: LocalSpeechModel) {
        // Outskill fix (18 Dec 2026): with Skydive mode and a Gemini key, the
        // model stays push to talk's fallback and Live stays on.
        speech.install(m.id) { [state] in state.useDownloadedSpeech(m.id) }
    }

    var cloudRow: some View {
        let on = state.speechModel.isEmpty
        // Outskill fix: Cloud is never shown as working without the OpenAI key it needs.
        let needsKey = cloudSpeechNeedsKey
        return HStack(spacing: 12) {
            Image(systemName: on && !needsKey ? "checkmark.circle.fill" : "cloud")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(on && !needsKey ? OB.accentText : OB.ink2)
                .frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Cloud").font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                Text(needsKey
                     ? "Needs an OpenAI key, and none is saved (Settings > Models). Until then push to talk uses "
                         + (autoSpeechModel.map { "\($0.name) on this Mac." } ?? "Apple's speech on this Mac.")
                     : "No download. Your voice goes with your request, to the companies you agreed to.")
                    .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if on && needsKey {
                OBStatusTag(on: false, offText: "Needs a key").obLabel("Cloud speech to text: needs an OpenAI key")
            } else if on {
                OBStatusTag(on: true, onText: "In use").obLabel("Cloud speech to text: in use")
            } else {
                Button("Use") {
                    cloudChosen = true
                    state.speechModel = ""
                }
                    .buttonStyle(OBSecondaryButton())
                    .obControl("Use cloud speech to text", hint: needsKey
                               ? "Needs an OpenAI key first. Sends your voice with your request instead of keeping it on this Mac"
                               : "Sends your voice with your request instead of keeping it on this Mac")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// A thin progress bar drawn in SwiftUI (so it also renders to PNG).
struct OBProgressBar: View {
    let value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(OB.line)
                Capsule().fill(OB.action).frame(width: g.size.width * min(1, max(0, value)))
            }
        }
        .frame(height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Download progress")
        .accessibilityValue("\(Int(value * 100)) percent")
    }
}
