import ApplicationServices
import CoreGraphics
import Foundation
import Testing

@testable import FreefallClient
import FreefallCore

/// Outskill fix (18 Dec 2026): Background-mode clicks in Chromium browsers
/// (WebClick). With a stubbed Accessibility tree: no app is touched, nothing
/// is posted, the screen is never read.
@Suite struct WebClickTests {
    /// A fake AX tree of Int elements, with a scripted hit test and a log.
    final class Tree: @unchecked Sendable {
        var role: [Int: String] = [:]
        var actions: [Int: [String]] = [:]
        var frame: [Int: CGRect] = [:]
        var parent: [Int: Int] = [:]
        var children: [Int: Int] = [:]
        /// The hit test's answers in order; the last one repeats.
        var hits: [Int?] = []
        var asked = 0
        var pauses: [Double] = []
        var performed: [String] = []
        var refuse = false

        var ops: WebClick.Ops<Int> {
            WebClick.Ops<Int>(
                hitTest: { _ in
                    defer { self.asked += 1 }
                    return self.hits.isEmpty ? nil : self.hits[min(self.asked, self.hits.count - 1)]
                },
                role: { self.role[$0] ?? "" },
                actions: { self.actions[$0] ?? [] },
                frame: { self.frame[$0] },
                parent: { self.parent[$0] },
                childCount: { self.children[$0] ?? 1 },
                same: { $0 == $1 },
                perform: { n, a in
                    self.performed.append("\(a.rawValue) \(n)")
                    return !self.refuse
                },
                pause: { self.pauses.append($0) })
        }

        func node(_ id: Int, _ role: String, press: Bool = false, in parent: Int? = nil, frame: CGRect = Tree.page) {
            self.role[id] = role
            if press { actions[id] = ["AXPress", "AXShowMenu", "AXScrollToVisible"] }
            self.frame[id] = frame
            if let parent { self.parent[id] = parent }
        }

        static let page = CGRect(x: 0, y: 100, width: 800, height: 600)
        static let button = CGRect(x: 300, y: 400, width: 160, height: 44)
        static let tile = CGRect(x: 280, y: 380, width: 100, height: 100)

        /// play2048.co after a game: the game-over overlay with its "Play
        /// Again" button (30, text 31) drawn over a tile (text 20) of the board.
        static func gameOver() -> Tree {
            let t = Tree()
            t.node(1, "AXWebArea")
            t.node(10, "AXGroup", in: 1)  // the game container
            t.node(11, "AXGroup", in: 10)  // the board
            t.node(21, "AXGroup", in: 11, frame: tile)  // a tile: no click handler of its own
            t.node(20, "AXStaticText", in: 21, frame: tile)  // "128"
            t.node(12, "AXGroup", in: 10)  // the overlay
            t.node(30, "AXButton", press: true, in: 12, frame: button)
            t.node(31, "AXStaticText", in: 30, frame: button)  // "Play Again"
            return t
        }
    }

    static let p = CGPoint(x: 330, y: 420)  // on the button, over the tile

    // MARK: Which element takes the click

    @Test func whatAClickDoesToEachKindOfElement() {
        let press = ["AXPress", "AXShowMenu"]
        #expect(WebClick.action(role: "AXButton", actions: press) == .press)
        #expect(WebClick.action(role: "AXLink", actions: press) == .press)
        #expect(WebClick.action(role: "AXCheckBox", actions: press) == .press)
        // A div with its own click handler: Chromium lists AXPress for it.
        #expect(WebClick.action(role: "AXGroup", actions: press) == .press)
        #expect(WebClick.action(role: "AXTextField", actions: []) == .focus)
        #expect(WebClick.action(role: "AXTextArea", actions: []) == .focus)
        #expect(WebClick.action(role: "AXComboBox", actions: press) == .focus)
        // Text inside a control (Chromium gives it no AXPress), a canvas, the page and the window: never.
        #expect(WebClick.action(role: "AXStaticText", actions: ["AXShowMenu", "AXScrollToVisible"]) == nil)
        #expect(WebClick.action(role: "AXImage", actions: []) == nil)
        for root in ["AXWebArea", "AXWindow", "AXApplication", "AXMenuBar"] {
            #expect(WebClick.action(role: root, actions: press) == nil, "\(root)")
        }
    }

    @Test func chromiumFamilyBrowsersAreRecognised() {
        for id in ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
                   "org.chromium.Chromium", "com.vivaldi.Vivaldi", "com.operasoftware.Opera"] {
            #expect(WebClick.isChromiumBrowser(bundleID: id), "\(id)")
        }
        for id: String? in ["com.apple.Safari", "org.mozilla.firefox", "com.tinyspeck.slackmacgap", "ai.freefall.app", nil] {
            #expect(!WebClick.isChromiumBrowser(bundleID: id))
        }
    }

    // MARK: The 17 Dec failure: an overlay over the board

    @Test func oneAskLandsOnTheTileUnderTheOverlayAndFindsNothingToPress() {
        // Chromium's first, synchronous answer is its local guess by bounds:
        // the tile, which comes later in the tree. That was all the executor
        // asked, so it fell back to a posted click, which Chrome dropped.
        let t = Tree.gameOver()
        #expect(WebClick.target(from: 20, at: Self.p, t.ops) == nil)
    }

    @Test func askingAgainGetsTheRenderersAnswerAndPressesPlayAgain() {
        let t = Tree.gameOver()
        t.hits = [20, 31, 31]  // the guess, then the renderer's cached hit, twice
        guard case .done(let n, let a) = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("refused")
            return
        }
        #expect(n == 30 && a == .press)
        #expect(t.performed == ["press 30"])
        #expect(t.asked == 3 && t.pauses == [0.06, 0.06])
    }

    @Test func twoMatchingAnswersAreEnough() {
        let t = Tree.gameOver()
        t.hits = [31]
        #expect(WebClick.settledHit(at: Self.p, t.ops) == 31)
        #expect(t.asked == 2 && t.pauses.count == 1)
    }

    @Test func answersThatNeverSettleStopAfterFourAsks() {
        let t = Tree.gameOver()
        t.hits = [20, 31, 20, 31, 20]
        #expect(WebClick.settledHit(at: Self.p, t.ops) == 31)
        #expect(t.asked == 4)
    }

    @Test func aLinkIsPressedFromItsText() {
        let t = Tree()
        t.node(1, "AXWebArea")
        t.node(40, "AXLink", press: true, in: 1, frame: Tree.button)
        t.node(41, "AXGroup", in: 40, frame: Tree.button)  // a span
        t.node(42, "AXStaticText", in: 41, frame: Tree.button)
        t.hits = [42]
        guard case .done(40, .press) = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("the link was not pressed")
            return
        }
    }

    @Test func aWebTextFieldIsFocusedNotPressed() {
        let t = Tree()
        t.node(1, "AXWebArea")
        t.node(50, "AXTextField", in: 1, frame: Tree.button)
        t.hits = [50]
        guard case .done(50, .focus) = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("the field was not focused")
            return
        }
        #expect(t.performed == ["focus 50"])
    }

    // MARK: Refusals: nothing is pressed

    @Test func aCanvasGameIsRefusedWithoutPressingAnything() {
        let t = Tree()
        t.node(1, "AXWebArea")
        t.node(60, "AXGroup", in: 1)
        t.node(61, "AXImage", in: 60)  // <canvas>
        t.hits = [61]
        guard case .refused(let why) = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("a canvas has nothing to press")
            return
        }
        #expect(why.contains("no button, link or field"))
        #expect(t.performed.isEmpty)
    }

    @Test func theWalkNeverLeavesThePage() {
        // A pressable element above the page (the browser's own view) is not
        // what a click inside the page means.
        let t = Tree()
        t.node(2, "AXGroup", press: true)
        t.node(1, "AXWebArea", in: 2)
        t.node(70, "AXStaticText", in: 1)
        t.hits = [70]
        guard case .refused = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("pressed outside the page")
            return
        }
        #expect(t.performed.isEmpty)
    }

    @Test func theWalkUpIsBounded() {
        let t = Tree()
        t.node(100, "AXButton", press: true)
        for i in 101...120 { t.node(i, "AXGroup", in: i - 1) }
        #expect(WebClick.target(from: 111, at: Self.p, t.ops)?.0 == 100)  // 12 elements: reached
        #expect(WebClick.target(from: 112, at: Self.p, t.ops) == nil)  // 13: not
    }

    @Test func aHitOutsideThePointIsNotTrusted() {
        // An inactive app can answer with its menu bar, nowhere near the point.
        let t = Tree()
        t.node(80, "AXButton", press: true, frame: CGRect(x: 0, y: 0, width: 40, height: 22))
        t.hits = [80]
        guard case .refused = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("pressed an element that does not hold the point")
            return
        }
        #expect(t.performed.isEmpty)
    }

    @Test func noAnswerIsRefused() {
        let t = Tree()
        guard case .refused(let why) = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("nothing answered")
            return
        }
        #expect(why.contains("did not say"))
    }

    @Test func aRefusedPressIsReported() {
        let t = Tree.gameOver()
        t.hits = [31]
        t.refuse = true
        guard case .refused(let why) = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("the browser refused the press")
            return
        }
        #expect(why.contains("refused") && t.performed == ["press 30"])
    }

    // MARK: A page whose tree is not built yet

    @Test func anEmptyPageIsAskedAgainUntilItsTreeIsBuilt() {
        let t = Tree.gameOver()
        t.node(5, "AXScrollArea")  // the browser's page view before it exposes the page
        t.children[5] = 0
        t.hits = [5, 5, 5, 5, 31]
        guard case .done(30, .press) = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("the button was not pressed once the tree was built")
            return
        }
        #expect(t.pauses.filter { $0 == 0.15 }.count == 2)  // two empty answers, then the tree
    }

    @Test func aPageThatStaysEmptyIsRefusedInBoundedTime() {
        let t = Tree()
        t.node(1, "AXWebArea")
        t.children[1] = 0
        t.hits = [1]
        guard case .refused = WebClick.click(at: Self.p, t.ops) else {
            Issue.record("an empty page has nothing to press")
            return
        }
        #expect(t.pauses.filter { $0 == 0.15 }.count == 4)
        #expect(t.pauses.reduce(0, +) < 1.0)
        #expect(t.performed.isEmpty)
    }

    // MARK: The executor: never a posted click in a Chromium browser

    let m = Mapping(shotW: 1000, shotH: 500, display: DisplayGeometry(id: 1, x: 100, y: 50, widthPt: 500, heightPt: 250, scale: 2))

    func plan(_ c: Command) -> [OSEvent] {
        var held = HeldState()
        return (try? EventPlanner.plan(c, mapping: m, held: &held)) ?? []
    }

    @Test func onlyMouseButtonsInAChromiumBrowserTakeTheWebPath() {
        let click = plan(.click(x: 10, y: 10, button: .left, count: 1))
        #expect(click.contains { $0.kind == .mouseDown })
        #expect(Executor.clickGoesThroughWebAX(planned: click, preferAX: true, chromium: { true }))
        #expect(Executor.clickGoesThroughWebAX(planned: plan(.double(x: 10, y: 10)), preferAX: true, chromium: { true }))
        #expect(Executor.clickGoesThroughWebAX(planned: plan(.holdMouse(button: .left)), preferAX: true, chromium: { true }))
        #expect(!Executor.clickGoesThroughWebAX(planned: click, preferAX: true, chromium: { false }))
        #expect(!Executor.clickGoesThroughWebAX(planned: click, preferAX: false, chromium: { true }))
        // Keys, typing, scrolling and a release keep their path (keys reach Chrome when posted to it).
        var asked = false
        for c: Command in [.press(keys: ["left"]), .type(text: "hi"), .scroll(x: 10, y: 10, dx: 0, dy: 3), .releaseMouse,
                           .move(x: 10, y: 10)] {
            #expect(!Executor.clickGoesThroughWebAX(planned: plan(c), preferAX: true, chromium: { asked = true; return true }), "\(c)")
        }
        #expect(!asked, "the browser check runs only for a button press")
    }

    func executor() -> (Executor, RecordingPoster) {
        let poster = RecordingPoster()
        let e = Executor(mode: .background, poster: poster)
        e.isChromiumBrowser = { _ in true }
        return (e, poster)
    }

    @Test func aLeftClickIsPressedThroughAccessibilityAndPostsNothing() {
        let (e, poster) = executor()
        var at: [CGPoint] = []
        e.webClick = { pid, p in
            #expect(pid == 4242)
            at.append(p)
            return .success(WebClick.Pressed(action: .press, observed: ["role": "AXButton", "title": "Play Again", "web_click": "1"]))
        }
        let cmd = Command.click(x: 500, y: 250, button: .left, count: 1)
        let out = e.chromiumClick(cmd, pid: 4242, planned: plan(cmd), cursor: CGPoint(x: 350, y: 175))
        #expect(out.ok && out.via == "ax-press" && out.error == nil)
        #expect(out.observed["title"] == "Play Again" && out.cursor == CGPoint(x: 350, y: 175))
        #expect(at == [CGPoint(x: 350, y: 175)])
        #expect(poster.log.isEmpty && e.postedCount == 0)
    }

    @Test func nothingPressableIsAClearRefusalForTheBrain() {
        let (e, poster) = executor()
        e.webClick = { _, _ in .failure(WebClick.Refusal("there is no button, link or field at that point")) }
        let cmd = Command.click(x: 500, y: 250, button: .left, count: 1)
        let out = e.chromiumClick(cmd, pid: 4242, planned: plan(cmd), cursor: CGPoint(x: 350, y: 175))
        #expect(!out.ok && out.via == "none")
        let error = out.error ?? ""
        #expect(error.hasPrefix("background_click_unsupported: "))
        #expect(error.contains("switch to Drive mode") && error.contains("nothing was clicked"))
        #expect(!error.contains("Chrome"), "the app is never named to the brain")
        #expect(poster.log.isEmpty && e.postedCount == 0)
    }

    @Test func otherButtonCommandsAreRefusedWithoutAsking() {
        let (e, poster) = executor()
        e.webClick = { _, _ in
            Issue.record("only a single left click is tried")
            return .failure(WebClick.Refusal("x"))
        }
        for cmd: Command in [.click(x: 1, y: 1, button: .right, count: 1), .click(x: 1, y: 1, button: .left, count: 2),
                             .double(x: 1, y: 1), .drag(x1: 1, y1: 1, x2: 9, y2: 9), .holdMouse(button: .left)] {
            let out = e.chromiumClick(cmd, pid: 4242, planned: plan(cmd), cursor: CGPoint(x: 101, y: 51))
            #expect(!out.ok && out.error?.hasPrefix(WebClick.unsupportedCode + ":") == true, "\(cmd)")
        }
        #expect(poster.log.isEmpty && e.postedCount == 0)
    }

    @Test func aFocusedWebFieldIsWhereTheNextTypeGoes() {
        let (e, _) = executor()
        let field = AXNode(AXUIElementCreateApplication(4242))  // never read or acted on
        e.webClick = { _, _ in .success(WebClick.Pressed(action: .focus, observed: ["role": "AXTextField"], focused: field)) }
        let cmd = Command.click(x: 500, y: 250, button: .left, count: 1)
        let out = e.chromiumClick(cmd, pid: 4242, planned: plan(cmd), cursor: CGPoint(x: 350, y: 175))
        #expect(out.ok && out.via == "ax-focus")
        #expect(e.lastFocused.map { CFEqual($0.element, field.element) } == true)
    }

    @Test func throughExecuteABackgroundClickInChromiumNeverPosts() {
        // The whole path, where a window is under the point to give a pid
        // (the window list is read, nothing on screen is touched: the browser
        // check and the click are stubs).
        let (e, poster) = executor()
        var clicks = 0
        e.webClick = { _, _ in clicks += 1; return .failure(WebClick.Refusal("stub")) }
        let cmd = Command.click(x: 500, y: 250, button: .left, count: 1)
        guard e.targetPID(at: CGPoint(x: 350, y: 175)) != nil else { return }
        let out = e.execute(cmd, mapping: m)
        #expect(clicks == 1 && !out.ok && out.error?.hasPrefix("background_click_unsupported:") == true)
        #expect(poster.log.isEmpty && e.postedCount == 0)
    }
}
