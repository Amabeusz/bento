public typealias WindowID = UInt32

public struct DwindleTree: Sendable {
    private enum Node: Sendable {
        case leaf(WindowID)
        indirect case split(horizontal: Bool, ratio: Double, first: Node, second: Node)

        func contains(_ id: WindowID) -> Bool {
            switch self {
            case .leaf(let w): w == id
            case .split(_, _, let a, let b): a.contains(id) || b.contains(id)
            }
        }

        var windows: [WindowID] {
            switch self {
            case .leaf(let w): [w]
            case .split(_, _, let a, let b): a.windows + b.windows
            }
        }
    }

    private var root: Node?

    public init() {}

    public var windows: [WindowID] { root?.windows ?? [] }

    public func contains(_ id: WindowID) -> Bool { root?.contains(id) ?? false }

    public mutating func insert(_ id: WindowID, splitting target: WindowID?, area: Rect, gapsIn: Double) {
        guard let current = root else {
            root = .leaf(id)
            return
        }
        let resolved = target.flatMap { contains($0) ? $0 : nil } ?? windows.last!
        let box = frames(in: area, gapsIn: gapsIn)[resolved] ?? area
        root = Self.splitting(current, resolved, with: id, horizontal: box.w >= box.h)
    }

    public mutating func insert(_ id: WindowID, beside target: WindowID, _ side: Direction) {
        guard let current = root, contains(target), !contains(id) else { return }
        root = Self.splitting(
            current, target, with: id, horizontal: side == .left || side == .right, first: side == .left || side == .up)
    }

    public mutating func insert(_ id: WindowID, left: Bool, top: Bool) {
        guard !contains(id) else { return }
        guard case .split(let h, _, let a, let b) = root else {
            root = root.map { Self.pair(.leaf(id), $0, horizontal: true, first: left) } ?? .leaf(id)
            return
        }
        let inFirst = h ? left : top
        let corner = Self.pair(.leaf(id), inFirst ? a : b, horizontal: !h, first: h ? top : left)
        root = .split(horizontal: h, ratio: 0.5, first: inFirst ? corner : a, second: inFirst ? b : corner)
    }

    public mutating func moveEdge(
        of id: WindowID, _ edge: Direction, by d: Double, area: Rect, gapsIn: Double, minimums: [WindowID: Size] = [:]
    ) {
        guard let current = root else { return }
        var pending: Double? = d
        root = Self.movingEdge(current, id, edge, area, gapsIn, minimums, &pending)
    }

    public mutating func replace(_ old: WindowID, with new: WindowID) {
        guard let root, contains(old), !contains(new) else { return }
        self.root = Self.swapping(root, old, new)
    }

    public mutating func remove(_ id: WindowID) {
        guard let current = root else { return }
        root = Self.removing(current, id)
    }

    public func frames(in area: Rect, gapsIn: Double, minimums: [WindowID: Size] = [:]) -> [WindowID: Rect] {
        var result: [WindowID: Rect] = [:]
        if let root { Self.layout(root, area, gapsIn, minimums, &result) }
        return result
    }

    public mutating func toggleSplit(of id: WindowID) {
        guard let current = root else { return }
        root = Self.toggling(current, id)
    }

    public mutating func resize(
        _ id: WindowID, dx: Double, dy: Double, area: Rect, gapsIn: Double, minimums: [WindowID: Size] = [:]
    ) {
        guard let current = root else { return }
        var pendingDx: Double? = dx
        var pendingDy: Double? = dy
        root = Self.resizing(current, id, area, gapsIn, minimums, &pendingDx, &pendingDy)
    }

    public mutating func swap(_ a: WindowID, _ b: WindowID) {
        guard let current = root, contains(a), contains(b) else { return }
        root = Self.swapping(current, a, b)
    }

    public func neighbor(of id: WindowID, _ dir: Direction, area: Rect, gapsIn: Double) -> WindowID? {
        let all = frames(in: area, gapsIn: gapsIn)
        guard let from = all[id] else { return nil }
        var best: (id: WindowID, distance: Double, overlap: Double)?
        for other in windows where other != id {
            guard let f = all[other] else { continue }
            let distance: Double
            let overlap: Double
            switch dir {
            case .right:
                distance = f.minX - from.maxX
                overlap = min(from.maxY, f.maxY) - max(from.minY, f.minY)
            case .left:
                distance = from.minX - f.maxX
                overlap = min(from.maxY, f.maxY) - max(from.minY, f.minY)
            case .down:
                distance = f.minY - from.maxY
                overlap = min(from.maxX, f.maxX) - max(from.minX, f.minX)
            case .up:
                distance = from.minY - f.maxY
                overlap = min(from.maxX, f.maxX) - max(from.minX, f.minX)
            }
            guard distance >= 0 else { continue }
            if let b = best, distance > b.distance || (distance == b.distance && overlap <= b.overlap) { continue }
            best = (other, distance, overlap)
        }
        return best?.id
    }

    private static func clamp(_ ratio: Double) -> Double { min(0.9, max(0.1, ratio)) }

    private static func minimum(_ node: Node, _ horizontal: Bool, _ mins: [WindowID: Size], _ gap: Double) -> Double {
        switch node {
        case .leaf(let w):
            return (horizontal ? mins[w]?.w : mins[w]?.h) ?? 0
        case .split(let h, _, let a, let b):
            let (ma, mb) = (minimum(a, horizontal, mins, gap), minimum(b, horizontal, mins, gap))
            return h == horizontal ? ma + mb + gap : max(ma, mb)
        }
    }

    private static func fitted(
        _ ratio: Double, _ rect: Rect, _ horizontal: Bool, _ a: Node, _ b: Node, _ mins: [WindowID: Size], _ gap: Double
    ) -> Double {
        let r = clamp(ratio)
        guard !mins.isEmpty else { return r }
        let length = horizontal ? rect.w : rect.h
        let (ma, mb) = (minimum(a, horizontal, mins, gap), minimum(b, horizontal, mins, gap))
        let lo = (ma + gap / 2) / length
        let hi = 1 - (mb + gap / 2) / length
        guard lo <= hi else { return ma / (ma + mb) }
        return min(max(r, lo), hi)
    }

    private static func children(of rect: Rect, horizontal: Bool, ratio: Double, gap: Double) -> (Rect, Rect) {
        if horizontal {
            let left = rect.w * ratio
            return (
                Rect(x: rect.x, y: rect.y, w: left - gap / 2, h: rect.h),
                Rect(x: rect.x + left + gap / 2, y: rect.y, w: rect.w - left - gap / 2, h: rect.h)
            )
        }
        let top = rect.h * ratio
        return (
            Rect(x: rect.x, y: rect.y, w: rect.w, h: top - gap / 2),
            Rect(x: rect.x, y: rect.y + top + gap / 2, w: rect.w, h: rect.h - top - gap / 2)
        )
    }

    private static func layout(
        _ node: Node, _ rect: Rect, _ gap: Double, _ mins: [WindowID: Size], _ out: inout [WindowID: Rect]
    ) {
        switch node {
        case .leaf(let w):
            out[w] = rect
        case .split(let horizontal, let ratio, let a, let b):
            let r = fitted(ratio, rect, horizontal, a, b, mins, gap)
            let (ra, rb) = children(of: rect, horizontal: horizontal, ratio: r, gap: gap)
            layout(a, ra, gap, mins, &out)
            layout(b, rb, gap, mins, &out)
        }
    }

    private static func pair(_ new: Node, _ old: Node, horizontal: Bool, first: Bool) -> Node {
        .split(horizontal: horizontal, ratio: 0.5, first: first ? new : old, second: first ? old : new)
    }

    private static func splitting(
        _ node: Node, _ target: WindowID, with id: WindowID, horizontal: Bool, first: Bool = false
    ) -> Node {
        switch node {
        case .leaf(let w):
            guard w == target else { return node }
            return pair(.leaf(id), node, horizontal: horizontal, first: first)
        case .split(let h, let r, let a, let b):
            return .split(
                horizontal: h, ratio: r,
                first: splitting(a, target, with: id, horizontal: horizontal, first: first),
                second: splitting(b, target, with: id, horizontal: horizontal, first: first)
            )
        }
    }

    private static func removing(_ node: Node, _ id: WindowID) -> Node? {
        switch node {
        case .leaf(let w):
            return w == id ? nil : node
        case .split(let h, let r, let a, let b):
            guard let na = removing(a, id) else { return b }
            guard let nb = removing(b, id) else { return a }
            return .split(horizontal: h, ratio: r, first: na, second: nb)
        }
    }

    private static func toggling(_ node: Node, _ id: WindowID) -> Node {
        guard case .split(let h, let r, let a, let b) = node else { return node }
        if case .leaf(let w) = a, w == id { return .split(horizontal: !h, ratio: r, first: a, second: b) }
        if case .leaf(let w) = b, w == id { return .split(horizontal: !h, ratio: r, first: a, second: b) }
        return .split(horizontal: h, ratio: r, first: toggling(a, id), second: toggling(b, id))
    }

    private static func resizing(
        _ node: Node, _ id: WindowID, _ rect: Rect, _ gap: Double, _ mins: [WindowID: Size],
        _ dx: inout Double?, _ dy: inout Double?
    ) -> Node {
        guard case .split(let h, var r, let a, let b) = node, node.contains(id) else { return node }
        let (ra, rb) = children(of: rect, horizontal: h, ratio: fitted(r, rect, h, a, b, mins, gap), gap: gap)
        let inFirst = a.contains(id)
        let na = inFirst ? resizing(a, id, ra, gap, mins, &dx, &dy) : a
        let nb = inFirst ? b : resizing(b, id, rb, gap, mins, &dx, &dy)
        if h, let d = dx {
            r = fitted(fitted(r, rect, h, a, b, mins, gap) + (inFirst ? d : -d) / rect.w, rect, h, a, b, mins, gap)
            dx = nil
        } else if !h, let d = dy {
            r = fitted(fitted(r, rect, h, a, b, mins, gap) + (inFirst ? d : -d) / rect.h, rect, h, a, b, mins, gap)
            dy = nil
        }
        return .split(horizontal: h, ratio: r, first: na, second: nb)
    }

    private static func movingEdge(
        _ node: Node, _ id: WindowID, _ edge: Direction, _ rect: Rect, _ gap: Double, _ mins: [WindowID: Size],
        _ d: inout Double?
    ) -> Node {
        guard case .split(let h, var r, let a, let b) = node, node.contains(id) else { return node }
        let shown = fitted(r, rect, h, a, b, mins, gap)
        let (ra, rb) = children(of: rect, horizontal: h, ratio: shown, gap: gap)
        let inFirst = a.contains(id)
        let na = inFirst ? movingEdge(a, id, edge, ra, gap, mins, &d) : a
        let nb = inFirst ? b : movingEdge(b, id, edge, rb, gap, mins, &d)
        if let delta = d, h == (edge == .left || edge == .right), inFirst == (edge == .right || edge == .down) {
            r = fitted(shown + delta / (h ? rect.w : rect.h), rect, h, a, b, mins, gap)
            d = nil
        }
        return .split(horizontal: h, ratio: r, first: na, second: nb)
    }

    private static func swapping(_ node: Node, _ a: WindowID, _ b: WindowID) -> Node {
        switch node {
        case .leaf(let w):
            if w == a { return .leaf(b) }
            if w == b { return .leaf(a) }
            return node
        case .split(let h, let r, let first, let second):
            return .split(horizontal: h, ratio: r, first: swapping(first, a, b), second: swapping(second, a, b))
        }
    }
}
