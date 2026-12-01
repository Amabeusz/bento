import BentoCore
import Foundation

@MainActor
final class Applier {
    private let tracker: WindowTracker
    private var plan = ApplyPlan()
    private var lastWrite: [WindowID: ContinuousClock.Instant] = [:]
    private var snapBack = SnapBack()
    var onRefused: (WindowID, Rect, Rect) -> Void = { _, _, _ in }

    init(tracker: WindowTracker) {
        self.tracker = tracker
    }

    func apply(_ s: LayoutSnapshot) {
        for (id, frame) in plan.writes(for: s) {
            place(id, frame)
        }
    }

    func place(_ id: WindowID, _ frame: Rect) {
        tracker.window(id)?.frame = frame
        let at = ContinuousClock.now
        lastWrite[id] = at
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.lastWrite[id] == at, let actual = self.tracker.window(id)?.frame else { return }
                self.onRefused(id, frame, actual)
            }
        }
    }

    func wroteRecently(_ id: WindowID) -> Bool {
        lastWrite[id].map { ContinuousClock.now - $0 < .milliseconds(300) } ?? false
    }

    func needsRestore(_ id: WindowID, frame: Rect, target: Rect) -> Bool {
        snapBack.needsRestore(id, frame: frame, target: target)
    }

    func restore(_ id: WindowID, to target: Rect, in s: LayoutSnapshot) {
        plan.invalidate(id)
        apply(s)
        if let frame = tracker.window(id)?.frame { snapBack.settle(id, target: target, at: frame) }
    }
}
