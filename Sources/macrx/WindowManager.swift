import AppKit
import MacrxCore

/// Owns the workspace model and applies it to real windows. All state changes go through here.
@MainActor
final class WindowManager {
    private(set) var config: Config
    private var model: WorkspaceModel

    private let displays: DisplayManager
    private let watcher: WindowWatcher
    private let mouse: MouseController
    private let tabBars: TabBarController
    private let statusBar = StatusBar()
    private let sizeBadges = SizeBadgeController()
    private let scrims = ScrimController()
    private let floatingIndicators = FloatingIndicatorController()

    private var axWindows: [WindowID: AXWindow] = [:]
    private var titles: [WindowID: String] = [:]
    private var ignored: Set<WindowID> = []
    /// Last frame we applied to each window.
    private var lastApplied: [WindowID: CGRect] = [:]
    /// Workspaces that were visible on the previous layout pass, so newly shown workspaces
    /// verify their windows' actual frames.
    private var lastVisibleWorkspaces: Set<Int> = []
    /// Currently visible tiles, with the display each belongs to.
    private var tiles: [(tile: Tile, display: DisplayID)] = []
    private var desiredFrames: [WindowID: CGRect] = [:]
    /// Frames actually achieved for windows that refused their tile size (centered in the tile).
    private var effectiveFrames: [WindowID: CGRect] = [:]
    /// Largest size each window has accepted along an axis it clamps (`.infinity` on a free axis).
    /// Fed to the layout engine so a tile of only size-capped windows shrinks to fit them.
    private var observedMax: [WindowID: CGSize] = [:]
    private var relayoutPending = false
    /// The tab rect of each window in a tab bar; size-constrained windows are anchored under it.
    private var tabAnchors: [WindowID: CGRect] = [:]
    private var verifyScheduled = false
    private var lastCorrection: [WindowID: Date] = [:]
    /// Windows for which `scheduleVerify` has already re-applied `desired` once, so an app that
    /// accepts `setFrame` synchronously and asynchronously snaps back to a constrained size
    /// (e.g. Qt's ~500ms aspect-ratio timer on Android Emulator) gets its settled size recorded.
    private var verifyRetried: [WindowID: (rect: CGRect, at: Date)] = [:]
    private var lastFocusAt = Date.distantPast
    /// Timestamp when an unfocused foreground window was raised above a background window, so
    /// the resulting focus-echo notification is not mistaken for a user focus change.
    private var restackedAt: [WindowID: Date] = [:]
    /// For `workspace back-and-forth`.
    private var currentWorkspaceID: Int?
    private var previousWorkspaceID: Int?
    /// Tiled windows the user is currently drag-resizing (applied on mouse-up).
    private var userResizing: Set<WindowID> = []
    /// Tiled windows the user is currently dragging by the title bar (dropped on mouse-up).
    private var userMoving: Set<WindowID> = []
    /// `true` while the user is dragging a tab in a tab bar.
    private var isDraggingTab = false
    /// Where a window lived when it was removed, so a window that is "destroyed" and "created"
    /// again with the same ID (AX hiccup, sleep/wake) returns to its place silently. CG window
    /// numbers are unique for the login session, so entries never expire by time; they go when
    /// used, when the owning app quits, or (safety valve) when the table gets large.
    private struct Departed { let workspace: Int; let neighbour: WindowID?; let floating: Bool; let at: Date }
    private var departed: [WindowID: Departed] = [:]
    private let departedLimit = 1000
    /// Layout persistence across restarts.
    private let store = LayoutStore()
    /// Windows placed by the restored snapshot that have not shown up yet.
    private var restoring: Set<WindowID> = []
    private var restoredFocus: WindowID?

    var onQuit: (() -> Void)?
    var onReload: (() -> Void)?
    /// Rewrite the config file with `transform` and reload it (set by the app delegate).
    var onEditConfig: ((_ transform: (String) -> String) -> Void)?

    init(config: Config, displays: DisplayManager, watcher: WindowWatcher, mouse: MouseController, tabBars: TabBarController) {
        self.config = config
        self.displays = displays
        self.watcher = watcher
        self.mouse = mouse
        self.tabBars = tabBars
        if let saved = store.load() {
            self.model = WorkspaceModel(restoring: saved, displays: displays.displays, firstWorkspaceID: config.firstWorkspace)
            self.restoring = model.allWindows
            self.restoredFocus = model.focused
        } else {
            self.model = WorkspaceModel(displays: displays.displays, firstWorkspaceID: config.firstWorkspace)
        }

        displays.onChange = { [weak self] d in self?.displaysChanged(d) }
        watcher.onEvent = { [weak self] e in self?.handle(e) }
        mouse.onPointerMoved = { [weak self] p in self?.pointerMoved(to: p) }
        mouse.onMouseUp = { [weak self] in self?.finishUserDrag() }
        mouse.onMouseDragged = { [weak self] in
            guard let self, self.hasVisibleFloatingWindows else { return }
            self.syncFloatingIndicators()
        }
        mouse.startDragTracking()
        tabBars.onTabClicked = { [weak self] w in self?.focus(w, warp: false) }
        tabBars.onTabClosed = { [weak self] w in self?.closeWindow(w) }
        tabBars.menuForTab = { [weak self] w in self?.buildTabMenu(for: w) }
        tabBars.onDragUpdated = { [weak self] w, p in self?.tabDragUpdated(w, at: p) }
        tabBars.onDragEnded = { [weak self] w, p in self?.tabDragEnded(w, at: p) }
        tabBars.onResetSize = { [weak self] id in self?.resetSize(nodeID: id) }
        sizeBadges.onResetSize = { [weak self] id in self?.resetSize(nodeID: id) }
        floatingIndicators.onUnfloat = { [weak self] w in
            guard let self, self.model.workspace(containing: w)?.floating.contains(w) == true else { return }
            self.model.toggleFloating(w)
            self.lastApplied[w] = nil
            self.applyLayout()
            self.focus(w, warp: false)
        }
        statusBar.onSelectWorkspace = { [weak self] n in self?.perform(.workspace(n)) }
        statusBar.onReload = { [weak self] in self?.onReload?() }
        statusBar.onQuit = { [weak self] in self?.onQuit?() }
        applyConfig(config)
    }

    func start() {
        if !restoring.isEmpty {
            log("restoring layout: \(restoring.count) windows in \(model.workspaces.count) workspaces")
        }
        watcher.start()
        if restoring.isEmpty, restoredFocus == nil {
            if let p = displays.display(containing: mouse.location) { model.setFocusedDisplay(p.id) }
        } else {
            // Give slow apps a moment to answer AX, then drop whatever never came back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.finishRestore() }
        }
    }

    /// Ends the restore window: snapshot windows that never appeared are removed from the model
    /// (but remembered in `departed`, so a straggler still lands back in its tile), then focus
    /// returns to the window that had it.
    private func finishRestore() {
        let missing = restoring
        restoring.removeAll()
        for id in missing {
            guard let ws = model.workspace(containing: id) else { continue }
            let neighbour = ws.tree.stack(containing: id)?.windows.first { $0 != id }
            remember(id, Departed(workspace: ws.id, neighbour: neighbour, floating: ws.floating.contains(id), at: Date()))
            model.remove(id)
        }
        let adopted = axWindows.count
        log("restored layout: \(adopted) adopted, \(missing.count) dropped")
        applyLayout()
        if let f = restoredFocus, axWindows[f] != nil {
            focus(f, warp: false)
        } else if let w = model.focusedWorkspace?.focused, axWindows[w] != nil {
            focus(w, warp: false)
        }
        restoredFocus = nil
    }

    func applyConfig(_ cfg: Config) {
        config = cfg
        model.firstWorkspaceID = cfg.firstWorkspace
        tabBars.fontSize = CGFloat(cfg.tabBar.fontSize)
        tabBars.position = cfg.tabBar.position
        if cfg.focusFollowsMouse { mouse.startFollowing() } else { mouse.stopFollowing() }
        statusBar.isShown = cfg.menuBar
        applyLayout()
    }

    private var rules: WindowRules { WindowRules(rules: config.rules) }

    // MARK: - Events

    private func handle(_ event: WindowEvent) {
        switch event {
        case .created(let w, let app):
            windowCreated(w, app: app)
        case .destroyed(let id):
            windowDestroyed(id)
        case .focused(let id):
            externalFocus(id)
        case .titleChanged(let id):
            guard let w = axWindows[id] else { return }
            titles[id] = w.title
            syncTabBars()
        case .elementChanged(let w):
            // Same window, fresh AX handle: keep every bit of state, just talk to the new element.
            if axWindows[w.id] != nil { axWindows[w.id] = w }
        case .appTerminated(let pid):
            appTerminated(pid)
        case .systemWoke:
            systemWoke()
        case .frameChanged(let id):
            guard let ax = axWindows[id] else { return }
            if let ws = model.workspace(containing: id), ws.floating.contains(id) {
                if model.isVisible(ws.id) { syncFloatingIndicators() }
                return
            }
            guard let want = desiredFrames[id] else { return }
            // A change while the button is held is the user dragging: an edge (resize) or the
            // title bar (move). Let it happen and fold it into the layout on mouse-up. Anything
            // else gets snapped back.
            if mouse.isPrimaryButtonDown, let have = ax.frame, model.isVisibleForeground(id) {
                let ref = effectiveFrames[id] ?? want
                let sizeChanged = abs(have.width - ref.width) > 2 || abs(have.height - ref.height) > 2
                let moved = abs(have.minX - ref.minX) > 2 || abs(have.minY - ref.minY) > 2
                if sizeChanged {
                    if effectiveFrames[id] == nil { userResizing.insert(id) }
                } else if moved {
                    userMoving.insert(id)
                    tabBars.showDropPreview(dropPreview(for: id, at: mouse.location))
                }
            } else if userResizing.isEmpty, userMoving.isEmpty {
                scheduleVerify()
            }
        }
    }

    /// Preview rect for dropping `w` at `p`, or nil when it would simply snap back.
    private func dropPreview(for w: WindowID, at p: CGPoint) -> CGRect? {
        switch dropTarget(for: w, at: p) {
        case .joinStack(_, _, let preview), .splitTile(_, _, let preview): return preview
        case .reorder, nil:
            if let d = displays.display(containing: p), tiles.allSatisfy({ $0.display != d.id }) { return d.frame }
            return nil
        }
    }

    private func windowCreated(_ w: AXWindow, app: AXApp) {
        guard axWindows[w.id] == nil, !ignored.contains(w.id) else { return }
        if restoring.remove(w.id) != nil {
            // Already placed by the restored layout: just attach, no focus change.
            axWindows[w.id] = w
            titles[w.id] = w.title
            applyLayout()
            log("↩ \(app.name) '\(w.title)' \(w.id) restored")
            return
        }
        if let d = departed.removeValue(forKey: w.id) {
            // Returning window: back to its old workspace/stack, no focus change, no pointer warp.
            axWindows[w.id] = w
            titles[w.id] = w.title
            model.add(w.id, toWorkspace: d.workspace, near: d.neighbour, floating: d.floating)
            applyLayout()
            log("↩ \(app.name) '\(w.title)' \(w.id) back to workspace \(d.workspace)")
            return
        }
        let disposition = rules.disposition(for: w, bundleID: app.bundleID)
        if disposition == .ignore {
            ignored.insert(w.id)
            return
        }
        axWindows[w.id] = w
        titles[w.id] = w.title
        let floating = disposition == .float
        // A `workspace = N` rule sends the window to that workspace. Like i3's `assign`, this
        // doesn't switch to it: if the workspace is hidden the window simply waits there.
        if let target = rules.assignedWorkspace(for: w, bundleID: app.bundleID),
           target != (display(of: w) ?? model.focusedDisplay).flatMap({ model.visibleWorkspace(on: $0)?.id }) {
            model.add(w.id, toWorkspace: target, floating: floating)
            applyLayout()
            if !floating, model.isVisible(target) { focus(w.id) }
            log("+ \(app.name) '\(w.title)' \(w.id) → workspace \(target) (rule)")
            return
        }
        if floating {
            model.add(w.id, floating: true, on: display(of: w))
            applyLayout()
        } else {
            model.add(w.id, on: display(of: w))
            applyLayout()
            focus(w.id)
        }
        log("+ \(app.name) '\(w.title)' \(w.id)")
    }

    private func windowDestroyed(_ id: WindowID) {
        ignored.remove(id)
        guard axWindows[id] != nil else { return }
        if let ws = model.workspace(containing: id) {
            let neighbour = ws.tree.stack(containing: id)?.windows.first { $0 != id }
            remember(id, Departed(workspace: ws.id, neighbour: neighbour, floating: ws.floating.contains(id), at: Date()))
        }
        let wasFocused = model.focused == id
        let replacement = model.remove(id)
        axWindows[id] = nil
        titles[id] = nil
        lastApplied[id] = nil
        effectiveFrames[id] = nil
        tabAnchors[id] = nil
        restackedAt[id] = nil
        verifyRetried[id] = nil
        // Keep `observedMax`: if the window comes back it is the same window with the same limits.
        applyLayout()
        if wasFocused, let r = replacement { focus(r, warp: false) }
        log("- \(id)")
    }

    private func remember(_ id: WindowID, _ d: Departed) {
        departed[id] = d
        if departed.count > departedLimit {
            for (k, _) in departed.sorted(by: { $0.value.at < $1.value.at }).prefix(departed.count - departedLimit) { departed[k] = nil }
        }
    }

    /// An app quit: nothing of its windows can ever come back under the same pid.
    private func appTerminated(_ pid: pid_t) {
        departed = departed.filter { $0.key.pid != pid }
        observedMax = observedMax.filter { $0.key.pid != pid }
    }

    /// The system says `id` is focused (click, ⌘-Tab, app activation…). Fold it into the model.
    private func externalFocus(_ id: WindowID, verified: Bool = false) {
        guard axWindows[id] != nil, model.focused != id, let ws = model.workspace(containing: id) else { return }
        // AX focus notifications echo our own raise/activate calls, sometimes late. Only trust
        // a report that matches reality: the app is frontmost and this is its focused window.
        // NSWorkspace's notion of "frontmost" lags the notification, so check on the next tick.
        guard verified else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.externalFocus(id, verified: true) }
            return
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == id.pid,
              let fw = watcher.app(for: id.pid)?.focusedWindow,
              watcher.managedWindow(for: fw.id) == id else {
            log("ignored stale focus report \(id)")
            return
        }
        // Right after we focused a different window of the same app (or raised an unfocused
        // foreground window during restacking), a report for that window is an echo, not the user.
        if let f = model.focused, f.pid == id.pid, Date().timeIntervalSince(lastFocusAt) < 1.0 {
            log("ignored same-app focus report \(id) shortly after focusing \(f)")
            return
        }
        if let t = restackedAt[id], Date().timeIntervalSince(t) < 0.5 {
            log("ignored restack focus report \(id)")
            return
        }
        log("external focus \(id)")
        if !model.isVisible(ws.id) { model.focusWorkspace(ws.id) }
        model.setFocused(id)
        model.update(ws.id) { $0.tree.makeTop(id) }
        applyLayout()
        mouse.suppress()
    }

    private func displaysChanged(_ d: [Display]) {
        log("displays changed: \(d.map { "\($0.id)[\($0.uuid.map { String($0.prefix(8)) } ?? "-")]=\($0.frame)" }.joined(separator: ", "))")
        model.setDisplays(d)
        observedMax.removeAll()
        let summary = model.workspaces.values
            .sorted { $0.id < $1.id }
            .map { "ws\($0.id)→\($0.displayID)\(model.isVisible($0.id) ? "*" : "")" }
            .joined(separator: ", ")
        log("workspaces after display change: \(summary)")
        invalidateAllFrames()
    }

    private func systemWoke() {
        displays.refresh()
        if model.displays != displays.displays {
            displaysChanged(displays.displays)
        } else {
            observedMax.removeAll()
            invalidateAllFrames()
        }
        for delay in [1.0, 3.0, 5.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.displays.refresh()
                if self.model.displays != self.displays.displays {
                    self.displaysChanged(self.displays.displays)
                } else {
                    self.invalidateAllFrames()
                }
            }
        }
    }

    /// Forces all managed windows to be re-placed and verified (after display changes or wake,
    /// when macOS WindowServer asynchronously relocates windows onto remaining screens).
    private func invalidateAllFrames() {
        lastApplied.removeAll()
        effectiveFrames.removeAll()
        lastCorrection.removeAll()
        verifyRetried.removeAll()
        applyLayout()
        scheduleVerify()
        for delay in [0.5, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.lastApplied.removeAll()
                self.applyLayout()
                self.scheduleVerify()
            }
        }
    }

    /// Display under the window's current center, falling back to the focused display.
    private func display(of w: AXWindow) -> DisplayID? {
        guard let f = w.frame, f.width > 0 else { return nil }
        return displays.display(containing: f.center)?.id
    }

    // MARK: - Focus

    /// Tracks the previously focused workspace for `workspace back-and-forth`.
    private func noteWorkspaceChange() {
        let now = model.focusedWorkspace?.id
        if now != currentWorkspaceID {
            previousWorkspaceID = currentWorkspaceID
            currentWorkspaceID = now
        }
    }

    func focus(_ id: WindowID, warp: Bool = true) {
        defer { noteWorkspaceChange() }
        guard let ax = axWindows[id], let ws = model.workspace(containing: id) else { return }
        log("focus \(id) '\(titles[id] ?? "")' warp=\(warp)")
        lastFocusAt = Date()
        if !model.isVisible(ws.id) { model.focusWorkspace(ws.id) }
        model.setFocused(id)
        model.update(ws.id) { $0.tree.makeTop(id) }

        // If `id` is a tiled window on a workspace that also has visible floating windows,
        // avoid calling `kAXRaiseAction` unless `id` is behind a background window — otherwise
        // raising `id` stomps over the floating window(s) and triggers a restack flicker.
        let hasFloatingAbove = !ws.floating.contains(id) && ws.floating.contains { axWindows[$0] != nil }
        let needsRaise: Bool
        if !hasFloatingAbove {
            needsRaise = true
        } else {
            let order = Self.normalLayerWindowOrder()
            let fg = foregroundWindows(on: ws.displayID)
            let bgSet = backgroundWindows(on: ws.displayID, foreground: Set(fg))
            if let topBgIndex = order.firstIndex(where: { bgSet.contains($0.root) }) {
                needsRaise = order.firstIndex(where: { $0.id == id }).map { $0 > topBgIndex } ?? true
            } else {
                needsRaise = false
            }
        }

        // Window-server level focus (`kCPSUserGenerated` focuses only `id`, without raising the
        // app's other windows that may live on other workspaces or behind in a stack). Fall back
        // to full app activation only when SkyLight isn't available.
        let sl = SkyLight.focus(pid: id.pid, windowID: id.cgID)
        if !sl {
            log("skylight focus unavailable/failed for \(id)")
            watcher.app(for: id.pid)?.activate()
        }
        if needsRaise {
            ax.raise()
        } else if !sl {
            ax.makeKey()
        }
        applyLayout()

        // Re-assert z-order and scrim placement shortly after activation settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.model.focused == id else { return }
            if !hasFloatingAbove {
                ax.raise()
            }
            self.restackWindows()
            self.tabBars.bringToFront()
            self.sizeBadges.bringToFront()
            self.floatingIndicators.bringToFront()
        }
        // Some apps (GLFW-based like kitty) ignore every programmatic key-window switch within
        // the app. For apps opted in via a `click-to-focus` rule, click the title bar if needed.
        if let app = watcher.app(for: id.pid), rules.clickToFocus(bundleID: app.bundleID, title: titles[id] ?? "") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.model.focused == id else { return }
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let key = app.focusedWindow.map { self.watcher.managedWindow(for: $0.id) ?? $0.id }
                guard front == id.pid, let key, key != id, let f = ax.frame else { return }
                log("app kept \(key) as key window; clicking title bar of \(id)")
                self.mouse.clickAndRestore(at: CGPoint(x: f.midX, y: f.minY + 8))
            }
        }

        if effectiveFrames[id] != nil {
            bringConstrainedWindowToPointer(id, mayWarp: warp && config.mouseFollowsFocus)
        } else if warp && config.mouseFollowsFocus, let f = currentFrame(of: id) {
            mouse.warp(to: f.center)
        } else {
            mouse.suppress()
        }
    }

    /// A size-constrained window can't fill its tile, so focusing it would otherwise leave the
    /// pointer over whatever is behind it. Bring the window to the pointer instead: centred on it,
    /// clamped to the tile (so from the tab bar it hugs the top edge). For keyboard focus
    /// (`mayWarp`), a pointer outside the tile is first warped to the tile's centre.
    private func bringConstrainedWindowToPointer(_ id: WindowID, mayWarp: Bool) {
        guard let eff = effectiveFrames[id], let content = desiredFrames[id], let ax = axWindows[id] else { return }
        var p = mouse.location
        if !content.contains(p) {
            if mayWarp {
                p = content.center
                mouse.warp(to: p)
            } else {
                // e.g. hovering the tab bar: aim at the nearest point inside the tile.
                mouse.suppress()
                p = CGPoint(x: min(max(p.x, content.minX), content.maxX), y: min(max(p.y, content.minY), content.maxY))
            }
        } else {
            mouse.suppress()
        }
        guard !eff.contains(p) else { return }
        var moved = Self.centered(size: eff.size, on: p, within: content)
        // Oversized axes stay where `place` anchored them (tile edge, on screen).
        if eff.width > content.width + 2 { moved.origin.x = eff.origin.x }
        if eff.height > content.height + 2 { moved.origin.y = eff.origin.y }
        guard moved.origin != eff.origin else { return }
        ax.setPosition(moved.origin)
        effectiveFrames[id] = moved
    }

    /// A rect of `size` centred on `p`, clamped to stay inside `bounds`.
    private static func centered(size: CGSize, on p: CGPoint, within bounds: CGRect) -> CGRect {
        let x = min(max(p.x - size.width / 2, bounds.minX), max(bounds.minX, bounds.maxX - size.width))
        let y = min(max(p.y - size.height / 2, bounds.minY), max(bounds.minY, bounds.maxY - size.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private func focusDisplay(_ d: Display) {
        model.setFocusedDisplay(d.id)
        if let w = model.focusedWorkspace?.focused, axWindows[w] != nil {
            focus(w)
        } else if config.mouseFollowsFocus {
            mouse.warp(to: d.frame.center)
        }
    }

    private func currentFrame(of id: WindowID) -> CGRect? {
        if let t = tiles.first(where: { $0.tile.top == id }) { return t.tile.content }
        return desiredFrames[id] ?? axWindows[id]?.frame
    }

    private func pointerMoved(to p: CGPoint) {
        guard !isDraggingTab, userMoving.isEmpty, config.focusFollowsMouse else { return }
        guard !MouseController.isMenuOpen() else {
            tabBars.setHovered(nil)
            tabBars.setBadgeHover(at: nil)
            return
        }
        // Tab bars: hovering a tab switches to it (unless hovering its × close button).
        // Never look through the bar at windows beneath — or through a window/menu above the bar.
        if tabBars.frames.values.contains(where: { $0.contains(p) }) {
            guard MouseController.isOwnPanelTopmost(at: p) else {
                tabBars.setHovered(nil)
                tabBars.setBadgeHover(at: nil)
                return
            }
            let hit = tabBars.tab(at: p)
            tabBars.setHovered(hit?.window, closeHovered: hit?.onClose ?? false)
            tabBars.setBadgeHover(at: p)
            if config.tabBar.switchOn == .hover, let hit, !hit.onClose,
               let tile = tiles.first(where: { $0.tile.stackID == hit.stack })?.tile,
               hit.window != tile.top {
                focus(hit.window, warp: false)
            }
            return
        }
        tabBars.setHovered(nil)
        tabBars.setBadgeHover(at: nil)
        // Respect the real z-order: a floating / dialog / unmanaged window over a tile wins.
        // Only actual window content counts — the desktop does nothing. Attached child windows
        // (e.g. a floating tool strip glued to a managed window) map to their parent window.
        guard let hit = Self.topmostWindow(at: p),
              let topmost = watcher.managedWindow(for: hit),
              axWindows[topmost] != nil else { return }
        // Never hover-focus windows in another workspace or behind the top of a stack.
        guard model.isVisibleForeground(topmost) else { return }
        if topmost != model.focused {
            log("hover \(p) → \(topmost)")
            focus(topmost, warp: false)
        }
    }

    /// The frontmost normal-layer on-screen window containing `p` (CG/AX coordinates),
    /// excluding `macrx`'s own overlay/scrim panels.
    private static func topmostWindow(at p: CGPoint) -> WindowID? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  pid != ownPID,
                  let num = info[kCGWindowNumber as String] as? UInt32,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"]
            else { continue }
            if CGRect(x: x, y: y, width: w, height: h).contains(p) {
                return WindowID(pid: pid, cgID: num)
            }
        }
        return nil
    }

    // MARK: - Commands

    func perform(_ cmd: Command) {
        log("cmd \(cmd) focused=\(model.focused.map(String.init(describing:)) ?? "nil")")
        defer { noteWorkspaceChange() }
        switch cmd {
        case .workspaceBack:
            if let prev = previousWorkspaceID, prev != model.focusedWorkspace?.id { perform(.workspace(prev)) }
        case .focus(let dir): focusNeighbor(dir)
        case .move(let dir): moveFocused(dir)
        case .resize(let dir):
            guard let w = model.focused, let ws = model.workspace(containing: w), let d = model.display(ws.displayID) else { return }
            let caps = observedMax
            model.update(ws.id) { $0.tree.resize(w, dir, step: CGFloat(config.resizeStep), in: d.frame, maxSize: { caps[$0] }) }
            applyLayout()
        case .resizeReset:
            guard let w = model.focused, let ws = model.workspace(containing: w) else { return }
            model.update(ws.id) { $0.tree.resetSize(w) }
            applyLayout()
        case .stack(let delta):
            // All visible tabs, across tiles and displays, behave as one long tab strip:
            // stepping past the end of a stack continues into the neighbouring tile.
            guard let w = model.focused else { return }
            let strip = tiles.flatMap { $0.tile.windows }
            guard let i = strip.firstIndex(of: w), strip.count > 1 else { return }
            let next = strip[((i + delta) % strip.count + strip.count) % strip.count]
            let sameTile = tiles.contains { $0.tile.windows.contains(w) && $0.tile.windows.contains(next) }
            // Within a tile the pointer is already over the window; across tiles it should follow.
            focus(next, warp: !sameTile)
        case .moveWorkspaceToDisplay(let dir):
            guard model.moveFocusedWorkspace(toDisplay: dir) else { return }
            applyLayout()
            if let w = model.focused { focus(w) }
            else if config.mouseFollowsFocus, let d = model.focusedDisplay.flatMap(model.display) { mouse.warp(to: d.frame.center) }
        case .moveToDisplay(let dir):
            guard let w = model.focused, model.moveWindow(w, toDisplay: dir) else { return }
            applyLayout()
            focus(w)
        case .workspace(let n):
            let before = model.focusedWorkspace?.id
            let pointerDisplay = displays.display(containing: mouse.location)?.id
            let target = model.focusWorkspace(n)
            guard before != n || target != model.focused else { return }
            // Don't yank the pointer around on a workspace switch; only move it when the
            // workspace lives on a different display (otherwise focus-follows-mouse would
            // immediately pull focus back to the display the pointer is on).
            let crossesDisplay = model.focusedDisplay != pointerDisplay
            if let target, axWindows[target] != nil {
                focus(target, warp: crossesDisplay)
            } else {
                applyLayout()
                if crossesDisplay, config.mouseFollowsFocus, let d = model.focusedDisplay.flatMap(model.display) {
                    mouse.warp(to: d.frame.center)
                } else {
                    mouse.suppress()
                }
            }
        case .moveToWorkspace(let n):
            guard let w = model.focused else { return }
            let replacement = model.moveWindow(w, toWorkspace: n)
            applyLayout()
            if let replacement { focus(replacement) }
        case .fullscreen:
            guard let w = model.focused else { return }
            model.toggleFullscreen(w)
            applyLayout()
            focus(w)
        case .float:
            guard let w = model.focused else { return }
            model.toggleFloating(w)
            lastApplied[w] = nil
            applyLayout()
            focus(w, warp: false)
        case .toggleOrientation:
            guard let w = model.focused, let ws = model.workspace(containing: w) else { return }
            model.update(ws.id) { $0.tree.toggleParentOrientation(w) }
            applyLayout()
        case .reload: onReload?()
        case .quit: onQuit?()
        }
    }

    private func focusNeighbor(_ dir: Direction) {
        guard let focused = model.focused, let origin = currentFrame(of: focused) else {
            // Nothing focused: pick something on the focused display.
            if let t = tiles.first(where: { $0.display == model.focusedDisplay }) { focus(t.tile.top) }
            return
        }
        var cands = tiles.filter { $0.tile.top != focused }.map { Navigation.Candidate(id: $0.tile.top, frame: $0.tile.frame) }
        for ws in model.visibleWorkspaces {
            for w in ws.floating where w != focused {
                if let f = axWindows[w]?.frame { cands.append(Navigation.Candidate(id: w, frame: f)) }
            }
        }
        if let n = Navigation.neighbor(from: origin, dir: dir, among: cands) {
            focus(n.id)
        } else if let ws = model.workspace(containing: focused), let d = model.display(in: dir, from: ws.displayID) {
            focusDisplay(d)
        }
    }

    private func moveFocused(_ dir: Direction) {
        guard let w = model.focused else { return }
        moveWindow(w, dir, warp: true)
    }

    private func moveWindow(_ w: WindowID, _ dir: Direction, warp: Bool) {
        guard let ws = model.workspace(containing: w), !ws.floating.contains(w),
              let display = model.display(ws.displayID) else { return }
        var result = MoveResult.noop
        model.update(ws.id) { result = $0.tree.move(w, dir, in: display.frame) }
        switch result {
        case .moved: break
        case .needsDisplayMove:
            guard model.moveWindow(w, toDisplay: dir) else { return }
        case .noop: return
        }
        applyLayout()
        focus(w, warp: warp)
    }

    // MARK: - Tab bar controls (close, drag, context menu)

    /// A size badge was clicked: make that node flexible again.
    private func resetSize(nodeID: ObjectIdentifier) {
        for ws in model.visibleWorkspaces {
            var changed = false
            model.update(ws.id) { changed = $0.tree.resetSize(nodeID: nodeID) }
            if changed {
                log("size badge: reset node to flex")
                applyLayout()
                return
            }
        }
    }

    private func closeWindow(_ id: WindowID) {
        guard let ax = axWindows[id] else { return }
        log("close tab \(id)")
        // The watcher reports the destruction (kAXUIElementDestroyed) and the layout follows.
        _ = ax.close()
    }

    private func tabDragUpdated(_ w: WindowID, at p: CGPoint) {
        isDraggingTab = true
        guard let ws = model.workspace(containing: w),
              let srcStack = ws.tree.stack(containing: w)?.id else {
            tabBars.showDropPreview(nil)
            return
        }
        let visibleTiles = tiles.map(\.tile)
        switch TabLayout.dropTarget(at: p, draggedWindow: w, sourceStack: srcStack, tiles: visibleTiles, tabRects: tabBars.tabRects) {
        case .reorder(let idx):
            tabBars.showDropPreview(nil)
            var reordered = false
            model.update(ws.id) { reordered = $0.tree.reorder(w, to: idx) }
            if reordered { applyLayout() }
        case .joinStack(_, _, let preview), .splitTile(_, _, let preview):
            tabBars.showDropPreview(preview)
        case nil:
            if let d = displays.display(containing: p), tiles.allSatisfy({ $0.display != d.id }) {
                tabBars.showDropPreview(d.frame)
            } else {
                tabBars.showDropPreview(nil)
            }
        }
    }

    private func tabDragEnded(_ w: WindowID, at p: CGPoint) {
        isDraggingTab = false
        tabBars.showDropPreview(nil)
        _ = applyDrop(of: w, at: p, allowReorder: true)
    }

    /// Where dropping `w` at `p` would put it (shared by tab drags and window drags).
    private func dropTarget(for w: WindowID, at p: CGPoint) -> TabDropTarget? {
        guard let ws = model.workspace(containing: w), let src = ws.tree.stack(containing: w)?.id else { return nil }
        return TabLayout.dropTarget(at: p, draggedWindow: w, sourceStack: src, tiles: tiles.map(\.tile), tabRects: tabBars.tabRects)
    }

    /// Moves `w` according to the drop target at `p`. Returns `false` if nothing changed.
    @discardableResult
    private func applyDrop(of w: WindowID, at p: CGPoint, allowReorder: Bool) -> Bool {
        guard let srcWS = model.workspace(containing: w) else { return false }
        switch dropTarget(for: w, at: p) {
        case .reorder(let idx):
            guard allowReorder else { return false }
            model.update(srcWS.id) { _ = $0.tree.reorder(w, to: idx) }
            applyLayout()
            focus(w, warp: false)
            return true
        case .joinStack(let dstStack, let index, _):
            guard let dstDisplay = tiles.first(where: { $0.tile.stackID == dstStack })?.display,
                  let dstWS = model.visibleWorkspace(on: dstDisplay)?.id else { return false }
            if dstWS != srcWS.id { _ = model.moveWindow(w, toWorkspace: dstWS) }
            model.update(dstWS) { _ = $0.tree.move(w, toStack: dstStack, at: index) }
            applyLayout()
            focus(w, warp: false)
            return true
        case .splitTile(let dstStack, let edge, _):
            guard let dstDisplay = tiles.first(where: { $0.tile.stackID == dstStack })?.display,
                  let dstWS = model.visibleWorkspace(on: dstDisplay)?.id else { return false }
            if dstWS != srcWS.id { _ = model.moveWindow(w, toWorkspace: dstWS) }
            model.update(dstWS) { _ = $0.tree.move(w, splitting: dstStack, edge: edge) }
            applyLayout()
            focus(w, warp: false)
            return true
        case nil:
            if let d = displays.display(containing: p),
               tiles.allSatisfy({ $0.display != d.id }),
               let dstWS = model.visibleWorkspace(on: d.id)?.id,
               dstWS != srcWS.id {
                _ = model.moveWindow(w, toWorkspace: dstWS)
                applyLayout()
                focus(w, warp: false)
                return true
            }
            return false
        }
    }

    private func buildTabMenu(for w: WindowID) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(.action("Move Left") { [weak self] in self?.moveWindow(w, .left, warp: false) })
        menu.addItem(.action("Move Right") { [weak self] in self?.moveWindow(w, .right, warp: false) })
        menu.addItem(.action("Move Up") { [weak self] in self?.moveWindow(w, .up, warp: false) })
        menu.addItem(.action("Move Down") { [weak self] in self?.moveWindow(w, .down, warp: false) })
        if model.displays.count > 1 {
            menu.addItem(.action("Move to Other Display") { [weak self] in
                guard let self else { return }
                let moved = self.model.moveWindow(w, toDisplay: .right) || self.model.moveWindow(w, toDisplay: .left)
                    || self.model.moveWindow(w, toDisplay: .down) || self.model.moveWindow(w, toDisplay: .up)
                guard moved else { return }
                self.applyLayout()
                self.focus(w, warp: false)
            })
        }
        menu.addItem(.separator())

        let wsSub = NSMenu()
        let currentWS = model.workspace(containing: w)?.id
        for n in config.firstWorkspace..<(config.firstWorkspace + 10) {
            let count = model.workspace(n)?.allWindows.count ?? 0
            let label = count > 0 ? "Workspace \(n)  (\(count))" : "Workspace \(n)"
            let item = NSMenuItem.action(label) { [weak self] in
                guard let self else { return }
                let wasFocused = self.model.focused == w
                let replacement = self.model.moveWindow(w, toWorkspace: n)
                self.applyLayout()
                if wasFocused, let replacement { self.focus(replacement, warp: false) }
            }
            if n == currentWS {
                item.state = .on
                item.isEnabled = false
            }
            wsSub.addItem(item)
        }
        let wsItem = NSMenuItem(title: "Move to Workspace", action: nil, keyEquivalent: "")
        wsItem.submenu = wsSub
        menu.addItem(wsItem)

        // Persist a `workspace = N` rule for this app (or drop the one macrx added earlier).
        if let app = watcher.app(for: w.pid), let bundleID = app.bundleID, let currentWS {
            let locked = ConfigEditor.workspaceRule(in: config.rules, appID: bundleID)
            if let locked {
                menu.addItem(.action("Unlock \(app.name) from Workspace \(locked)") { [weak self] in
                    self?.onEditConfig?({ ConfigEditor.removingWorkspaceRule(from: $0, appID: bundleID) })
                })
            } else {
                menu.addItem(.action("Always Open \(app.name) on Workspace \(currentWS)") { [weak self] in
                    self?.onEditConfig?({ ConfigEditor.settingWorkspaceRule(in: $0, appID: bundleID, workspace: currentWS) })
                })
            }
        }

        menu.addItem(.action("Float Window") { [weak self] in
            guard let self else { return }
            self.model.toggleFloating(w)
            self.lastApplied[w] = nil
            self.applyLayout()
            self.focus(w, warp: false)
        })
        menu.addItem(.separator())
        menu.addItem(.action("Close") { [weak self] in self?.closeWindow(w) })
        return menu
    }

    // MARK: - Layout

    private func tabBarHeight(_ count: Int) -> CGFloat {
        config.tabBar.height(forWindowCount: count)
    }

    func applyLayout() {
        relayoutPending = false
        var desired: [WindowID: CGRect] = [:]
        var newTiles: [(tile: Tile, display: DisplayID)] = []
        var fullscreenDisplays: Set<DisplayID> = []
        var visibleWorkspaces: Set<Int> = []
        var markers: [(LayoutEngine.SizeMarker, [Tile])] = []
        let caps = observedMax

        for display in model.displays {
            for ws in model.workspaces.values where ws.displayID == display.id {
                let visible = model.isVisible(ws.id)
                if visible {
                    visibleWorkspaces.insert(ws.id)
                    if !lastVisibleWorkspaces.contains(ws.id) {
                        for w in ws.allWindows { lastApplied[w] = nil }
                    }
                }
                let ts = LayoutEngine.tiles(ws.tree, in: display.frame, tabBarHeight: tabBarHeight, tabBarPosition: config.tabBar.position, maxSize: { caps[$0] })
                for t in ts {
                    for w in t.windows {
                        desired[w] = t.content
                    }
                    if visible { newTiles.append((t, display.id)) }
                }
                if let fs = ws.fullscreen, ws.contains(fs) {
                    desired[fs] = display.frame
                    if visible { fullscreenDisplays.insert(display.id) }
                } else if visible {
                    markers += LayoutEngine.sizeMarkers(ws.tree, in: display.frame, tabBarHeight: tabBarHeight, maxSize: { caps[$0] })
                        .map { ($0, ts) }
                }
            }
        }
        lastVisibleWorkspaces = visibleWorkspaces
        tiles = newTiles
        desiredFrames = desired
        // Size badges: hosted by the tab bar of the tile at the node's top-right corner when it
        // has one, otherwise by a small floating badge in that corner.
        var barBadges: [ObjectIdentifier: [SizeBadge]] = [:]
        var floating: [ObjectIdentifier: (corner: CGPoint, badges: [SizeBadge])] = [:]
        var kindsByNode: [ObjectIdentifier: (frame: CGRect, kinds: [LayoutEngine.SizeMarkerKind], tiles: [Tile])] = [:]
        for (m, ts) in markers {
            var e = kindsByNode[m.nodeID] ?? (m.frame, [], ts)
            e.kinds.append(m.kind)
            kindsByNode[m.nodeID] = e
        }
        for (nodeID, e) in kindsByNode {
            let badges = SizeBadge.badges(for: e.kinds, nodeID: nodeID)
            let corner = CGPoint(x: e.frame.maxX, y: e.frame.minY)
            let barY = config.tabBar.position == .bottom ? e.frame.maxY : e.frame.minY
            let host = e.tiles.first {
                let y = config.tabBar.position == .bottom ? $0.frame.maxY : $0.frame.minY
                return abs($0.frame.maxX - corner.x) < 1 && abs(y - barY) < 1
            }
            if let host, host.hasTabBar {
                barBadges[host.stackID, default: []] += badges
            } else {
                floating[nodeID] = (corner, badges)
            }
        }
        // Tab bars first: constrained windows are anchored under their tabs.
        syncTabBars(excluding: fullscreenDisplays, badges: barBadges)
        sizeBadges.sync(floating)
        var movedAnchors: Set<WindowID> = []
        for (tile, _) in newTiles {
            for id in tile.windows {
                let a = tabBars.anchor(for: id)
                if a != tabAnchors[id] {
                    tabAnchors[id] = a
                    if effectiveFrames[id] != nil { movedAnchors.insert(id) }
                }
            }
        }

        var placedAny = false
        for (id, rect) in desired {
            guard let ax = axWindows[id] else { continue }
            // Constrained windows also need re-placing when their tab moved (tabs added/removed).
            if lastApplied[id] != rect || movedAnchors.contains(id) {
                if place(ax, in: rect) != nil {
                    lastApplied[id] = rect
                    placedAny = true
                }
            }
        }
        if placedAny { scheduleVerify() }

        restackWindows()
        updateStatusBar()
        if restoring.isEmpty { store.save(model.snapshot(bootTime: LayoutStore.bootTime)) }
        // A window just told us (via place) how big it can really get: lay out once more so its
        // tile shrinks to fit and the neighbours take the rest. One extra pass at most.
        if relayoutPending, observedMax != caps {
            log("size caps changed; re-laying out")
            applyLayout()
        }
        relayoutPending = false
    }

    private func updateStatusBar() {
        guard statusBar.isShown else { return }
        let entries = model.displays.map { d -> StatusBar.DisplayEntry in
            let visibleWS = model.visibleWorkspace(on: d.id)
            let visible = visibleWS?.id
            // Empty workspaces are noise in the menu; keep only populated ones (and the current one).
            let wss = model.workspaces.values
                .filter { $0.displayID == d.id && (!$0.isEmpty || $0.id == visible) }
                .sorted { $0.id < $1.id }
            return StatusBar.DisplayEntry(
                name: displays.names[d.id] ?? "Display",
                visibleWorkspace: visible ?? 0,
                isFocused: model.focusedDisplay == d.id,
                visibleFloatingCount: visibleWS?.floating.count ?? 0,
                workspaces: wss.map { ($0.id, $0.allWindows.count, $0.floating.count) })
        }
        statusBar.update(entries)
    }

    /// Foreground windows on `displayID` in desired back-to-front order (tile tops, then
    /// floating, with `model.focused` last if it lives on this display).
    private func foregroundWindows(on displayID: DisplayID) -> [WindowID] {
        guard let ws = model.visibleWorkspace(on: displayID) else { return [] }
        var fg = ws.foregroundWindows.filter { axWindows[$0] != nil }
        if let f = model.focused, let idx = fg.firstIndex(of: f) {
            fg.remove(at: idx)
            fg.append(f)
        }
        return fg
    }

    /// Managed windows on `displayID` that belong behind the scrim (other workspaces on that
    /// display, non-top stack members, or tiled windows behind a fullscreen window).
    private func backgroundWindows(on displayID: DisplayID, foreground: Set<WindowID>) -> Set<WindowID> {
        var bg: Set<WindowID> = []
        for ws in model.workspaces.values where ws.displayID == displayID {
            for w in ws.allWindows where axWindows[w] != nil && !foreground.contains(w) {
                bg.insert(w)
            }
        }
        return bg
    }

    private struct LayeredWindow {
        let id: WindowID
        /// `id` itself for top-level windows, or the top-level WindowServer ancestor for
        /// attached child windows (`NSWindow.addChildWindow`) that share its ordering group.
        let root: WindowID
    }

    /// Normal-layer (`kCGNormalWindowLevel`) on-screen windows in front-to-back z-order,
    /// excluding `macrx`'s own overlay/scrim panels.
    private static func normalLayerWindowOrder() -> [LayeredWindow] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        var raw: [WindowID] = []
        var pidByCGID: [CGWindowID: pid_t] = [:]
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  pid != ownPID,
                  let num = info[kCGWindowNumber as String] as? UInt32
            else { continue }
            raw.append(WindowID(pid: pid, cgID: num))
            pidByCGID[num] = pid
        }
        let roots = SkyLight.rootWindows(of: raw.map(\.cgID))
        return raw.map { w in
            if let rootCG = roots[w.cgID] {
                return LayeredWindow(id: w, root: WindowID(pid: pidByCGID[rootCG] ?? w.pid, cgID: rootCG))
            }
            return LayeredWindow(id: w, root: w)
        }
    }

    /// Orders every visible workspace's foreground windows above background workspaces' windows
    /// and non-top stack members, and places each display's translucent scrim between its
    /// foreground and background windows.
    private func restackWindows(allowRetry: Bool = true) {
        let now = Date()
        let order = Self.normalLayerWindowOrder()
        var didRaiseUnfocused = false
        var needsFocusedRaise = false
        for display in model.displays {
            let ws = model.visibleWorkspace(on: display.id)
            let floatingSet = ws?.floating ?? []
            let fg = foregroundWindows(on: display.id)
            let bgSet = backgroundWindows(on: display.id, foreground: Set(fg))
            // 1. Raise foreground tiled windows above background windows first, so floating
            //    windows raised in step 2 always end up above tiled windows.
            if let topBgIndex = order.firstIndex(where: { bgSet.contains($0.root) }) {
                for w in fg where !floatingSet.contains(w) {
                    guard let fgIndex = order.firstIndex(where: { $0.id == w }), fgIndex > topBgIndex else { continue }
                    if w == model.focused {
                        if floatingSet.contains(where: { axWindows[$0] != nil }) {
                            _ = SkyLight.focus(pid: w.pid, windowID: w.cgID)
                            axWindows[w]?.raise()
                            didRaiseUnfocused = true
                        } else {
                            needsFocusedRaise = true
                        }
                    } else {
                        if let t = restackedAt[w], now.timeIntervalSince(t) < 0.15 { continue }
                        restackedAt[w] = now
                        _ = SkyLight.focus(pid: w.pid, windowID: w.cgID)
                        axWindows[w]?.orderFront()
                        didRaiseUnfocused = true
                    }
                }
            }
            // 2. Keep visible floating windows above both tiled and background windows on this display.
            if let ws, !ws.floating.isEmpty {
                let belowFloating: Set<WindowID>
                if let fs = ws.fullscreen {
                    belowFloating = bgSet.union([fs])
                } else {
                    belowFloating = bgSet.union(ws.tree.allStacks.compactMap(\.topWindow))
                }
                let currentOrder = didRaiseUnfocused ? Self.normalLayerWindowOrder() : order
                if let topBelowIndex = currentOrder.firstIndex(where: { belowFloating.contains($0.root) }) {
                    for w in ws.floating where axWindows[w] != nil {
                        if let flIndex = currentOrder.firstIndex(where: { $0.id == w }), flIndex > topBelowIndex {
                            if w == model.focused {
                                needsFocusedRaise = true
                            } else {
                                if let t = restackedAt[w], now.timeIntervalSince(t) < 0.15 { continue }
                                restackedAt[w] = now
                                _ = SkyLight.focus(pid: w.pid, windowID: w.cgID)
                                axWindows[w]?.orderFront()
                                didRaiseUnfocused = true
                            }
                        }
                    }
                }
            }
        }
        if (didRaiseUnfocused || needsFocusedRaise), let f = model.focused, let ax = axWindows[f] {
            lastFocusAt = Date()
            let sl = SkyLight.focus(pid: f.pid, windowID: f.cgID)
            if !sl { watcher.app(for: f.pid)?.activate() }
            if needsFocusedRaise {
                ax.raise()
            } else if !sl {
                // `SkyLight.focus` already delivers key focus without reordering windows;
                // avoid `kAXRaiseAction` / `kAXMainAttribute` (which AppKit/Chrome implement
                // via `makeKeyAndOrderFront:`), so floating windows stay on top of `f`.
                ax.makeKey()
            }
            if allowRetry {
                // Chrome PWA shims (`app_mode_loader`) process window raises asynchronously
                // (~100-180ms); re-verify once they settle so neither a foreground window nor
                // the scrim is left behind.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.restackWindows(allowRetry: false)
                }
            }
        }

        let finalOrder = (didRaiseUnfocused || needsFocusedRaise) ? Self.normalLayerWindowOrder() : order
        let scrimEntries = model.displays.map { display -> ScrimController.Entry in
            let fg = foregroundWindows(on: display.id)
            let bgSet = backgroundWindows(on: display.id, foreground: Set(fg))
            let frame = displays.fullFrames[display.id] ?? display.frame
            let ordering: ScrimController.Ordering
            if let highestBg = finalOrder.first(where: { bgSet.contains($0.root) })?.id.cgID {
                ordering = .above(highestBg)
            } else if fg.isEmpty {
                ordering = .hidden
            } else {
                let nonFocusedFg = Set(fg.filter { $0 != model.focused })
                let candidates = nonFocusedFg.isEmpty ? Set(fg) : nonFocusedFg
                if let lowestFg = finalOrder.last(where: { candidates.contains($0.root) })?.id.cgID ?? fg.first?.cgID {
                    ordering = .below(lowestFg)
                } else {
                    ordering = .hidden
                }
            }
            return ScrimController.Entry(id: display.id, frame: frame, ordering: ordering)
        }
        scrims.sync(displays: scrimEntries)
        syncFloatingIndicators()
    }

    private var hasVisibleFloatingWindows: Bool {
        model.visibleWorkspaces.contains { !$0.floating.isEmpty }
    }

    private func syncFloatingIndicators() {
        let hint = config.bindings.first { $0.value == .float }?.key.description
        var entries: [FloatingIndicatorController.Entry] = []
        for ws in model.visibleWorkspaces {
            for w in ws.floating {
                guard let ax = axWindows[w], let frame = ax.frame else { continue }
                let screenFrame = displays.display(containing: frame.center)?.frame
                    ?? model.display(ws.displayID)?.frame
                entries.append(FloatingIndicatorController.Entry(
                    id: w,
                    frame: frame,
                    screenFrame: screenFrame,
                    isFocused: model.focused == w,
                    shortcutHint: hint))
            }
        }
        floatingIndicators.sync(entries)
    }

    private func syncTabBars(excluding fullscreenDisplays: Set<DisplayID> = [], badges: [ObjectIdentifier: [SizeBadge]] = [:]) {
        let visibleTiles = tiles.filter { !fullscreenDisplays.contains($0.display) }.map(\.tile)
        tabBars.sync(tiles: visibleTiles, focused: model.focused, badges: badges) { [self] id in
            let app = watcher.app(for: id.pid)
            let full = titles[id] ?? ""
            let label = config.tabBar.stripAppSuffix ? TitleCleaner.clean(full, appName: app?.name) : (full.isEmpty ? (app?.name ?? "Untitled") : full)
            return TabItem(id: id, title: label, fullTitle: full.isEmpty ? (app?.name ?? "") : full, icon: app?.icon)
        }
    }

    /// Applies `rect`; if the app clamps the size (minimum-size constraints), centers the
    /// window inside the tile instead of leaving it in the corner. Returns the effective frame,
    /// or `nil` if the window has not settled at its final size yet.
    @discardableResult
    private func place(_ ax: AXWindow, in rect: CGRect) -> CGRect? {
        let before = ax.frame
        if let before,
           abs(before.minX - rect.minX) <= 2, abs(before.minY - rect.minY) <= 2,
           abs(before.width - rect.width) <= 2, abs(before.height - rect.height) <= 2 {
            effectiveFrames[ax.id] = nil
            return rect
        }
        let wasAtOrigin = before.map { abs($0.minX - rect.minX) <= 2 && abs($0.minY - rect.minY) <= 2 } ?? false
        ax.setFrame(rect)
        guard let actual = ax.frame else { return nil }
        // When a window moves from another position (e.g. across displays or tiles), AppKit
        // can clamp `kAXSizeAttribute` against the screen edge using the old origin before the
        // position update settles. Let the window settle at `rect.origin` and re-verify before
        // treating a smaller size as a real window size cap.
        if !wasAtOrigin, observedMax[ax.id] == nil, lastCorrection[ax.id] == nil,
           actual.width < rect.width - 2 || actual.height < rect.height - 2 {
            ax.setPosition(rect.origin)
            effectiveFrames[ax.id] = nil
            scheduleVerify()
            return nil
        }
        noteAcceptedSize(actual.size, requested: rect.size, for: ax.id)
        if abs(actual.width - rect.width) > 2 || abs(actual.height - rect.height) > 2 {
            return positionConstrained(ax, actualSize: actual.size, in: rect)
        }
        effectiveFrames[ax.id] = nil
        return rect
    }

    /// Positions a window whose achieved size differs from its tile `rect` (centered / anchored
    /// under its tab, with oversized axes anchored to the tile's leading edge on screen) and
    /// records the resulting `effectiveFrames` entry.
    @discardableResult
    private func positionConstrained(_ ax: AXWindow, actualSize actual: CGSize, in rect: CGRect) -> CGRect {
        var placed: CGRect
        if ax.id == model.focused {
            // Focused: go straight to where `bringConstrainedWindowToPointer` would put it
            // (centred on the pointer if it's in the tile, else the tile centre), so the
            // window doesn't hop from under its tab to the pointer in two steps.
            let p = mouse.location
            let target = rect.contains(p) ? p : rect.center
            placed = Self.centered(size: actual, on: target, within: rect)
        } else if let tab = tabAnchors[ax.id] {
            // In a tab group: sit directly beside its tab (clamped to the tile), so moving the
            // pointer from the tab into the tile lands on this window rather than the one behind it.
            let x = min(max(tab.midX - actual.width / 2, rect.minX), max(rect.minX, rect.maxX - actual.width))
            let y = config.tabBar.position == .bottom ? rect.maxY - actual.height : rect.minY
            placed = CGRect(x: x, y: y, width: actual.width, height: actual.height)
        } else {
            placed = CGRect(x: rect.midX - actual.width / 2, y: rect.midY - actual.height / 2,
                            width: actual.width, height: actual.height)
        }
        // An axis the app made *larger* than the tile (minimum size) is anchored to the
        // tile's leading edge and kept on screen: the overflow spills over the neighbour
        // towards the display interior rather than off the edge, and never leaves a strip
        // of desktop beside the tile.
        if let screen = displays.display(containing: rect.center)?.frame {
            if actual.width > rect.width + 2 {
                placed.origin.x = min(max(rect.minX, screen.minX), max(screen.minX, screen.maxX - actual.width))
            }
            if actual.height > rect.height + 2 {
                placed.origin.y = min(max(rect.minY, screen.minY), max(screen.minY, screen.maxY - actual.height))
            }
        }
        ax.setPosition(placed.origin)
        effectiveFrames[ax.id] = placed
        return placed
    }

    /// Records the size an app actually accepted. An axis that came back smaller than requested
    /// is a cap; an axis the app filled is free. A previously capped axis that now fills is freed
    /// again, and a cap grows if the app accepts more than we had recorded. Coming back *larger*
    /// than requested is a minimum-size constraint and says nothing about the maximum — and it is
    /// deliberately not fed back into the layout: growing the tile would fight the neighbours, so
    /// such a window just overflows its tile (still focusable). We avoid wasting space, never
    /// compete for it.
    private func noteAcceptedSize(_ actual: CGSize, requested: CGSize, for id: WindowID) {
        let old = observedMax[id]
        func axis(_ got: CGFloat, _ asked: CGFloat, _ previous: CGFloat?) -> CGFloat {
            if got < asked - 2 { return got }                          // clamped: that's the cap
            if got > asked + 2 { return previous ?? .infinity }         // hit a minimum: keep what we knew
            if let p = previous, p.isFinite, abs(asked - p) <= 2 { return p }  // got exactly the cap we asked for
            return .infinity                                            // filled a larger request: free
        }
        let new = CGSize(width: axis(actual.width, requested.width, old?.width),
                         height: axis(actual.height, requested.height, old?.height))
        let value: CGSize? = (new.width.isFinite || new.height.isFinite) ? new : nil
        if value != old {
            observedMax[id] = value
            relayoutPending = true
            log("size cap \(id): \(value.map { "\(Int($0.width.isFinite ? $0.width : -1))×\(Int($0.height.isFinite ? $0.height : -1))" } ?? "none")")
        }
    }

    /// After an app moves/resizes its own window, put it back where the layout wants it.
    private func scheduleVerify() {
        guard !verifyScheduled else { return }
        verifyScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.verifyScheduled = false
            guard !self.mouse.isPrimaryButtonDown, self.userResizing.isEmpty, self.userMoving.isEmpty else { return }
            let now = Date()
            let asyncCapWindow: TimeInterval = 2.0
            var asyncClamped: [(id: WindowID, ax: AXWindow, size: CGSize, desired: CGRect)] = []
            var needsFollowUp = false
            for (id, desired) in self.desiredFrames {
                guard let ax = self.axWindows[id], let have = ax.frame else { continue }
                let want = self.effectiveFrames[id] ?? desired
                let off = abs(have.minX - want.minX) + abs(have.minY - want.minY)
                    + abs(have.width - want.width) + abs(have.height - want.height)
                guard off > 2 else {
                    // Only expire a pending async-cap watch once its window has elapsed — an app
                    // with a debounced resize timer (e.g. Qt's 500ms timer) still matches `want`
                    // during an early 250ms check before snapping back.
                    if let r = self.verifyRetried[id], r.rect != desired || now.timeIntervalSince(r.at) >= asyncCapWindow {
                        self.verifyRetried[id] = nil
                    }
                    continue
                }
                let sizeDiff = abs(have.width - desired.width) > 2 || abs(have.height - desired.height) > 2
                // If we already retried `desired` once recently and the app asynchronously snapped
                // back to a different size, record its settled size instead of fighting it.
                if let r = self.verifyRetried[id], r.rect == desired,
                   now.timeIntervalSince(r.at) < asyncCapWindow, sizeDiff {
                    self.verifyRetried[id] = nil
                    self.noteAcceptedSize(have.size, requested: desired.size, for: id)
                    asyncClamped.append((id, ax, have.size, desired))
                    continue
                }
                // Avoid fighting apps that enforce a minimum size: at most one correction per second.
                if let last = self.lastCorrection[id], now.timeIntervalSince(last) < 1 { continue }
                self.lastCorrection[id] = now
                if let placed = self.place(ax, in: desired) {
                    self.lastApplied[id] = desired
                    if sizeDiff, self.effectiveFrames[id] == nil, placed == desired {
                        // `place` saw `desired` synchronously, but the app previously drifted from it;
                        // remember this retry so an async snap-back (via AX notification or fallback
                        // timer) is recognized as a size cap.
                        self.verifyRetried[id] = (desired, now)
                        needsFollowUp = true
                    } else {
                        self.verifyRetried[id] = nil
                    }
                }
            }
            if self.relayoutPending {
                log("size caps changed on verify; re-laying out")
                self.applyLayout()
            }
            for entry in asyncClamped {
                // Only adjust windows whose tile didn't change during `applyLayout()`.
                guard let rect = self.desiredFrames[entry.id], rect == entry.desired else { continue }
                if abs(entry.size.width - rect.width) > 2 || abs(entry.size.height - rect.height) > 2 {
                    self.positionConstrained(entry.ax, actualSize: entry.size, in: rect)
                } else {
                    self.effectiveFrames[entry.id] = nil
                }
            }
            if needsFollowUp {
                // Fallback check in case an async-clamping app snaps back without firing
                // `kAXWindowResizedNotification` (delayed past Qt's ~500ms debounce timer).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.scheduleVerify()
                }
            }
        }
    }

    // MARK: - Mouse drag (resize / move)

    /// Mouse-up after the user dragged tiled windows: edge drags become fixed sizes, title-bar
    /// drags drop the window into the tile under the pointer (or snap it back).
    private func finishUserDrag() {
        if hasVisibleFloatingWindows {
            syncFloatingIndicators()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                guard let self, self.hasVisibleFloatingWindows, !MouseController.isMenuOpen() else { return }
                self.restackWindows()
            }
        }
        guard !userResizing.isEmpty || !userMoving.isEmpty else { return }
        let resizing = userResizing, moving = userMoving
        userResizing.removeAll()
        userMoving.removeAll()
        tabBars.showDropPreview(nil)
        var changed = false

        for id in resizing {
            guard let ax = axWindows[id], let have = ax.frame, let want = desiredFrames[id],
                  let ws = model.workspace(containing: id), let display = model.display(ws.displayID) else { continue }
            // The user may have pulled the window past a size we thought was its limit along
            // the axis that changed: re-measure that axis only, so the app-cap guard keeps
            // working on the other one.
            if var cap = observedMax[id] {
                if abs(have.width - want.width) > 2 { cap.width = .infinity }
                if abs(have.height - want.height) > 2 { cap.height = .infinity }
                observedMax[id] = (cap.width.isFinite || cap.height.isFinite) ? cap : nil
            }
            let edges: [(Direction, CGFloat)] = [
                (.left, have.minX - want.minX), (.right, have.maxX - want.maxX),
                (.up, have.minY - want.minY), (.down, have.maxY - want.maxY),
            ]
            for (edge, delta) in edges where abs(delta) >= 2 {
                var ok = false
                let caps = observedMax
                model.update(ws.id) { ok = $0.tree.resizeEdge(id, edge: edge, by: delta, in: display.frame, maxSize: { caps[$0] }) }
                if ok { changed = true; log("mouse resize \(id) \(edge) by \(Int(delta))") }
            }
            lastApplied[id] = nil  // force re-apply even if the tile didn't change (snap back)
        }

        for id in moving {
            lastApplied[id] = nil  // whatever happens, the window ends up placed in a tile
            if applyDrop(of: id, at: mouse.location, allowReorder: false) {
                changed = true
                log("mouse move \(id) dropped at \(mouse.location)")
            }
        }

        applyLayout()
        if !changed { scheduleVerify() }
    }

    // MARK: - Shutdown

    /// Saves the layout snapshot and hides macrx's overlay panels on exit.
    func shutdown() {
        store.saveNow(model.snapshot(bootTime: LayoutStore.bootTime))
        sizeBadges.hideAll()
        floatingIndicators.hideAll()
        scrims.hideAll()
    }

}

@MainActor
private final class ClosureMenuTarget: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke() { handler() }
}

extension NSMenuItem {
    @MainActor
    static func action(_ title: String, _ handler: @escaping () -> Void) -> NSMenuItem {
        let target = ClosureMenuTarget(handler)
        let item = NSMenuItem(title: title, action: #selector(ClosureMenuTarget.invoke), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        return item
    }
}
