import Cocoa
import QuartzCore

/// How a window action animates while the experimental animation setting is on.
struct WindowMoveAnimation {
    /// The frame to animate to, in AX coordinates.
    let destination: CGRect
    let placement: WindowAnimationPlacement?
    let releasedSnap: Bool
    let profile: WindowAnimationProfile

    /// The animation for moving a window to a calculated target, or nil to place it immediately.
    static func forMove(of windowElement: AccessibilityElement, action: WindowAction,
                        calcResult: WindowCalculationResult, screenFrame: CGRect,
                        isFixedSize: Bool, isMovedAcrossDisplays: Bool, source: ExecutionSource) -> WindowMoveAnimation? {
        guard windowElement.canAnimate, !isFixedSize, !isMovedAcrossDisplays || source == .dragToSnap else { return nil }

        let flippedScreenFrame = screenFrame.screenFlipped
        let placement = WindowAnimationPlacement(
            screenFrame: flippedScreenFrame,
            sharedEdges: action.resizes ? Defaults.moveFixedSizeToEdge.value.alignmentEdges(
                for: calcResult.initialRect.screenFlipped, in: flippedScreenFrame) : nil,
            constrainToScreen: !(action.allowedToExtendOutsideCurrentScreenArea && !NSScreen.screensHaveSeparateSpaces),
            gap: CGFloat(Defaults.gapSize.value))
        return WindowMoveAnimation(destination: calcResult.rect.screenFlipped,
                                   placement: placement,
                                   releasedSnap: source == .dragToSnap,
                                   profile: source == .keyboardShortcut ? .keyboard : .standard)
    }

    /// The animation for restoring a window to a saved frame, or nil to restore it immediately.
    static func forRestore(to restoreRect: CGRect, of windowElement: AccessibilityElement,
                           source: ExecutionSource) -> WindowMoveAnimation? {
        guard windowElement.canAnimate, windowElement.isResizable() else { return nil }
        return WindowMoveAnimation(destination: restoreRect, placement: nil, releasedSnap: false,
                                   profile: source == .keyboardShortcut ? .keyboard : .standard)
    }
}

/// Thread-safe cancellation token owned by one animation request.
final class WindowAnimationRequest {
    private let lock = NSLock()
    private var current = true
    private var cancellation: (() -> Void)?

    init(cancellation: (() -> Void)?) { self.cancellation = cancellation }

    var isCurrent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func complete() {
        lock.lock()
        current = false
        cancellation = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let cleanup = current ? cancellation : nil
        current = false
        cancellation = nil
        lock.unlock()
        cleanup?()
    }
}

/// Lifecycle and display callbacks run on main; animation writes run on one serial
/// worker. While the worker has work in flight, incoming VSync ticks drop without queuing a backlog.
final class WindowAnimator {
    static let shared = WindowAnimator()

    /// Animation stays off for every action while cooperative resize is on, including ones that can't cooperate.
    static var enabled: Bool {
        Defaults.experimentalWindowAnimations.enabled
            && !Defaults.cooperativeCornerResize.enabled
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !NSWorkspace.shared.isVoiceOverEnabled
            && !NSWorkspace.shared.isSwitchControlEnabled
    }

    func finishForNewDrag() { cancel() }

    typealias WindowLookup = (pid_t, CGWindowID, TimeInterval, AXUIElement?, () -> Bool) -> WindowAccessibilityLookup.Result
    private struct Active {
        let element: AccessibilityElement
        let destination: CGRect
        let request: WindowAnimationRequest
        let pid: pid_t
    }

    private let queue: DispatchQueue
    private let busyLock = NSLock()
    private var inFlightCount = 0
    private var active: Active?
    private var retiring: [(AccessibilityElement, CGRect, WindowAnimationRequest)] = []
    private var displayCleanup: (() -> Void)?
    private var generation: UInt64 = 0
    private var displayInterval: TimeInterval = 1.0 / 60
    private var mouseMonitor: Any?
    private var observingLifecycle = false
    private let lookupWindow: WindowLookup

    // Accessed exclusively on `queue`.
    private var workerWindow: WindowAnimationWorkerTarget?
    private var observedMinimums: [CGWindowID: (launch: TimeInterval, size: CGSize)] = [:]
    private let engine = WindowAnimationEngine()

    init(queue: DispatchQueue = DispatchQueue(label: "Rectangle.WindowAnimation", qos: .userInteractive),
         lookupWindow: @escaping WindowLookup = { pid, id, launch, preferred, isCurrent in
             WindowAccessibilityLookup.resolveResult(pid: pid, id: id, launch: launch, preferred: preferred, isCurrent: isCurrent)
         }) {
        self.queue = queue
        self.lookupWindow = lookupWindow
    }

    static func sampleTime(now: TimeInterval, deadline: TimeInterval?, displayInterval: TimeInterval) -> TimeInterval {
        guard let deadline, deadline.isFinite else { return now }
        return max(now, min(deadline, now + displayInterval))
    }

    private var hasInFlightWork: Bool {
        busyLock.lock()
        defer { busyLock.unlock() }
        return inFlightCount > 0
    }

    private func markEnqueued() {
        busyLock.lock()
        inFlightCount += 1
        busyLock.unlock()
    }

    private func tryAcquireTick() -> Bool {
        busyLock.lock()
        defer { busyLock.unlock() }
        guard inFlightCount == 0 else { return false }
        inFlightCount += 1
        return true
    }

    private func releaseWorker() {
        busyLock.lock()
        inFlightCount = max(0, inFlightCount - 1)
        busyLock.unlock()
    }

    private func observeLifecycle() {
        guard !observingLifecycle else { return }
        observingLifecycle = true
        for name in [Notification.Name.windowAnimationPreferencesChanged, .configImported] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.finish()
            }
        }
        for name in [NSApplication.willTerminateNotification, NSApplication.didChangeScreenParametersNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.cancel()
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.cancel()
            }
        }
        workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.cancelIfTargetDiffers(from: app?.processIdentifier)
        }
    }

    func destination(for element: AccessibilityElement) -> CGRect? {
        if let active, active.element == element { return active.destination }
        return retiring.last(where: { $0.0 == element })?.1
    }

    /// True when no animation is running or still has writes in flight.
    var isIdle: Bool { active == nil && retiring.isEmpty && !hasInFlightWork }

    func afterPendingWrites(cancellation: (() -> Void)? = nil, _ body: @escaping () -> Void) {
        if isIdle { body(); return }
        let expected = generation
        queue.async { [self] in
            DispatchQueue.main.async { [self] in
                guard generation == expected else { cancellation?(); return }
                body()
            }
        }
    }

    func cancel(for element: AccessibilityElement) {
        guard active?.element == element else { return }
        cancel()
    }

    func cancel() {
        generation &+= 1
        guard let previous = active else { return }
        retiring.append((previous.element, previous.destination, previous.request))
        active = nil
        stopDisplay()
        previous.request.cancel()
        let drained = retiring.map { $0.2 }
        queue.async { [self] in
            engine.cancel()
            workerWindow = nil
            DispatchQueue.main.async { [self] in
                retiring.removeAll { entry in drained.contains { $0 === entry.2 } }
            }
        }
    }

    func cancelIfTargetDiffers(from pid: pid_t?) {
        if let pid, let active, active.pid != pid { cancel() }
    }

    func finish() {
        guard let current = active else { return }
        stopDisplay()
        queue.async { [self] in
            guard current.request.isCurrent else { return }
            engine.finish()
            DispatchQueue.main.async { [self] in clear(current.request, cancelled: true) }
        }
    }

    /// Animates the window when there is an animation, or waits out pending writes before immediate placement.
    func place(_ windowElement: AccessibilityElement, animation: WindowMoveAnimation?,
               cancellation: (() -> Void)?, completion: @escaping (CGRect?) -> Void) {
        guard let animation else {
            cancel(for: windowElement)
            afterPendingWrites(cancellation: cancellation) { completion(nil) }
            return
        }
        animate(windowElement, animation: animation, cancellation: cancellation) { frame in
            completion(frame.isNull ? nil : frame)
        }
    }

    func animate(_ element: AccessibilityElement, animation: WindowMoveAnimation,
                 cancellation: (() -> Void)? = nil, completion: @escaping (CGRect) -> Void) {
        guard WindowAnimator.enabled, let pid = element.pid, let id = element.windowId,
              let launch = WindowProcessIdentity.launchTime(for: pid) else {
            completion(.null)
            return
        }
        observeLifecycle()
        generation &+= 1
        let sameWindow = active?.element == element
        if let previous = active {
            previous.request.cancel()
            retiring.append((previous.element, previous.destination, previous.request))
        }
        let drained = retiring.map { $0.2 }
        let request = WindowAnimationRequest(cancellation: cancellation)
        active = Active(element: element, destination: animation.destination, request: request, pid: pid)

        let nsScreens = NSScreen.screens
        let displays = nsScreens.map { $0.frame.screenFlipped }
        let destScreen = Self.primaryScreen(for: animation.destination, in: nsScreens)
        let screenContext = destScreen.map { Self.screenContext(for: $0, in: nsScreens) }
        let bundle = element.bundleIdentifier
        let native = bundle.map { Defaults.directAnimationNativeResizeApps.typedValue?.contains($0) == true } ?? false
        let enhanced = Defaults.enhancedUI.value
        let assistive = NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        let preferredWindow = element.axElement
        let interval = startDisplay(on: destScreen)

        markEnqueued()
        queue.async { [self] in
            defer { releaseWorker() }
            guard request.isCurrent else { return }

            if !sameWindow { engine.cancel() }
            if workerWindow?.windowId != id || workerWindow?.process != pid || workerWindow?.launch != launch {
                workerWindow = nil
                switch lookupWindow(pid, id, launch, preferredWindow, { request.isCurrent }) {
                case .found(let raw):
                    workerWindow = WindowAnimationWorkerTarget(
                        raw, pid: pid, id: id, launch: launch, bundle: bundle,
                        enhancedUI: enhanced, assistiveTechnology: assistive, request: request
                    )
                case .unavailable:
                    break
                case .timedOut, .cancelled:
                    DispatchQueue.main.async { [self] in
                        retiring.removeAll { entry in drained.contains { $0 === entry.2 } }
                        clear(request, cancelled: true)
                    }
                    return
                }
            }
            guard request.isCurrent else { return }
            DispatchQueue.main.async { [self] in
                retiring.removeAll { entry in drained.contains { $0 === entry.2 } }
            }
            guard let window = workerWindow else {
                DispatchQueue.main.async { [self] in
                    guard active?.request === request else { return }
                    clear(request)
                    completion(.null)
                }
                return
            }

            window.request = request
            if let cached = observedMinimums[id], cached.launch == launch {
                window.observedMinimumSize = cached.size
            }
            engine.start(window, to: animation.destination, releasedSnap: animation.releasedSnap,
                         placement: animation.placement, profile: animation.profile,
                         displays: displays, screenContext: screenContext, nativeResizeApp: native) { [weak self] frame in
                if let self {
                    if let minSize = window.observedMinimumSize {
                        if self.observedMinimums.count >= 32, self.observedMinimums[id] == nil {
                            self.observedMinimums.removeAll(keepingCapacity: true)
                        }
                        self.observedMinimums[id] = (launch, minSize)
                    } else {
                        self.observedMinimums.removeValue(forKey: id)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active?.request === request, request.isCurrent else { return }
                    self.clear(request)
                    completion(frame)
                }
            }
            // Emit the first motion step immediately unless mouse-up drag release is exiting native tracking.
            if !animation.releasedSnap, request.isCurrent, engine.destination(for: window) != nil {
                let stepTime = ProcessInfo.processInfo.systemUptime
                engine.advance(at: stepTime, presentationTime: stepTime + interval, frameInterval: interval)
            }
        }
    }

    private func clear(_ request: WindowAnimationRequest, cancelled: Bool = false) {
        retiring.removeAll { $0.2 === request }
        guard active?.request === request else { return }
        active = nil
        stopDisplay()
        if cancelled { request.cancel() } else { request.complete() }
    }

    private func tick(timestamp: TimeInterval? = nil, targetTimestamp: TimeInterval? = nil) {
        guard let current = active else { return }
        if !WindowAnimator.enabled { finish(); return }
        if let timestamp, let targetTimestamp {
            let measured = targetTimestamp - timestamp
            if measured > 0.002 && measured < 0.05 { displayInterval = measured }
        }
        guard tryAcquireTick() else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let interval = displayInterval
        let deadline = targetTimestamp.map { now + ($0 - CACurrentMediaTime()) }
        queue.async { [self] in
            defer { releaseWorker() }
            let start = ProcessInfo.processInfo.systemUptime
            if current.request.isCurrent {
                let reads = workerWindow?.readCount ?? 0
                let writes = workerWindow?.writeCount ?? 0
                let sampleTime = Self.sampleTime(now: start, deadline: deadline, displayInterval: interval)
                engine.advance(at: start, presentationTime: sampleTime, frameInterval: interval)
                DiagnosticTrace.event("animation-executor-tick", fields: [
                    "windowID": workerWindow?.windowId ?? 0,
                    "queueMilliseconds": (start - now) * 1000,
                    "milliseconds": (ProcessInfo.processInfo.systemUptime - start) * 1000,
                    "reads": (workerWindow?.readCount ?? 0) - reads,
                    "writes": (workerWindow?.writeCount ?? 0) - writes
                ])
            }
            let finished = workerWindow.map { engine.destination(for: $0) == nil } ?? true
            if finished {
                DispatchQueue.main.async { [self] in
                    guard active?.request === current.request else { return }
                    clear(current.request, cancelled: true)
                }
            }
        }
    }

    private func stopDisplay() {
        displayCleanup?()
        displayCleanup = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }

    private func startDisplay(on screen: NSScreen?) -> TimeInterval {
        stopDisplay()
        let rate = max(60, screen?.maximumFramesPerSecond ?? 60)
        displayInterval = 1.0 / Double(rate)
        if let screen {
            let target = WindowAnimationDisplayLinkTarget { [weak self] ts, targetTs in
                self?.tick(timestamp: ts, targetTimestamp: targetTs)
            }
            let link = screen.displayLink(target: target, selector: #selector(WindowAnimationDisplayLinkTarget.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: Float(rate), preferred: Float(rate))
            link.add(to: .main, forMode: .common)
            displayCleanup = { link.invalidate(); _ = target }
        } else {
            let timer = Timer(timeInterval: displayInterval, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(timer, forMode: .common)
            displayCleanup = { timer.invalidate() }
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in self?.cancel() }
        return displayInterval
    }

    private static func primaryScreen(for rect: CGRect, in screens: [NSScreen]) -> NSScreen? {
        screens.max {
            let a = $0.frame.screenFlipped.intersection(rect)
            let b = $1.frame.screenFlipped.intersection(rect)
            return (a.isNull ? 0 : a.width * a.height) < (b.isNull ? 0 : b.width * b.height)
        }
    }

    private static func screenContext(for destScreen: NSScreen, in screens: [NSScreen]) -> WindowAnimationScreenContext {
        let snapshot = DockUtil.snapshot(for: screens)
        var rawVisible = DockUtil.correctedVisibleFrame(for: destScreen, snapshot: snapshot)
        if Defaults.ignoreMenuBar.userEnabled {
            rawVisible = MenuBarUtil.frameIgnoringMenuBar(
                rawVisible, screenFrame: destScreen.frame, topSafeAreaInset: destScreen.safeAreaInsets.top
            )
        }
        let others = screens.filter { $0 !== destScreen }.map { $0.frame.screenFlipped }
        return WindowAnimationScreenContext(
            screenFrame: destScreen.frame.screenFlipped,
            systemVisibleFrame: rawVisible.screenFlipped,
            otherScreenFrames: others
        )
    }
}

@available(macOS 14.0, *)
final class WindowAnimationDisplayLinkTarget: NSObject {
    private let onFrame: (TimeInterval, TimeInterval) -> Void
    init(onFrame: @escaping (TimeInterval, TimeInterval) -> Void) { self.onFrame = onFrame }
    @objc func tick(_ link: CADisplayLink) { onFrame(link.timestamp, link.targetTimestamp) }
}

extension AccessibilityElement {
    /// Where the window is settling: a running animation's destination, or its current frame.
    var logicalFrame: CGRect { WindowAnimator.shared.destination(for: self) ?? frame }

    /// Rectangle's own windows place immediately instead of animating off the main thread.
    var canAnimate: Bool { WindowAnimator.enabled && pid != getpid() }
}
