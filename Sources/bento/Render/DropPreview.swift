import AppKit
import BentoCore

@MainActor
final class DropPreview {
    private let window: NSWindow

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .normal
        window.collectionBehavior = [.transient, .ignoresCycle]
        window.isReleasedWhenClosed = false
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.layer?.borderWidth = 2
        window.contentView = view
    }

    func show(_ rect: Rect, below id: WindowID, color: RGBA?) {
        guard let frame = appKitFrame(rect) else { return }
        let tint = color.map { NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1) } ?? .controlAccentColor
        window.contentView?.layer?.backgroundColor = tint.withAlphaComponent(0.2).cgColor
        window.contentView?.layer?.borderColor = tint.withAlphaComponent(0.8).cgColor
        window.setFrame(frame, display: true)
        window.order(.below, relativeTo: Int(id))
    }

    func hide() {
        window.orderOut(nil)
    }
}
