public func windowHit(at p: Point, in s: LayoutSnapshot, stacking: () -> [WindowID]) -> (id: WindowID, frame: Rect, isFloating: Bool)? {
    var hits: [(id: WindowID, frame: Rect, isFloating: Bool)] = []
    for (id, placement) in s.placements {
        switch placement {
        case .floating(let r) where r.contains(p): hits.append((id, r, true))
        case .tiled(let r) where r.contains(p): hits.append((id, r, false))
        default: break
        }
    }
    guard hits.count > 1 else { return hits.first }
    guard hits.contains(where: \.isFloating) else { return hits.first { $0.id == s.focused } ?? hits.first }
    let order = stacking()
    func rank(_ h: (id: WindowID, frame: Rect, isFloating: Bool)) -> (Int, Int) {
        (order.firstIndex(of: h.id) ?? order.count, h.isFloating ? 0 : 1)
    }
    return hits.min { rank($0) < rank($1) }
}
