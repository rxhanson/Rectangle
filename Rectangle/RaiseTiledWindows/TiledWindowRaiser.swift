import Cocoa

/// When the user switches to a window Rectangle tiled, brings forward the windows tiled together with it,
/// so the layout comes back as a whole. The window switched to stays on top.
/// Windows pair up when Rectangle tiles them (see `TiledWindowGroup.join`), and count while they are still
/// at the frame Rectangle last gave them.
final class TiledWindowRaiser {
    private static let axTimeout: Float = 0.25
    private let windowHistory: WindowHistory
    private let raiseQueue = DispatchQueue(label: "TiledWindowRaiser.raise", qos: .userInitiated)
    private let focusChanges = AccessibilityWindowCreationObserver(notification: kAXFocusedWindowChangedNotification)
    private var focusToken: AnyObject?
    /// The windows a round is raising, until shortly after: a raise makes the front app report a focus
    /// change to one of them about 10 ms later, which is not the user's and must not start another round.
    private var echoIds = Set<CGWindowID>()
    private var groups = [Set<CGWindowID>]()
    /// Each app's last focused window, and the apps active now and before, to tell when the app in front quits.
    private var lastFocused = [pid_t: LastFocus]()
    private var activeApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
    private var previousApp: pid_t?
    private var activatedAt = Date.distantPast
    private var observers = [NSObjectProtocol]()
    /// A window picked on its own in the window switcher: for this switch its group stays where it is.
    private var alone: (window: CGWindowID, until: Date)?
    /// Told the groups, and where Rectangle last placed each window, whenever they change: the window
    /// switcher shows each group as one entry.
    var onGroupsChanged: (([Set<CGWindowID>], [CGWindowID: CGRect]) -> Void)?

    init(windowHistory: WindowHistory) {
        self.windowHistory = windowHistory
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
            [weak self] notification in
            guard let self else { return }
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            (previousApp, activeApp, activatedAt) = (activeApp, app?.processIdentifier, Date())
            observeFocus(of: app)
            scheduleRaise(appSwitch: true)
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) {
            [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.appQuit(app.processIdentifier)
        })
        observeFocus(of: NSWorkspace.shared.frontmostApplication)
        windowHistory.onRecord = { [weak self] id, frame in
            DispatchQueue.main.async { self?.pair(id, at: frame) }
        }
    }

    deinit {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    }

    /// Switching between windows of the active app posts no activation, only a focus change in that app.
    private func observeFocus(of app: NSRunningApplication?) {
        focusToken = nil
        guard Defaults.raiseTiledWindowsTogether.enabled, let pid = app?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return }
        focusToken = focusChanges.observeWindowCreation(pid: pid, onReady: {}, onWindowCreated: { [weak self] window in
            guard let self else { return }
            if let id = window.windowId, echoIds.contains(id) { return }
            scheduleRaise(appSwitch: false)
        }, onFailed: {})
    }

    /// `appSwitch`: the user picked an app (Cmd-Tab, the Dock), which brings all its windows forward,
    /// rather than one window of it (Cmd-`, a click on a window of the active app).
    private func scheduleRaise(appSwitch: Bool) {
        raisePartners(appSwitch: appSwitch)
        // Switchers make an app active before they focus the window chosen in it; a second look catches
        // that. Partners already in front are left alone, so it raises nothing twice.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.raisePartners(appSwitch: appSwitch) }
    }

    /// Rectangle just tiled `window` at `frame`: it leaves its old group and pairs with its neighbours.
    private func pair(_ window: CGWindowID, at frame: CGRect) {
        defer { onGroupsChanged?(groups, windowHistory.lastRectangleActions.mapValues(\.rect)) }
        // Groups not kept up to date while off would be stale when the setting is turned back on.
        guard Defaults.raiseTiledWindowsTogether.enabled || Defaults.windowSwitcher.enabled else { groups = []; return }
        let tiles = TiledWindowGroup.tiled(WindowUtil.getWindowList(forceRefresh: true), recorded: windowHistory.lastRectangleActions)
            .filter { $0.id != window }
        let display = Self.displayBounds(containing: CGPoint(x: frame.midX, y: frame.midY))
        groups = TiledWindowGroup.join(window, at: frame, tiles: TiledWindowGroup.on(display: display, tiles),
                                       groups: groups, tolerance: Self.tolerance)
    }

    /// When the app in front quits, macOS activates the app used before it, not the app of a partner Rectangle
    /// raised, since that one never became active: its windows would cover the layout still in view. The
    /// partner of the window the user was in gets the focus instead.
    private func appQuit(_ pid: pid_t) {
        let window = lastFocused.removeValue(forKey: pid)?.atQuit(Date())
        // The quit and the activation macOS makes for it arrive in either order, close together; an earlier
        // activation was the user's own switch away.
        let wasInFront = activeApp == pid || (previousApp == pid && Date().timeIntervalSince(activatedAt) < 0.5)
        guard Defaults.raiseTiledWindowsTogether.enabled, wasInFront, let window else { return }
        let windows = WindowUtil.getWindowList(forceRefresh: true)
        let tiles = TiledWindowGroup.tiled(windows, recorded: windowHistory.lastRectangleActions).map(\.id)
        guard let partner = TiledWindowGroup.partners(of: window, groups: groups, tiles: tiles).first,
              let partnerApp = windows.first(where: { $0.id == partner })?.pid else { return }
        raiseQueue.async {
            guard let element = Self.windowElement(partner, pid: partnerApp) else { return }
            element.raise()
            element.isMainWindow = true
            // macOS may refuse a plain activation request from a background app like Rectangle; Accessibility it does not.
            let app = AXUIElementCreateApplication(partnerApp)
            AXUIElementSetMessagingTimeout(app, Self.axTimeout)
            guard AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success else { return }
            DispatchQueue.main.async { NSRunningApplication(processIdentifier: partnerApp)?.activate() }
        }
    }

    /// The window switcher brought `window` forward without its group. Long enough for the activation and
    /// the app's focus report, both of which raise partners.
    func leaveGroupAlone(_ window: CGWindowID) {
        alone = (window, Date().addingTimeInterval(1.5))
    }

    /// Apps that resize in whole characters, such as Terminal, stop a few points short of their tile.
    private static var tolerance: CGFloat { CGFloat(Defaults.gapSize.value) + 20 }

    private func raisePartners(appSwitch: Bool) {
        guard Defaults.raiseTiledWindowsTogether.enabled else { return }
        // On screen (the window list holds only those), front to back.
        let windows = WindowUtil.getWindowList(forceRefresh: true)
        let tiles = TiledWindowGroup.tiled(windows, recorded: windowHistory.lastRectangleActions).map(\.id)
        let groups = groups
        let alone = alone
        guard !groups.isEmpty, !tiles.isEmpty else { return }
        // Accessibility calls wait for the app to answer; a hung app must not hold up Rectangle.
        raiseQueue.async {
            // A switcher makes an app active before it focuses the window chosen there: until that window
            // is in front, the app may still report its previous one.
            guard let focused = Self.focusedWindow(), let focusedId = focused.windowId else { return }
            if let pid = windows.first(where: { $0.id == focusedId })?.pid {
                let onScreen = Set(windows.map(\.id))
                DispatchQueue.main.async {
                    self.lastFocused[pid, default: LastFocus(focusedId, at: Date())].focus(focusedId, onScreen: onScreen, at: Date())
                }
            }
            if let alone, alone.window == focusedId, Date() < alone.until { return }
            guard tiles.contains(focusedId), windows.first(where: { $0.level == 0 && $0.alpha > 0 })?.id == focusedId
            else { return }
            focused.setMessagingTimeout(Self.axTimeout)
            let partners = TiledWindowGroup.partners(of: focusedId, groups: groups, tiles: tiles)
            // Partners nothing lies over stay where they are, so they don't flicker.
            let hidden = TiledWindowGroup.covered(partners, focused: focusedId, windows: windows, appSwitch: appSwitch)
            guard !hidden.isEmpty else { return }
            // Known on main before the first raise, since its echo comes within milliseconds.
            DispatchQueue.main.sync { self.echoIds = Set(hidden + [focusedId]) }
            defer { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.echoIds = [] } }
            // A raise lifts a window without activating its app.
            for id in hidden.reversed() {
                guard let pid = windows.first(where: { $0.id == id })?.pid else { continue }
                Self.windowElement(id, pid: pid)?.raise()
            }
            // The window switched to goes back on top, unless the user has moved on meanwhile. Raising a
            // window of the same app can hand it the focus; that is no reason to skip.
            guard let now = Self.focusedWindow()?.windowId, now == focusedId || partners.contains(now) else { return }
            focused.raise()
        }
    }

    /// The front app's focused window, asking with a short timeout: a hung front app must not stall the queue.
    private static func focusedWindow() -> AccessibilityElement? {
        guard let app = AccessibilityElement.getFrontApplicationElement() else { return nil }
        app.setMessagingTimeout(axTimeout)
        return app.focusedWindowElement
    }

    /// Window `id` of app `pid`, asking with a short timeout like `focusedWindow`.
    private static func windowElement(_ id: CGWindowID, pid: pid_t) -> AccessibilityElement? {
        let app = AccessibilityElement(pid)
        app.setMessagingTimeout(axTimeout)
        let window = app.windowElements?.first { $0.windowId == id }
        window?.setMessagingTimeout(axTimeout)
        return window
    }

    /// The bounds of the display showing `point`, in the window server's coordinates.
    private static func displayBounds(containing point: CGPoint) -> CGRect {
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 else { return .infinite }
        return CGDisplayBounds(display)
    }
}
