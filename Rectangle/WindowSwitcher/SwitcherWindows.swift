/// SwitcherWindows.swift

import Cocoa

/// Apps that recently let an Accessibility call time out: one hung app costs one timeout, not one per
/// look. Any thread.
final class BusyAppList {
    static let shared = BusyAppList()
    private let lock = NSLock()
    private var apps = BusyApps<pid_t>()

    func isBusy(_ pid: pid_t) -> Bool {
        lock.withLock { apps.isBusy(pid, at: ProcessInfo.processInfo.systemUptime) }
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
        let frontToBack = onScreen.filter { $0[kCGWindowLayer as String] as? Int == 0 }
            .compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
        let depth = Dictionary(frontToBack.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        // An app reports a native tab in the background as a window of its own, which the window server
        // does not list; only windows it knows are real ones, so a hidden tabbed app is not listed per tab.
        let known = Set((CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? [])
            .compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        let windows = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            .filter { apps?.contains($0.processIdentifier) ?? true }
            .flatMap { app in standardWindows(of: app, onScreen: depth, known: known) }
        return windows.filter(\.visible).sorted { (depth[$0.number] ?? .max) < (depth[$1.number] ?? .max) }
            + windows.filter { !$0.visible }
    }

    private static func standardWindows(of app: NSRunningApplication, onScreen depth: [CGWindowID: Int],
                                        known: Set<CGWindowID>) -> [SwitchableWindow] {
        let pid = app.processIdentifier
        // Read once: this runs off the main thread, where AppKit may change it between two reads.
        let hidden = app.isHidden
        let launched = app.launchDate
        return axWindows(of: pid, launched: launched).compactMap { window in
            guard !BusyAppList.shared.isBusy(pid) else { return nil }
            var subrole: AnyObject?
            let result = AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole)
            if result == .cannotComplete { BusyAppList.shared.record(pid, result, launched: launched) }
            guard window.getValue(.role) as? String == kAXWindowRole,
                  [kAXStandardWindowSubrole, kAXDialogSubrole].contains(subrole as? String),
                  let number = window.getWindowId(), number != 0 else { return nil }
            let element = AccessibilityElement(window)
            let frame = element.frame
            guard !frame.isNull else { return nil }
            // On screen wins: right after a restore from the Dock an app still reports the window as
            // minimized for about half a second.
            let minimized = depth[number] == nil && window.getValue(.minimized) as? Bool == true
            guard depth[number] != nil || ((minimized || hidden) && known.contains(number)) else { return nil }
            return SwitchableWindow(number: number, element: element, pid: pid, frame: frame,
                                    title: element.title ?? "", minimized: minimized, appHidden: hidden)
        }
    }

    /// An app's windows, asking with a short timeout and skipping apps that recently did not answer.
    private static func axWindows(of pid: pid_t, launched: Date?) -> [AXUIElement] {
        guard !BusyAppList.shared.isBusy(pid) else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)  // the default wait is several seconds
        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        BusyAppList.shared.record(pid, result, launched: launched)
        let windows = value as? [AXUIElement] ?? []
        windows.forEach { AXUIElementSetMessagingTimeout($0, axTimeout) }  // windows do not inherit their app's timeout
        return windows
    }

    /// The window the front app has focused, asking with a short timeout: every keystroke on the system
    /// may be waiting for the answer.
    static func focusedNumber(of pid: pid_t) -> CGWindowID? {
        let app = AccessibilityElement(pid)
        app.setMessagingTimeout(axTimeout)
        guard let number = app.focusedWindowElement?.windowId, number != 0 else { return nil }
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
