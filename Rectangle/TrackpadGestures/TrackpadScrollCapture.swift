import CoreGraphics
import Foundation

enum TrackpadScrollStreamPhase: Equatable, Sendable {
    case none
    case active
    case scrollEnded
    case cancelled
    case momentumEnded
}

enum QuartzScrollEventPhaseDecoder {
    private static let scrollEnded = UInt64(CGScrollPhase.ended.rawValue)
    private static let scrollCancelled = UInt64(CGScrollPhase.cancelled.rawValue)
    private static let momentumEnd = Int64(CGMomentumScrollPhase.end.rawValue)

    static func phase(scrollPhase: Int64, momentumPhase: Int64) -> TrackpadScrollStreamPhase {
        if momentumPhase == momentumEnd { return .momentumEnded }
        if momentumPhase != 0 { return .active }
        let scrollBits = UInt64(bitPattern: scrollPhase)
        if (scrollBits & scrollCancelled) != 0 { return .cancelled }
        if (scrollBits & scrollEnded) != 0 { return .scrollEnded }
        return scrollPhase != 0 ? .active : .none
    }
}

protocol TrackpadScrollEventTapDriver: AnyObject {
    var isEnabled: Bool { get }
    var onDisabled: (@Sendable () -> Void)? { get set }
    var onUnexpectedStop: (@Sendable () -> Void)? { get set }
    func start(filter: @escaping @Sendable (TrackpadScrollStreamPhase) -> Bool) -> Bool
    func reenable() -> Bool
    func recreate(filter: @escaping @Sendable (TrackpadScrollStreamPhase) -> Bool) -> Bool
    func stop()
}

final class QuartzScrollEventTap: TrackpadScrollEventTapDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var filter: (@Sendable (TrackpadScrollStreamPhase) -> Bool)?
    private var disabledCallback: (@Sendable () -> Void)?
    private var unexpectedStopCallback: (@Sendable () -> Void)?
    private var generation: UInt = 0

    var onDisabled: (@Sendable () -> Void)? {
        get { lock.withLock { disabledCallback } }
        set { lock.withLock { disabledCallback = newValue } }
    }

    var onUnexpectedStop: (@Sendable () -> Void)? {
        get { lock.withLock { unexpectedStopCallback } }
        set { lock.withLock { unexpectedStopCallback = newValue } }
    }

    var isEnabled: Bool {
        lock.withLock {
            guard let tap else { return false }
            return CGEvent.tapIsEnabled(tap: tap)
        }
    }

    deinit { stop() }

    func start(filter: @escaping @Sendable (TrackpadScrollStreamPhase) -> Bool) -> Bool {
        lock.lock()
        if let tap {
            self.filter = filter
            let enabled = CGEvent.tapIsEnabled(tap: tap)
            lock.unlock()
            return enabled
        }
        generation &+= 1
        let startGeneration = generation
        self.filter = filter
        lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                ready.signal()
                return
            }
            Thread.current.name = "com.rectangle.trackpad.exclusive-event-tap"
            let mask = CGEventMask(1) << CGEventType.scrollWheel.rawValue
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: quartzScrollTapCallback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
                ready.signal()
                return
            }
            let runLoop = CFRunLoopGetCurrent()

            self.lock.lock()
            guard self.generation == startGeneration, self.tap == nil else {
                self.lock.unlock()
                ready.signal()
                return
            }
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.tap = tap
            self.source = source
            self.runLoop = runLoop
            self.lock.unlock()

            ready.signal()
            CFRunLoopRun()

            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            let callback: (@Sendable () -> Void)? = self.lock.withLock {
                guard self.generation == startGeneration else { return nil }
                self.tap = nil
                self.source = nil
                self.runLoop = nil
                self.filter = nil
                return self.unexpectedStopCallback
            }
            callback?()
        }
        thread.qualityOfService = .userInteractive
        thread.start()

        guard ready.wait(timeout: .now() + 2) == .success else {
            cancelStart(generation: startGeneration)
            return false
        }
        return isEnabled
    }

    func reenable() -> Bool {
        lock.withLock {
            guard let tap else { return false }
            CGEvent.tapEnable(tap: tap, enable: true)
            return CGEvent.tapIsEnabled(tap: tap)
        }
    }

    func recreate(filter: @escaping @Sendable (TrackpadScrollStreamPhase) -> Bool) -> Bool {
        stop()
        return start(filter: filter)
    }

    func stop() {
        let state = lock.withLock { clearTapStateLocked() }
        tearDownTap(state.tap, source: state.source, runLoop: state.runLoop)
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let callback = lock.withLock { disabledCallback }
            callback?()
            return Unmanaged.passUnretained(event)
        }
        guard type == .scrollWheel else { return Unmanaged.passUnretained(event) }

        let phase = QuartzScrollEventPhaseDecoder.phase(
            scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
            momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        )
        let currentFilter = lock.withLock { filter }
        return (currentFilter?(phase) ?? false) ? nil : Unmanaged.passUnretained(event)
    }

    private func cancelStart(generation startGeneration: UInt) {
        let state: (tap: CFMachPort?, source: CFRunLoopSource?, runLoop: CFRunLoop?)? = lock.withLock {
            guard generation == startGeneration else { return nil }
            return clearTapStateLocked()
        }
        if let state { tearDownTap(state.tap, source: state.source, runLoop: state.runLoop) }
    }

    private func clearTapStateLocked() -> (tap: CFMachPort?, source: CFRunLoopSource?, runLoop: CFRunLoop?) {
        generation &+= 1
        let state = (tap, source, runLoop)
        tap = nil
        source = nil
        runLoop = nil
        filter = nil
        return state
    }

    private func tearDownTap(_ tap: CFMachPort?, source: CFRunLoopSource?, runLoop: CFRunLoop?) {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source, let runLoop { CFRunLoopRemoveSource(runLoop, source, .commonModes) }
        if let runLoop { CFRunLoopStop(runLoop) }
    }
}

private let quartzScrollTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<QuartzScrollEventTap>.fromOpaque(userInfo).takeUnretainedValue()
        .handle(type: type, event: event)
}

struct TrackpadScrollGate {
    private enum State {
        case idle
        case exclusive
        case draining(deadline: TimeInterval)
    }

    private let quietInterval: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private var enabled = false
    private var allowedFingerCounts: Set<Int> = [3]
    private var contactCount = 0
    private var committed = false
    private var contaminated = false
    private var outageActive: Bool
    private(set) var hasLeakedScrollInSession = false
    private(set) var revision: UInt = 0
    private var state: State = .idle

    init(
        quietInterval: TimeInterval = 0.150,
        outageActive: Bool = false,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.quietInterval = quietInterval
        self.outageActive = outageActive
        self.now = now
    }

    var isExclusive: Bool {
        if case .exclusive = state { return true }
        return false
    }

    private var isActive: Bool {
        enabled && !outageActive && !contaminated
    }

    var canAuthorizeAction: Bool {
        isActive && allowedFingerCounts.contains(contactCount)
            && !hasLeakedScrollInSession && isExclusive
    }

    mutating func setEnabled(_ value: Bool) {
        if enabled != value { revision &+= 1 }
        enabled = value
        if !isActive {
            state = .idle
            committed = false
        }
    }

    mutating func setAllowedFingerCounts(_ counts: Set<Int>) {
        if contactCount >= 3 && allowedFingerCounts.contains(contactCount) && !counts.contains(contactCount) {
            contaminated = true
        }
        if allowedFingerCounts != counts {
            revision &+= 1
            allowedFingerCounts = counts
        }
        if !isActive || !counts.contains(contactCount) {
            state = .idle
            committed = false
        }
    }

    mutating func setOutage(_ active: Bool) {
        if active {
            outageActive = true
            if contactCount > 0 { contaminated = true }
            state = .idle
            committed = false
        } else {
            if outageActive && contactCount > 0 { contaminated = true }
            outageActive = false
            if !isActive {
                state = .idle
                committed = false
            }
        }
    }

    mutating func bumpRevision() {
        revision &+= 1
    }

    mutating func contaminateSession() {
        revision &+= 1
        if contactCount > 0 { contaminated = true }
        if !isActive {
            state = .idle
            committed = false
        }
    }

    mutating func observeContactCount(_ count: Int) {
        if count > 0 && contactCount == 0 { revision &+= 1 }
        if count == 0 {
            contaminated = false
            hasLeakedScrollInSession = false
        } else if contactCount == 0 && outageActive {
            contaminated = true
        }
        contactCount = count
        defer { if count == 0 { committed = false } }
        guard isActive else {
            state = .idle
            return
        }

        switch state {
        case .idle:
            break
        case .exclusive:
            if count == 0 {
                state = committed ? .draining(deadline: now() + quietInterval) : .idle
            } else if !committed && !allowedFingerCounts.contains(count) {
                state = .idle
            }
        case .draining:
            // New contacts end the previous gesture's inertial-tail drain immediately.
            if count > 0 { state = .idle }
        }
    }

    mutating func observeMotion(eligible: Bool, committed: Bool) {
        guard isActive, allowedFingerCounts.contains(contactCount), !hasLeakedScrollInSession else { return }
        if eligible {
            state = .exclusive
            self.committed = self.committed || committed
        } else if !self.committed {
            state = .idle
        }
    }

    mutating func shouldSuppressScroll(phase: TrackpadScrollStreamPhase) -> Bool {
        guard isActive else { return false }

        switch state {
        case .idle:
            if contactCount > 0 && !hasLeakedScrollInSession {
                hasLeakedScrollInSession = true
                revision &+= 1
            }
            return false
        case .exclusive:
            return true
        case .draining(let deadline):
            let current = now()
            guard current <= deadline else {
                state = .idle
                return false
            }
            if phase == .momentumEnded || phase == .cancelled {
                state = .idle
            } else {
                state = .draining(deadline: current + quietInterval)
            }
            return true
        }
    }

    mutating func reset() {
        contactCount = 0
        hasLeakedScrollInSession = false
        committed = false
        contaminated = false
        revision &+= 1
        state = .idle
    }
}

final class TrackpadScrollCapture: @unchecked Sendable {
    private let lifecycleLock = NSLock()
    private let stateLock = NSLock()
    private let driver: any TrackpadScrollEventTapDriver
    private var gate: TrackpadScrollGate
    private var healthy = false
    private var accessibilityTrusted = false
    private var started = false
    private var healthChangeCallback: (@Sendable (Bool) -> Void)?

    var actionToken: UInt { stateLock.withLock { gate.revision } }
    var isHealthy: Bool { stateLock.withLock { healthy } }

    var onHealthChange: (@Sendable (Bool) -> Void)? {
        get { stateLock.withLock { healthChangeCallback } }
        set { stateLock.withLock { healthChangeCallback = newValue } }
    }

    convenience init() {
        self.init(driver: QuartzScrollEventTap())
    }

    init(driver: any TrackpadScrollEventTapDriver, gate: TrackpadScrollGate = TrackpadScrollGate(outageActive: true)) {
        self.driver = driver
        self.gate = gate
        driver.onDisabled = { [weak self] in self?.recoverAfterDisable() }
        driver.onUnexpectedStop = { [weak self] in self?.driverStoppedUnexpectedly() }
    }

    deinit {
        driver.onDisabled = nil
        driver.onUnexpectedStop = nil
        driver.stop()
    }

    func start(allowedFingerCounts: Set<Int> = [3], accessibilityTrusted trusted: Bool) {
        let change: (callback: @Sendable (Bool) -> Void, value: Bool)? = lifecycleLock.withLock {
            stateLock.withLock {
                started = true
                accessibilityTrusted = trusted
                gate.setAllowedFingerCounts(allowedFingerCounts)
                gate.setEnabled(true)
            }
            let didStart = driver.start { [weak self] phase in
                self?.shouldSuppressScroll(phase: phase) ?? false
            }
            return transitionHealth(to: trusted && didStart && driver.isEnabled)
        }
        notify(change)
    }

    func stop() {
        let change: (callback: @Sendable (Bool) -> Void, value: Bool)? = lifecycleLock.withLock {
            stateLock.withLock {
                started = false
                gate.setEnabled(false)
            }
            let healthChange = transitionHealth(to: false)
            stateLock.withLock { gate.reset() }
            driver.stop()
            return healthChange
        }
        notify(change)
    }

    func recheck(accessibilityTrusted trusted: Bool) {
        let change: (callback: @Sendable (Bool) -> Void, value: Bool)? = lifecycleLock.withLock {
            let canRecover = stateLock.withLock { () -> Bool in
                accessibilityTrusted = trusted
                return trusted && started
            }
            guard canRecover else { return transitionHealth(to: false) }
            if driver.reenable() && driver.isEnabled {
                return transitionHealth(to: true)
            }
            let recreated = driver.recreate { [weak self] phase in
                self?.shouldSuppressScroll(phase: phase) ?? false
            }
            return transitionHealth(to: recreated && driver.isEnabled)
        }
        notify(change)
    }

    func observeContactCount(_ count: Int) {
        stateLock.withLock { gate.observeContactCount(count) }
    }

    func observeMotion(eligible: Bool, committed: Bool) {
        stateLock.withLock { gate.observeMotion(eligible: eligible, committed: committed) }
    }

    func contaminateSession() {
        stateLock.withLock { gate.contaminateSession() }
    }

    func authorizeAction() -> UInt? {
        stateLock.withLock {
            guard healthy, accessibilityTrusted, started, gate.canAuthorizeAction else { return nil }
            return gate.revision
        }
    }

    private func shouldSuppressScroll(phase: TrackpadScrollStreamPhase) -> Bool {
        stateLock.withLock {
            guard healthy, accessibilityTrusted, started else { return false }
            return gate.shouldSuppressScroll(phase: phase)
        }
    }

    private func recoverAfterDisable() {
        var changes: [(callback: @Sendable (Bool) -> Void, value: Bool)] = []
        lifecycleLock.withLock {
            if let change = transitionHealth(to: false) { changes.append(change) }
            let canRecover = stateLock.withLock { accessibilityTrusted && started }
            if canRecover {
                let enabled = driver.reenable() && driver.isEnabled
                if let change = transitionHealth(to: enabled) { changes.append(change) }
            }
        }
        for change in changes { change.callback(change.value) }
    }

    private func driverStoppedUnexpectedly() {
        let change = lifecycleLock.withLock { transitionHealth(to: false) }
        notify(change)
    }

    private func notify(_ change: (callback: @Sendable (Bool) -> Void, value: Bool)?) {
        if let change { change.callback(change.value) }
    }

    private func transitionHealth(to value: Bool) -> (callback: @Sendable (Bool) -> Void, value: Bool)? {
        stateLock.withLock {
            gate.setOutage(!value)
            guard healthy != value else { return nil }
            healthy = value
            gate.bumpRevision()
            return healthChangeCallback.map { ($0, value) }
        }
    }
}
