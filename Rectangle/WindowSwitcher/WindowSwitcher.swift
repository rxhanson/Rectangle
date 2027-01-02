/// WindowSwitcher.swift

import Carbon.HIToolbox
import Cocoa
import MASShortcut

/// A window switcher: Command-Tab shows the windows on the current Space, windows tiled together as one
/// entry, and the recorded same-app shortcut shows the front app's windows. Off by default.
///
/// Keys are read with an event tap on a thread of its own: macOS holds every keystroke on the system
/// until the tap answers, so it must never wait for the main thread, which makes slow Accessibility
/// calls. The tap thread decides alone whether a key is swallowed; the panel and focusing run on main.
/// Everything both threads touch is guarded by `lock`.
final class WindowSwitcher {
    static let shared = WindowSwitcher()
    /// Where the recorder in the Behavior tab keeps the same-app shortcut.
    static let sameAppShortcutKey = "windowSwitcherSameAppShortcut"
    private static let hotKeySignature = OSType(0x5253_5753)  // "RSWS"

    // Main thread only.
    private var tap: CFMachPort?
    private var hotKeys: [EventHotKeyRef] = []
    private var hotKeyHandlerInstalled = false
    private var releaseCheck: Timer?
    private var arrivalCheck: Timer?
    /// On-screen windows the open session is done with: listed, or not switchable.
    private var seenOnScreen = Set<CGWindowID>()
    /// When each on-screen window not yet listed was first noticed.
    private var noticed: [CGWindowID: TimeInterval] = [:]
    /// A look at new windows is under way: an app not ready yet can take a while to answer.
    private var lookingUp = false
    /// The window used last, whose picture is taken when the user leaves it.
    private var lastUsed: CGWindowID?
    private var observers: [NSObjectProtocol] = []
    private var layoutObserver: NSObjectProtocol?
    private var defaultsObservation: NSKeyValueObservation?
    private let focusChanges = AccessibilityWindowCreationObserver(notification: kAXFocusedWindowChangedNotification)
    private var focusToken: AnyObject?
    private var recent = RecentWindows<CGWindowID>()
    /// Builds a session's list off the key thread: an app that answers slowly must not hold up typing.
    private let builder = DispatchQueue(label: "WindowSwitcher.build", qos: .userInteractive)
    private lazy var panel: SwitcherPanel = {
        let panel = SwitcherPanel()
        panel.onClick = { [unowned self] index in react(perform(.click(index))) }
        return panel
    }()
    /// Told when one window of a group was picked on its own, so its partners stay where they are.
    var onPickedAlone: ((CGWindowID) -> Void)?

    // Shared; guarded by `lock`.
    private let lock = NSLock()
    private var activeTap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    /// While a shortcut is being recorded in the settings, every key goes to the recorder.
    private var recording = false
    private var sameAppShortcut: SwitcherShortcut?
    /// The window just picked, until its app has surely come forward: a quick second Command-Tab must
    /// count it as the window the user is in, though macOS still reports the old one for a moment.
    private var lastPick: (window: CGWindowID, at: TimeInterval)?
    private var keys = SwitcherKeys()
    /// A shortcut whose list is still being built, with the keys pressed meanwhile; nil otherwise.
    private var pending: [SwitcherKeys.Input]?
    /// The modifiers were let go while the list was being built: the session will end as soon as it
    /// opens, so later keys are the user's typing again, not switcher keys.
    private var pendingReleased = false
    /// Open to keys: a session, or one being built that has not been let go.
    private var takesKeys: Bool { keys.isActive || (pending != nil && !pendingReleased) }
    /// Each entry's windows, last used first.
    private var entries: [[SwitchableWindow]] = []
    /// The windows of the group opened with Enter, shown one by one; nil in the full list.
    private var openGroup: [SwitchableWindow]?
    /// The entries on screen: the opened group's windows one by one, or the full list.
    private var shownEntries: [[SwitchableWindow]] { openGroup.map { $0.map { [$0] } } ?? entries }
    private var columns = 1
    /// How many entries fit on the display.
    private var capacity = 1
    private var display = CGMainDisplayID()
    private var sessionShortcut = SwitcherShortcut.commandTab
    private var session = 0
    /// Keys whose press was swallowed: their release is swallowed too, so no app sees half a keystroke.
    private var swallowed = Set<Int64>()
    /// The order of use and the tiled groups, handed over by the main thread.
    private var recentSnapshot = RecentWindows<CGWindowID>()
    private var groupsSnapshot: [Set<CGWindowID>] = []
    /// The frame Rectangle last gave each window: a group member counts only while it is still there.
    private var tilesSnapshot: [CGWindowID: CGRect] = [:]
    /// The key that types "q" in the current layout.
    private var quitKey = Int64(kVK_ANSI_Q)
    /// Apps asked to quit that have not yet: their windows are drawn faded.
    private var quitting = Set<pid_t>()

    /// What the main thread does after a key: all it needs is captured under the lock.
    private enum Reaction {
        case start(session: Int, entries: [[SwitchableWindow]], selection: Int, columns: Int, display: CGDirectDisplayID)
        /// A level changed: into a group or back to the full list.
        /// `group`: the opened group, whose windows each tile draws in place.
        case show(entries: [[SwitchableWindow]], group: [SwitchableWindow]?, selection: Int, columns: Int, display: CGDirectDisplayID)
        case select(Int)
        /// The entry's windows, the one to focus first.
        case pick([SwitchableWindow])
        /// One window of an opened group: it comes forward without its group.
        case pickAlone(SwitchableWindow)
        /// Ask these apps to quit, as their own Command-Q would; an app with unsaved work may ask first.
        case quit(Set<pid_t>)
        case close
    }

    private init() {}

    /// Follows the setting, the recorded shortcut and shortcut recording from now on. Main thread.
    func start() {
        guard observers.isEmpty else { return }
        // Rectangle may have stopped without giving Command-Tab back (a forced quit, a crash).
        NativeHotKeys.giveBack()
        observers.append(Notification.Name.windowSwitcherChanged.onPost(queue: .main) { [weak self] _ in self?.update() })
        observers.append(Notification.Name.configImported.onPost(queue: .main) { [weak self] _ in self?.update() })
        observers.append(Notification.Name.shortcutRecording.onPost(queue: .main) { [weak self] notification in
            guard let self, let isRecording = notification.object as? Bool else { return }
            lock.withLock { self.recording = isRecording }
        })
        defaultsObservation = UserDefaults.standard.observe(\.windowSwitcherSameAppShortcut, options: []) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateShortcuts() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
            [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.update()
            self?.frontAppChanged(app)
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) {
            [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.appTerminated(app.processIdentifier)
        })
        update()
    }

    /// Turns the switcher on or off to match the setting. While access is limited to the apps the user
    /// chose (macOS 27.3) it stays off: its key tap would receive nothing while macOS's own Command-Tab is
    /// off. That can change while Rectangle runs, so every app activation checks again.
    private func update() {
        if Defaults.windowSwitcher.enabled && !AppControlAccess.limitedToChosenApps { enable() } else { disable() }
    }

    /// Starts reading keys and turns macOS's own Command-Tab off. Asks for Screen Recording for the
    /// pictures. Main thread.
    private func enable() {
        guard tap == nil else { return }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: tapCallback, userInfo: nil),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            Logger.log("Window switcher: unable to create the event tap")
            return
        }
        self.tap = tap
        lock.withLock {
            activeTap = tap
            keys = SwitcherKeys()
        }
        let thread = Thread { [self] in
            lock.withLock { tapRunLoop = CFRunLoopGetCurrent() }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()  // until disable() stops it
        }
        thread.name = "WindowSwitcher keys"
        thread.qualityOfService = .userInteractive
        thread.start()
        NativeHotKeys.giveBackOnQuitSignals()
        updateShortcuts()
        updateQuitKey()
        registerHotKeys()
        frontAppChanged(NSWorkspace.shared.frontmostApplication)
        SwitcherThumbnails.requestAccess()
    }

    /// Stops reading keys and gives Command-Tab back to macOS. Main thread.
    private func disable() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        self.tap = nil
        lock.withLock {
            activeTap = nil
            // Invalidating does not wake the thread's run loop; without a stop it would wait forever.
            if let tapRunLoop { CFRunLoopStop(tapRunLoop) }
            tapRunLoop = nil
            if keys.isActive { _ = keys.handle(.cancel, count: entries.count) }
            pending = nil
            entries = []
            openGroup = nil
            swallowed = []
            session += 1
        }
        focusToken = nil
        panel.dismiss()
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys = []
        NativeHotKeys.giveBack()
    }

    /// For quitting: gives macOS's shortcuts back. Main thread.
    func stop() {
        disable()
    }

    /// Reads the recorded same-app shortcut and turns off macOS's own shortcuts on the same keys, which
    /// would otherwise act too.
    private func updateShortcuts() {
        let shortcut = SwitcherShortcut(recorded: UserDefaults.standard.dictionary(forKey: Self.sameAppShortcutKey))
        lock.withLock { sameAppShortcut = shortcut }
        guard tap != nil else { return }
        let preferences = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
        let ids = ([SwitcherShortcut.commandTab] + (shortcut.map { [$0] } ?? []))
            .flatMap { SymbolicHotKeys.matching($0, in: preferences) }
        NativeHotKeys.takeOver(Set(ids))
    }

    /// The tiled groups and where Rectangle last placed each window, for showing groups as one entry.
    func publish(groups: [Set<CGWindowID>], tiles: [CGWindowID: CGRect]) {
        lock.withLock {
            groupsSnapshot = groups
            tilesSnapshot = tiles
        }
    }

    // MARK: Order of use (main thread)

    /// Switching between windows of the active app posts no activation, only a focus change in that app.
    private func frontAppChanged(_ app: NSRunningApplication?) {
        // Only apps with windows to switch to: menu bar utilities would cost Accessibility calls for nothing.
        guard tap != nil, let app, app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        let pid = app.processIdentifier
        noteFocus(in: pid)
        focusToken = focusChanges.observeWindowCreation(pid: pid, onReady: {}, onWindowCreated: { [weak self] window in
            guard let number = window.windowId, number != 0 else { return }
            self?.noteUse(number)
        }, onFailed: {})
    }

    /// Records the app's focused window as the one used last. Asks off the main thread, with a short timeout.
    private func noteFocus(in pid: pid_t) {
        builder.async { [weak self] in
            guard let number = SwitchableWindow.focusedNumber(of: pid) else { return }
            DispatchQueue.main.async { self?.noteUse(number) }
        }
    }

    private func noteUse(_ window: CGWindowID) {
        if window != lastUsed {
            let left = lastUsed
            lastUsed = window
            // A moment later, so a window just opened has drawn itself.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.pictureAhead(left: left) }
        }
        recent.focus(window)
        let recent = recent
        lock.withLock {
            recentSnapshot = recent
            // A pick still counted as the current window is stale once another window took over, except for
            // the first moments, in which the window left behind may still report its focus.
            if let pick = lastPick, pick.window != window, ProcessInfo.processInfo.systemUptime - pick.at > 0.15 { lastPick = nil }
        }
    }

    /// Drops the order and pictures of windows that no longer exist anywhere, on any Space.
    private func forgetClosedWindows() {
        let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        let existing = Set(all.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        SwitcherThumbnails.keep(only: existing)
        recent.keep(only: existing)
        let recent = recent
        lock.withLock { recentSnapshot = recent }
    }

    // MARK: Tap thread

    /// Returns nil to swallow the event.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS turns a slow tap off; keys pressed meanwhile went by unseen, a release among them.
            if let tap = lock.withLock({ activeTap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            releaseIfLetGo(CGEventSource.flagsState(.combinedSessionState))
            return pass
        case .flagsChanged:
            releaseIfLetGo(event.flags)
            return pass  // apps must see the modifier go up
        case .keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            return lock.withLock { swallowed.remove(code) != nil } ? nil : pass
        case .keyDown:
            return keyDown(event) ? nil : pass
        default:
            return pass
        }
    }

    /// Returns whether the key was swallowed.
    private func keyDown(_ event: CGEvent) -> Bool {
        releaseIfLetGo(event.flags)  // a release the tap missed while macOS had switched it off
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let (open, sameApp, quit, isRecording) = lock.withLock { (takesKeys, sameAppShortcut, quitKey, recording) }
        guard !isRecording else { return false }
        guard let input = input(code, event.flags, active: open, sameApp: sameApp, quitKey: quit) else {
            // While the switcher is open no other key reaches the app underneath: Command-Q must not quit it.
            // A Tab still held after letting go of Command keeps repeating; those repeats must not type either.
            return lock.withLock {
                let swallow = takesKeys || (repeating && swallowed.contains(code))
                if swallow { swallowed.insert(code) } else { swallowed.remove(code) }
                return swallow
            }
        }
        lock.withLock { _ = swallowed.insert(code) }
        // A held Q must quit only the app chosen, a held Escape only go back one level.
        guard !repeating || input.repeatsWhenHeld else { return true }
        trigger(input)
        return true
    }

    /// Starts a session, or applies a key to the one open or being built. The key thread and the
    /// password-field hot keys call it. Never waits for an app.
    private func trigger(_ input: SwitcherKeys.Input) {
        let start: SwitcherKeys.Mode? = lock.withLock {
            if pending != nil {
                pending!.append(input)  // applied once the list is there, a new shortcut after a release too
                // A new shortcut after letting go takes keys again for the session it opens; its release ends that.
                if case .trigger = input { pendingReleased = false }
                if input == .release { pendingReleased = true }
                return nil
            }
            guard !keys.isActive, case .trigger(let mode, _) = input else { return nil }
            pending = []
            pendingReleased = false
            sessionShortcut = mode == .all ? .commandTab : (sameAppShortcut ?? .commandTab)
            return mode
        }
        guard let mode = start else {
            if lock.withLock({ keys.isActive }) { react(perform(input)) }
            return
        }
        builder.async { [self] in begin(mode, with: input) }
    }

    /// On the builder queue: builds the list, opens the session and catches up on what happened meanwhile.
    private func begin(_ mode: SwitcherKeys.Mode, with input: SwitcherKeys.Input) {
        let built = build(mode)
        // Opening the session and applying the keys queued meanwhile happen as one step, so no release seen
        // in between can act on the session before it has caught up. Keys up to the release belong to this
        // session; a shortcut after it starts the next one.
        let (reactions, next): ([Reaction?], ArraySlice<SwitcherKeys.Input>) = lock.withLock {
            let meanwhile = pending ?? []
            // Turned off while the list was being built: nothing could ever close a session now.
            guard pending != nil, activeTap != nil, !keys.isActive else { pending = nil; return ([], []) }
            pending = nil
            pendingReleased = false
            let outcome = keys.handle(input, count: built.entries.count, columns: built.columns, currentFirst: built.currentFirst)
            guard case .started(_, let selection) = outcome else { return ([], []) }  // nothing to show
            entries = built.entries
            openGroup = nil
            columns = built.columns
            capacity = built.capacity
            display = built.display
            session += 1
            let start = Reaction.start(session: session, entries: entries, selection: selection, columns: columns, display: built.display)
            let release = meanwhile.firstIndex(of: .release).map { $0 + 1 } ?? meanwhile.count
            return ([start] + meanwhile[..<release].map(performLocked), meanwhile[release...])
        }
        guard !reactions.isEmpty else { return }
        reactions.forEach(react)
        // Let go before the list was there without the tap noticing: a quick tap, which switches to the
        // window preselected.
        releaseIfLetGo(CGEventSource.flagsState(.combinedSessionState))
        next.forEach(trigger)
    }

    private func releaseIfLetGo(_ flags: CGEventFlags) {
        let letGo: Bool = lock.withLock {
            guard !sessionShortcut.isHeld(flags) else { return false }
            if pending != nil {
                // The list is still being built: the release is applied once it is there.
                if !pendingReleased { pending!.append(.release) }
                pendingReleased = true
                return false
            }
            return keys.isActive
        }
        if letGo { react(perform(.release)) }
    }

    private func input(_ code: Int64, _ flags: CGEventFlags, active: Bool, sameApp: SwitcherShortcut?, quitKey: Int64) -> SwitcherKeys.Input? {
        guard active else {
            if let backwards = SwitcherShortcut.commandTab.trigger(code, flags) { return .trigger(.all, backwards: backwards) }
            if let backwards = sameApp?.trigger(code, flags) { return .trigger(.sameApp, backwards: backwards) }
            return nil
        }
        let backwards = flags.contains(.maskShift)
        switch code {
        case Int64(kVK_Tab), sameApp?.keyCode ?? -1: return .trigger(.all, backwards: backwards)  // steps whichever list is open
        case quitKey: return .quit
        case Int64(kVK_LeftArrow): return .move(.left)
        case Int64(kVK_RightArrow): return .move(.right)
        case Int64(kVK_UpArrow): return .move(.up)
        case Int64(kVK_DownArrow): return .move(.down)
        case Int64(kVK_Escape): return .cancel
        case Int64(kVK_Return), Int64(kVK_ANSI_KeypadEnter): return .expand(members: 0)  // the count is filled in under the lock
        default: return nil
        }
    }

    /// The entries for a new session, capped to what fits on the display with the mouse.
    private func build(_ mode: SwitcherKeys.Mode) -> (entries: [[SwitchableWindow]], columns: Int, capacity: Int, currentFirst: Bool, display: CGDirectDisplayID) {
        let windows = SwitchableWindow.all()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // The window the user is in counts as used last, even if its focus was never reported.
        let pick = lock.withLock { lastPick.flatMap { ProcessInfo.processInfo.systemUptime - $0.at < 1 ? $0.window : nil } }
        // If the front app does not say, its frontmost window on screen is the one the user is in.
        let current = pick ?? front.flatMap(SwitchableWindow.focusedNumber) ?? windows.first { $0.pid == front && $0.visible }?.number
        var (recent, groups, tiles) = lock.withLock { (recentSnapshot, groupsSnapshot, tilesSnapshot) }
        if let current {
            recent.focus(current)
            lock.withLock { recentSnapshot.focus(current) }
            DispatchQueue.main.async { [weak self] in self?.noteUse(current) }
        }
        let pool = mode == .sameApp ? windows.filter { $0.pid == front } : windows
        let byNumber = Dictionary(pool.map { ($0.number, $0) }) { first, _ in first }
        // A member counts while it is in view and still where Rectangle tiled it; only the list of all
        // windows shows groups.
        let tiled = Set(pool.filter { window in
            window.visible && tiles[window.number].map { TiledWindowGroup.sameTile($0, window.frame) } == true
        }.map(\.number))
        groups = mode == .all ? groups.map { $0.intersection(tiled) } : []
        let display = Self.displayWithMouse()
        let bounds = CGDisplayBounds(display)
        // Leaves room for the menu bar and the Dock, which only AppKit knows on the main thread.
        let grid = switcherGrid(area: CGSize(width: bounds.width * 0.9, height: bounds.height * 0.8 - SwitcherPanel.titleHeight),
                                tile: SwitcherPanel.tileSize, padding: SwitcherPanel.padding, spacing: SwitcherPanel.spacing)
        let entries = switcherEntries(recent.ordered(pool.map(\.number)), groups: groups)
            .prefix(grid.columns * grid.rows)
            .map { entry in entry.members.map { byNumber[$0]! } }
        let currentFirst = entries.first?.contains { $0.number == current } ?? false
        return (entries, grid.columns, grid.columns * grid.rows, currentFirst, display)
    }

    // MARK: Either thread

    /// Applies a key to the session and captures what the main thread must do.
    private func perform(_ input: SwitcherKeys.Input) -> Reaction? {
        lock.withLock { performLocked(input) }
    }

    /// `perform` with the lock already held: a session's opening and its queued keys must apply as one step.
    private func performLocked(_ input: SwitcherKeys.Input) -> Reaction? {
        var input = input
        let selected = keys.selection
        if case .expand = input {
            // Enter opens only a group, and only from the full list.
            input = .expand(members: openGroup == nil && entries.indices.contains(selected) ? entries[selected].count : 1)
        }
        switch keys.handle(input, count: openGroup?.count ?? entries.count, columns: columns) {
        case .selected(let selection):
            return .select(selection)
        case .expanded(let selection):
            openGroup = entries[selected]
            return .show(entries: openGroup!.map { [$0] }, group: openGroup, selection: selection, columns: columns, display: display)
        case .collapsed(let selection):
            openGroup = nil
            return .show(entries: entries, group: nil, selection: selection, columns: columns, display: display)
        case .picked(let selection):
            let members = entries[selection]
            remember(pick: members[0])
            return .pick(members)
        case .pickedMember(let selection):
            let window = openGroup![selection]
            remember(pick: window)
            return .pickAlone(window)
        case .quit(let selection):
            // A group quits all its apps; inside an opened group, only the selected window's app.
            let windows = openGroup.map { [$0[selection]] } ?? entries[selection]
            return .quit(Set(windows.map(\.pid)))
        case .cancelled:
            entries = []
            openGroup = nil
            return .close
        case .started, .ignored:
            return nil
        }
    }

    /// Under the lock: a quick second Command-Tab must already see this pick.
    private func remember(pick window: SwitchableWindow) {
        recentSnapshot.focus(window.number)
        lastPick = (window.number, ProcessInfo.processInfo.systemUptime)
        entries = []
        openGroup = nil
    }

    private func react(_ reaction: Reaction?) {
        guard let reaction else { return }
        DispatchQueue.main.async { [self] in
            switch reaction {
            case .start(let session, let entries, let selection, let columns, let display):
                let quitting = lock.withLock { self.quitting }
                panel.arrange(entries.map { panelEntry($0, quitting: quitting) }, columns: columns, on: display)
                panel.select(selection)
                // A quick tap switches without the panel flashing up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in present(session, entries) }
                watchForRelease()
                watchForNewWindows()
                forgetClosedWindows()
            case .show(let entries, let group, let selection, let columns, let display):
                let visible = panel.isVisible
                let quitting = lock.withLock { self.quitting }
                panel.arrange(panelEntries(entries, group: group, quitting: quitting), columns: columns, on: display)
                panel.select(selection)
                if visible { panel.present() }
            case .select(let selection):
                panel.select(selection)
            case .pickAlone(let window):
                panel.dismiss()
                noteUse(window.number)
                onPickedAlone?(window.number)
                window.focus()
            case .pick(let members):
                panel.dismiss()
                noteUse(members[0].number)
                // A group's other windows come forward at once, without waiting for the activation.
                members[0].focus(with: Array(members.dropFirst()))
            case .quit(let apps):
                // Many apps take a second or two to quit, and some ask about unsaved work first. Their
                // windows fade at once and leave the list once the app has quit (appTerminated); an app
                // still running after a few seconds is not quitting after all, and comes back to normal.
                apps.forEach { NSRunningApplication(processIdentifier: $0)?.terminate() }
                lock.withLock { quitting.formUnion(apps) }
                showCurrentLevel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                    lock.withLock { quitting.subtract(apps) }
                    showCurrentLevel()
                }
            case .close:
                panel.dismiss()
            }
        }
    }

    // MARK: Main thread

    /// An app quit: while the switcher is open its windows leave the list, and the selection stays on
    /// the entry it was on, or the one after it.
    private func appTerminated(_ pid: pid_t) {
        let reaction: Reaction? = lock.withLock {
            quitting.remove(pid)
            guard keys.isActive, entries.contains(where: { $0.contains { $0.pid == pid } }) else { return nil }
            let shown = shownEntries
            keys.remove(shown.indices.filter { shown[$0].allSatisfy { $0.pid == pid } }, from: shown.count)
            entries = entries.map { $0.filter { $0.pid != pid } }.filter { !$0.isEmpty }
            openGroup = openGroup.map { $0.filter { $0.pid != pid } }
            let level = shownEntries
            guard !level.isEmpty else {
                _ = keys.handle(.cancel, count: 0)
                entries = []
                openGroup = nil
                return .close
            }
            return .show(entries: level, group: openGroup, selection: keys.selection, columns: columns, display: display)
        }
        react(reaction)
    }

    /// Checks the modifiers while a session is open: a release can go by the tap unseen, while macOS had it
    /// switched off or while a password field hides keys, and the session must still end.
    private func watchForRelease() {
        releaseCheck?.invalidate()
        releaseCheck = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self, lock.withLock({ self.keys.isActive }) else { return timer.invalidate() }
            releaseIfLetGo(CGEventSource.flagsState(.combinedSessionState))
        }
        RunLoop.main.add(releaseCheck!, forMode: .common)
    }

    /// While a session is open, windows that appear, such as the first window of an app just launched, join
    /// the list in front: it was built before they were there.
    private func watchForNewWindows() {
        seenOnScreen = Set(Self.onScreenWindows().map(\.number))
        noticed = [:]
        arrivalCheck?.invalidate()
        arrivalCheck = Timer(timeInterval: 0.2, repeats: true) { [weak self] timer in
            guard let self, lock.withLock({ self.keys.isActive && self.keys.mode == .all }) else { return timer.invalidate() }
            let arrived = Self.onScreenWindows().filter { !self.seenOnScreen.contains($0.number) }
            guard !arrived.isEmpty, !lookingUp else { return }
            lookingUp = true
            builder.async { [self] in
                let listed = SwitchableWindow.all(of: Set(arrived.map(\.pid))).filter { window in arrived.contains { $0.number == window.number } }
                DispatchQueue.main.async { [self] in
                    // A window not listed may belong to an app not ready yet: it is looked at again for a
                    // second, then taken for one the switcher does not show, such as a palette.
                    self.lookingUp = false
                    let now = ProcessInfo.processInfo.systemUptime
                    for window in arrived where self.noticed[window.number] == nil { self.noticed[window.number] = now }
                    self.seenOnScreen.formUnion(listed.map(\.number))
                    self.seenOnScreen.formUnion(arrived.filter { now - self.noticed[$0.number]! > 1 }.map(\.number))
                    self.add(listed)
                }
            }
        }
        RunLoop.main.add(arrivalCheck!, forMode: .common)
    }

    /// Puts windows in front of the open list; the selection stays on its entry.
    private func add(_ windows: [SwitchableWindow]) {
        let reaction: Reaction? = lock.withLock {
            let known = Set(entries.joined().map(\.number))
            let new = windows.filter { !known.contains($0.number) }
            guard keys.isActive, keys.mode == .all, !new.isEmpty else { return nil }
            entries = Array((new.map { [$0] } + entries).prefix(capacity))
            keys.insertInFront(new.count, count: entries.count)
            guard openGroup == nil else { return nil }
            return .show(entries: entries, group: nil, selection: keys.selection, columns: columns, display: display)
        }
        react(reaction)
        SwitcherThumbnails.refresh(windows.filter(\.visible).map { ($0.number, $0.frame) }, maxPoints: SwitcherPanel.thumbnailBox) { [weak self] number in
            self?.panel.refresh(number)
        }
    }

    /// Pictures taken ahead, so the switcher rarely shows an icon: the window just left, which the user may
    /// have changed, and every window on screen without a picture yet.
    private func pictureAhead(left: CGWindowID?) {
        guard tap != nil else { return }
        let wanted = Self.onScreenWindows().filter { $0.number == left || SwitcherThumbnails.images[$0.number] == nil }
        SwitcherThumbnails.refresh(wanted.map { ($0.number, $0.frame) }, maxPoints: SwitcherPanel.thumbnailBox) { [weak self] number in
            self?.panel.refresh(number)
        }
    }

    /// Other apps' normal windows on screen, as the window server lists them.
    private static func onScreenWindows() -> [(number: CGWindowID, pid: pid_t, frame: CGRect)] {
        let own = ProcessInfo.processInfo.processIdentifier
        return (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { info in
                guard info[kCGWindowLayer as String] as? Int == 0,
                      let number = info[kCGWindowNumber as String] as? CGWindowID,
                      let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                      let bounds = info[kCGWindowBounds as String] as? [String: Any],
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
                return (number, pid, frame)
            }
    }

    /// Password fields hide keys from the tap but not from hot keys registered with macOS. Command-Tab and
    /// Shift-Command-Tab are registered too; they act only while keys are hidden, otherwise the tap already
    /// has them. MASShortcut handles hot keys on the same target, so only this signature's are taken.
    private func registerHotKeys() {
        if !hotKeyHandlerInstalled {
            var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard id.signature == WindowSwitcher.hotKeySignature else { return OSStatus(eventNotHandledErr) }
                WindowSwitcher.shared.hotKeyPressed(backwards: id.id == 2)
                return noErr
            }, 1, &pressed, nil, nil)
            hotKeyHandlerInstalled = true
        }
        for (id, modifiers) in [(UInt32(1), cmdKey), (UInt32(2), cmdKey | shiftKey)] {
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(kVK_Tab), UInt32(modifiers), EventHotKeyID(signature: Self.hotKeySignature, id: id),
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                hotKeys.append(ref)
            }
        }
    }

    private func hotKeyPressed(backwards: Bool) {
        guard IsSecureEventInputEnabled() else { return }
        trigger(.trigger(.all, backwards: backwards))
    }

    /// Redraws the list now shown, for example after its entries started or stopped quitting.
    private func showCurrentLevel() {
        react(lock.withLock {
            guard keys.isActive else { return nil }
            return .show(entries: shownEntries, group: openGroup, selection: keys.selection, columns: columns, display: display)
        })
    }

    private func present(_ session: Int, _ entries: [[SwitchableWindow]]) {
        guard lock.withLock({ keys.isActive && self.session == session }) else { return }
        panel.present()
        let shown = entries.flatMap { $0 }.filter(\.visible).map { ($0.number, $0.frame) }
        SwitcherThumbnails.refresh(shown, maxPoints: SwitcherPanel.thumbnailBox) { [weak self] number in
            self?.panel.refresh(number)
        }
    }

    /// Inside an opened group each tile stands for one window, but draws the whole group, so every member
    /// keeps its size and place: a quarter never looks larger than a half.
    private func panelEntries(_ entries: [[SwitchableWindow]], group: [SwitchableWindow]?, quitting: Set<pid_t>) -> [SwitcherPanelEntry] {
        guard let group else { return entries.map { panelEntry($0, quitting: quitting) } }
        let byNumber = Dictionary(group.map { ($0.number, $0) }) { first, _ in first }
        return entries.map { entry in
            let drawn = memberTile(group.map(\.number), showing: entry[0].number).compactMap { byNumber[$0] }
            return panelEntry(drawn, quitting: quitting, shown: entry[0])
        }
    }

    /// `shown`: the one window of `members` this tile stands for; the others are drawn faded.
    private func panelEntry(_ members: [SwitchableWindow], quitting: Set<pid_t>, shown: SwitchableWindow? = nil) -> SwitcherPanelEntry {
        let named = shown.map { [$0] } ?? members
        let apps = named.map { NSRunningApplication(processIdentifier: $0.pid) }
        let names = apps.map { $0?.localizedName ?? "?" }
        let title = named.count == 1 ? (named[0].title.isEmpty ? names[0] : named[0].title) : switcherGroupTitle(names)
        var seen = Set<pid_t>()
        let icons = zip(named, apps).compactMap { member, app in seen.insert(member.pid).inserted ? app?.icon : nil }
        return SwitcherPanelEntry(title: title, icons: icons,
                                  windows: members.map { ($0.number, $0.frame, $0.visible, NSRunningApplication(processIdentifier: $0.pid)?.icon) },
                                  quitting: named.allSatisfy { quitting.contains($0.pid) }, shown: shown?.number)
    }

    /// Q is where the layout puts it: on a French keyboard, for example, where A is on a US one.
    private func updateQuitKey() {
        let quit = Int64((0..<128).first { Self.character(forKeyCode: $0) == "q" } ?? kVK_ANSI_Q)
        lock.withLock { quitKey = quit }
        if layoutObserver == nil {
            layoutObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
            ) { [weak self] _ in self?.updateQuitKey() }
        }
    }

    /// What a key types in the current layout without modifiers.
    private static func character(forKeyCode code: Int) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKeys: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        guard UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                             OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars) == noErr else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }

    /// The display the mouse is on, in the window server's coordinates.
    private static func displayWithMouse() -> CGDirectDisplayID {
        let mouse = CGEvent(source: nil)?.location ?? .zero
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        return CGGetDisplaysWithPoint(mouse, 1, &display, &count) == .success && count > 0 ? display : CGMainDisplayID()
    }
}

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    WindowSwitcher.shared.handle(type, event)
}

private extension UserDefaults {
    /// For observing the recorded shortcut; the key path's name must match the defaults key.
    @objc dynamic var windowSwitcherSameAppShortcut: Any? {
        object(forKey: WindowSwitcher.sameAppShortcutKey)
    }
}

/// The switcher turns off macOS's own shortcuts on the keys it uses, so a shortcut macOS already has,
/// such as Command-` for "Move focus to next window", may be recorded.
final class SwitcherShortcutValidator: MASShortcutValidator {
    override func isShortcutAlreadyTaken(bySystem shortcut: MASShortcut!, explanation: AutoreleasingUnsafeMutablePointer<NSString?>!) -> Bool {
        false
    }
}
