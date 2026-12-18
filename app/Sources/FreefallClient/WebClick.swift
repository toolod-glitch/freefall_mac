import AppKit
import ApplicationServices
import Foundation

/// Outskill fix (18 Dec 2026): Background-mode clicks in Chromium browsers.
///
/// Background mode used to try AX press on the element under the point and,
/// when that found nothing, post the click to the browser's process
/// (`CGEventPostToPid`). Chromium drops mouse clicks posted that way to its
/// web content (and they cannot activate its window, so its views never see
/// them either), while keys posted the same way arrive. The click was then
/// acknowledged as done although nothing happened: 17 identical "Play Again"
/// clicks on play2048.co in Chrome (17 Dec real run) had no effect, while
/// arrow keys in the same session played the game.
///
/// Why the AX press did not catch it: Chromium answers a synchronous hit test
/// (`AXUIElementCopyElementAtPosition`) with a local guess from element
/// bounds ("wrong in cases of z-index, overflow", e.g. the tile under a
/// game-over overlay) and asks the renderer for the real answer, which it
/// returns on the next ask at that point (`CachingAsyncHitTest` in
/// ui/accessibility/platform/browser_accessibility_manager.cc). The executor
/// asked once, so on an overlay it got the element underneath, found no
/// button above it within four parents, and fell back to the posted click.
///
/// Now, for Chromium-family browsers, a background left click goes only
/// through Accessibility: the point is asked until two answers agree, then
/// the nearest element on the way up that takes AXPress (a button, link,
/// checkbox, or any element with its own click handler: Chromium lists
/// AXPress only for those) is pressed, or a text field is focused. With no
/// such element, the click is refused with `background_click_unsupported`
/// and nothing is posted, so the planner can tell the user to switch to
/// Drive. The real pointer never moves.
public enum WebClick {
    /// The error code the brain routes on (its recovery hint and the user notice).
    public static let unsupportedCode = "background_click_unsupported"

    /// The refusal for the brain: never names the app (only "this browser").
    public static func unsupported(_ why: String) -> String {
        "\(unsupportedCode): \(why); nothing was clicked. Background mode can't click this here: switch to Drive mode for this click"
    }

    /// Chromium-family browsers (Chrome, Edge, Brave, Arc, Vivaldi, Opera, Chromium) by bundle id.
    public static func isChromiumBrowser(bundleID: String?) -> Bool {
        bundleID.map(SecureFieldMask.chromiumBrowsers.contains) ?? false
    }

    public enum Action: String, Equatable, Sendable {
        case press  // AXPress
        case focus  // AXFocused = true on a text field

        public var via: String { self == .press ? "ax-press" : "ax-focus" }
    }

    /// Roots the walk up stops at: the page itself, the browser's window and
    /// app. Pressing one is never what a click on a point inside it means.
    static let stopRoles: Set<String> = ["AXWebArea", "AXWindow", "AXApplication", "AXMenuBar"]

    /// What a click at an element of this role and these actions does, or nil.
    /// Text fields (also a password field: focusing types nothing) are
    /// focused; anything else must list AXPress. Chromium lists AXPress only
    /// for controls and elements with their own click handler (never for
    /// text inside one: the walk goes on up to it).
    public static func action(role: String, actions: [String]) -> Action? {
        if stopRoles.contains(role) { return nil }
        if AXNode.textRoles.contains(role) { return .focus }
        return actions.contains(kAXPressAction as String) ? .press : nil
    }

    /// The AX reads and actions one click needs, over any element type (AXNode live, Int in tests).
    public struct Ops<E> {
        public var hitTest: (CGPoint) -> E?
        public var role: (E) -> String
        public var actions: (E) -> [String]
        public var frame: (E) -> CGRect?
        public var parent: (E) -> E?
        public var childCount: (E) -> Int
        public var same: (E, E) -> Bool
        public var perform: (E, Action) -> Bool
        public var pause: (Double) -> Void

        public init(hitTest: @escaping (CGPoint) -> E?, role: @escaping (E) -> String, actions: @escaping (E) -> [String],
                    frame: @escaping (E) -> CGRect?, parent: @escaping (E) -> E?, childCount: @escaping (E) -> Int,
                    same: @escaping (E, E) -> Bool, perform: @escaping (E, Action) -> Bool, pause: @escaping (Double) -> Void)
        {
            self.hitTest = hitTest
            self.role = role
            self.actions = actions
            self.frame = frame
            self.parent = parent
            self.childCount = childCount
            self.same = same
            self.perform = perform
            self.pause = pause
        }
    }

    /// Ask the point until two answers in a row are the same element (at
    /// most `asks` times, `gap` seconds apart); the last answer. Chromium's
    /// first answer can be its local guess, the next one the renderer's.
    public static func settledHit<E>(at p: CGPoint, _ ax: Ops<E>, asks: Int = 4, gap: Double = 0.06) -> E? {
        var last = ax.hitTest(p)
        for _ in 1..<max(asks, 2) {
            ax.pause(gap)
            let next = ax.hitTest(p)
            switch (last, next) {
            case (nil, nil): return nil
            case let (a?, b?) where ax.same(a, b): return b
            default: last = next
            }
        }
        return last
    }

    /// The element a click at `p` acts on, from the hit and up through its
    /// parents (at most `maxUp` elements), and how; nil when none can be
    /// acted on without the mouse. The hit must hold the point (an inactive
    /// app can answer with an element elsewhere, such as its menu bar).
    public static func target<E>(from hit: E, at p: CGPoint, _ ax: Ops<E>, maxUp: Int = 12) -> (E, Action)? {
        guard let f = ax.frame(hit), f.insetBy(dx: -1, dy: -1).contains(p) else { return nil }
        var node: E? = hit
        for _ in 0..<maxUp {
            guard let n = node else { return nil }
            let role = ax.role(n)
            if stopRoles.contains(role) { return nil }
            if let a = action(role: role, actions: ax.actions(n)) { return (n, a) }
            node = ax.parent(n)
        }
        return nil
    }

    /// The page's content is not exposed (yet): the hit is the page or the
    /// browser view itself, with nothing inside. Chromium builds a page's
    /// tree only once an assistive app asks, and then not at once.
    static func treeNotReady<E>(_ hit: E?, _ ax: Ops<E>) -> Bool {
        guard let hit else { return true }
        let role = ax.role(hit)
        return (role == "AXWebArea" || role == "AXScrollArea") && ax.childCount(hit) == 0
    }

    public enum Outcome<E> {
        case done(E, Action)
        case refused(String)  // the reason, for `unsupported`
    }

    /// One background left click at `p` (Quartz global points). Posts no
    /// event: only the AX action, or nothing.
    public static func click<E>(at p: CGPoint, _ ax: Ops<E>, readyTries: Int = 4, readyGap: Double = 0.15) -> Outcome<E> {
        var hit = settledHit(at: p, ax)
        var tries = 0
        while treeNotReady(hit, ax), tries < readyTries {
            tries += 1
            ax.pause(readyGap)
            hit = settledHit(at: p, ax)
        }
        guard let hit else { return .refused("this browser did not say what is at that point") }
        guard let found = target(from: hit, at: p, ax) else {
            return .refused("there is no button, link or field at that point that this browser lets Freefall press without the mouse")
        }
        let (node, action) = found
        guard ax.perform(node, action) else { return .refused("this browser refused to press the element at that point") }
        return .done(node, action)
    }

    /// What the executor gets from one live click: no AX element leaves
    /// here except the focused text field (`type` writes into it next).
    public struct Pressed {
        public var action: Action
        public var observed: [String: String]
        public var focused: AXNode?

        public init(action: Action, observed: [String: String], focused: AXNode? = nil) {
            self.action = action
            self.observed = observed
            self.focused = focused
        }
    }

    public struct Refusal: Error, Equatable {
        public var why: String
        public init(_ why: String) { self.why = why }
    }

    /// One live background left click at `p` in `pid`'s windows.
    public static func clickLive(pid: pid_t, at p: CGPoint) -> Result<Pressed, Refusal> {
        switch click(at: p, live(pid: pid)) {
        case .done(let node, let action):
            var observed = node.summary
            observed["web_click"] = "1"
            return .success(Pressed(action: action, observed: observed, focused: action == .focus ? node : nil))
        case .refused(let why):
            return .failure(Refusal(why))
        }
    }

    /// The live reads, on `pid`'s application element. Before the first
    /// ask the browser is asked for its page tree (AXManualAccessibility, as
    /// capture does; set back when the session ends). Current Chrome also
    /// builds it once its page view is asked for its role, which the hit
    /// test's role read does.
    static func live(pid: pid_t) -> Ops<AXNode> {
        SecureFieldMask.enableManualAccessibility(pid: pid)
        let app = AXNode.application(pid: pid)
        // A hung browser must not hold the input queue for the default 6 s.
        AXUIElementSetMessagingTimeout(app.element, 1.0)
        return Ops<AXNode>(
            hitTest: { app.element(at: $0) },
            role: { $0.role },
            actions: { $0.actions },
            frame: { $0.frame },
            parent: { $0.parent },
            childCount: { n in
                var count: CFIndex = 0
                return AXUIElementGetAttributeValueCount(n.element, kAXChildrenAttribute as CFString, &count) == .success ? count : 0
            },
            same: { CFEqual($0.element, $1.element) },
            perform: { n, a in
                switch a {
                case .press: return n.perform(kAXPressAction)
                case .focus: return n.set(kAXFocusedAttribute, kCFBooleanTrue)
                }
            },
            pause: { usleep(useconds_t(max(0, $0) * 1_000_000)) })
    }
}
