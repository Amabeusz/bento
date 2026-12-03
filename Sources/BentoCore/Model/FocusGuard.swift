public enum UserInput: Equatable, Sendable {
    case click(app: Int32?, at: Double)
    case command(at: Double)
}

public func refusesFocus(
    _ w: WindowInfo, pid: Int32, focusedPid: Int32?, rules: [WindowRule], lastInput: UserInput?, now: Double,
    window: Double = 1
) -> Bool {
    guard let focusedPid, focusedPid != pid, rules.contains(where: { $0.matches(w) }) else { return false }
    switch lastInput {
    case .click(let app, let at) where now - at <= window: return app != nil && app != pid
    case .command(let at) where now - at <= window: return false
    default: return true
    }
}
