import Cocoa

final class WindowDividerAXWindow: AccessibilityElement {
    private let id: CGWindowID

    init(_ element: AXUIElement, messagingTimeout: Float = 0.05, windowID: CGWindowID) {
        id = windowID
        super.init(element)
        setMessagingTimeout(messagingTimeout)
    }

    override var windowId: CGWindowID? { id }

    func writePosition(_ position: CGPoint) -> AXError {
        var position = position
        guard let value = AXValueCreate(.cgPoint, &position) else { return .failure }
        return AXUIElementSetAttributeValue(axElement, kAXPositionAttribute as CFString, value)
    }

    func writeSize(_ size: CGSize) -> AXError {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return .failure }
        return AXUIElementSetAttributeValue(axElement, kAXSizeAttribute as CFString, value)
    }
}

struct WindowDividerPreparedPair {
    struct Input {
        let id: CGWindowID
        let pid: pid_t
        let bundle: String?
        init(id: CGWindowID, pid: pid_t) {
            self.id = id
            self.pid = pid
            bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    }
    struct Window {
        let input: Input
        let element: AXUIElement
        let minimum: CGSize?
    }
    let left: Window
    let right: Window

    init?(left: Input, right: Input) {
        guard let l = Self.read(left), let r = Self.read(right) else { return nil }
        self.left = l; self.right = r
    }

    static func read(_ input: Input) -> Window? {
        let reader = AccessibilityReadBatch(budget: 0.2)
        guard let windows = reader.value(AXUIElementCreateApplication(input.pid), kAXWindowsAttribute) as? [AXUIElement],
              let element = windows.first(where: { reader.windowID($0) == input.id }),
              reader.value(element, kAXRoleAttribute) as? String == kAXWindowRole,
              reader.value(element, kAXSubroleAttribute) as? String != kAXSystemDialogSubrole,
              reader.value(element, kAXMinimizedAttribute) as? Bool != true,
              reader.settable(element, kAXSizeAttribute) == true else { return nil }
        let minimum: CGSize? = reader.wrapped(element, "AXMinSize", type: .cgSize)
            ?? reader.wrapped(element, "AXMinimumSize", type: .cgSize)
        guard reader.available else { return nil }
        return Window(input: input, element: element, minimum: minimum)
    }

    static func passiveCaptureOverlayIDs(in infos: [WindowInfo], at point: CGPoint?, ownedPIDs: Set<pid_t>) -> Set<CGWindowID> {
        guard let point else { return [] }
        let capturePIDs = Set(infos.filter { $0.isOnScreen && $0.frame.contains(point) }.compactMap { info in
            NSRunningApplication(processIdentifier: info.pid)?.bundleIdentifier == "com.apple.screencaptureui" ? info.pid : nil
        })
        guard !capturePIDs.isEmpty else { return [] }
        // Scope hit-testing to per-app AXUIElements so messaging timeouts never mutate the system-wide default.
        for candidate in capturePIDs.sorted() + ownedPIDs.sorted() {
            let application = AXUIElementCreateApplication(candidate)
            AXUIElementSetMessagingTimeout(application, 0.08)
            var hit: AXUIElement?
            var pid: pid_t = 0
            guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &hit) == .success,
                  let hit, AXUIElementGetPid(hit, &pid) == .success else { continue }
            return WindowDividerGeometry.passiveCaptureOverlayIDs(in: infos, at: point, hitPID: pid,
                ownedPIDs: ownedPIDs, capturePIDs: capturePIDs)
        }
        return []
    }

    func observedFrames() -> (left: CGRect?, right: CGRect?) {
        func observed(_ member: Window) -> CGRect? {
            guard let current = Self.read(member.input), CFEqual(current.element, member.element),
                  let server = WindowUtil.getWindowFrame(id: member.input.id) else { return nil }
            let frame = WindowDividerAXWindow(current.element, windowID: member.input.id).frame
            return WindowDividerGeometry.matches(frame, server, tolerance: 1) ? frame : nil
        }
        return (observed(left), observed(right))
    }

    func place(left originalLeft: CGRect, right originalRight: CGRect, axis: WindowDividerSplitAxis, divider: CGFloat,
               ignoring: Set<CGWindowID>, hoverFrame: CGRect, policy: EnhancedUI, assistive: Bool,
               operation: WindowDividerOperation) -> WindowDividerPlacement.Result? {
        let valid = { operation.isCurrent }
        guard valid() else { return nil }
        let infos = WindowUtil.getWindowList(all: false, forceRefresh: true)
        let passive = Self.passiveCaptureOverlayIDs(in: infos, at: CGEvent(source: nil)?.location,
            ownedPIDs: [left.input.pid, right.input.pid, getpid()])
        guard WindowDividerGeometry.unobscured(left: left.input.id, right: right.input.id,
            in: infos, near: hoverFrame, ignoring: ignoring.union(passive)),
              WindowDividerGeometry.matches(infos.first { $0.id == left.input.id && $0.pid == left.input.pid }?.frame ?? .null, originalLeft),
              WindowDividerGeometry.matches(infos.first { $0.id == right.input.id && $0.pid == right.input.pid }?.frame ?? .null, originalRight), valid() else { return nil }
        guard let fresh = WindowDividerPreparedPair(left: left.input, right: right.input),
              CFEqual(fresh.left.element, left.element), CFEqual(fresh.right.element, right.element),
              valid() else { return nil }
        let minimumLeft = WindowDividerGeometry.minimumExtent(reported: fresh.left.minimum, current: originalLeft.size, axis: axis)
        let minimumRight = WindowDividerGeometry.minimumExtent(reported: fresh.right.minimum, current: originalRight.size, axis: axis)
        let l = WindowDividerAXWindow(fresh.left.element, windowID: left.input.id)
        let r = WindowDividerAXWindow(fresh.right.element, windowID: right.input.id)
        guard WindowDividerGeometry.matches(l.frame, originalLeft), valid(),
              WindowDividerGeometry.matches(r.frame, originalRight), valid() else { return nil }
        var restores: [() -> Void] = []
        defer { restores.reversed().forEach { $0() } }
        var preparedPIDs = Set<pid_t>()
        for window in [left, right] where preparedPIDs.insert(window.input.pid).inserted {
            guard valid() else { return nil }
            let app = AXUIElementCreateApplication(window.input.pid)
            AXUIElementSetMessagingTimeout(app, 0.05)
            restores.append(policy.beginWindowAdjustment(bundleIdentifier: window.input.bundle,
                builtInAssistiveTechnologyEnabled: assistive,
                readEnhancedUI: {
                    var value: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &value) == .success else { return nil }
                    return value as? Bool
                }, writeEnhancedUI: { enabled in
                    _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString,
                        enabled ? kCFBooleanTrue : kCFBooleanFalse)
                }))
        }
        guard valid(), let placement = WindowDividerPlacement(left: originalLeft, right: originalRight,
            axis: axis, divider: divider, minimumLeft: minimumLeft, minimumRight: minimumRight,
            write: { isLeft, frame, attribute in
                guard valid() else { return false }
                let window = isLeft ? l : r
                let status = attribute == .size ? window.writeSize(frame.size) : window.writePosition(frame.origin)
                return status == .success
            }, read: { isLeft in valid() ? (isLeft ? l : r).frame : .null },
            acknowledged: { isLeft, expected in
                guard valid(), let actual = WindowUtil.getWindowFrame(id: isLeft ? left.input.id : right.input.id) else { return false }
                return WindowDividerGeometry.matches(actual, expected, tolerance: 1)
            }) else { return nil }
        return placement.settle(isCurrent: valid, shouldRollback: { operation.rollbackRequested })
    }
}
