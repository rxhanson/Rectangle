import Cocoa

final class LayoutHelperPlacement {
    enum Outcome {
        case placed(CGRect)
        case failed
        case cancelled
    }

    final class Cancellation {
        private let lock = NSLock()
        private var active = true
        private var completion: ((Outcome) -> Void)?
        private let validity: () -> Bool

        init(isCurrent: @escaping () -> Bool, completion: @escaping (Outcome) -> Void) {
            self.validity = isCurrent
            self.completion = completion
        }

        var isCurrent: Bool {
            lock.lock()
            defer { lock.unlock() }
            return active
        }

        func finish(_ outcome: Outcome) {
            lock.lock()
            guard active else {
                lock.unlock()
                return
            }
            active = false
            let callback = completion
            completion = nil
            lock.unlock()
            let deliver = { [weak self] in
                guard let self else { return }
                callback?(self.validity() ? outcome : .cancelled)
            }
            if Thread.isMainThread { deliver() }
            else { DispatchQueue.main.async(execute: deliver) }
        }

        func cancel() { finish(.cancelled) }
    }

    static let shared = LayoutHelperPlacement()
    private static let workerQueue = DispatchQueue(label: "Rectangle.LayoutHelper.Placement", qos: .userInteractive)
    private var active: [AccessibilityElement: Cancellation] = [:]
    private let animator: WindowAnimator
    private let activate: (AccessibilityElement) -> Void
    private let moveWindow: (ResultParameters) -> Void

    init(animator: WindowAnimator = .shared,
         activate: @escaping (AccessibilityElement) -> Void = LayoutHelperPlacement.activateAndRaise,
         moveWindow: @escaping (ResultParameters) -> Void = LayoutHelperPlacement.applyMovers) {
        self.animator = animator
        self.activate = activate
        self.moveWindow = moveWindow
    }

    static func applyMovers(_ result: ResultParameters) {
        let movers: [WindowMover] = result.isFixedSize
            ? [FixedSizeWindowMover(), BestEffortWindowMover()]
            : [StandardWindowMover(), EdgeAlignmentWindowMover(), BestEffortWindowMover()]
        for mover in movers {
            mover.moveWindow(toRect: result.calcResult.rect, resultParameters: result)
        }
    }

    /// Bring only the selected window forward without raising its application siblings.
    static func activateAndRaise(_ window: AccessibilityElement) {
        guard let pid = window.pid else { return }
        let main = AXUIElementSetAttributeValue(window.axElement, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raise = AXUIElementPerformAction(window.axElement, kAXRaiseAction as CFString)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            if main == .success, raise == .success,
               let app = NSRunningApplication(processIdentifier: pid), app.activate(options: []) {
                return
            }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.05)
            _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }

    func cancel(_ window: AccessibilityElement) {
        active[window]?.cancel()
    }

    @discardableResult
    func place(_ result: ResultParameters, placement: ImmediateWindowPlacement,
               animated: Bool, minimized: Bool = false,
               isCurrent: @escaping () -> Bool,
               completion: @escaping (Outcome) -> Void) -> Cancellation {
        let animator = self.animator
        let activate = self.activate
        let moveWindow = self.moveWindow
        let window = result.windowElement
        let target = result.calcResult.rect.screenFlipped
        cancel(window)

        var animating = false
        let operation = Cancellation(isCurrent: isCurrent) { [weak self] outcome in
            self?.active.removeValue(forKey: window)
            if animating {
                animating = false
                animator.cancel(for: window)
            }
            completion(outcome)
        }
        active[window] = operation

        guard isCurrent() else {
            operation.cancel()
            return operation
        }
        guard LayoutHelperGeometry.valid(target) else {
            operation.finish(.failed)
            return operation
        }

        func applyDirect() {
            guard operation.isCurrent, isCurrent() else {
                operation.cancel()
                return
            }
            let applyNow = {
                guard operation.isCurrent, isCurrent() else {
                    operation.cancel()
                    return
                }
                activate(window)
                moveWindow(result)
                let achieved = window.frame
                operation.finish(LayoutHelperGeometry.valid(achieved) ? .placed(achieved) : .failed)
            }
            guard animator.destination(for: window) != nil else {
                applyNow()
                return
            }
            animator.cancel(for: window)
            animator.afterPendingWrites(cancellation: { operation.cancel() }, applyNow)
        }

        func placeNow(allowAnimation: Bool) {
            guard operation.isCurrent, isCurrent() else {
                operation.cancel()
                return
            }
            if allowAnimation, animated, window.canAnimate, !result.isFixedSize, animator.isIdle {
                activate(window)
                let animation = WindowMoveAnimation(
                    destination: target,
                    placement: WindowAnimationPlacement(screenFrame: placement.screenFrame,
                                                        sharedEdges: placement.sharedEdges,
                                                        constrainToScreen: placement.constrainToScreen,
                                                        gap: placement.gap),
                    releasedSnap: false,
                    profile: .standard
                )
                animating = true
                animator.place(window, animation: animation, cancellation: {
                    animating = false
                    operation.cancel()
                }) { frame in
                    animating = false
                    guard operation.isCurrent, isCurrent() else {
                        operation.cancel()
                        return
                    }
                    if let frame, LayoutHelperGeometry.valid(frame) {
                        operation.finish(.placed(frame))
                    } else {
                        applyDirect()
                    }
                }
            } else {
                applyDirect()
            }
        }

        guard minimized else {
            placeNow(allowAnimation: true)
            return operation
        }

        animator.cancel(for: window)
        Self.workerQueue.async {
            let restored = Self.unminimize(window, isCurrent: { operation.isCurrent })
            DispatchQueue.main.async {
                guard operation.isCurrent, isCurrent() else {
                    operation.cancel()
                    return
                }
                if restored { placeNow(allowAnimation: false) }
                else { operation.finish(.failed) }
            }
        }
        return operation
    }

    private static func unminimize(_ window: AccessibilityElement, isCurrent: () -> Bool) -> Bool {
        guard isCurrent(), let isMinimized = window.isMinimized else { return false }
        if isMinimized {
            let status = AXUIElementSetAttributeValue(window.axElement, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            guard status == .success || status == .cannotComplete else { return false }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        while isCurrent() {
            if window.isMinimized == false, LayoutHelperGeometry.valid(window.frame) { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return false
    }
}
