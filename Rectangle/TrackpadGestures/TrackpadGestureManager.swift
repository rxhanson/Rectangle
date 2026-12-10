import AppKit
import Observation

@Observable
final class TrackpadGestureManager {
    static let shared = TrackpadGestureManager()
    private static let defaultFullIgnorePrefixes = [
        "com.install4j", "com.mathworks.matlab", "com.live2d.cubism.CECubismEditorApp",
        "com.aquafold.datastudio.DataStudio", "com.adobe.illustrator", "com.adobe.AfterEffects"
    ]

    var settings: TrackpadGestureSettings {
        didSet {
            guard settings != oldValue else { return }
            Defaults.trackpadGestures.typedValue = settings.validated
            refresh(force: true, checkSystemSettings: settings.enabled != oldValue.enabled || settings.fingers != oldValue.fingers)
        }
    }
    private(set) var status: String?
    private(set) var systemConflict = false
    private var runtime: TrackpadGestureRuntime?
    private var deviceMonitor: TrackpadDeviceMonitor?
    private var cachedSystemFingers: Set<Int>?
    private var macTouchRunning = false
    private var observers: [NSObjectProtocol] = []
    private var actionObservers: [NSObjectProtocol] = []
    private var started = false
    private var suspended = false
    private var activeSettings: TrackpadGestureSettings?
    private var occupiedFingers = Set<Int>()
    private var actionGeneration: UInt = 0

    private init() {
        settings = (Defaults.trackpadGestures.typedValue ?? TrackpadGestureSettings()).validated
    }

    func start() {
        guard !started else { return }
        started = true
        macTouchRunning = NSRunningApplication.runningApplications(withBundleIdentifier: "com.bozhenpeng.mac-touch")
            .contains { !$0.isTerminated }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.suspended = true
                self?.refresh(force: true)
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.suspended = false
                self?.refresh(force: true)
            })
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.bozhenpeng.mac-touch" else { return }
                self?.macTouchRunning = name == NSWorkspace.didLaunchApplicationNotification
                self?.refresh(checkSystemSettings: false)
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier == ProcessInfo.processInfo.processIdentifier ||
                    app.bundleIdentifier == "com.apple.systempreferences" else { return }
            self?.refresh()
        })
        observers.append(center.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == "com.apple.systempreferences" else { return }
            self?.refresh()
        })
        actionObservers.append(Notification.Name.windowActionWillExecute.onPost { [weak self] _ in
            self?.actionGeneration &+= 1
        })
        actionObservers.append(Notification.Name.configImported.onPost { [weak self] _ in
            self?.settings = (Defaults.trackpadGestures.typedValue ?? TrackpadGestureSettings()).validated
        })
        refresh(force: true)
    }

    func stop() {
        started = false
        deviceMonitor?.stop()
        cachedSystemFingers = nil
        runtime?.stop()
        activeSettings = nil
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        for observer in actionObservers { NotificationCenter.default.removeObserver(observer) }
        actionObservers.removeAll()
        actionGeneration &+= 1
    }

    func setEnabledByUser(_ enabled: Bool) {
        guard enabled != settings.enabled else { return }
        var updated = settings
        if enabled {
            let occupied = TrackpadSystemGestures.occupiedFingerCounts()
            updated.fingers = occupied.contains(4) && !occupied.contains(3) ? 3 : 4
        }
        updated.enabled = enabled
        settings = updated
    }

    func refreshStatus() {
        refresh(force: true)
    }

    private func refresh(force: Bool = false, checkSystemSettings: Bool = true) {
        guard started else { return }
        if settings.enabled && !suspended {
            if deviceMonitor == nil {
                deviceMonitor = TrackpadDeviceMonitor { [weak self] in
                    self?.refresh(force: true, checkSystemSettings: false)
                }
            }
            deviceMonitor?.start()
            if checkSystemSettings || cachedSystemFingers == nil {
                cachedSystemFingers = TrackpadSystemGestures.occupiedFingerCounts()
            }
        } else {
            deviceMonitor?.stop()
            cachedSystemFingers = nil
        }
        let conflicts = cachedSystemFingers ?? []
        systemConflict = conflicts.contains(settings.fingers)
        var blocked: String?
        if !settings.enabled || suspended {
            blocked = ""
        } else if !AXIsProcessTrusted() {
            blocked = String(localized: "Accessibility access is required.")
        } else if macTouchRunning {
            blocked = String(localized: "Quit MacTouch to use gestures in Rectangle.")
        } else if systemConflict {
            blocked = settings.fingers == 3
                ? String(localized: "macOS is using three-finger gestures. Choose another finger count or change Trackpad settings.")
                : String(localized: "macOS is using four-finger gestures. Choose another finger count or change Trackpad settings.")
        } else if TrackpadMultitouchAPI.shared == nil {
            blocked = String(localized: "Trackpad gestures are unavailable on this system.")
        } else if TrackpadDirection.allCases.allSatisfy({ settings[$0] == TrackpadGestureAction.none }) {
            blocked = String(localized: "Choose an action for at least one direction.")
        }
        if let blocked {
            if activeSettings != nil { runtime?.stop(); activeSettings = nil }
            status = blocked.isEmpty ? nil : blocked
            return
        }
        if runtime == nil {
            let runtime = TrackpadGestureRuntime()
            runtime.onAction = { [weak self] action, target, generation in
                self?.execute(action, target: target, generation: generation)
            }
            runtime.onHealthChange = { [weak self] in
                guard let self, self.activeSettings != nil else { return }
                if self.runtime?.healthy == false { self.runtime?.recheck() }
                self.updateRuntimeStatus()
            }
            self.runtime = runtime
        }
        guard let runtime else { return }
        if force || activeSettings != settings || conflicts != occupiedFingers {
            occupiedFingers = conflicts
            activeSettings = settings
            runtime.start(settings: settings, systemFingers: conflicts)
        } else {
            runtime.recheck()
        }
        updateRuntimeStatus()
    }

    private func updateRuntimeStatus() {
        guard activeSettings != nil, let runtime else { return }
        if runtime.deviceCount == 0 { status = String(localized: "No trackpad connected.") }
        else if !runtime.healthy { status = String(localized: "Gesture capture is unavailable. Gestures are paused.") }
        else { status = nil }
    }

    static func allowsGestures(for bundle: String?,
                               disabledApps: Set<String>? = Defaults.disabledApps.typedValue,
                               fullIgnorePrefixes: [String]? = Defaults.fullIgnoreBundleIds.typedValue) -> Bool {
        guard let bundle else { return true }
        guard disabledApps?.contains(bundle) != true else { return false }
        return !(fullIgnorePrefixes ?? defaultFullIgnorePrefixes).contains { bundle.hasPrefix($0) }
    }

    private func execute(_ action: Int, target: TrackpadWindowTargeter.Target, generation: UInt) {
        guard runtime?.accepts(generation: generation) == true,
              let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        func appAllowsGestures() -> Bool {
            !app.isTerminated && Self.allowsGestures(for: app.bundleIdentifier)
        }
        guard action != TrackpadGestureAction.none, TrackpadGestureAction.isValid(action),
              appAllowsGestures() else { return }

        let element = AccessibilityElement(target.window)
        element.setMessagingTimeout(0.1)
        let eligible = { [weak self] in
            self?.runtime?.accepts(generation: generation) == true && appAllowsGestures()
        }
        guard element.pid == target.pid, element.getWindowId() == target.windowID,
              element.isMinimized == false, eligible() else { return }
        let isCurrent = beginAction(action, runtimeIsCurrent: eligible)
        let apply = {
            Self.apply(action, to: element, pid: target.pid, windowID: target.windowID, isCurrent: isCurrent)
        }
        if action == TrackpadGestureAction.minimize {
            WindowAnimator.shared.cancel(for: element)
            apply()
        } else {
            element.activateAndRaiseForGesture(isCurrent: isCurrent, onRaised: apply)
        }
    }

    static func apply(_ action: Int, to element: AccessibilityElement, pid: pid_t, windowID: CGWindowID,
                      isCurrent: () -> Bool, notifications: NotificationCenter = .default,
                      minimize: (AXUIElement) -> Void = {
                          AXUIElementSetAttributeValue($0, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                      }) {
        guard isCurrent(), element.pid == pid, element.getWindowId() == windowID,
              element.isMinimized == false else { return }
        // Recheck after blocking AX reads in case a newer gesture invalidated this action.
        guard isCurrent() else { return }
        if action == TrackpadGestureAction.minimize {
            minimize(element.axElement)
        } else if let windowAction = WindowAction(rawValue: action), TrackpadGestureAction.isValid(action) {
            // Reset the short gesture lookup timeout before dispatching window placement.
            element.setMessagingTimeout(0)
            let parameters = ExecutionParameters(windowAction, windowElement: element, windowId: windowID, source: .trackpadGesture)
            windowAction.notificationName.post(center: notifications, object: parameters)
        }
    }

    // Post before incrementing actionGeneration so our observer only invalidates older actions.
    func beginAction(_ action: Int, runtimeIsCurrent: @escaping () -> Bool) -> () -> Bool {
        if action == TrackpadGestureAction.minimize {
            Notification.Name.windowActionWillExecute.post()
        }
        actionGeneration &+= 1
        let actionToken = actionGeneration
        return { [weak self] in
            self?.actionGeneration == actionToken && runtimeIsCurrent()
        }
    }
}

final class TrackpadGestureRuntime: @unchecked Sendable {
    private let source: TrackpadTouchSource
    private let capture: TrackpadScrollCapture
    private let targeter: TrackpadWindowTargeter
    private let lock = NSLock()
    private var recognizer = TrackpadGestureRecognizer()
    private var settings = TrackpadGestureSettings()
    private var systemFingers = Set<Int>()
    private var threeFingerOrigin: TrackpadPoint?
    private var generation: UInt = 0
    private var running = false
    private var recognizedCaptureToken: UInt?
    var onAction: ((Int, TrackpadWindowTargeter.Target, UInt) -> Void)?
    var onHealthChange: (() -> Void)?

    var deviceCount: Int { source.deviceCount }
    var healthy: Bool { capture.isHealthy }

    init(source: TrackpadTouchSource = TrackpadMultitouchTouchSource(),
         capture: TrackpadScrollCapture = TrackpadScrollCapture(),
         targeter: TrackpadWindowTargeter = TrackpadWindowTargeter()) {
        self.source = source
        self.capture = capture
        self.targeter = targeter
        // Scroll events lack reliable device identity, so multi-device overlap falls back to scrolling.
        source.onDeviceOverlap = { [weak capture] in capture?.contaminateSession() }
        source.onContactCount = { [weak capture] in capture?.observeContactCount($0) }
        source.onContactFrame = { [weak self] in self?.handle($0) }
        capture.onHealthChange = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.generation &+= 1 }
            DispatchQueue.main.async { [weak self] in self?.onHealthChange?() }
        }
    }

    func start(settings: TrackpadGestureSettings, systemFingers: Set<Int>, accessibilityTrusted: Bool = AXIsProcessTrusted()) {
        stop()
        guard settings.enabled, [3, 4].contains(settings.fingers),
              !systemFingers.contains(settings.fingers) else { return }
        lock.withLock {
            generation &+= 1
            self.settings = settings
            self.systemFingers = systemFingers
            recognizer = TrackpadGestureRecognizer(thresholds: settings.sensitivity.thresholds)
            threeFingerOrigin = nil
            running = true
        }
        capture.start(allowedFingerCounts: [settings.fingers], accessibilityTrusted: accessibilityTrusted)
        source.start()
    }

    func stop() {
        lock.withLock {
            running = false
            generation &+= 1
        }
        source.stop()
        targeter.reset()
        capture.stop()
    }

    func recheck() {
        capture.recheck(accessibilityTrusted: AXIsProcessTrusted())
    }

    func accepts(generation: UInt) -> Bool {
        let (active, expectedCapture) = lock.withLock {
            (running && self.generation == generation, recognizedCaptureToken)
        }
        return active && capture.isHealthy && expectedCapture == capture.actionToken
    }

    private func handle(_ frame: TrackpadTouchFrame) {
        lock.lock()
        guard running else { lock.unlock(); return }
        let configuration = settings
        let event = recognizer.process(frame)
        if recognizer.identitiesChanged || recognizer.rejected { generation &+= 1 }
        let rejected = recognizer.rejected
        let eligible = recognizer.captureEligible
        let action = event.flatMap {
            $0.fingers == configuration.fingers && configuration[$0.direction] != TrackpadGestureAction.none
                ? configuration[$0.direction] : nil
        }
        if action != nil { generation &+= 1 }
        let token = generation
        var contaminated = recognizer.identitiesChanged && recognizer.hasFired
        // Contaminate if a 3-finger system gesture moves so adding a 4th finger cannot hijack it.
        if systemFingers.contains(3), frame.touches.count == 3 {
            let center = centroid(of: frame.touches)
            if let origin = threeFingerOrigin {
                let dx = center.x - origin.x, dy = center.y - origin.y
                contaminated = contaminated || dx * dx + dy * dy >= 0.02 * 0.02
            } else {
                threeFingerOrigin = center
            }
        } else {
            threeFingerOrigin = nil
        }
        lock.unlock()

        if contaminated || rejected { capture.contaminateSession() }
        capture.observeMotion(eligible: eligible, committed: action != nil)
        targeter.observeFrame(contactCount: frame.touches.count)
        guard let action, let captureToken = capture.authorizeAction() else { return }
        lock.withLock { recognizedCaptureToken = captureToken }
        targeter.withPreparedWindow { [weak self] target in
            guard let self, self.accepts(generation: token) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.accepts(generation: token) else { return }
                self.onAction?(action, target, token)
            }
        }
    }
}
