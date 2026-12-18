import AppKit
import Carbon
import Combine
import FreefallClient
import FreefallCore
import SwiftUI

// Freefall: menu-bar app. The Drop lives on screen; this shell is the quiet
// utility around it (popover, onboarding, settings, history).
//
//   Freefall.app                      normal launch
//   FreefallApp --shot popover|onboarding|settings|history [--theme light|dark] [--frame-file PATH]
//                                     render one window with sample data for screenshots
//                                     (no brain connection, no microphone, no prompts)
//   Freefall --self-test DIR          onboarding to the Demo model and a dry run with the
//                                     app's own brain, settings isolated (see SelfTest.swift)
//   FreefallApp --render-onboarding DIR
//                                     every onboarding screen to PNG (ImageRenderer, light
//                                     and dark); needs no visible screen

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let state = AppState.shared
    var statusItem: NSStatusItem?
    let popover = NSPopover()
    var windows: [String: NSWindow] = [:]
    var hotkey: Hotkey?
    var stopHotkey: Hotkey?
    var openHotkey: Hotkey?
    var liveHotkey: Hotkey?  // Outskill fix (18 Dec 2026): ⌃⇧L turns Live on and off
    /// The command box as a floating window, when the menu-bar icon cannot hold the popover.
    var commandPanel: NSPanel?
    private var indicatorObserver: AnyCancellable?
    /// Built-in updates (design: src/freefall/update.py): nothing is asked until the user clicks
    /// "Check for Updates…" or turns on the daily check.
    var updates: UpdateController?
    let updateItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")

    /// An accessory app shows no menu bar, but AppKit still finds the editing shortcuts
    /// (Cmd+V, Cmd+C, Cmd+A, Cmd+Z) through the main menu's key equivalents. Without one,
    /// nothing sends them to the focused field, so a key could not be pasted.
    func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        updateItem.target = updates
        updateItem.action = #selector(UpdateController.menuAction)
        appMenu.addItem(updateItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Freefall", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        watchOtherApps()  // Outskill fix (18 Dec 2026)
        watchDemoTyping()  // Outskill (18 Dec 2026): for recordings, off unless turned on
        state.sendFromBoxHandler = { [weak self] text in self?.sendFromBox(text) }
        // Apps a crashed or killed run asked for their accessibility tree go back first.
        try? FileManager.default.createDirectory(at: UpdateController.profile, withIntermediateDirectories: true)
        SecureFieldMask.manualStateFile = UpdateController.profile.appendingPathComponent("manual-accessibility.json")
        SecureFieldMask.restoreAfterCrash()
        let u = UpdateController(state: state)
        u.changed = { [weak self] in self?.refreshUpdateItem() }
        state.openUpdate = { [weak self, weak u] in
            self?.popover.performClose(nil)
            u?.menuAction()
        }
        updates = u
        installMenu()
        u.start()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = StatusIcon.image(running: false)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityLabel("Freefall")
        statusItem = item

        popover.behavior = .transient
        popover.delegate = self

        state.overlay.model.visible = state.showBuddy
        state.overlay.model.followPointer = state.followCursor
        state.overlay.show()
        indicatorObserver = state.$status.combineLatest(state.$live, state.$captureMode, state.$privateApp)
            .combineLatest(state.$label, state.$listening)
            .combineLatest(state.$mode, state.$provider)  // Outskill fix: practice mode shows at once
            .sink { [weak self] _ in
                // Published emits before the properties are set.
                DispatchQueue.main.async { self?.refreshIndicator() }
            }
        state.showDisclosure = { [weak self] in
            guard let self, self.windows["onboarding"]?.isVisible != true else { return }
            self.show("disclosure")
        }

        state.runOnboarding = { [weak self] in self?.rerunOnboarding() }
        state.shortcutsChanged = { [weak self] in self?.registerShortcuts() }
        registerShortcuts()
        state.recordStatus()  // what `freefall-client doctor` reports for this app, not for a terminal
        // Look for a signed-in Codex CLI up front, so a user on the Demo model
        // or without a key is offered the ChatGPT plan without opening Settings.
        // A provider the user never chose is the first model that works here
        // (ModelChoice.firstWorking); the slow checks finish before connecting.
        // Outskill fix: back from "Restart Freefall now" (permissions page):
        // setup reopens on the page it was on, even after setup was finished.
        state.resumeOnboardingAt = state.onboardingRelaunchStep
        state.onboardingRelaunchStep = nil
        if !state.onboarded {
            state.pickFirstModel {}
            show("onboarding")
        } else {
            state.pickFirstModel { [weak self] in
                guard let self else { return }
                if self.state.modelOffer != nil, self.state.chatgptSignIn == .unchecked { self.state.checkChatGPTPlan() }
                self.state.connect()
                self.state.skydiveLaunch()  // Outskill fix (18 Dec 2026): Live starts with Skydive mode on
            }
            if state.resumeOnboardingAt != nil { show("onboarding") }
        }
    }

    /// Settings > General > Run onboarding again: a fresh flow from the welcome.
    /// The consent already given stays; the disclosure page asks again only for a new company.
    func rerunOnboarding() {
        windows["settings"]?.close()
        windows["onboarding"]?.close()
        windows["onboarding"] = nil
        show("onboarding")
    }

    /// Opening Freefall again (Dock, Finder, Spotlight) opens the command box,
    /// so it is reachable even when the menu-bar icon hides behind the notch.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !state.onboarded { show("onboarding") } else { openCommandBox() }
        return false
    }

    /// The command box: the popover under the menu-bar icon when the icon is
    /// on screen and clear of the notch, else a floating window (CommandBox).
    func openCommandBox() {
        NSApp.activate(ignoringOtherApps: true)
        showCommandBox()
    }

    /// The menu-bar click and the open shortcut both come here. The popover
    /// is sized for the screen of the icon before it is shown, and checked
    /// once shown: if any of it is outside that screen's visible frame
    /// (under the menu bar, behind the notch, past an edge), the floating
    /// window opens on that screen instead (public #1007, #854).
    func showCommandBox() {
        guard !popover.isShown else { return }
        if let p = commandPanel, p.isMiniaturized {  // Outskill fix (18 Dec 2026): bring a minimized box back
            p.deminiaturize(nil)
            p.makeKeyAndOrderFront(nil)
            return
        }
        if let p = commandPanel, p.isVisible {  // already open, maybe because the popover did not fit
            p.makeKeyAndOrderFront(nil)
            return
        }
        guard commandBoxPresentation == .popover, let b = statusItem?.button, let screen = b.window?.screen else {
            showCommandPanel()
            return
        }
        commandPanel?.close()
        popover.contentViewController = commandView(on: screen).makeController()
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
    }

    func commandView(on screen: NSScreen) -> PopoverView {
        PopoverView(state: state, openSettings: { [weak self] in self?.show("settings") },
                    openHistory: { [weak self] in self?.show("history") },
                    maximumHeight: CommandBox.maxHeight(visibleFrame: screen.visibleFrame))
    }

    /// Watches the shown popover's window; AppKit can move or grow it after
    /// it opens (the opening animation, content that grows).
    private var popoverWatch: [NSObjectProtocol] = []

    func popoverDidShow(_ notification: Notification) {
        guard let w = popover.contentViewController?.view.window else { return }
        let check: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.keepPopoverOnScreen() }
        }
        popoverWatch = [NSWindow.didResizeNotification, NSWindow.didMoveNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: w, queue: .main, using: check)
        }
        keepPopoverOnScreen()
    }

    func popoverDidClose(_ notification: Notification) {
        popoverWatch.forEach(NotificationCenter.default.removeObserver)
        popoverWatch = []
    }

    /// The popover's content (the box under its arrow) must lie inside the
    /// visible frame of its screen; otherwise it gives way to the floating
    /// window there, which is always placed inside it.
    func keepPopoverOnScreen() {
        guard popover.isShown, let v = popover.contentViewController?.view, let w = v.window,
              let screen = w.screen ?? statusItem?.button?.window?.screen else { return }
        let content = w.convertToScreen(v.convert(v.bounds, to: nil))
        if CommandBox.fits(content, in: screen.visibleFrame) { return }
        popover.performClose(nil)
        showCommandPanel(on: screen)
    }

    /// macOS acts on this shortcut itself: an input-source shortcut
    /// (symbolic hotkeys 60 and 61) with more than one keyboard input source.
    func systemHolds(_ s: Shortcut) -> Bool {
        SystemShortcuts.holds(s, symbolicHotKeys: AppState.symbolicHotKeys, keyboardSources: AppState.keyboardSources)
    }

    var commandBoxPresentation: CommandBox.Presentation {
        guard let b = statusItem?.button, let w = b.window else { return .floating }
        let frame = w.convertToScreen(b.convert(b.bounds, to: nil))
        let screen = w.screen
        let notch = screen.flatMap { CommandBox.notch(leftArea: $0.auxiliaryTopLeftArea, rightArea: $0.auxiliaryTopRightArea) }
        return CommandBox.presentation(button: frame, visible: w.occlusionState.contains(.visible),
                                       screen: screen?.frame, notch: notch)
    }

    /// Keeps the floating window inside its screen's visible frame as its
    /// content grows (an NSWindow grows up from its bottom edge); removed
    /// when the window closes.
    private var panelWatch: [NSObjectProtocol] = []

    /// The floating command box, on `screen` or else the screen the pointer
    /// is on, sized for it and placed inside its visible frame. Freefall is
    /// made the active app first, so typing and Esc go to the box even when
    /// it opens from a menu-bar click (or the popover fallback) while
    /// another app is in front.
    func showCommandPanel(on screen: NSScreen? = nil, activate: Bool = true) {
        if activate { NSApp.activate(ignoringOtherApps: true) }  // Outskill fix (18 Dec 2026): demo typing opens it quietly
        popover.performClose(nil)
        if let p = commandPanel, p.isVisible, screen == nil || p.screen == screen {
            if activate { p.makeKeyAndOrderFront(nil) } else { p.orderFrontRegardless() }
            return
        }
        commandPanel?.close()
        let screens = NSScreen.screens
        let pointer = CommandBox.visibleFrame(at: NSEvent.mouseLocation, screens: screens.map { ($0.frame, $0.visibleFrame) })
        guard let screen = screen ?? screens.first(where: { $0.visibleFrame == pointer }) ?? NSScreen.main else { return }
        var box = commandView(on: screen)
        box.fillsWindow = true  // Outskill fix (18 Dec 2026): the floating box grows with its window
        let host = NSHostingController(rootView: box.background(P.surface))
        host.sizingOptions = [.preferredContentSize]
        host.view.setFrameSize(host.preferredContentSize)  // placed from its real size, as the popover
        let p = NSPanel(contentViewController: host)
        // Outskill fix (18 Dec 2026): the command box can be minimized, resized and zoomed like other windows.
        p.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        p.title = "Freefall"
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        p.setAccessibilityLabel("Freefall command box")
        p.setFrameOrigin(CommandBox.cornerOrigin(size: p.frame.size, visibleFrame: screen.visibleFrame))  // Outskill fix (18 Dec 2026)
        host.sizingOptions = [.minSize]  // Outskill fix (18 Dec 2026): opens at its size, then the user may enlarge it
        stopPanelWatch()
        let center = NotificationCenter.default
        panelWatch = [
            center.addObserver(forName: NSWindow.didResizeNotification, object: p, queue: .main) { [weak p] _ in
                MainActor.assumeIsolated {
                    guard let p else { return }
                    let inside = CommandBox.clamped(p.frame, to: (p.screen ?? screen).visibleFrame)
                    if inside != p.frame { p.setFrame(inside, display: true) }
                }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    // Only this window's close: a replaced window's close must not drop the new one's watch.
                    guard let self, (note.object as? NSWindow) === self.commandPanel else { return }
                    self.stopPanelWatch()
                }
            },
        ]
        commandPanel = p
        if activate { p.makeKeyAndOrderFront(nil) } else { p.orderFrontRegardless() }
    }

    // MARK: - Outskill fix (18 Dec 2026): the box stays, the keyboard goes back

    /// The last app other than Freefall that was in front: where Drive's keys must go.
    var lastOtherApp: NSRunningApplication?
    private var otherAppWatch: NSObjectProtocol?

    func watchOtherApps() {
        let me = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != me { lastOtherApp = front }
        otherAppWatch = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != me else { return }
            MainActor.assumeIsolated { self?.lastOtherApp = app }
        }
    }

    /// Return in the box: the popover gives way to the floating box in the top-right corner (a popover
    /// closes as soon as another app is in front), the app you were using comes back in front, and only
    /// then the command goes out, so its first key press reaches that app, not the box.
    func sendFromBox(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if popover.isShown {
            let screen = statusItem?.button?.window?.screen
            popover.performClose(nil)
            showCommandPanel(on: screen)
        }
        guard NSApp.isActive, let app = lastOtherApp, !app.isTerminated else {
            state.ask(t)
            return
        }
        NSApp.yieldActivation(to: app)
        app.activate()
        Task { @MainActor [weak self] in
            for _ in 0..<30 {  // 0.6 s at most
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            self?.state.ask(t)
        }
    }

    // MARK: - Outskill (18 Dec 2026): demo typing for screen recordings

    /// Off by default. Only with `defaults write ai.freefall.app demoTyping -bool true`: a local program
    /// posts the distributed notification "ai.freefall.demo.type" with the command as its object, and
    /// Freefall opens its box in the top-right corner without taking the keyboard, types the command
    /// into it letter by letter, and sends it, as if typed there. The setting is read on every
    /// notification, so turning it off takes effect at once.
    private var demoTypingWatch: NSObjectProtocol?
    private var demoTimer: Timer?

    func watchDemoTyping() {
        demoTypingWatch = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("ai.freefall.demo.type"), object: nil, queue: .main
        ) { [weak self] note in
            guard UserDefaults.standard.bool(forKey: "demoTyping"), let text = note.object as? String else { return }
            MainActor.assumeIsolated { self?.demoType(text) }
        }
    }

    func demoType(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if commandPanel?.isVisible != true || commandPanel?.isMiniaturized == true {
            commandPanel?.deminiaturize(nil)
            showCommandPanel(on: NSScreen.main, activate: false)
        }
        // "/mode guide" (or drive, background, dryRun) presses that mode in the box, as a click would.
        if t.hasPrefix("/mode "), let m = InputMode(rawValue: String(t.dropFirst(6))) {
            state.pickMode(m)
            return
        }
        demoTimer?.invalidate()
        state.draft = ""
        let chars = Array(t)
        var i = 0
        demoTimer = Timer.scheduledTimer(withTimeInterval: 0.035, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                if i < chars.count {
                    self.state.draft.append(chars[i])
                    i += 1
                    return
                }
                timer.invalidate()
                self.state.ask(t)  // Freefall is not in front: its keys go to the app you are using
            }
        }
    }

    func stopPanelWatch() {
        panelWatch.forEach(NotificationCenter.default.removeObserver)
        panelWatch = []
    }

    /// Talk (hold), open the command box, and the optional extra stop
    /// shortcut, from Settings. Esc twice is separate (the input tap) and always on.
    func registerShortcuts() {
        hotkey = nil
        stopHotkey = nil
        openHotkey = nil
        liveHotkey = nil
        var taken: [String] = []
        let talk = state.companion.talk
        refreshIndicator()  // the tooltip names the chosen talk shortcut
        let h = Hotkey(id: 1, keyCode: UInt32(talk.keyCode), modifiers: talk.carbonModifiers,
                       down: { [weak self] in self?.state.startListening() },
                       up: { [weak self] in self?.state.stopListening() })
        if h.registered { hotkey = h } else { taken.append(talk.display) }
        if let stop = state.companion.stop {
            let s = Hotkey(id: 2, keyCode: UInt32(stop.keyCode), modifiers: stop.carbonModifiers,
                           down: { [weak self] in self?.state.stop() }, up: {})
            if s.registered { stopHotkey = s } else { taken.append(stop.display) }
        }
        // The open shortcut: refused when it is the talk or stop shortcut, or
        // one macOS holds itself; said so in Settings and onboarding.
        let c = state.companion
        var openProblem = CommandBox.openShortcutProblem(open: c.open, talk: c.talk, stop: c.stop,
                                                         systemHeld: c.open.map(systemHolds) ?? false)
        if let open = c.open, openProblem == nil {
            let o = Hotkey(id: 3, keyCode: UInt32(open.keyCode), modifiers: open.carbonModifiers,
                           down: { [weak self] in self?.openCommandBox() }, up: {})
            if o.registered {
                openHotkey = o
            } else {
                openProblem = CommandBox.openShortcutProblem(open: open, talk: c.talk, stop: c.stop,
                                                             systemHeld: false, registered: false)
            }
        }
        state.openShortcutNote = openProblem
        // Outskill fix (18 Dec 2026): ⌃⇧L turns Live on and off from any app
        // (Skydive mode). Skipped when it is one of the user's own shortcuts.
        var liveProblem = SkydiveMode.shortcutProblem(talk: c.talk, stop: c.stop, open: c.open)
        if liveProblem == nil {
            let live = SkydiveMode.liveShortcut
            let l = Hotkey(id: 4, keyCode: UInt32(live.keyCode), modifiers: live.carbonModifiers,
                           down: { [weak self] in self?.state.toggleLive() }, up: {})
            if l.registered { liveHotkey = l } else { liveProblem = "\(live.display) is already used by another app, so it does not turn Live on or off." }
        }
        state.liveShortcutNote = liveProblem
        let held = systemHolds(talk)
        state.shortcutNote = !taken.isEmpty
            ? "\(taken.joined(separator: " and ")) is already used by another app. Pick another shortcut."
            : (held ? SystemShortcuts.note(talk) : nil)
    }

    func applicationWillTerminate(_ n: Notification) {
        state.session?.close()
        state.cancelChatGPTSignIn?()  // a `codex login` still waiting stops with the app
        state.brain.stop()  // only stops a brain this app started
        SecureFieldMask.restoreManualAccessibility()  // Electron apps and browsers go back as they were
    }

    /// "Screen → OpenAI" next to the icon while frames stream, with the full
    /// sentence as tooltip and accessibility label; the bare icon otherwise.
    func refreshIndicator() {
        guard let item = statusItem, let b = item.button else { return }
        let activity = state.menuBarActivity
        b.image = StatusIcon.image(running: activity.isActive)
        let label = activity.displayLabel
        let word = label == .idle ? "" : ", \(label.word)"
        // Outskill fix: a dry-run session says so in the tooltip and to VoiceOver too.
        let practice = state.practiceNotice.map { " " + $0 } ?? ""
        if state.status == .connected {
            item.length = NSStatusItem.variableLength
            b.imagePosition = .imageLeading
            b.title = " " + state.menuBarTitle
            b.toolTip = "\(state.sendingText). Hold \(state.companion.talk.display) to talk.\(practice)"
            b.setAccessibilityLabel("Freefall\(word). \(state.sendingText).\(practice)")
        } else {
            item.length = NSStatusItem.squareLength
            b.title = ""
            b.imagePosition = .imageOnly
            b.toolTip = "Freefall: hold \(state.companion.talk.display) to talk. Not sending anything.\(practice)"
            b.setAccessibilityLabel("Freefall\(word)\(practice.isEmpty ? "" : "." + practice)")
        }
    }

    @objc func togglePopover() {
        guard let b = statusItem?.button else { return }
        if let e = NSApp.currentEvent, e.type == .rightMouseUp || e.modifierFlags.contains(.control) {
            popover.performClose(nil)
            statusMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
            return
        }
        // Outskill fix (18 Dec 2026): Freefall has no Dock icon, so a minimized window was lost.
        // A click on the menu-bar icon brings minimized windows back first.
        if restoreMinimizedWindows() { return }
        if popover.isShown {
            popover.performClose(nil)
        } else if let p = commandPanel, p.isVisible {
            p.close()
        } else {
            showCommandBox()
        }
    }

    /// Outskill fix (18 Dec 2026): un-minimize Freefall's own windows (setup, Settings, History,
    /// the command box). True when one came back, so the click does nothing else.
    @discardableResult
    func restoreMinimizedWindows() -> Bool {
        var restored = false
        for name in ["onboarding", "disclosure", "settings", "history"] {
            if let w = windows[name], w.isMiniaturized {
                w.deminiaturize(nil)
                w.makeKeyAndOrderFront(nil)
                restored = true
            }
        }
        if let p = commandPanel, p.isMiniaturized {
            p.deminiaturize(nil)
            p.makeKeyAndOrderFront(nil)
            restored = true
        }
        if restored { NSApp.activate(ignoringOtherApps: true) }
        return restored
    }

    /// Right-click (or Control-click) on the menu-bar icon.
    func statusMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        // Outskill fix: the right-click menu says when nothing will be clicked,
        // with one click to the models.
        if let practice = state.practiceNotice {
            let line = NSMenuItem(title: practice, action: nil, keyEquivalent: "")
            line.isEnabled = false
            m.addItem(line)
            if BrainLaunch.provider(named: state.provider).scripted {
                let pick = NSMenuItem(title: "Pick a Real Model…", action: #selector(openSettingsWindow), keyEquivalent: "")
                pick.target = self
                m.addItem(pick)
            }
            m.addItem(.separator())
        }
        if let u = updates {
            let check = NSMenuItem(title: u.menuTitle, action: #selector(UpdateController.menuAction), keyEquivalent: "")
            check.target = u
            check.isEnabled = u.menuEnabled
            m.addItem(check)
            if let old = u.installer.rollbackVersion {
                let back = NSMenuItem(title: "Go back to Freefall \(old)…", action: #selector(UpdateController.rollbackAction),
                                      keyEquivalent: "")
                back.target = u
                m.addItem(back)
            }
            m.addItem(.separator())
        }
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settings.target = self
        m.addItem(settings)
        m.addItem(withTitle: "Quit Freefall", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }

    @objc func openSettingsWindow() { show("settings") }

    /// The app menu's update item follows the update phase (title, progress, enabled).
    func refreshUpdateItem() {
        guard let u = updates else { return }
        updateItem.title = u.menuTitle
        updateItem.isEnabled = u.menuEnabled
    }

    func show(_ name: String) {
        popover.performClose(nil)
        if let w = windows[name] {
            // Outskill fix (18 Dec 2026): a minimized window came back invisible (no Dock icon to restore it from).
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = AppWindows.make(name, state: state) { [weak self] in
            self?.windows[name]?.close()
            if name != "disclosure" { self?.state.connect() }  // accepting connects by itself
            if name == "onboarding" { self?.state.skydiveLaunch() }  // Outskill fix (18 Dec 2026)
        }
        w.isReleasedWhenClosed = false
        w.center()
        windows[name] = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum AppWindows {
    static func make(_ name: String, state: AppState, onboardingDone: @escaping () -> Void = {}) -> NSWindow {
        let view: AnyView
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        var title = "Freefall"
        switch name {
        case "onboarding":
            // A first run picks up where it left off (a relaunch for Screen
            // Recording); Run onboarding again starts from the agent page.
            // Outskill fix: after "Restart Freefall now", on the page it was on.
            let restartedAt = state.resumeOnboardingAt
            state.resumeOnboardingAt = nil  // only the first window after the restart
            let flow = state.onboarded && restartedAt == nil ? OnboardingFlow()
                : OnboardingFlow.resume(saved: restartedAt ?? state.onboardingResumeStep,
                                        .init(consentCovered: state.disclosureAccepted,
                                              permissionsGranted: PermissionsModel.allGranted))
            view = AnyView(OnboardingView(state: state, flow: flow, finish: onboardingDone))
            style.insert(.fullSizeContentView)
        case "settings":
            view = AnyView(SettingsView(state: state))
            title = "Settings"
            style.insert(.fullSizeContentView)
        case "history":
            view = AnyView(HistoryView(state: state))
            title = "History"
            style.insert(.fullSizeContentView)
        case "disclosure":
            view = AnyView(DisclosureView(state: state, done: onboardingDone))
            title = "What Freefall sends"
        default:
            view = AnyView(PopoverView(state: state).background(.regularMaterial))
        }
        // Outskill fix (17 Dec 2026): onboarding, Settings and History can be
        // resized, and the green button zooms them. They open at their usual
        // size; the SwiftUI views give the smallest size they take.
        let ideal: CGSize? = switch name {
        case "onboarding": OnboardingView.size
        case "settings": SettingsView.size
        case "history": HistoryView.size
        default: nil
        }
        if ideal != nil { style.insert(.resizable) }
        let host = NSHostingController(rootView: view)
        if ideal != nil { host.sizingOptions = [.minSize] }  // a minimum only: the window may grow past the content
        let w = NSWindow(contentViewController: host)
        w.styleMask = style
        if let ideal {
            w.setContentSize(ideal)
            // The green button zooms (fills the screen) instead of opening a
            // full-screen Space, which would hide the menu bar Freefall lives in.
            w.collectionBehavior.insert(.fullScreenNone)
        }
        w.title = title
        if name == "onboarding" {
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
        }
        if name == "settings" || name == "history" {
            // Quiet chrome like the mock: no visible title, content runs under the bar.
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
        }
        return w
    }
}

/// Outskill fix (17 Dec 2026): "Restart Freefall now" on the permissions page.
/// macOS applies a Screen Recording grant only to a fresh process, and its own
/// "Quit & Reopen" often just quit Freefall. A tiny shell waits until this
/// process has exited (30 s at most), then opens the same app bundle again;
/// setup resumes on the saved page (`onboardingStep` / `onboardingRelaunchStep`).
enum AppRelaunch {
    /// Only an app bundle can be opened again (not a bare `swift run` binary).
    static var available: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static func relaunch() {
        guard available else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The pid and the path go in as $1 and $2, never into the script text.
        p.arguments = ["-c", "i=0; while /bin/kill -0 \"$1\" 2>/dev/null && [ $i -lt 150 ]; do /bin/sleep 0.2; i=$((i+1)); done; "
                       + "exec /usr/bin/open \"$2\"",
                       "freefall-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return }  // nothing quits when the helper cannot start
        NSApp.terminate(nil)
    }
}

/// Menu-bar icon: template outline, with an orange dot during tasks or microphone capture.
enum StatusIcon {
    static func image(running: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { _ in
            let k: CGFloat = 14 / 28
            let p = NSBezierPath()
            func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: 2 + x * k, y: 2 + y * k) }
            p.move(to: pt(3, 3))
            p.line(to: pt(18.43, 7.34))
            p.appendArc(withCenter: pt(16, 16), radius: 9 * k, startAngle: atan2(7.34 - 16, 18.43 - 16) * 180 / .pi,
                        endAngle: atan2(18.43 - 16, 7.34 - 16) * 180 / .pi, clockwise: false)
            p.close()
            p.lineWidth = 1.4
            NSColor.black.setStroke()
            p.stroke()
            if running {
                NSColor(srgbRed: 1, green: 0.384, blue: 0.2, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: 13, y: 13, width: 4, height: 4)).fill()
            }
            return true
        }
        img.isTemplate = !running
        return img
    }
}

/// Global hotkey with press and release (push to talk), via Carbon.
final class Hotkey {
    var ref: EventHotKeyRef?
    var handler: EventHandlerRef?
    let id: UInt32
    let down: () -> Void
    let up: () -> Void
    /// False when another app already registered the same shortcut.
    private(set) var registered = false

    init(id: UInt32, keyCode: UInt32, modifiers: UInt32, down: @escaping () -> Void, up: @escaping () -> Void) {
        self.id = id
        self.down = down
        self.up = up
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let data, let event else { return OSStatus(eventNotHandledErr) }
            let hk = Unmanaged<Hotkey>.fromOpaque(data).takeUnretainedValue()
            var hid = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hid)
            // Each shortcut has its own handler: pass the others' events on.
            guard hid.id == hk.id else { return OSStatus(eventNotHandledErr) }
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { hk.down() } else { hk.up() }
            return noErr
        }, 2, &types, me, &handler)
        let status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x4646_4C4C), id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        registered = status == noErr
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - Entry

let argv = CommandLine.arguments
let app = NSApplication.shared
if let i = argv.firstIndex(of: "--render-onboarding"), i + 1 < argv.count {
    exit(MainActor.assumeIsolated { OnboardingRender.run(to: argv[i + 1]) } ? 0 : 1)
} else if let i = argv.firstIndex(of: "--shot"), i + 1 < argv.count {
    Shots.run(name: argv[i + 1], argv: argv)
} else if let i = argv.firstIndex(of: "--self-test"), i + 1 < argv.count {
    SelfTest.run(outDir: argv[i + 1])
} else {
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
