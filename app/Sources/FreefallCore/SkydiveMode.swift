import Foundation

/// Outskill fix (18 Dec 2026): "Skydive mode", one switch that makes Freefall
/// feel like OpenAI Skydive out of the box: Live voice on (Gemini Live, half
/// duplex) when a Gemini key is saved, Drive mode (only with the Drive consent
/// the user already gave, never skipping it), spoken replies on, the
/// companion and drawings visible, a LIVE label while Live listens, and a
/// global shortcut (⌃⇧L) that turns Live on and off. When Live cannot start,
/// push to talk stays and the reason is said in plain words. Pure, so the
/// rules are unit tested; AppState applies the plan.
public enum SkydiveMode {
    /// UserDefaults key of the switch (default on).
    public static let defaultsKey = "skydiveMode"
    /// Set once the bundle of settings was applied, so a later launch does not
    /// undo what the user changed by hand afterwards.
    public static let appliedKey = "skydiveModeApplied"
    /// The Keychain account (and brain env var) of the Gemini key Live uses.
    public static let geminiKeyAccount = "GEMINI_API_KEY"
    /// The Live model Skydive mode starts: Gemini Live, half duplex.
    public static let liveProvider = LiveProviders.appDefault

    /// Turns Live on and off from any app: ⌃⇧L. Not ⌃Space or ⌃⇧Space (push
    /// to talk), not ⇧⌘Space (the command box), not ⌃⌥ (VoiceOver), and no
    /// macOS shortcut in `ShortcutRules`.
    public static let liveShortcut = Shortcut(keyCode: 37, modifiers: [.control, .shift])

    /// What the switch turns on, and why anything it could not.
    public struct Plan: Equatable, Sendable {
        /// Live can start (the brain may still refuse; that is reported as usual).
        public var live: Bool
        /// Drive mode is chosen (only with the user's Drive consent).
        public var drive: Bool
        public var speakReplies = true
        public var showCompanion = true
        public var drawing = true
        /// Plain words for what stayed off and how to turn it on.
        public var notes: [String] = []
    }

    /// Why Live cannot start now, or nil when it can.
    /// - geminiKey: a Gemini key is saved.
    /// - localSpeech: the on-device model picked in Settings > Voice (nil = none).
    /// - voiceLocal: "Voice stays on this Mac" (a Whisper server) is on.
    public static func liveProblem(geminiKey: Bool, localSpeech: String?, voiceLocal: Bool, talk: Shortcut) -> String? {
        if !geminiKey {
            return "Live voice needs a Gemini key (free at aistudio.google.com/apikey). Until you add one in "
                + "Settings > Models, hold \(talk.display) to talk."
        }
        if let model = localSpeech {
            return "Live voice is off because your voice stays on this Mac (\(model) is picked in Settings > Voice). "
                + "Pick Cloud there to use Live. Until then, hold \(talk.display) to talk."
        }
        if voiceLocal {
            return "Live voice is off because Voice stays on this Mac is on (Settings > Voice). Turn it off to use "
                + "Live. Until then, hold \(talk.display) to talk."
        }
        return nil
    }

    public static func plan(geminiKey: Bool, localSpeech: String?, voiceLocal: Bool, driveConsent: Bool,
                            talk: Shortcut) -> Plan {
        let problem = liveProblem(geminiKey: geminiKey, localSpeech: localSpeech, voiceLocal: voiceLocal, talk: talk)
        var p = Plan(live: problem == nil, drive: driveConsent)
        if let problem { p.notes.append(problem) }
        if !driveConsent {
            p.notes.append("Drive mode (your real mouse and keyboard) waits for your OK: turn on Allow Drive mode "
                + "in Settings > Safety. Until then Freefall works in the background.")
        }
        return p
    }

    /// The one line under the switch: what is on, or the first thing missing.
    public static func summary(_ p: Plan, liveOn: Bool) -> String {
        if let first = p.notes.first { return first }
        return liveOn
            ? "Live is listening. Press \(liveShortcut.display) to turn it off, or Esc twice to stop a task."
            : "Live starts when Freefall connects. \(liveShortcut.display) turns it on or off from any app."
    }

    /// Outskill fix (18 Dec 2026): after a speech model finishes downloading,
    /// pick it in Settings > Voice ("your voice stays on this Mac", which keeps
    /// Live off) only when Live cannot carry the voice anyway. With Skydive
    /// mode on and a Gemini key, the model stays a fallback for push to talk:
    /// the brain uses a downloaded model by itself when no OpenAI key is
    /// saved, and Live keeps working.
    public static func pickDownloadedModel(skydiveMode: Bool, geminiKey: Bool) -> Bool {
        !(skydiveMode && geminiKey)
    }

    /// Outskill fix (18 Dec 2026): the one-click offer under the Skydive
    /// switch when push to talk has no speech to text: no OpenAI key, no
    /// model on this Mac, none picked. nil when it has one (or while the
    /// models are still being checked).
    public static func speechOffer(openAIKey: Bool, modelState: SpeechModelState, picked: String?,
                                   model: LocalSpeechModel) -> String? {
        guard !openAIKey, picked == nil else { return nil }
        switch modelState {
        case .missing, .failed:
            return "Push to talk has no speech to text yet: no OpenAI key is saved. Download \(model.name) "
                + "(\(model.size), once) and it turns your voice into text on this Mac, with no key."
        case .checking, .unavailable, .downloading, .ready:
            return nil
        }
    }

    /// Why the Live shortcut cannot be registered: it is one of the user's
    /// own Freefall shortcuts. Nil when it is free.
    public static func shortcutProblem(talk: Shortcut, stop: Shortcut?, open: Shortcut?) -> String? {
        guard [talk, stop, open].compactMap({ $0 }).contains(liveShortcut) else { return nil }
        return "\(liveShortcut.display) is one of your Freefall shortcuts, so it does not turn Live on or off. "
            + "Change that shortcut in Settings > Shortcuts."
    }
}
