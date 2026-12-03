import AppKit
import ApplicationServices
import BentoCore
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let loader = ConfigLoader()
    var world: World?
    private(set) var isPaused = false
    private let statePath = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("bento/state.json").path
    private lazy var state = AppState.load(path: statePath)
    private var autoTiling: Bool { state.autoTiling }

    private let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/bento/bento.conf")
    private var statusItem: NSStatusItem?
    private var watcher: ConfigWatcher?
    private var accessibilityTimer: Timer?
    private var screenRecordingItem: NSMenuItem?
    private var permissionsLost = false
    private var ioErrorMessage: String?
    private var tracker: WindowTracker?
    private var applier: Applier?
    private var signalSources: [DispatchSourceSignal] = []
    private var effects: Effects?
    private var eventTap: EventTap?
    private var keyBinds: [KeyChord: Action] = [:]
    private var unknownKeys: [String] = []
    private var drag: Drag?
    private var grab: Grab?
    private var pressStart: [WindowID: Rect] = [:]
    private let dropPreview = DropPreview()
    private var lastFocusDisturbance = ContinuousClock.now - .seconds(1)
    private var pendingReveal: WindowID?
    private var refocusScheduled = false
    private var frameChecks: Set<WindowID> = []
    private var lastInput: UserInput?
    private var lastBounce = 0.0
    private let borders = BorderManager()
    private let animator = Animator()
    private let workspaceMemory = WorkspaceMemoryStore()
    private let clipboard = ClipboardWatcher()
    private let keepAwake = KeepAwake()
    private var settings: SettingsWindow?
    private var recordingShortcut = false
    private lazy var commandPalette = CommandPalettePanel(
        commands: { [weak self] in paletteCommands(binds: self?.loader.current.keyBinds ?? []) },
        isOn: { [weak self] command in
            switch command.target {
            case .app(.toggleTiling): self?.autoTiling ?? false
            case .app(.keepAwake): self?.keepAwake.isOn ?? false
            case .app(.launchAtLogin): SMAppService.mainApp.status == .enabled
            default: false
            }
        },
        run: { [weak self] command in self?.runPaletteCommand(command) })
    private lazy var clipboardPanel = ClipboardPanel(actions: ClipboardActions(
        entries: { [weak self] query in self?.clipboard.matching(query) ?? [] },
        image: { [weak self] entry in self?.clipboard.image(for: entry) },
        pick: { [weak self] entry, plain in self?.paste(entry, plain: plain) },
        togglePin: { [weak self] key in self?.clipboard.togglePin(key) },
        remove: { [weak self] key in self?.clipboard.remove(key) }))
    private var shown: LayoutSnapshot?
    private lazy var bars = BarManager(
        onSelect: { [weak self] number in self?.selectWorkspace(number) },
        onPick: { [weak self] id in
            guard let self, let world else { return }
            pickFromOverview(world.iconTarget(id))
        },
        icon: { [weak self] id in
            self?.tracker?.window(id).flatMap { NSRunningApplication(processIdentifier: $0.pid)?.icon }
        })
    private lazy var overview = OverviewManager(
        onPick: { [weak self] id in self?.pickFromOverview(id) },
        onPickWorkspace: { [weak self] n in self?.selectWorkspace(n) },
        icon: { [weak self] id in
            self?.tracker?.window(id).flatMap { NSRunningApplication(processIdentifier: $0.pid)?.icon }
        },
        title: { [weak self] id in
            self?.tracker?.window(id).map { $0.title.isEmpty ? $0.app : $0.title }
        })

    private struct Drag {
        let id: WindowID
        let button: Int
        let action: MouseAction
        let isFloating: Bool
        var frame: Rect
        var last: Point
    }

    private struct Grab {
        let id: WindowID
        let start: Rect
        var last: Rect
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.button?.image = Self.barIcon

        animator.onActiveChange = { [weak self] active in
            if active { self?.borders.hideAll() } else { self?.borders.showAll() }
        }
        clipboard.start()
        writeDefaultConfigIfMissing()
        reloadFromDisk()
        if state.keepAwake || loader.current.keepAwakeOnLaunch { toggleKeepAwake() }
        watcher = ConfigWatcher(url: configURL) { [weak self] in self?.configDidChange() }

        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        refreshMenu()

        installSignalHandlers()
        NSApp.activate()
        warnAboutConflictingManagers()
        waitForAccessibility()
    }

    func applicationWillTerminate(_ notification: Notification) {
        keepAwake.stop()
        borders.removeAll()
        bars.removeAll()
        restoreParkedWindows()
    }

    func configDidChange() {
        reloadFromDisk()
        settings?.model.configError = configErrors.first
        settings?.model.reload()
        world?.updateConfig(loader.current)
        syncTap()
        refreshMenu()
        applyLayout()
    }

    func startTiling() {
        let tracker = WindowTracker()
        tracker.onAdd = { [weak self] info in
            let before = self?.world?.snapshot().focused
            self?.world?.addWindow(info, at: ProcessInfo.processInfo.systemUptime)
            self?.keepFocus(from: info.id, on: before)
            self?.applyLayout(animated: true)
            self?.animator.refreshContent()
        }
        tracker.onRemove = { [weak self] id in self?.windowRemoved(id) }
        tracker.onClose = { [weak self] id in self?.windowRemoved(id, closedAt: ProcessInfo.processInfo.systemUptime) }
        tracker.onReplace = { [weak self] old, new in
            self?.world?.replaceWindow(old, with: new)
            self?.applyLayout()
        }
        tracker.onFocus = { [weak self] id in self?.windowFocused(id) }
        tracker.onAppGone = { [weak self] in self?.noteFocusDisturbance() }
        tracker.onFrameChange = { [weak self] id, old, new in
            self?.noteGrab(id, from: old, to: new)
            self?.scheduleFrameCheck(id)
        }
        tracker.start()
        self.tracker = tracker
        effects = Effects(tracker: tracker)
        let eventTap = EventTap { [weak self] event in self?.handleTap(event) }
        self.eventTap = eventTap
        syncTap()
        eventTap.start()
        refreshMenu()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if !isPaused { buildWorld() }
    }

    private func buildWorld() {
        guard let tracker else { return }
        restoreParkedWindows()
        let world = World(config: loader.current)
        world.setTiling(autoTiling)
        world.setMonitors(monitorInfos())
        world.remember(workspaceMemory.load())
        tracker.managedWindows.sorted { $0.id < $1.id }.forEach { world.addWindow($0.info) }
        if let id = tracker.focusedWindowID() { world.externalFocus(id) }
        self.world = world
        let applier = Applier(tracker: tracker)
        applier.onRefused = { [weak self] id, target, actual in self?.noteRefusal(id, target: target, actual: actual) }
        self.applier = applier
        applyLayout()
        animator.refreshContent()
    }

    private func applyLayout(animated: Bool = false) {
        guard let world, let applier else { return }
        let snapshot = world.snapshot()
        workspaceMemory.save(world.memory)
        let old = shown
        shown = snapshot
        if animated, let old {
            animator.transition(from: old, to: snapshot, kind: TransitionKind(from: old, to: snapshot)) {
                applier.apply(snapshot)
            }
        } else if snapshot.placements != old?.placements {
            animator.finish()
            applier.apply(snapshot)
        }
        let focusedApp = snapshot.focused.flatMap { tracker?.window($0)?.pid }
        for id in snapshot.pinned {
            if let w = tracker?.window(id), w.pid != focusedApp { w.raise() }
        }
        borders.update(snapshot, config: loader.current)
        let errors = configErrors
        bars.update(
            snapshot, monitors: monitorInfos(), config: loader.current,
            error: errors.isEmpty ? nil : errors.joined(separator: "\n"))
    }

    private func selectWorkspace(_ number: Int) {
        guard !isPaused, let world else { return }
        run(world.perform(.workspace(number)))
        applyLayout(animated: true)
    }

    private func run(_ list: [SideEffect]) {
        for effect in list {
            switch effect {
            case .focusWindow, .focusNothing: noteFocusDisturbance()
            case .toggleOverview: toggleOverview(workspaces: false)
            case .toggleWorkspaceOverview: toggleOverview(workspaces: true)
            case .toggleClipboard: clipboardPanel.isOpen ? clipboardPanel.close() : clipboardPanel.show()
            case .togglePalette: commandPalette.isOpen ? commandPalette.close() : commandPalette.show()
            default: break
            }
            effects?.run(effect)
        }
    }

    private func toggleOverview(workspaces: Bool) {
        guard let world, !(overview.isOpen && overview.showsWorkspaces == workspaces) else { return overview.close() }
        overview.show(monitorInfos().compactMap { m in
            appKitFrame(m.frame).map { OverviewScreen(monitor: m, frame: $0, items: world.overview(on: m.id)) }
        }, focused: world.snapshot().focused, workspaces: workspaces)
    }

    private func pickFromOverview(_ id: WindowID) {
        guard !isPaused, let world else { return }
        world.externalFocus(id)
        run([.focusWindow(id)])
        applyLayout(animated: true)
    }

    private func noteFocusDisturbance() {
        lastFocusDisturbance = .now
    }

    private func windowRemoved(_ id: WindowID, closedAt: Double? = nil) {
        noteFocusDisturbance()
        if grab?.id == id {
            grab = nil
            hideDropTarget()
        }
        guard let world else { return }
        let wasFocused = world.snapshot().focused == id
        world.removeWindow(id, closedAt: closedAt)
        applyLayout(animated: true)
        animator.refreshContent()
        guard wasFocused, !refocusScheduled else { return }
        refocusScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refocusScheduled = false
            self?.reassertFocus()
        }
    }

    private func reassertFocus() {
        guard let world else { return }
        run([world.snapshot().focused.map { .focusWindow($0) } ?? .focusNothing])
    }

    private func scheduleFrameCheck(_ id: WindowID, after milliseconds: Int = 150) {
        guard frameChecks.insert(id).inserted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { [weak self] in
            self?.frameChecks.remove(id)
            self?.checkFrame(id)
        }
    }

    private func noteGrab(_ id: WindowID, from old: Rect?, to new: Rect) {
        guard drag == nil, world != nil, NSEvent.pressedMouseButtons == 1, let old, applier?.wroteRecently(id) == false
        else { return }
        let p = cursor()
        if pressStart[id] == nil { pressStart[id] = old }
        if grab == nil, new.inset(by: -8).contains(p) { grab = Grab(id: id, start: pressStart[id] ?? old, last: new) }
        guard let grab, grab.id == id else { return }
        self.grab?.last = new
        borders.updateFrame(id, new)
        if new.hasSize(of: grab.start) {
            showDropTarget(for: id, at: p)
        } else {
            hideDropTarget()
        }
    }

    private func noteRefusal(_ id: WindowID, target: Rect, actual: Rect) {
        guard let world, NSEvent.pressedMouseButtons == 0, world.snapshot().placements[id] == .tiled(target),
              world.noteRefusal(id, target: target, actual: actual)
        else { return }
        applyLayout()
    }

    private func cursor() -> Point {
        let p = CGEvent(source: nil)?.location ?? .zero
        return Point(x: p.x, y: p.y)
    }

    private func showDropTarget(for id: WindowID, at p: Point) {
        bars.dropPoint = p
        if bars.workspace(at: p) == nil, let r = world?.dropPreview(id, at: p) {
            dropPreview.show(r, below: id, color: loader.current.activeBorder.colors.first)
        } else {
            dropPreview.hide()
        }
    }

    private func hideDropTarget() {
        bars.dropPoint = nil
        dropPreview.hide()
    }

    private func finishDrag(_ id: WindowID, from start: Rect, to frame: Rect, moved: Bool, at p: Point) {
        guard let world else { return }
        let focused = world.snapshot().focused
        if moved, let n = bars.workspace(at: p) {
            world.send(id, to: n)
        } else {
            world.finishDrag(id, from: start, to: frame, at: p)
        }
        hideDropTarget()
        applyLayout()
        if world.snapshot().focused != focused { reassertFocus() }
    }

    private func checkFrame(_ id: WindowID) {
        guard NSEvent.pressedMouseButtons == 0 else {
            scheduleFrameCheck(id, after: grab?.id == id ? 16 : 150)
            return
        }
        pressStart[id] = nil
        let released = grab?.id == id ? grab : nil
        if released != nil {
            grab = nil
            hideDropTarget()
        }
        guard let world, let applier, let w = tracker?.window(id) else { return }
        if let released {
            let moved = released.last.hasSize(of: released.start)
            var frame = w.frame
            if case .tiled = world.snapshot().placements[id], moved {
                frame.w = released.start.w
                frame.h = released.start.h
            }
            finishDrag(id, from: released.start, to: frame, moved: moved, at: cursor())
        }
        guard !applier.wroteRecently(id) else { return }
        let frame = w.frame
        let s = world.snapshot()
        switch s.placements[id] {
        case .floating(let r) where r != frame:
            if world.setFloatingFrame(id, frame) {
                applyLayout()
            } else {
                applier.place(id, r)
            }
        case .tiled(let r) where applier.needsRestore(id, frame: frame, target: r),
             .parked(let r) where applier.needsRestore(id, frame: frame, target: r):
            animator.finish()
            applier.restore(id, to: r, in: s)
        default:
            break
        }
    }

    private func windowFocused(_ id: WindowID) {
        guard let world else { return }
        if world.snapshot().pinned.contains(id),
           tracker?.window(id)?.pid != NSWorkspace.shared.frontmostApplication?.processIdentifier { return }
        if keepFocus(from: id, on: world.snapshot().focused) { return }
        pendingReveal = nil
        guard case .parked = world.snapshot().placements[id] else {
            let before = world.snapshot().focused
            world.externalFocus(id)
            guard before != id else { return }
            applyLayout()
            return
        }
        pendingReveal = id
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            self?.revealIfIntended(id)
        }
    }

    @discardableResult
    private func keepFocus(from id: WindowID, on current: WindowID?) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let world, let w = tracker?.window(id), current != id else { return false }
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid
        guard refusesFocus(w.info, pid: w.pid, frontmost: frontmost, focusedPid: current.flatMap { tracker?.window($0)?.pid },
                           rules: loader.current.noAutoFocusRules, lastInput: lastInput, now: now)
        else { return false }
        guard let current else { return true }
        world.externalFocus(current)
        if frontmost, now - lastBounce > 0.2 {
            lastBounce = now
            run([.focusWindow(current)])
        }
        return true
    }

    private func noteClick(at p: Point) {
        guard !loader.current.noAutoFocusRules.isEmpty, let tracker else { return }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let owner = list.lazy.compactMap { info -> Int32? in
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != getpid(),
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds), r.contains(CGPoint(x: p.x, y: p.y))
            else { return nil }
            return pid
        }.first
        let managed = owner.flatMap { pid in tracker.allWindows.contains { $0.pid == pid } ? pid : nil }
        lastInput = .click(app: managed, at: ProcessInfo.processInfo.systemUptime)
    }

    private func revealIfIntended(_ id: WindowID) {
        guard pendingReveal == id, let world else { return }
        pendingReveal = nil
        guard ContinuousClock.now - lastFocusDisturbance >= .milliseconds(400) else {
            reassertFocus()
            return
        }
        world.externalFocus(id)
        applyLayout()
    }

    private func syncTap() {
        eventTap?.configure(
            chords: Set(keyBinds.keys),
            mouseBinds: Set(loader.current.mouseBinds.map { MouseChord(mods: $0.mods, button: $0.button) }),
            followMouse: loader.current.followMouse,
            paused: isPaused || recordingShortcut)
    }

    private func handleTap(_ event: TapEvent) {
        switch event {
        case .key(let chord): handleKey(chord)
        case .mouse(let mouse): handleMouse(mouse)
        case .click(let p): noteClick(at: p)
        case .command: lastInput = .command(at: ProcessInfo.processInfo.systemUptime)
        case .permissions(let change): permissionsChanged(change)
        }
    }

    private func permissionsChanged(_ change: PermissionChange) {
        permissionsLost = change == .lost
        if permissionsLost {
            tearDownTiling()
        } else if !isPaused {
            buildWorld()
        }
        refreshMenu()
    }

    private func handleKey(_ chord: KeyChord) {
        guard !isPaused, let world, let action = keyBinds[chord] else { return }
        lastInput = .command(at: ProcessInfo.processInfo.systemUptime)
        run(world.perform(action))
        applyLayout(animated: true)
    }

    private func handleMouse(_ event: MouseEvent) {
        guard !isPaused, let world else {
            drag = nil
            return
        }
        switch event {
        case .down(let button, let mods, let p):
            drag = nil
            guard let bind = loader.current.mouseBinds.first(where: { $0.mods == mods && $0.button == button }),
                  let hit = managedWindow(at: p, in: world.snapshot())
            else { return }
            animator.finish()
            drag = Drag(id: hit.id, button: button, action: bind.action, isFloating: hit.isFloating, frame: hit.frame, last: p)
        case .dragged(let button, let p):
            guard var d = drag, d.button == button else { return }
            let dx = p.x - d.last.x
            let dy = p.y - d.last.y
            d.last = p
            switch (d.action, d.isFloating) {
            case (.move, true):
                d.frame.x += dx
                d.frame.y += dy
                world.setFloatingFrame(d.id, d.frame)
                applyLayout()
                showDropTarget(for: d.id, at: p)
            case (.move, false):
                d.frame.x += dx
                d.frame.y += dy
                applier?.place(d.id, d.frame)
                borders.updateFrame(d.id, d.frame)
                showDropTarget(for: d.id, at: p)
            case (.resize, true):
                d.frame.w += dx
                d.frame.h += dy
                world.setFloatingFrame(d.id, d.frame)
                applyLayout()
            case (.resize, false):
                world.resizeTiled(d.id, dx: dx, dy: dy)
                applyLayout()
            }
            drag = d
        case .up(let button, let p):
            guard let d = drag, d.button == button else { return }
            drag = nil
            guard d.action == .move else { return }
            finishDrag(d.id, from: d.frame, to: d.frame, moved: true, at: p)
            if !d.isFloating, case .tiled(let r) = world.snapshot().placements[d.id] { applier?.place(d.id, r) }
        case .moved(let p):
            guard loader.current.followMouse, settings?.isUnderMouse != true else { return }
            let snapshot = world.snapshot()
            guard let hit = managedWindow(at: p, in: snapshot), hit.id != snapshot.focused else { return }
            world.externalFocus(hit.id)
            run([.focusWindow(hit.id)])
            applyLayout()
        }
    }

    private func managedWindow(at p: Point, in s: LayoutSnapshot) -> (id: WindowID, frame: Rect, isFloating: Bool)? {
        windowHit(at: p, in: s) {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            return list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        }
    }

    private func restoreParkedWindows() {
        let monitors = monitorInfos()
        guard let tracker, let main = monitors.first else { return }
        for w in tracker.allWindows where isParked(w.frame, monitors: monitors) {
            w.frame = recoveryFrame(for: w.frame, on: main)
        }
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.restoreParkedWindows()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    @objc private func screensChanged() {
        let focusedBefore = world?.snapshot().focused
        world?.setMonitors(monitorInfos())
        applyLayout()
        if world?.snapshot().focused != focusedBefore { reassertFocus() }
    }

    private func writeDefaultConfigIfMissing() {
        guard !FileManager.default.fileExists(atPath: configURL.path) else { return }
        do {
            try FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try defaultConfigText.write(to: configURL, atomically: true, encoding: .utf8)
        } catch {
            ioErrorMessage = "cannot write default config: \(error.localizedDescription)"
        }
    }

    private func reloadFromDisk() {
        do {
            let text = try String(contentsOf: configURL, encoding: .utf8)
            ioErrorMessage = nil
            loader.reload(text: text)
        } catch {
            ioErrorMessage = "cannot read config: \(error.localizedDescription)"
        }
        (keyBinds, unknownKeys) = keyTable(for: loader.current.keyBinds)
        animator.config = loader.current
        clipboard.setLimit(loader.current.clipboardHistorySize)
    }

    private func refreshMenu() {
        let menu = NSMenu()
        menu.addItem(item("Settings…", #selector(openSettings), key: ",", symbol: "gearshape"))
        for error in configErrors {
            menu.addItem(disabledItem("Config Error: \(error)", symbol: "exclamationmark.triangle"))
        }
        if permissionsLost {
            menu.addItem(disabledItem("Permissions lost — hotkeys and tiling stopped", symbol: "lock"))
        }
        if accessibilityTimer != nil {
            menu.addItem(item("Accessibility needed — tiling and shortcuts off", #selector(openPermissions), symbol: "lock"))
        }
        if eventTap?.isRunning == false {
            menu.addItem(disabledItem("Hotkeys unavailable — check Accessibility permission", symbol: "keyboard"))
        }
        screenRecordingItem = disabledItem("Animations off (no Screen Recording)", symbol: "video.slash")
        screenRecordingItem?.isHidden = CGPreflightScreenCaptureAccess()
        menu.addItem(screenRecordingItem!)
        menu.addItem(.separator())
        let tiling = item("Auto-Tiling", #selector(toggleAutoTiling), symbol: "rectangle.split.2x2")
        tiling.state = autoTiling ? .on : .off
        menu.addItem(tiling)
        menu.addItem(item(isPaused ? "Resume Bento" : "Pause Bento", #selector(togglePause),
                            symbol: isPaused ? "play.circle" : "pause.circle"))
        let awake = item("Keep Awake", #selector(toggleKeepAwake), symbol: "cup.and.saucer")
        awake.state = keepAwake.isOn ? .on : .off
        menu.addItem(awake)
        menu.addItem(item("Clipboard History…", #selector(showClipboardHistory), symbol: "list.clipboard"))
        menu.addItem(item("Clear Clipboard History", #selector(clearClipboard), symbol: "clipboard"))
        menu.addItem(.separator())
        menu.addItem(item("Quit Bento", #selector(quit), key: "q", symbol: "xmark.circle"))
        menu.delegate = self
        statusItem?.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        screenRecordingItem?.isHidden = CGPreflightScreenCaptureAccess()
    }

    private var configErrors: [String] {
        var errors: [String] = []
        if let ioErrorMessage {
            errors.append(ioErrorMessage)
        } else if let error = loader.lastError {
            errors.append("line \(error.line) — \(error.message)")
        }
        return errors + unknownKeys.map { "unknown key '\($0)'" }
    }

    private func item(_ title: String, _ action: Selector, key: String = "", symbol: String) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.target = self
        menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return menuItem
    }

    private func disabledItem(_ title: String, symbol: String) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menuItem.isEnabled = false
        menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return menuItem
    }

    @objc private func toggleAutoTiling() {
        state.autoTiling.toggle()
        state.save(path: statePath)
        world?.setTiling(autoTiling)
        applyLayout(animated: true)
        refreshMenu()
    }

    @objc private func togglePause() {
        isPaused.toggle()
        syncTap()
        if isPaused {
            tearDownTiling()
        } else if !permissionsLost {
            buildWorld()
        }
        refreshMenu()
    }

    private func tearDownTiling() {
        animator.finish()
        shown = nil
        borders.removeAll()
        bars.removeAll()
        restoreParkedWindows()
        world = nil
        applier = nil
    }

    @objc private func openSettings() {
        showSettings(tab: nil)
    }

    @objc private func openPermissions() {
        showSettings(tab: .permissions)
    }

    @objc private func showClipboardHistory() {
        clipboardPanel.show()
    }

    private func showSettings(tab: SettingsTab?) {
        if settings == nil {
            let model = SettingsModel(url: configURL)
            model.launchAtLogin = { SMAppService.mainApp.status == .enabled }
            model.setLaunchAtLogin = { [weak self] on in self?.setLaunchAtLogin(on) }
            model.permissionGranted = { permission in
                switch permission {
                case .accessibility: AXIsProcessTrusted()
                case .screenRecording: CGPreflightScreenCaptureAccess()
                }
            }
            model.onRecording = { [weak self] on in
                self?.recordingShortcut = on
                self?.syncTap()
            }
            settings = SettingsWindow(model: model)
        }
        settings?.model.configError = configErrors.first
        if let tab { settings?.model.tab = tab }
        settings?.show()
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLogin(SMAppService.mainApp.status != .enabled)
    }

    private func setLaunchAtLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        do {
            if on {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        refreshMenu()
    }

    @objc private func clearClipboard() {
        clipboard.clear()
    }

    @objc private func toggleKeepAwake() {
        keepAwake.toggle()
        state.keepAwake = keepAwake.isOn
        state.save(path: statePath)
        statusItem?.button?.image = keepAwake.isOn ? Self.awakeBarIcon : Self.barIcon
        refreshMenu()
    }

    private static let barIcon = makeBarIcon(awake: false)
    private static let awakeBarIcon = makeBarIcon(awake: true)

    /// The bento logo as a menu bar template; with Keep Awake on, a coffee cup takes the top-right compartment.
    private static func makeBarIcon(awake: Bool) -> NSImage {
        let cup = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .bold))
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let area = NSRect(x: 1.5, y: 2, width: 15, height: 14), gap = 1.5
            let half = (area.width - gap) / 2, upper = (area.height - gap) / 2, quarter = (half - gap) / 2
            let right = area.minX + half + gap
            let cells = [NSRect(x: area.minX, y: area.minY, width: half, height: area.height),
                         NSRect(x: right, y: area.maxY - upper, width: half, height: upper),
                         NSRect(x: right, y: area.minY, width: quarter, height: upper),
                         NSRect(x: right + quarter + gap, y: area.minY, width: quarter, height: upper)]
            for (i, (cell, alpha)) in zip(cells, [1.0, 0.75, 0.55, 0.4]).enumerated() where !(awake && i == 1) {
                NSColor.black.withAlphaComponent(alpha).setFill()
                NSBezierPath(roundedRect: cell, xRadius: 1.5, yRadius: 1.5).fill()
            }
            if awake, let cup {
                let box = NSRect(x: 7.5, y: 7, width: 10.5, height: 11)
                let k = min(box.width / cup.size.width, box.height / cup.size.height)
                let size = NSSize(width: cup.size.width * k, height: cup.size.height * k)
                let frame = NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height)
                for dx in [-1.2, 0, 1.2] {
                    for dy in [-1.2, 0, 1.2] {
                        cup.draw(in: frame.offsetBy(dx: dx, dy: dy), from: .zero, operation: .destinationOut, fraction: 1)
                    }
                }
                cup.draw(in: frame)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = awake ? "Bento, Keep Awake on" : "Bento"
        return image
    }

    private func paste(_ entry: ClipEntry, plain: Bool) {
        clipboard.put(entry, plain: plain)
        guard pasteMode(postEventAllowed: CGPreflightPostEventAccess()) == .paste, let v = keyCode(for: "v") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let source = CGEventSource(stateID: .combinedSessionState)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: down)
                event?.flags = .maskCommand
                event?.post(tap: .cgSessionEventTap)
            }
        }
    }

    private func runPaletteCommand(_ command: PaletteCommand) {
        switch command.target {
        case .action(let action):
            guard !isPaused, let world else { return }
            run(world.perform(action))
            applyLayout(animated: true)
        case .app(.settings): openSettings()
        case .app(.toggleTiling): toggleAutoTiling()
        case .app(.pauseBento): togglePause()
        case .app(.keepAwake): toggleKeepAwake()
        case .app(.launchAtLogin): toggleLaunchAtLogin()
        case .app(.clearClipboard): clearClipboard()
        case .app(.quit): quit()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func warnAboutConflictingManagers() {
        let conflicts = NSWorkspace.shared.runningApplications.compactMap { app -> String? in
            if app.localizedName == "OmniWM" || app.localizedName == "Rectangle" { return app.localizedName }
            if app.bundleIdentifier == "com.knollsoft.Rectangle" { return "Rectangle" }
            return nil
        }
        guard !conflicts.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Another window manager is running"
        alert.informativeText = "\(Set(conflicts).sorted().joined(separator: ", ")) will fight with Bento over window positions. Quit it and relaunch Bento."
        alert.runModal()
    }

    private func waitForAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            startTiling()
            return
        }
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollAccessibility() }
        }
        refreshMenu()
        openPermissions()
    }

    private func pollAccessibility() {
        guard AXIsProcessTrusted() else { return }
        accessibilityTimer?.invalidate()
        accessibilityTimer = nil
        startTiling()
    }
}

@MainActor
func monitorInfos() -> [MonitorInfo] {
    guard let primaryHeight = NSScreen.screens.first?.frame.height else { return [] }
    func flip(_ r: NSRect) -> Rect {
        Rect(x: r.minX, y: primaryHeight - r.maxY, w: r.width, h: r.height)
    }
    return NSScreen.screens.compactMap { screen in
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let id = CGDirectDisplayID(number.uint32Value)
        return MonitorInfo(id: id, frame: flip(screen.frame), usable: flip(screen.visibleFrame), isBuiltin: CGDisplayIsBuiltin(id) != 0)
    }
}

@MainActor
func appKitFrame(_ r: Rect) -> NSRect? {
    guard let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
    return NSRect(x: r.x, y: primaryHeight - (r.y + r.h), width: r.w, height: r.h)
}
