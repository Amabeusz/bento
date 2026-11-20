import Testing
@testable import BentoCore

private func snapshot(_ placements: [WindowID: Placement], focused: WindowID?) -> LayoutSnapshot {
    LayoutSnapshot(placements: placements, focused: focused, bars: [:], visibleWorkspace: [:])
}

private let lower = Rect(x: 0, y: 0, w: 500, h: 500)
private let upper = Rect(x: 300, y: 300, w: 500, h: 500)
private let overlap = Point(x: 400, y: 400)

@Suite struct WindowHitTests {
    @Test func topmostFloatingWindowWins() {
        let s = snapshot([1: .floating(lower), 2: .floating(upper), 3: .floating(Rect(x: 2000, y: 0, w: 400, h: 400))], focused: 3)
        #expect(windowHit(at: overlap, in: s, stacking: { [3, 2, 1] })?.id == 2)
        #expect(windowHit(at: overlap, in: s, stacking: { [3, 1, 2] })?.id == 1)

        let focusedBelow = snapshot([1: .floating(lower), 2: .floating(upper)], focused: 1)
        #expect(windowHit(at: overlap, in: focusedBelow, stacking: { [2, 1] })?.id == 2)
        #expect(windowHit(at: overlap, in: focusedBelow, stacking: { [7] })?.isFloating == true)
    }

    @Test func fullscreenWindowOnTopWinsOverFloatingBelow() {
        let s = snapshot([1: .tiled(Rect(x: 0, y: 0, w: 1000, h: 1000)), 2: .floating(lower)], focused: 2)
        let top = windowHit(at: Point(x: 100, y: 100), in: s, stacking: { [1, 2] })
        #expect(top?.id == 1)
        #expect(top?.isFloating == false)
        #expect(windowHit(at: Point(x: 100, y: 100), in: s, stacking: { [2, 1] })?.id == 2)
    }

    @Test func stackingReadOnlyWhenFloatingWindowsOverlap() {
        var reads = 0
        let s = snapshot([1: .floating(lower), 2: .floating(upper)], focused: nil)
        #expect(windowHit(at: Point(x: 100, y: 100), in: s, stacking: { reads += 1; return [2, 1] })?.id == 1)
        #expect(reads == 0)
    }

    @Test func tiledWindowHitWhenNoFloatingUnderCursor() {
        let s = snapshot([1: .tiled(lower), 2: .floating(Rect(x: 2000, y: 0, w: 400, h: 400))], focused: 2)
        let hit = windowHit(at: Point(x: 100, y: 100), in: s, stacking: { [2, 1] })
        #expect(hit?.id == 1)
        #expect(hit?.isFloating == false)
    }
}
