import Darwin
import Testing
@testable import BentoCore

private func tempPath() -> String {
    "/tmp/bento-state-test-\(UInt64.random(in: 0...UInt64.max))/state.json"
}

private func writeRaw(_ text: String, to path: String) {
    guard let file = fopen(path, "w") else { return }
    fputs(text, file)
    fclose(file)
}

@Suite struct AppStateTests {
    @Test func savedStateLoadsBack() {
        let path = tempPath()
        var state = AppState()
        state.autoTiling = false
        state.keepAwake = true
        state.save(path: path)
        #expect(AppState.load(path: path) == state)
    }

    @Test func missingOrBrokenStateFallsBackToDefaults() {
        let path = tempPath()
        #expect(AppState.load(path: path) == AppState())
        #expect(AppState().autoTiling)
        #expect(!AppState().keepAwake)

        AppState().save(path: path)
        writeRaw("not json", to: path)
        #expect(AppState.load(path: path) == AppState())

        writeRaw(#"{"keepAwake": true}"#, to: path)
        let partial = AppState.load(path: path)
        #expect(partial.keepAwake)
        #expect(partial.autoTiling)

        writeRaw(#"{"autoTiling": false}"#, to: path)
        let other = AppState.load(path: path)
        #expect(!other.autoTiling)
        #expect(!other.keepAwake)
    }
}
