import FreefallClient
import FreefallCore
import Testing

/// Outskill fix (18 Dec 2026): on a page with animated ads (play2048.co) every
/// Drive click was refused as stale_target, because one rect around all the
/// changes (ads left and right, the tab spinner at the top) covered most of
/// the screen. The changed cells now decide; a real change under the pointer
/// still makes the click stale.
@Suite struct StaleTargetMaskTests {
    static let w = 1280, h = 800
    static let button = (x: 640, y: 400)  // a static button in the middle

    /// A 256 x 160 grid where the given (col, row) ranges changed.
    static func grid(changed: [(cols: ClosedRange<Int>, rows: ClosedRange<Int>)]) -> [UInt8] {
        var g = [UInt8](repeating: 100, count: FrameGate.cols * FrameGate.rows)
        for area in changed {
            for r in area.rows { for c in area.cols { g[r * FrameGate.cols + c] = 200 } }
        }
        return g
    }

    static let ads: [(cols: ClosedRange<Int>, rows: ClosedRange<Int>)] = [
        (0...20, 20...140),     // video ad on the left
        (235...255, 20...140),  // video ad on the right
        (10...12, 0...3),       // the browser's tab spinner at the top
    ]

    /// Frame 1 (the model's), then frame 2 with `changes`, 1 s later; the click is checked at 2 s.
    func history(_ changes: [(cols: ClosedRange<Int>, rows: ClosedRange<Int>)], mask: Bool = true) -> FrameHistory {
        var gate = FrameGate()
        let base = gate.feed(Self.grid(changed: []), width: Self.w, height: Self.h)
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0, changedRect: base, changedMask: gate.lastMask)
        let rect = gate.feed(Self.grid(changed: changes), width: Self.w, height: Self.h)
        h.record(seq: 2, ts: 1.0, changedRect: rect, changedMask: mask ? gate.lastMask : nil)
        return h
    }

    @Test func twoAnimatedCornersAndASpinnerDoNotMakeTheMiddleButtonStale() {
        var gate = FrameGate()
        _ = gate.feed(Self.grid(changed: []), width: Self.w, height: Self.h)
        let rect = gate.feed(Self.grid(changed: Self.ads), width: Self.w, height: Self.h)
        #expect(rect != nil && rect![2] > 1200, "the one rect spans the whole width")
        #expect(gate.lastMask != nil && !(gate.lastMask!.isEmpty))
        let h = history(Self.ads)
        #expect(!h.isStale(seq: 1, now: 2.0, point: Self.button))
        // Before the fix (rect only) the same click was refused.
        #expect(history(Self.ads, mask: false).isStale(seq: 1, now: 2.0, point: Self.button))
    }

    @Test func aChangeUnderTheButtonIsStillStale() {
        let under = Self.ads + [(126...130, 78...82)]  // around (640, 400)
        #expect(history(under).isStale(seq: 1, now: 2.0, point: Self.button))
        // Near enough (within the 48 px radius) counts too.
        let near = [(cols: 136...137, rows: 80...80)]  // about 40 px to the right
        #expect(history(near).isStale(seq: 1, now: 2.0, point: Self.button))
    }

    @Test func aClickOnTheAdItselfIsStale() {
        #expect(history(Self.ads).isStale(seq: 1, now: 2.0, point: (x: 50, y: 400)))
    }

    @Test func aFreshFrameIsNeverStaleAndNoMaskMeansTheRectDecides() {
        #expect(!history(Self.ads).isStale(seq: 1, now: 1.2, point: Self.button), "younger than 1.5 s")
        var h = FrameHistory(staleMs: 1500)
        h.record(seq: 1, ts: 0, changedRect: [0, 0, Self.w, Self.h])
        h.record(seq: 2, ts: 1, changedRect: [600, 360, 80, 80])
        #expect(h.isStale(seq: 1, now: 2, point: Self.button))
        h.record(seq: 3, ts: 1.1, changedRect: [])  // a heartbeat changes nothing
        #expect(!h.isStale(seq: 2, now: 3, point: Self.button))
    }

    @Test func theMaskIsOnlyFromChangedFramesAndTheGateResets() {
        var gate = FrameGate()
        _ = gate.feed(Self.grid(changed: []), width: Self.w, height: Self.h)
        #expect(gate.lastMask == nil, "the first frame is all new: the rect covers it")
        _ = gate.feed(Self.grid(changed: Self.ads), width: Self.w, height: Self.h)
        #expect(gate.lastMask != nil)
        #expect(gate.feed(Self.grid(changed: Self.ads), width: Self.w, height: Self.h) == nil)
        #expect(gate.lastMask == nil, "no change: no mask")
        gate.reset()
        #expect(gate.lastMask == nil && gate.last == nil)
    }

    @Test func maskCellsMapToFramePixels() {
        let m = ChangeMask(width: 1280, height: 800, changed: [(col: 16, row: 10)])  // x 640-680, y 400-440
        #expect(m.touches(x: 660, y: 420, radius: 0))
        #expect(m.touches(x: 600, y: 380, radius: 48))
        #expect(!m.touches(x: 500, y: 200, radius: 48))
        #expect(ChangeMask(width: 1280, height: 800, cells: []).touches(x: 0, y: 0, radius: 0), "a bad mask counts as changed")
    }
}
