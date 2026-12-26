/// EventMonitor.swift

import Cocoa

protocol EventMonitor {
    var running: Bool { get }
    
    func start()
    func stop()
}

public class PassiveEventMonitor: EventMonitor {
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private let mask: NSEvent.EventTypeMask
    private let handler: (NSEvent) -> Void

    var running: Bool { localMonitor != nil && globalMonitor != nil }
    
    public init(mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) {
        self.mask = mask
        self.handler = handler
    }
    
    deinit {
        stop()
    }
    
    public func start() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            self.handler(event)
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler)
    }
    
    public func stop() {
        if localMonitor != nil {
            NSEvent.removeMonitor(localMonitor!)
            localMonitor = nil
        }
        if globalMonitor != nil {
            NSEvent.removeMonitor(globalMonitor!)
            globalMonitor = nil
        }
    }
}

public class ActiveEventMonitor: EventMonitor {
    // start(), stop(), app launches and activations, and the taps' own re-enable
    // can all run at once - the last of those arrives on the taps' thread while
    // the others come from the main thread - so the taps and their thread are guarded.
    private let lock = NSLock()
    private var started = false
    private var thread: RunLoopThread?
    private var sessionTap: CFMachPort?
    /// When access is limited to the apps the user chose (macOS 27.3), a session
    /// tap is created but never receives an event, while a tap on an allowed app
    /// does. So in that case there is one tap for each allowed app instead.
    private var appTaps = [pid_t: CFMachPort]()
    private var workspaceObservers = [NSObjectProtocol]()
    private let mask: NSEvent.EventTypeMask
    public let filterer: (NSEvent) -> Bool
    public let handler: (NSEvent) -> Void

    var running: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    public init(mask: NSEvent.EventTypeMask, filterer: @escaping (NSEvent) -> Bool, handler: @escaping (NSEvent) -> Void) {
        self.mask = mask
        self.filterer = filterer
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        if AppControlAccess.limitedToChosenApps {
            thread = RunLoopThread(mode: .default, qualityOfService: .userInteractive, start: true)
            tapAllowedApps()
        } else {
            // Only a trusted process can create a tap. Failing silently here
            // leaves every consumer of this monitor looking simply broken, with
            // nothing anywhere to say why.
            guard let tap = createTap(pid: nil) else {
                Logger.log("Unable to create an event tap - accessibility may no longer be authorized")
                return
            }
            thread = RunLoopThread(mode: .default, qualityOfService: .userInteractive, start: true)
            add(tap)
            sessionTap = tap
        }
        started = true
        observeWorkspace()
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard started else { return }
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        if let tap = sessionTap { remove(tap) }
        sessionTap = nil
        appTaps.values.forEach { remove($0) }
        appTaps.removeAll()
        thread?.cancel()
        thread = nil
        started = false
    }

    /// macOS disables a tap whose callback ran long, or on some user input.
    /// Re-enabling the existing port is both the documented remedy and safer
    /// than tearing the monitor down from inside its own callback, which
    /// races any concurrent stop().
    fileprivate func reEnable() {
        lock.lock()
        defer { lock.unlock() }
        if let tap = sessionTap { CGEvent.tapEnable(tap: tap, enable: true) }
        appTaps.values.forEach { CGEvent.tapEnable(tap: $0, enable: true) }
    }

    private func createTap(pid: pid_t?) -> CFMachPort? {
        let userInfo = CUtil.bridge(obj: self)
        if let pid {
            return CGEvent.tapCreateForPid(pid: pid, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask.rawValue, callback: tapCallback, userInfo: userInfo)
        }
        return CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask.rawValue, callback: tapCallback, userInfo: userInfo)
    }

    private func add(_ tap: CFMachPort) {
        thread?.runLoop?.add(tap, forMode: .default)
    }

    private func remove(_ tap: CFMachPort) {
        thread?.runLoop?.remove(tap, forMode: .default)
        CGEvent.tapEnable(tap: tap, enable: false)
        // CoreGraphics holds internal references to the CFMachPort from tapCreate, so
        // releasing ours never deallocates it; without an explicit invalidate, the
        // WindowServer keeps the (disabled) tap registration until the process exits.
        // stop()/start() cycles (app switches while snapping is active, and the
        // tapDisabledByTimeout recovery below) would otherwise each leak one entry,
        // degrading system-wide input latency once they accumulate.
        CFMachPortInvalidate(tap)
    }

    // MARK: - Access limited to chosen apps

    /// Access can change at any time, so it is checked again whenever an app
    /// launches or comes to the front.
    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [NSWorkspace.didLaunchApplicationNotification,
                                          NSWorkspace.didActivateApplicationNotification,
                                          NSWorkspace.didTerminateApplicationNotification]
        workspaceObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.update(for: app, terminated: name == NSWorkspace.didTerminateApplicationNotification)
            }
        }
    }

    private func update(for app: NSRunningApplication, terminated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard started else { return }
        if terminated {
            if let tap = appTaps.removeValue(forKey: app.processIdentifier) { remove(tap) }
            return
        }
        let limited = AppControlAccess.limitedToChosenApps
        if limited, let tap = sessionTap {
            remove(tap)
            sessionTap = nil
            tapAllowedApps()
        } else if !limited, sessionTap == nil {
            appTaps.values.forEach { remove($0) }
            appTaps.removeAll()
            if let tap = createTap(pid: nil) {
                add(tap)
                sessionTap = tap
            }
        } else if limited {
            updateAppTap(for: app)
        }
    }

    private func tapAllowedApps() {
        NSWorkspace.shared.runningApplications.forEach { updateAppTap(for: $0) }
    }

    private func updateAppTap(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy != .prohibited,
              let bundleIdentifier = app.bundleIdentifier
        else { return }
        let allowed = AppControlAccess.mayControl(bundleIdentifier: bundleIdentifier)
        if allowed, appTaps[pid] == nil, let tap = createTap(pid: pid) {
            add(tap)
            appTaps[pid] = tap
        } else if !allowed, let tap = appTaps.removeValue(forKey: pid) {
            remove(tap)
        }
    }
}

fileprivate func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    var filtered = false
    if let ptr = refcon {
        let eventMonitor = CUtil.bridge(ptr: ptr) as ActiveEventMonitor
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            eventMonitor.reEnable()
        } else {
            if let nsEvent = NSEvent(cgEvent: event) {
                filtered = eventMonitor.filterer(nsEvent)
                DispatchQueue.main.async { eventMonitor.handler(nsEvent) }
            }
        }
    }
    return filtered ? nil : Unmanaged.passUnretained(event)
}
