import AppKit
import ApplicationServices

final class TrackpadWindowTargeter: @unchecked Sendable {
    final class Target: @unchecked Sendable {
        let window: AXUIElement
        let pid: pid_t
        let windowID: CGWindowID

        init(window: AXUIElement, pid: pid_t, windowID: CGWindowID) {
            self.window = window
            self.pid = pid
            self.windowID = windowID
        }
    }

    typealias PointerWindow = (id: CGWindowID, pid: pid_t)

    private let lock = NSLock()
    private let lookupQueue: DispatchQueue
    private let cursorLocation: @Sendable () -> CGPoint?
    private let ownerAtPoint: @MainActor @Sendable (CGPoint) -> PointerWindow?
    private let findWindow: @Sendable (CGPoint, PointerWindow, TimeInterval) -> Target?
    private let now: @Sendable () -> TimeInterval
    private var generation: UInt64 = 0
    private var inSession = false
    private var target: Target?
    private var lookupPending = false
    private var pendingAction: ((Target) -> Void)?
    private var pendingDeadline: TimeInterval = 0

    convenience init() {
        self.init(
            cursorLocation: { CGEvent(source: nil)?.location },
            ownerAtPoint: { Self.frontmostWindow(at: $0) },
            findWindow: { Self.window(at: $0, owner: $1, deadline: $2) }
        )
    }

    init(
        cursorLocation: @escaping @Sendable () -> CGPoint?,
        ownerAtPoint: @escaping @MainActor @Sendable (CGPoint) -> PointerWindow?,
        findWindow: @escaping @Sendable (CGPoint, PointerWindow, TimeInterval) -> Target?,
        lookupQueue: DispatchQueue = DispatchQueue(label: "com.rectangle.trackpad.window-lookup", qos: .userInteractive),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.cursorLocation = cursorLocation
        self.ownerAtPoint = ownerAtPoint
        self.findWindow = findWindow
        self.lookupQueue = lookupQueue
        self.now = now
    }

    func observeFrame(contactCount: Int) {
        lock.lock()
        if contactCount == 0 {
            // Preserve generation on lift when a recognized swipe is still awaiting its in-flight lookup.
            if pendingAction == nil { generation &+= 1 }
            inSession = false
            target = nil
            lock.unlock()
            return
        }
        guard contactCount >= 3, !inSession else {
            lock.unlock()
            return
        }
        inSession = true
        generation &+= 1
        pendingAction = nil
        let session = generation
        let cursor = cursorLocation()
        let deadline = now() + 0.10
        lookupPending = true
        lock.unlock()

        if Thread.isMainThread {
            MainActor.assumeIsolated { prepareLookup(at: cursor, session: session, deadline: deadline) }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.prepareLookup(at: cursor, session: session, deadline: deadline)
            }
        }
    }

    private func canLookUp(_ session: UInt64, deadline: TimeInterval) -> Bool {
        lock.withLock {
            let time = now()
            return generation == session && time <= deadline
                && (inSession || pendingAction != nil && time <= pendingDeadline)
        }
    }

    @MainActor
    private func prepareLookup(at cursor: CGPoint?, session: UInt64, deadline: TimeInterval) {
        guard canLookUp(session, deadline: deadline), let cursor, let owner = ownerAtPoint(cursor) else {
            finishLookup(nil, session: session, deadline: deadline)
            return
        }
        lookupQueue.async { [weak self] in
            guard let self else { return }
            let found = self.canLookUp(session, deadline: deadline) ? self.findWindow(cursor, owner, deadline) : nil
            self.finishLookup(found, session: session, deadline: deadline)
        }
    }

    private func finishLookup(_ found: Target?, session: UInt64, deadline: TimeInterval) {
        let delivery: (Target, (Target) -> Void)? = lock.withLock {
            guard generation == session else { return nil }
            let time = now()
            let selected = time <= deadline ? found : nil
            target = inSession ? selected : nil
            lookupPending = false
            let action = time <= pendingDeadline ? pendingAction : nil
            pendingAction = nil
            guard let selected, let action else { return nil }
            return (selected, action)
        }
        if let (selected, action) = delivery { action(selected) }
    }

    func withPreparedWindow(_ action: @escaping (Target) -> Void) {
        let selected: Target? = lock.withLock {
            guard inSession else { return nil }
            if target == nil, lookupPending {
                pendingAction = action
                pendingDeadline = now() + 0.040
            }
            return target
        }
        if let selected { action(selected) }
    }

    func reset() {
        lock.withLock {
            generation &+= 1
            inSession = false
            target = nil
            pendingAction = nil
        }
    }

    @MainActor
    private static func frontmostWindow(at point: CGPoint) -> PointerWindow? {
        let location = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - point.y)
        let number = NSWindow.windowNumber(at: location, belowWindowWithWindowNumber: 0)
        guard let id = CGWindowID(exactly: number), id != kCGNullWindowID,
              let info = WindowUtil.getWindowList(ids: [id], forceRefresh: true).first(where: { $0.id == id }),
              info.frame.contains(point) else { return nil }
        return (id, info.pid)
    }

    static func window(at point: CGPoint, owner: PointerWindow?, deadline: TimeInterval,
                       hitTest: (AXUIElement, CGPoint, CGWindowID, TimeInterval) -> Target? = hitWindow) -> Target? {
        guard let owner, owner.pid > 0, owner.pid != getpid() else { return nil }
        // Query the owning app element directly; setting a timeout on system-wide AX mutates the process default.
        let app = AXUIElementCreateApplication(owner.pid)
        guard let target = hitTest(app, point, owner.id, deadline),
              target.pid == owner.pid, target.windowID == owner.id else { return nil }
        return target
    }

    private static func hitWindow(in app: AXUIElement, at point: CGPoint, windowID: CGWindowID, deadline: TimeInterval) -> Target? {
        func withinDeadline(_ element: AXUIElement) -> Bool {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            return remaining > 0 && AXUIElementSetMessagingTimeout(element, Float(remaining)) == .success
        }

        var hit: AXUIElement?
        guard withinDeadline(app),
              AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              let hit, withinDeadline(hit) else { return nil }
        var rawWindow: CFTypeRef?
        let window: AXUIElement
        if AXUIElementCopyAttributeValue(hit, kAXWindowAttribute as CFString, &rawWindow) == .success,
           let rawWindow, CFGetTypeID(rawWindow) == AXUIElementGetTypeID() {
            window = unsafeDowncast(rawWindow as AnyObject, to: AXUIElement.self)
        } else {
            window = hit
        }
        var role: CFTypeRef?
        var subrole: CFTypeRef?
        guard withinDeadline(window),
              AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role) == .success,
              (role as? String) == (kAXWindowRole as String), withinDeadline(window),
              AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole) == .success,
              let subrole = subrole as? String,
              subrole == (kAXStandardWindowSubrole as String) || subrole == (kAXDialogSubrole as String),
              withinDeadline(window), let pid = window.getPid(), NSRunningApplication(processIdentifier: pid) != nil,
              withinDeadline(window) else { return nil }
        let resolvedID = window.getWindowId() ?? windowID
        guard ProcessInfo.processInfo.systemUptime <= deadline else { return nil }
        return Target(window: window, pid: pid, windowID: resolvedID)
    }
}

extension AccessibilityElement {
    func activateAndRaiseForGesture(isCurrent: @escaping () -> Bool, onRaised: @escaping () -> Void) {
        guard isCurrent(), let pid else { return }
        let workspace = NSWorkspace.shared
        func canContinue(after error: AXError) -> Bool {
            error != .cannotComplete && error != .invalidUIElement
        }
        func raiseSelected() {
            guard isCurrent(), workspace.frontmostApplication?.processIdentifier == pid else { return }
            let main = AXUIElementSetAttributeValue(axElement, kAXMainAttribute as CFString, kCFBooleanTrue)
            guard isCurrent(), canContinue(after: main) else { return }
            if AXUIElementPerformAction(axElement, kAXRaiseAction as CFString) == .success {
                onRaised()
            }
        }

        if workspace.frontmostApplication?.processIdentifier == pid {
            raiseSelected()
            return
        }

        let selectedMain = AXUIElementSetAttributeValue(axElement, kAXMainAttribute as CFString, kCFBooleanTrue)
        guard isCurrent(), canContinue(after: selectedMain) else { return }
        let selectedRaise = AXUIElementPerformAction(axElement, kAXRaiseAction as CFString)
        guard isCurrent(), canContinue(after: selectedRaise) else { return }

        var observer: NSObjectProtocol?
        var timeout: DispatchWorkItem?
        var finished = false
        var activation = AXError.success
        let finish = {
            guard !finished else { return }
            finished = true
            if let observer { workspace.notificationCenter.removeObserver(observer) }
            observer = nil
            timeout?.cancel()
            timeout = nil
            if canContinue(after: activation) { raiseSelected() }
        }

        observer = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier == pid else { return }
            DispatchQueue.main.async(execute: finish)
        }
        let deadline = DispatchWorkItem(block: finish)
        timeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: deadline)

        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.05)
        guard isCurrent() else {
            finish()
            return
        }
        if selectedMain == .success, selectedRaise == .success,
           let app = NSRunningApplication(processIdentifier: pid), app.activate(options: []) {
            activation = .success
        } else {
            // Fall back to AX frontmost activation when an app refuses background main-window changes.
            activation = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        if activation != .success || workspace.frontmostApplication?.processIdentifier == pid {
            finish()
        }
    }
}
