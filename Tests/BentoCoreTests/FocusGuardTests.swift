import Testing
@testable import BentoCore

private let verto = WindowInfo(id: 5, app: "VERTO", title: "Pytanie", isDialog: true, frame: Rect(x: 0, y: 0, w: 400, h: 200))
private let rules = [WindowRule(appPattern: "^VERTO$")]
private let vertoPid: Int32 = 50
private let editorPid: Int32 = 10

private func refuses(
    _ input: UserInput?, frontmost: Bool = true, focusedPid: Int32? = editorPid, window w: WindowInfo = verto, now: Double = 100
) -> Bool {
    refusesFocus(w, pid: vertoPid, frontmost: frontmost, focusedPid: focusedPid, rules: rules, lastInput: input, now: now)
}

@Suite struct FocusGuardTests {
    @Test func refusesWithoutUserInput() {
        #expect(refuses(nil))
    }

    @Test func userInputAllowsFocus() {
        #expect(!refuses(.click(app: vertoPid, at: 99.5)))
        #expect(!refuses(.click(app: nil, at: 99.5)))
        #expect(!refuses(.command(at: 99.5)))
    }

    @Test func staleOrForeignClickRefuses() {
        #expect(refuses(.click(app: editorPid, at: 99.9)))
        #expect(refuses(.click(app: vertoPid, at: 98.5)))
        #expect(refuses(.command(at: 98.5)))
    }

    @Test func backgroundAppNeverTakesFocus() {
        #expect(refuses(.click(app: nil, at: 99.9), frontmost: false))
        #expect(refuses(.click(app: vertoPid, at: 99.9), frontmost: false))
        #expect(refuses(.command(at: 99.9), frontmost: false))
        #expect(refuses(nil, frontmost: false, focusedPid: nil))
        #expect(!refuses(nil, frontmost: false, focusedPid: vertoPid))
    }

    @Test func sameAppOrNoRuleAllows() {
        #expect(!refuses(nil, focusedPid: vertoPid))
        #expect(!refuses(nil, focusedPid: nil))
        let other = WindowInfo(id: 6, app: "Safari", title: "", isDialog: false, frame: verto.frame)
        #expect(!refuses(nil, window: other))
    }
}
