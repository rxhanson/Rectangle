/// SwitcherWindows.swift

import Cocoa

/// Apps that recently let an Accessibility call time out: one hung app costs one timeout, not one per
/// look. Any thread.
final class BusyAppList {
    static let shared = BusyAppList()
    private let lock = NSLock()
    private var apps = BusyApps<pid_t>()

    func skips(_ pid: pid_t, showingWindow: Bool) -> Bool {
        lock.withLock { apps.skips(pid, at: ProcessInfo.processInfo.systemUptime, showingWindow: showingWindow) }
    }

    /// Records how an app answered; a timeout puts it on the list, an answer takes it off. `launched` is
    /// the app's launch date, nil if unknown: an app fails or times out until it is ready, which would hide
    /// its first window, so it is never put on the list during its first seconds.
    func record(_ pid: pid_t, _ result: AXError, launched: Date?) {
        let launching = launched.map { -$0.timeIntervalSinceNow < 10 } ?? false
        lock.withLock {
            if result == .cannotComplete, !launching {
                apps.markBusy(pid, at: ProcessInfo.processInfo.systemUptime)
            }
            if result == .success { apps.markResponsive(pid) }
        }
    }
}

/// A window the switcher can show and focus.
struct SwitchableWindow {
    static let axTimeout: Float = 0.25

    let number: CGWindowID
    let element: AccessibilityElement
    let pid: pid_t
    /// In the window server's coordinates, top-left origin.
    let frame: CGRect
    let title: String
    let minimized: Bool
    let appHidden: Bool
    /// On screen and not minimized: the window can be pictured and be part of a tiled group.
    var visible: Bool { !minimized && !appHidden }

    /// Windows of all regular apps on the current Space, front to back, followed by minimized windows and
    /// windows of hidden apps. Windows on other Spaces are left out: they are neither on screen nor
    /// minimized, and their apps are not hidden. `apps` limits the list to these apps' windows. Runs off the
    /// main thread: apps can be slow to answer.
    static func all(of apps: Set<pid_t>? = nil) -> [SwitchableWindow] {
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let normal = onScreen.filter { $0[kCGWindowLayer as String] as? Int == 0 }
        let frontToBack = normal.compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
        let depth = Dictionary(frontToBack.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        let showing = Set(normal.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
        let bounds = Dictionary(normal.compactMap { info -> (CGWindowID, CGRect)? in
            guard let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dictionary) else { return nil }
            return (number, rect)
        }) { first, _ in first }
        // An app reports a native tab in the background as a window of its own, which the window server
        // does not list; only windows it knows are real ones, so a hidden tabbed app is not listed per tab.
        let known = Set((CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        let windows = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            .filter { apps?.contains($0.processIdentifier) ?? true }
            .flatMap { app in
                standardWindows(of: app, showing: showing.contains(app.processIdentifier), onScreen: depth,
                                bounds: bounds, known: known)
            }
        return windows.filter(\.visible).sorted { (depth[$0.number] ?? .max) < (depth[$1.number] ?? .max) }
            + windows.filter { !$0.visible }
    }

    private static func standardWindows(of app: NSRunningApplication, showing: Bool,
                                        onScreen depth: [CGWindowID: Int], bounds: [CGWindowID: CGRect],
                                        known: Set<CGWindowID>) -> [SwitchableWindow] {
        let pid = app.processIdentifier
        // Read once: this runs off the main thread, where AppKit may change it between two reads.
        let hidden = app.isHidden
        let launched = app.launchDate
        guard let windows = axWindows(of: pid, launched: launched, showingWindow: showing) else { return [] }
        // Only this look's own timeout stops it, not a busy mark another thread sets meanwhile. A window
        // whose role timed out is still listed, with the window server's frame, and the app's later
        // windows are not.
        var stalled = false
        let listed = windows.compactMap { window -> SwitchableWindow? in
            guard !stalled else { return nil }
            // Before the app is asked anything else: once it stalls, this may not arrive either.
            let number = window.getWindowId()
            let (subroleResult, subrole) = attribute(.subrole, of: window, pid: pid, launched: launched)
            guard subroleResult != .cannotComplete else {
                stalled = true
                return nil
            }
            let (roleResult, role) = attribute(.role, of: window, pid: pid, launched: launched)
            stalled = roleResult == .cannotComplete
            let element = AccessibilityElement(window)
            let axFrame = stalled ? CGRect.null : element.frame
            guard stalled || role as? String == kAXWindowRole,
                  [kAXStandardWindowSubrole, kAXDialogSubrole].contains(subrole as? String),
                  let number, number != 0,
                  let frame = axFrame.isNull ? bounds[number] : axFrame else { return nil }
            // On screen wins: right after a restore from the Dock an app still reports the window as
            // minimized for about half a second.
            let minimized = depth[number] == nil && !stalled && window.getValue(.minimized) as? Bool == true
            guard depth[number] != nil || ((minimized || hidden) && known.contains(number)) else { return nil }
            return SwitchableWindow(number: number, element: element, pid: pid, frame: frame,
                                    title: stalled || axFrame.isNull ? "" : element.title ?? "",
                                    minimized: minimized, appHidden: hidden)
        }
        // Only a look that got every answer takes the app off the list: had the window list's answer done
        // it, an app that answers that but not its windows' questions would never be skipped.
        if !stalled { BusyAppList.shared.record(pid, .success, launched: launched) }
        return listed
    }

    /// One attribute of a window with how its app answered; a timeout puts the app on the busy list.
    private static func attribute(_ name: NSAccessibility.Attribute, of window: AXUIElement, pid: pid_t,
                                  launched: Date?) -> (AXError, AnyObject?) {
        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(window, name.rawValue as CFString, &value)
        if result == .cannotComplete { BusyAppList.shared.record(pid, result, launched: launched) }
        return (result, value)
    }

    /// An app's windows, asking with a short timeout and skipping apps that recently did not answer, unless
    /// the app is `showingWindow` on screen. Nil if skipped or the app did not answer.
    private static func axWindows(of pid: pid_t, launched: Date?, showingWindow: Bool) -> [AXUIElement]? {
        guard !BusyAppList.shared.skips(pid, showingWindow: showingWindow) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)  // the default wait is several seconds
        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        guard result == .success else {
            BusyAppList.shared.record(pid, result, launched: launched)
            return nil
        }
        let windows = value as? [AXUIElement] ?? []
        windows.forEach { AXUIElementSetMessagingTimeout($0, axTimeout) }  // windows do not inherit their app's timeout
        return windows
    }

    /// The window the front app has focused, asking once with a short timeout and skipping an app that
    /// recently did not answer: every keystroke on the system may be waiting for the answer.
    static func focusedNumber(of pid: pid_t) -> CGWindowID? {
        guard !BusyAppList.shared.skips(pid, showingWindow: false) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
        // Only a timeout counts: like the window list, this answer says nothing about the window's own.
        guard result == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            BusyAppList.shared.record(pid, result, launched: NSRunningApplication(processIdentifier: pid)?.launchDate)
            return nil
        }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, axTimeout)
        guard let number = window.getWindowId(), number != 0 else { return nil }
        return number
    }

    /// Brings this window to the front and gives it focus: unhides its app, restores it if minimized,
    /// raises it and makes its app frontmost. `partners`, the other windows of its tiled group, are raised
    /// after that, so the app's other windows cannot cover them, and this window is put back on top last.
    func focus(with partners: [SwitchableWindow] = []) {
        Self.focusQueue.async { [self] in
            let app = NSRunningApplication(processIdentifier: pid)
            if appHidden { app?.unhide() }
            if minimized { element.axElement.setValue(.minimized, false) }
            element.axElement.setValue(.main, true)
            element.raise()
            // Frontmost through Accessibility works for a background app like Rectangle, where macOS may
            // refuse a plain activation request; the request stays as a fallback.
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, Self.axTimeout)
            if AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
                DispatchQueue.main.async { app?.activate() }
            }
            guard !partners.isEmpty else { return }
            raise(partners)
            // When the app finishes coming forward, macOS brings its other windows along, which can cover a
            // partner again; once it is active the partners go back on top.
            let deadline = Date().addingTimeInterval(0.5)
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            raise(partners)
        }
    }

    /// A raise lifts a window of an app in the background without making that app active.
    private func raise(_ partners: [SwitchableWindow]) {
        partners.forEach { $0.element.raise() }
        element.raise()
        element.axElement.setValue(.main, true)
    }

    private static let focusQueue = DispatchQueue(label: "WindowSwitcher.focus", qos: .userInteractive)
}
