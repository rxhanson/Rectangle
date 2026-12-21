/// TitleBarManager.swift

import Foundation

class TitleBarManager {
    private static let maxTitleBarInspectionHeight: CGFloat = 120
    private static let interactiveControlRoles: Set<String> = [
        kAXButtonRole as String,
        kAXPopUpButtonRole as String,
        kAXMenuButtonRole as String,
        kAXCheckBoxRole as String,
        kAXDisclosureTriangleRole as String,
        "AXSegmentedControl"
    ]
    private static let tabRoles: Set<String> = [
        kAXRadioButtonRole as String,
        "AXTab"
    ]

    private var eventMonitor: EventMonitor!
    private var lastEventNumber: Int?
    private let tabButtonPress = TitleBarTabButtonPress()

    init() {
        eventMonitor = PassiveEventMonitor(mask: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .keyDown], handler: handle)
        toggleListening()
        Notification.Name.windowTitleBar.onPost { notification in
            self.toggleListening()
        }
        Notification.Name.configImported.onPost { notification in
            self.toggleListening()
        }
    }
    
    private func toggleListening() {
        if WindowAction(rawValue: Defaults.doubleClickTitleBar.value - 1) != nil {
            if !eventMonitor.running { eventMonitor.start() }
        } else {
            tabButtonPress.stop()
            eventMonitor.stop()
        }
    }
    
    private func handle(_ event: NSEvent) {
        let location = event.cgEvent?.location ?? NSEvent.mouseLocation.screenFlipped
        let expectedWindow = TitleBarTabButtonPress.eventWindowID(for: event)
        tabButtonPress.handle(event) { [weak self] in
            self?.handleDoubleClick(event, at: location, expectedWindow: expectedWindow)
        }
    }

    private func handleDoubleClick(_ event: NSEvent, at location: CGPoint, expectedWindow: CGWindowID) {
        guard
            event.type == .leftMouseUp,
            event.clickCount == 2,
            event.eventNumber != lastEventNumber,
            TitleBarManager.systemSettingDisabled,
            let action = WindowAction(rawValue: Defaults.doubleClickTitleBar.value - 1),
            let element = AccessibilityElement(location)?.getSelfOrChildElementRecursively(location),
            let windowElement = element.windowElement,
            var titleBarFrame = windowElement.titleBarFrame
        else {
            return
        }
        if expectedWindow != 0, let actualWindow = windowElement.windowId, actualWindow != expectedWindow {
            return
        }
        lastEventNumber = event.eventNumber
        let isTitleBarSpacer = element.isTitleBarSpacer(in: titleBarFrame)
        
        var bundleIdentifier: String?
        if let pid = element.pid {
            bundleIdentifier = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
        
        if let toolbarFrame = windowElement.getChildElement(.toolbar)?.frame, toolbarFrame != .null {
            if let bundleIdentifier,
               let toolbarIgnoredIds = Defaults.doubleClickToolBarIgnoredApps.typedValue,
               toolbarIgnoredIds.contains(bundleIdentifier) {
               // don't add the toolbar frame to the title bar
            } else {
                titleBarFrame = titleBarFrame.union(toolbarFrame)
            }
        }
        guard
            titleBarFrame.contains(location),
            element.isWindow == true || element.isToolbar == true || element.isGroup == true || element.isTabGroup == true || element.isStaticText == true || isTitleBarSpacer,
            !Self.isInsideInteractiveControl(element.axElement, window: windowElement.windowId, at: location)
        else {
            return
        }
        if let bundleIdentifier,
           Self.isIgnored(bundleIdentifier: bundleIdentifier,
                          disabledApps: Defaults.disabledApps.typedValue,
                          titleBarIgnoredApps: Defaults.doubleClickTitleBarIgnoredApps.typedValue) {
            return
        }
        let historyAction = windowElement.windowId.flatMap { AppDelegate.windowHistory.lastRectangleActions[$0] }
        let resolvedAction = Self.resolveAction(action,
            restoreEnabled: Defaults.doubleClickTitleBarRestore.enabled != false,
            windowFrame: windowElement.logicalFrame,
            lastAction: historyAction)
        let clickedScreen = Self.screenForClick(at: location.screenFlipped, screens: NSScreen.screens)
        resolvedAction.postTitleBar(windowElement: windowElement, screen: clickedScreen)
    }

    static func hitTestApplication(window: CGWindowID) -> AXUIElement? {
        hitTestApplication(window: window, at: nil)
    }

    static func hitTestApplication(window: CGWindowID, at point: CGPoint?) -> AXUIElement? {
        guard window != 0,
              let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window) as? [[String: Any]],
              let info = windows.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window }),
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        if let point,
           let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
           let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
           !isWithinTitleBarInspectionBand(point: point, windowBounds: bounds) {
            return nil
        }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.05)
        return application
    }

    static func isWithinTitleBarInspectionBand(point: CGPoint, windowBounds: CGRect) -> Bool {
        !windowBounds.isNull
            && !windowBounds.isEmpty
            && windowBounds.contains(point)
            && (point.y - windowBounds.minY) <= maxTitleBarInspectionHeight
    }

    static func isInteractiveTitleBarRoleChain(_ rolesBeforeWindow: [String], hitsTab: Bool = false) -> Bool {
        guard !rolesBeforeWindow.contains("AXWebArea"),
              !rolesBeforeWindow.contains(kAXScrollAreaRole as String) else { return false }
        if hitsTab || rolesBeforeWindow.contains(where: { interactiveControlRoles.contains($0) }) {
            return true
        }
        return rolesBeforeWindow.contains(where: { tabRoles.contains($0) })
            && rolesBeforeWindow.contains(kAXTabGroupRole as String)
    }

    // Chrome can return a transparent AXGroup over the tabs. Its sibling
    // AXTabGroup also covers gaps, so only suppress a hit on an actual tab.
    static func hitsTabOverlay(_ element: AXUIElement, parent: AXUIElement, at point: CGPoint,
                               value: (AXUIElement, String) -> CFTypeRef?) -> Bool {
        guard let siblings = value(parent, kAXChildrenAttribute) as? [AXUIElement],
              siblings.count == 2, let group = siblings.first(where: { !CFEqual($0, element) }),
              value(group, kAXRoleAttribute) as? String == kAXTabGroupRole,
              let tabs = value(group, kAXChildrenAttribute) as? [AXUIElement], !tabs.isEmpty else { return false }
        func frame(_ index: Int) -> CGRect? {
            guard let raw = value(tabs[index], "AXFrame"), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var frame = CGRect.zero
            return AXValueGetValue(raw as! AXValue, .cgRect, &frame) ? frame : nil
        }
        // Tabs are in visual order, so search them rather than reading every frame.
        guard let first = frame(0), let last = tabs.count == 1 ? first : frame(tabs.count - 1) else { return false }
        let vertical = abs(last.midY - first.midY) > abs(last.midX - first.midX)
        let reversed = vertical ? last.midY < first.midY : last.midX < first.midX
        var low = 0, high = tabs.count - 1
        while low <= high {
            let mid = (low + high) / 2
            guard let tabFrame = mid == 0 ? first : mid == tabs.count - 1 ? last : frame(mid) else { return false }
            if tabFrame.contains(point) {
                return (value(tabs[mid], kAXRoleAttribute) as? String).map(tabRoles.contains) == true
            }
            let before = vertical ? point.y < tabFrame.minY : point.x < tabFrame.minX
            if before != reversed { high = mid - 1 } else { low = mid + 1 }
        }
        return false
    }

    static func isInsideInteractiveControl(_ element: AXUIElement, window: CGWindowID?,
                                           at point: CGPoint, click: TitleBarClickSequence.Click? = nil) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + (click == nil ? 0.04 : 0.08)
        func value(_ ax: AXUIElement, _ attribute: String) -> CFTypeRef? {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, click?.isCancelled != true else { return nil }
            AXUIElementSetMessagingTimeout(ax, Float(min(0.03, remaining)))
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(ax, attribute as CFString, &value) == .success ? value : nil
        }
        defer { AXUIElementSetMessagingTimeout(element, 0) }
        var node = element
        var roles: [String] = []
        var hitsTab = false
        for _ in 0..<12 {
            guard let role = value(node, kAXRoleAttribute) as? String else { return false }
            // Emacs exposes its standard window as a text field.
            if role == kAXWindowRole || (role == kAXTextFieldRole &&
                value(node, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole) {
                return isInteractiveTitleBarRoleChain(roles, hitsTab: hitsTab) && (window == nil || node.getWindowId() == window)
            }
            guard let parent = value(node, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            let ancestor = parent as! AXUIElement
            if roles.isEmpty, role == kAXGroupRole {
                hitsTab = hitsTabOverlay(node, parent: ancestor, at: point, value: value)
            }
            roles.append(role)
            node = ancestor
        }
        return false
    }

    static func screenForClick(at location: CGPoint, screens: [NSScreen]) -> NSScreen? {
        screens.first { $0.frame.contains(location) }
    }

    /// Apps ignored from the Rectangle menu get no title bar action either, like they get no shortcuts.
    static func isIgnored(bundleIdentifier: String, disabledApps: Set<String>?, titleBarIgnoredApps: [String]?) -> Bool {
        disabledApps?.contains(bundleIdentifier) == true
            || titleBarIgnoredApps?.contains(bundleIdentifier) == true
    }

    /// - Parameter windowFrame: The window's logical frame, since during an animation
    ///   the real window may not have reached its target
    static func resolveAction(_ action: WindowAction, restoreEnabled: Bool,
                              windowFrame: CGRect,
                              lastAction: RectangleAction?) -> WindowAction {
        guard restoreEnabled, windowFrame != .null,
              let lastAction, lastAction.action == action, lastAction.rect == windowFrame
        else { return action }
        return .restore
    }
}

extension TitleBarManager {
    static var systemSettingDisabled: Bool {
        UserDefaults(suiteName: ".GlobalPreferences")?.string(forKey: "AppleActionOnDoubleClick") == "None"
    }
}

/// Closing a tab can expose the title bar before mouse-up or during rapid click bursts.
/// Remember confirmed tab/control presses across short bursts so consecutive closes cannot trigger a title-bar double-click.
final class TitleBarTabButtonPress {
    private let worker: DispatchQueue
    private let applicationForClick: (CGWindowID, CGPoint) -> AXUIElement?
    private let hitTest: (AXUIElement, CGPoint, TitleBarClickSequence.Click) -> Bool
    private let sequence = TitleBarClickSequence()
    private var inFlightReads = 0

    init(worker: DispatchQueue = DispatchQueue(label: "com.knollsoft.Rectangle.titlebar-button", qos: .userInitiated, attributes: .concurrent),
         applicationForClick: @escaping (CGWindowID, CGPoint) -> AXUIElement? = TitleBarManager.hitTestApplication,
         hitTest: @escaping (AXUIElement, CGPoint, TitleBarClickSequence.Click) -> Bool = TitleBarTabButtonPress.hitTestControl) {
        self.worker = worker
        self.applicationForClick = applicationForClick
        self.hitTest = hitTest
    }

    static func eventWindowID(for event: NSEvent) -> CGWindowID {
        guard let cgEvent = event.cgEvent else { return 0 }
        let raw = cgEvent.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
        return CGWindowID(exactly: raw > 0 ? raw : cgEvent.getIntegerValueField(.mouseEventWindowUnderMousePointer)) ?? 0
    }

    func stop() {
        sequence.reset()
    }

    func handle(_ event: NSEvent, completion: @escaping () -> Void) {
        if event.type == .leftMouseDragged {
            if let cgEvent = event.cgEvent {
                sequence.mouseDragged(point: cgEvent.location)
            }
            return
        }
        guard event.type == .leftMouseDown || event.type == .leftMouseUp,
              let cgEvent = event.cgEvent else {
            sequence.reset()
            return
        }
        let window = Self.eventWindowID(for: event)
        let point = cgEvent.location
        let pressTime = event.timestamp
        if event.type == .leftMouseDown {
            sequence.mouseDown(window: window, point: point, time: pressTime,
                               count: event.clickCount, interval: NSEvent.doubleClickInterval)
            // Cap reads so a hung app can't tie up worker threads during rapid clicking.
            guard inFlightReads < 4, let click = sequence.beginRead() else { return }
            inFlightReads += 1
            worker.async { [weak self, applicationForClick, hitTest] in
                let positive: Bool
                if !click.isCancelled, let app = applicationForClick(window, point), !click.isCancelled {
                    positive = hitTest(app, point, click)
                } else {
                    positive = false
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.inFlightReads -= 1
                    self.sequence.endRead(click, positive: positive)
                }
            }
        } else if event.clickCount == 2 {
            if let pending = sequence.finish(window: window, completion: { veto in
                if !veto { completion() }
            }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.sequence.timeout(pending)
                }
            }
        }
    }

    private static func hitTestControl(_ application: AXUIElement, point: CGPoint, click: TitleBarClickSequence.Click) -> Bool {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &element) == .success,
              let element else { return false }
        return TitleBarManager.isInsideInteractiveControl(element, window: click.window, at: point, click: click)
    }
}

// Nearby presses share their outstanding AX reads even if macOS restarts clickCount.
// Only the latest double-click may act. A confirmed control stays suppressed until
// the pointer moves away, input is interrupted, or the double-click interval expires.
final class TitleBarClickSequence {
    final class Click {
        let window: CGWindowID
        var point: CGPoint
        var time: TimeInterval
        var pendingReads = 0
        var confirmed = false
        private let cancellationLock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            cancellationLock.lock()
            defer { cancellationLock.unlock() }
            return cancelled
        }

        func cancel() {
            cancellationLock.lock()
            cancelled = true
            cancellationLock.unlock()
        }

        init(window: CGWindowID, point: CGPoint, time: TimeInterval) {
            self.window = window
            self.point = point
            self.time = time
        }
    }

    private var click: Click?
    private var pending: (id: UUID, completion: (Bool) -> Void)?

    func reset() {
        click?.cancel()
        click = nil
        pending = nil
    }

    func mouseDown(window: CGWindowID, point: CGPoint, time: TimeInterval, count: Int, interval: TimeInterval) {
        pending = nil
        if let click, click.window == window, time >= click.time, time - click.time <= interval,
           hypot(point.x - click.point.x, point.y - click.point.y) <= 28 {
            click.point = point
            click.time = time
        } else {
            reset()
            if window != 0 && count != 2 {
                click = Click(window: window, point: point, time: time)
            }
        }
    }

    func mouseDragged(point: CGPoint) {
        if let click, hypot(point.x - click.point.x, point.y - click.point.y) > 6 {
            reset()
        }
    }

    func beginRead() -> Click? {
        guard let click, !click.confirmed else { return nil }
        click.pendingReads += 1
        return click
    }

    func endRead(_ click: Click, positive: Bool) {
        guard self.click === click else { return }
        click.pendingReads -= 1
        if positive {
            click.confirmed = true
            click.cancel()
        }
        if let pending, click.confirmed || click.pendingReads == 0 {
            self.pending = nil
            pending.completion(click.confirmed)
        }
    }

    @discardableResult
    func finish(window: CGWindowID, completion: @escaping (Bool) -> Void) -> UUID? {
        guard let click, click.window == window else {
            reset()
            completion(false)
            return nil
        }
        if click.confirmed || click.pendingReads == 0 {
            completion(click.confirmed)
            return nil
        }
        let id = UUID()
        pending = (id, completion)
        return id
    }

    func timeout(_ id: UUID) {
        guard let pending, pending.id == id else { return }
        reset()
        pending.completion(false)
    }
}
