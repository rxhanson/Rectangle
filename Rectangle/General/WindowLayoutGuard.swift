// WindowLayoutGuard.swift
// Rectangle

import Cocoa


/// Remembers where every on-screen window sits on demand and puts drifted
/// windows back on their original displays later.
///
/// Use "Remember Window Layout" before sleeping the displays and "Restore
/// Window Layout" after they come back. macOS only does its best to relocate
/// windows when a disconnected display (an HDMI monitor entering power-save,
/// for example) reconnects; this guard keeps a manual safety net instead of
/// guessing when displays sleep and wake.
final class WindowLayoutGuard {

    /// A lightweight description of where a window currently is. Used for
    /// plan evaluation without holding on to AccessibilityElements.
    struct CurrentWindowFrame {
        var windowId: CGWindowID?
        var pid: pid_t
        var title: String?
        var frame: CGRect

        init(windowId: CGWindowID?, pid: pid_t, title: String?, frame: CGRect) {
            self.windowId = windowId
            self.pid = pid
            self.title = title
            self.frame = frame
        }

        init(from element: AccessibilityElement) {
            self.init(windowId: element.windowId, pid: element.pid ?? 0,
                      title: element.title, frame: element.frame)
        }
    }

    /// A window position saved before the display configuration changed.
    struct SavedWindowLayout: Equatable {
        var windowId: CGWindowID?
        var pid: pid_t
        var title: String?
        var screenName: String
        var frame: CGRect
    }

    /// Two frames count as "already in place" when every edge is within this
    /// many points.
    static let frameTolerance: CGFloat = 2.0

    private var saved: [SavedWindowLayout] = []

    var hasSavedLayout: Bool { !saved.isEmpty }

    /// When the user last clicked "Remember Window Layout", for the menu
    /// timestamp. Nil once no layout is remembered anymore.
    private(set) var rememberedAt: Date?

    // MARK: - Menu actions

    /// Records the current position of every on-screen window, replacing any
    /// previous snapshot. Call before putting the displays to sleep.
    func remember() {
        let screenDetection = ScreenDetection()
        saved = AccessibilityElement.getAllWindowElements().compactMap { element -> SavedWindowLayout? in
            guard let windowId = element.windowId,
                  let pid = element.pid,
                  !element.frame.isNull,
                  let screen = screenDetection.detectScreens(using: element)?.currentScreen else { return nil }
            return SavedWindowLayout(windowId: windowId, pid: pid, title: element.title,
                                     screenName: screen.localizedName, frame: element.frame)
        }
        NSLog("Rectangle guard: remember \(saved.count) windows")
        rememberedAt = saved.isEmpty ? nil : Date()
    }

    /// Puts remembered windows back on their displays: the display must be
    /// available, the window must still exist, and it must not already be
    /// within tolerance of its saved frame. Windows on displays that are
    /// still missing stay remembered for a later attempt.
    func restore() {
        guard hasSavedLayout else {
            NSLog("Rectangle guard: restore nothing remembered")
            return
        }
        let elements = AccessibilityElement.getAllWindowElements()
        let current = elements.map { CurrentWindowFrame(from: $0) }
        let availableScreens = Set(NSScreen.screens.map(\.localizedName))
        let plan = Self.planRestore(saved: saved, current: current, availableScreens: availableScreens)
        NSLog("Rectangle guard: restore \(plan.count) of \(saved.count) saved, screens: \(availableScreens.sorted().joined(separator: ","))")

        for entry in plan {
            guard let element = elements.first(where: { Self.matches($0, with: entry) }),
                  let screen = NSScreen.screens.first(where: { $0.localizedName == entry.screenName }) else { continue }
            NSLog("Rectangle guard: restoring pid \(entry.pid) title \(entry.title ?? "") to \(entry.screenName)")
            element.setFrame(Self.constrained(entry.frame, to: screen.adjustedVisibleFrame().screenFlipped))
        }

        saved = saved.filter { !availableScreens.contains($0.screenName) }
        if saved.isEmpty { rememberedAt = nil }
    }

    // MARK: - Pure plan logic

    /// Finds the AX element that belongs to a saved layout, by window id
    /// first and pid plus title as a fallback for windows whose id changed
    /// across the disconnect.
    static func matches(_ element: AccessibilityElement, with entry: SavedWindowLayout) -> Bool {
        if let savedId = entry.windowId, let elementId = element.windowId {
            return savedId == elementId
        }
        return element.pid == entry.pid && (element.title ?? "") == (entry.title ?? "")
    }

    /// Finds the snapshot of the window that belongs to a saved layout: by
    /// window id first, with pid plus title as a fallback for windows whose
    /// id changed across the disconnect.
    static func currentFrame(for entry: SavedWindowLayout, in current: [CurrentWindowFrame]) -> CurrentWindowFrame? {
        if let savedId = entry.windowId,
           let byId = current.first(where: { $0.windowId == savedId }) {
            return byId
        }
        return current.first(where: { $0.pid == entry.pid && ($0.title ?? "") == (entry.title ?? "") })
    }

    /// Decides which saved windows to put back: the display must be available
    /// again, the window must still exist, and it must not already be within
    /// `frameTolerance` of its saved frame.
    static func planRestore(saved: [SavedWindowLayout],
                            current: [CurrentWindowFrame],
                            availableScreens: Set<String>,
                            tolerance: CGFloat = frameTolerance) -> [SavedWindowLayout] {
        saved.filter { entry in
            guard availableScreens.contains(entry.screenName) else { return false }
            guard let match = currentFrame(for: entry, in: current) else { return false }
            return !framesMatch(entry.frame, match.frame, tolerance: tolerance)
        }
    }

    private static func framesMatch(_ first: CGRect, _ second: CGRect, tolerance: CGFloat) -> Bool {
        return abs(first.minX - second.minX) <= tolerance
            && abs(first.minY - second.minY) <= tolerance
            && abs(first.width - second.width) <= tolerance
            && abs(first.height - second.height) <= tolerance
    }

    /// Keeps a saved origin inside the display so a reconnecting display
    /// whose size changed slightly cannot leave a window half off-screen.
    static func constrained(_ frame: CGRect, to screenFrame: CGRect) -> CGRect {
        var result = frame
        if result.minX < screenFrame.minX { result.origin.x = screenFrame.minX }
        if result.minY < screenFrame.minY { result.origin.y = screenFrame.minY }
        if result.maxX > screenFrame.maxX { result.origin.x = screenFrame.maxX - result.width }
        if result.maxY > screenFrame.maxY { result.origin.y = screenFrame.maxY - result.height }
        return result
    }
}