import AppKit
import BentoCore
@preconcurrency import ScreenCaptureKit
import VideoToolbox

struct OverviewScreen {
    let monitor: MonitorInfo
    let frame: NSRect
    let items: [OverviewItem]
}

enum OverviewPick: Equatable {
    case window(WindowID)
    case workspace(Int)
}

@MainActor
final class OverviewManager {
    private let onPick: (WindowID) -> Void
    private let onPickWorkspace: (Int) -> Void
    private let icon: (WindowID) -> NSImage?
    private let title: (WindowID) -> String?
    private var panels: [OverviewPanel] = []
    private var slots: [(panel: Int, rect: Rect, local: Rect, pick: OverviewPick)] = []
    private var selection: Int?
    private var streams: [ThumbnailStream] = []
    private var generation = 0
    private(set) var showsWorkspaces = false

    init(onPick: @escaping (WindowID) -> Void, onPickWorkspace: @escaping (Int) -> Void,
         icon: @escaping (WindowID) -> NSImage?, title: @escaping (WindowID) -> String?) {
        self.onPick = onPick
        self.onPickWorkspace = onPickWorkspace
        self.icon = icon
        self.title = title
    }

    var isOpen: Bool { !panels.isEmpty }

    func show(_ screens: [OverviewScreen], focused: WindowID?, workspaces: Bool) {
        close()
        showsWorkspaces = workspaces
        for (p, screen) in screens.enumerated() {
            let m = screen.monitor
            let local = Rect(x: m.usable.x - m.frame.x, y: m.usable.y - m.frame.y, w: m.usable.w, h: m.usable.h)
                .inset(by: workspaces ? 16 : 40)
            let thumbs: [Thumbnail]
            let cells: [WorkspaceTile]
            let picks: [(Rect, OverviewPick)]
            if workspaces {
                cells = workspaceOverviewTiles(screen.items, screen: m.usable, in: local, gap: 12)
                thumbs = cells.flatMap(\.items).map { Thumbnail(item: $0, rect: $0.frame, icon: icon($0.id), title: title($0.id) ?? "") }
                picks = cells.map { ($0.rect, .workspace($0.workspace)) }
            } else {
                let rects = overviewGrid(sizes: screen.items.map(\.frame), in: local, gap: 30, label: OverviewView.labelHeight)
                thumbs = zip(screen.items, rects).map { item, rect in
                    Thumbnail(item: item, rect: rect, icon: icon(item.id), title: title(item.id) ?? "")
                }
                cells = []
                picks = thumbs.map { ($0.rect, .window($0.item.id)) }
            }
            for (r, pick) in picks {
                slots.append((p, Rect(x: r.x + m.frame.x, y: r.y + m.frame.y, w: r.w, h: r.h), r, pick))
            }
            let panel = OverviewPanel(frame: screen.frame, thumbnails: thumbs, cells: cells)
            panel.view.onClick = { [weak self] pick in self?.finish(pick) }
            panel.view.onKey = { [weak self] code in self?.key(code) ?? false }
            panels.append(panel)
        }
        let mouse = panels.firstIndex { $0.frame.contains(NSEvent.mouseLocation) }
        let focusedWorkspace = panels.flatMap(\.view.thumbnails).first { $0.item.id == focused }?.item.workspace
        selection = slots.firstIndex { slot in
            switch slot.pick {
            case .window(let id): id == focused
            case .workspace(let n): n == focusedWorkspace
            }
        } ?? slots.firstIndex { $0.panel == mouse } ?? slots.indices.first
        mouse.map { panels[$0].makeKey() } ?? panels.first?.makeKey()
        showSelection()
        capture()
    }

    func close() {
        generation += 1
        streams.forEach { $0.stop() }
        streams = []
        panels.forEach { $0.close() }
        panels = []
        slots = []
        selection = nil
    }

    private func finish(_ pick: OverviewPick?) {
        close()
        switch pick {
        case .window(let id): onPick(id)
        case .workspace(let n): onPickWorkspace(n)
        case nil: break
        }
    }

    private func key(_ code: UInt16) -> Bool {
        let directions: [UInt16: Direction] = [123: .left, 124: .right, 125: .down, 126: .up]
        switch code {
        case 53:
            finish(nil)
        case 36, 76, 49:
            finish(selection.map { slots[$0].pick })
        default:
            guard let dir = directions[code] else { return false }
            if let s = selection, let next = overviewNeighbor(from: s, in: slots.map(\.rect), toward: dir) {
                selection = next
                showSelection()
            }
        }
        return true
    }

    private func showSelection() {
        for (p, panel) in panels.enumerated() {
            panel.view.selected = selection.flatMap { slots[$0].panel == p ? slots[$0].local : nil }
        }
    }

    private func capture() {
        guard CGPreflightScreenCaptureAccess() else { return }
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        let thumbs = panels.flatMap(\.view.thumbnails)
        let wanted = Set(thumbs.map(\.item.id))
        let generation = generation
        Task { [weak self] in
            guard let content = try? await SCShareableContent.current else { return }
            let windows = content.windows.filter { wanted.contains($0.windowID) }
            for window in windows {
                let configuration = SCStreamConfiguration()
                configuration.width = max(1, Int(window.frame.width * scale))
                configuration.height = max(1, Int(window.frame.height * scale))
                configuration.captureResolution = .best
                configuration.scalesToFit = true
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                let image = try? await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
                guard let self, self.generation == generation else { return }
                guard let image else { continue }
                self.panels.forEach { $0.view.setImage(image, for: window.windowID) }
            }
            guard let self, self.generation == generation else { return }
            for window in windows {
                guard let thumb = thumbs.first(where: { $0.item.id == window.windowID }) else { continue }
                let configuration = SCStreamConfiguration()
                configuration.width = max(1, Int(thumb.rect.w * scale))
                configuration.height = max(1, Int(thumb.rect.h * scale))
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 10)
                configuration.pixelFormat = kCVPixelFormatType_32BGRA
                configuration.queueDepth = 3
                configuration.scalesToFit = true
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                let stream = ThumbnailStream(window: window, configuration: configuration) { [weak self] id, image in
                    guard let self, self.generation == generation else { return }
                    self.panels.forEach { $0.view.setImage(image, for: id) }
                }
                streams.append(stream)
                stream.start()
            }
        }
    }
}

private final class ThumbnailStream: NSObject, SCStreamOutput, @unchecked Sendable {
    private let id: WindowID
    private let stream: SCStream
    private let onFrame: @MainActor (WindowID, CGImage) -> Void

    init(window: SCWindow, configuration: SCStreamConfiguration, onFrame: @escaping @MainActor (WindowID, CGImage) -> Void) {
        id = window.windowID
        stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: nil)
        self.onFrame = onFrame
        super.init()
        try? stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
    }

    func start() { stream.startCapture { _ in } }
    func stop() { stream.stopCapture { _ in } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, SCFrameStatus(rawValue: status) == .complete,
              let pixels = sampleBuffer.imageBuffer else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard let image else { return }
        MainActor.assumeIsolated { onFrame(id, image) }
    }
}

struct Thumbnail {
    let item: OverviewItem
    let rect: Rect
    let icon: NSImage?
    let title: String
}

private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
private final class OverviewPanel {
    private let panel: KeyPanel
    let view: OverviewView
    let frame: NSRect

    init(frame: NSRect, thumbnails: [Thumbnail], cells: [WorkspaceTile]) {
        self.frame = frame
        panel = KeyPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        view = OverviewView(frame: NSRect(origin: .zero, size: frame.size), thumbnails: thumbnails, cells: cells)
        panel.contentView = view
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
    }

    func makeKey() {
        panel.makeKey()
        panel.makeFirstResponder(view)
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }
}

@MainActor
private final class OverviewView: NSView {
    static let labelHeight = 28.0
    let thumbnails: [Thumbnail]
    let cells: [WorkspaceTile]
    var onClick: ((OverviewPick?) -> Void)?
    var onKey: ((UInt16) -> Bool)?
    var selected: Rect? {
        didSet { if selected != oldValue { needsDisplay = true } }
    }
    private var images: [WindowID: CGImage] = [:]

    init(frame: NSRect, thumbnails: [Thumbnail], cells: [WorkspaceTile]) {
        self.thumbnails = thumbnails
        self.cells = cells
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setImage(_ image: CGImage, for id: WindowID) {
        guard let t = thumbnails.first(where: { $0.item.id == id }) else { return }
        images[id] = image
        setNeedsDisplay(rect(t).insetBy(dx: -1, dy: -1))
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let t = thumbnails.first(where: { rect($0).contains(p) }) {
            onClick?(.window(t.item.id))
        } else {
            onClick?(cells.first { ns($0.rect).contains(p) }.map { .workspace($0.workspace) })
        }
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event.keyCode) != true { super.keyDown(with: event) }
    }

    private func rect(_ t: Thumbnail) -> NSRect { ns(t.rect) }

    private func ns(_ r: Rect) -> NSRect {
        NSRect(x: r.x, y: r.y, width: r.w, height: r.h)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.6).setFill()
        bounds.fill()
        NSGraphicsContext.current?.imageInterpolation = .high
        for cell in cells {
            let path = NSBezierPath(roundedRect: ns(cell.rect), xRadius: 10, yRadius: 10)
            NSColor.white.withAlphaComponent(0.08).setFill()
            path.fill()
            NSColor.white.withAlphaComponent(0.2).setStroke()
            path.stroke()
        }
        let radius = cells.isEmpty ? 10.0 : 6.0
        for t in thumbnails {
            let r = rect(t)
            let clip = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
            NSGraphicsContext.saveGraphicsState()
            clip.addClip()
            if let image = images[t.item.id] {
                NSImage(cgImage: image, size: r.size).draw(in: r)
            } else {
                drawPlaceholder(t, in: r)
            }
            if !cells.isEmpty { drawLabel(t, inside: r) }
            NSGraphicsContext.restoreGraphicsState()
            if cells.isEmpty {
                drawBadge(t.item.workspace, at: r)
                drawLabel(t, above: r)
            }
        }
        for cell in cells { drawBadge(cell.workspace, at: ns(cell.rect)) }
        if let selected {
            let ring = NSBezierPath(roundedRect: ns(selected).insetBy(dx: -5, dy: -5), xRadius: 14, yRadius: 14)
            ring.lineWidth = 4
            NSColor.controlAccentColor.setStroke()
            ring.stroke()
        }
    }

    private func drawLabel(_ t: Thumbnail, inside r: NSRect) {
        let strip = 20.0, side = 14.0
        guard r.width >= 60, r.height >= strip * 2 else { return }
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSRect(x: r.minX, y: r.minY, width: r.width, height: strip).fill()
        t.icon?.draw(in: NSRect(x: r.minX + 4, y: r.minY + (strip - side) / 2, width: side, height: side),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: t.title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: style,
        ]).draw(in: NSRect(x: r.minX + side + 8, y: r.minY + 3, width: r.width - side - 12, height: 15))
    }

    private func drawLabel(_ t: Thumbnail, above r: NSRect) {
        let side = 18.0
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: t.title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: style,
        ])
        let width = min(text.size().width, max(0, r.width - side - 6))
        let left = r.midX - (side + 6 + width) / 2
        let y = r.minY - Self.labelHeight
        t.icon?.draw(in: NSRect(x: left, y: y + (Self.labelHeight - side) / 2, width: side, height: side),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        text.draw(in: NSRect(x: left + side + 6, y: y + (Self.labelHeight - 18) / 2, width: width, height: 18))
    }

    private func drawPlaceholder(_ t: Thumbnail, in r: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(0.9).setFill()
        r.fill()
        let side = min(96, r.width / 3, r.height / 3)
        let iconRect = NSRect(x: r.midX - side / 2, y: r.midY - side / 2 - 12, width: side, height: side)
        t.icon?.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        let text = NSAttributedString(string: t.title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.labelColor,
        ])
        let width = min(text.size().width, r.width - 16)
        text.draw(with: NSRect(x: r.midX - width / 2, y: iconRect.maxY + 8, width: width, height: 18),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawBadge(_ number: Int, at r: NSRect) {
        let text = NSAttributedString(string: "\(number)", attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .bold), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        let side = max(26, size.width + 12)
        let badge = NSRect(x: r.minX + 8, y: r.minY + 8, width: side, height: 26)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 13, yRadius: 13).fill()
        text.draw(at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2))
    }
}
