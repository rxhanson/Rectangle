import Cocoa

final class LayoutHelperWindowElement: AccessibilityElement {
    private let id: CGWindowID
    init(_ element: AXUIElement, windowID: CGWindowID) {
        id = windowID
        super.init(element)
        setMessagingTimeout(0.05)
    }
    override var windowId: CGWindowID? { id }
}

struct LayoutHelperWindowSnapshot {
    let id: CGWindowID
    let pid: pid_t
    let bundleID: String
    let title: String
    let frame: CGRect
    let resizable: Bool?
    let element: AXUIElement?
    var isMinimized = false
    var isLayoutWindow: Bool?

    var previewKey: LayoutHelperPreviewKey {
        LayoutHelperPreviewKey(id: id, pid: pid,
                               width: Int(frame.width.rounded()), height: Int(frame.height.rounded()))
    }

    func accessibilityElement() -> LayoutHelperWindowElement? {
        element.map { LayoutHelperWindowElement($0, windowID: id) }
    }
}

/// Keeps app groups and their window order stable during one helper session.
struct LayoutHelperWindowOrder {
    private var groups: [String] = []
    private var windows: [String: [CGWindowID]] = [:]

    mutating func ordered(_ candidates: [(CGWindowID, String)]) -> [CGWindowID] {
        let live = Dictionary(uniqueKeysWithValues: candidates)
        for group in groups { windows[group]?.removeAll { live[$0] != group } }
        for (id, group) in candidates {
            if !groups.contains(group) { groups.append(group) }
            if windows[group]?.contains(id) != true { windows[group, default: []].append(id) }
        }
        return groups.flatMap { windows[$0] ?? [] }
    }
}

/// Background AX catalog with bounded per-app read budgets (up to 3 concurrent apps).
final class LayoutHelperWindowCatalog {
    private struct Application {
        let pid: pid_t, bundle: String, name: String
        let infos: [WindowInfo]
    }
    private struct Batch {
        let windows: [LayoutHelperWindowSnapshot], checked: Set<CGWindowID>, timedOut: Bool
        var observer: AXObserver?
    }
    private final class Cancellation {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private(set) var snapshots: [CGWindowID: LayoutHelperWindowSnapshot] = [:]
    private var applications: [pid_t: Application] = [:]
    private var order: [CGWindowID] = []
    private var waiting: [pid_t] = []
    private var running = Set<pid_t>()
    private var demands: [CGWindowID: [(LayoutHelperWindowSnapshot?) -> Void]] = [:]
    private var rejected = Set<CGWindowID>()
    private var observers: [pid_t: AXObserver] = [:]
    private var generation = 0, refreshID = 0
    private(set) var isEnumerating = false
    private var enumerationRunning = false, refreshAgain = false
    private var invalidation: DispatchWorkItem?, updateDelivery: DispatchWorkItem?
    private var cancellation = Cancellation()
    private let windowList: () -> [WindowInfo]
    private let excludedWindowID: () -> CGWindowID?
    private var excludedID: CGWindowID?
    private(set) var isSuspended = false
    private(set) var hasCurrentInventory = false
    var didUpdate: (() -> Void)?
    var isRefreshing: Bool { isEnumerating || !running.isEmpty || !waiting.isEmpty }

    init(windowList: @escaping () -> [WindowInfo] = { WindowUtil.getWindowList(all: true, forceRefresh: true) },
         excludedWindowID: @escaping () -> CGWindowID? = { Defaults.todo.userEnabled ? TodoManager.cachedWindowID : nil }) {
        self.windowList = windowList
        self.excludedWindowID = excludedWindowID
    }

    func stop() {
        isSuspended = false
        discardPendingWork()
        didUpdate = nil
    }
    func clear() {
        stop()
        hasCurrentInventory = false
        snapshots.removeAll()
        applications.removeAll()
        order.removeAll()
        rejected.removeAll()
        excludedID = nil
    }
    func suspendForPlacement() {
        guard !isSuspended else { return }
        isSuspended = true
        discardPendingWork()
    }
    func resumeAfterPlacement() {
        guard isSuspended else { return }
        isSuspended = false
        refresh()
    }

    private func discardPendingWork() {
        generation += 1
        refreshID += 1
        isEnumerating = false
        refreshAgain = false
        cancellation.cancel()
        cancellation = Cancellation()
        updateDelivery?.cancel()
        updateDelivery = nil
        invalidation?.cancel()
        invalidation = nil
        waiting.removeAll()
        demands.removeAll()
        for observer in observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observers.removeAll()
    }

    func layoutWindowQualification(for id: CGWindowID) -> Bool? {
        id == excludedID || rejected.contains(id) ? false : snapshots[id]?.isLayoutWindow
    }

    func windows(on screen: NSScreen) -> [LayoutHelperWindowSnapshot] {
        let detection = ScreenDetection()
        let ignored = Set((Defaults.disabledApps.typedValue ?? []) + (Defaults.fullIgnoreBundleIds.typedValue ?? []))
        return order.compactMap { snapshots[$0] }.filter { snapshot in
            !ignored.contains(snapshot.bundleID)
                && Self.matchesScreen(detection.screenContaining(snapshot.frame, screens: NSScreen.screens), requested: screen)
        }
    }

    static func matchesScreen(_ candidate: NSScreen?, requested: NSScreen) -> Bool {
        guard let candidate else { return false }
        return candidate === requested || candidate.frame == requested.frame
    }

    static func admits(onScreen: Bool, minimized: Bool?) -> Bool {
        minimized == true || onScreen
    }

    func refresh() {
        guard !isSuspended else { return }
        guard !enumerationRunning else {
            refreshAgain = true
            isEnumerating = true
            return
        }
        enumerationRunning = true
        isEnumerating = true
        let excludedTodo = excludedWindowID()
        excludedID = excludedTodo
        let appInfo = NSWorkspace.shared.runningApplications.reduce(into: [pid_t: (String, String)]()) { result, app in
            guard !app.isTerminated, !app.isHidden, app.activationPolicy == .regular else { return }
            result[app.processIdentifier] = (app.bundleIdentifier ?? "", app.localizedName ?? String(localized: "Window"))
        }
        refreshID += 1
        let request = refreshID, epoch = generation, cancellation = cancellation
        let windowList = windowList
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let infos = (cancellation.isCancelled ? [] : windowList()).filter {
                $0.level == 0 && $0.pid != getpid()
                    && LayoutHelperGeometry.valid($0.frame) && $0.id != excludedTodo
            }
            let apps = Dictionary(grouping: infos, by: \.pid).reduce(into: [pid_t: Application]()) { result, group in
                guard let app = appInfo[group.key] else { return }
                result[group.key] = Application(pid: group.key, bundle: app.0, name: app.1, infos: group.value)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.enumerationRunning = false
                self.isEnumerating = false
                let again = self.refreshAgain
                self.refreshAgain = false
                if self.generation == epoch, self.refreshID == request, !self.isSuspended {
                    self.apply(infos: infos, applications: apps)
                }
                if again { self.refresh() }
            }
        }
    }

    private func apply(infos: [WindowInfo], applications: [pid_t: Application]) {
        self.applications = applications
        order = infos.filter { applications[$0.pid] != nil }.map(\.id)
        for (pid, observer) in observers where applications[pid] == nil {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            observers.removeValue(forKey: pid)
        }
        let live = Set(order)
        let onScreenIDs = Set(infos.filter(\.isOnScreen).map(\.id))
        rejected.formIntersection(live)
        snapshots = snapshots.filter { id, snapshot in
            live.contains(id) && applications[snapshot.pid] != nil
                && (onScreenIDs.contains(id) || snapshot.isMinimized)
        }
        for app in applications.values {
            for info in app.infos where info.isOnScreen && snapshots[info.id] == nil && !rejected.contains(info.id) {
                snapshots[info.id] = LayoutHelperWindowSnapshot(
                    id: info.id, pid: info.pid, bundleID: app.bundle,
                    title: app.name, frame: info.frame, resizable: nil, element: nil
                )
            }
        }
        var seen = Set<pid_t>()
        let onScreenPIDs = infos.filter(\.isOnScreen).map(\.pid).filter {
            applications[$0] != nil && !running.contains($0) && seen.insert($0).inserted
        }
        let offScreenPIDs = infos.filter { !$0.isOnScreen }.map(\.pid).filter {
            applications[$0] != nil && !running.contains($0) && seen.insert($0).inserted
        }
        waiting = onScreenPIDs + offScreenPIDs
        hasCurrentInventory = true
        failMissingDemands()
        scheduleUpdate()
        pump()
    }

    private func failMissingDemands() {
        let missing = demands.keys.filter { id in
            guard let snapshot = snapshots[id], let app = applications[snapshot.pid] else { return true }
            return !app.infos.contains { $0.id == id }
        }
        missing.flatMap { demands.removeValue(forKey: $0) ?? [] }.forEach { $0(nil) }
    }

    func resolve(_ id: CGWindowID, completion: @escaping (LayoutHelperWindowSnapshot?) -> Void) {
        guard !isSuspended, let snapshot = snapshots[id], applications[snapshot.pid] != nil else {
            completion(nil)
            return
        }
        demands[id, default: []].append(completion)
        if !running.contains(snapshot.pid) {
            waiting.removeAll { $0 == snapshot.pid }
            waiting.insert(snapshot.pid, at: 0)
        }
        pump()
    }

    private func pump() {
        guard !isSuspended else { return }
        while running.count < 3, !waiting.isEmpty {
            let pid = waiting.removeFirst()
            guard let app = applications[pid], running.insert(pid).inserted else { continue }
            let epoch = generation, cancellation = cancellation, observe = observers[pid] == nil
            let context = Unmanaged.passUnretained(self).toOpaque()
            let preferred = demands.keys.first(where: { snapshots[$0]?.pid == pid }).flatMap { snapshots[$0]?.element }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let batch = Self.scan(app, observe: observe, context: context, preferred: preferred, cancellation: cancellation)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.running.remove(pid)
                    guard self.applications[pid] != nil else {
                        self.failMissingDemands()
                        self.pump()
                        return
                    }
                    guard epoch == self.generation else {
                        if !self.isSuspended, self.didUpdate != nil, !self.waiting.contains(pid) { self.waiting.append(pid) }
                        self.pump()
                        return
                    }
                    let live = Set(self.order), found = Set(batch.windows.map(\.id))
                    if !batch.timedOut {
                        for id in batch.checked where !found.contains(id) {
                            self.snapshots.removeValue(forKey: id)
                            self.rejected.insert(id)
                        }
                    }
                    for window in batch.windows where live.contains(window.id) {
                        self.snapshots[window.id] = window
                        self.rejected.remove(window.id)
                    }
                    if let observer = batch.observer, self.observers[pid] == nil {
                        self.observers[pid] = observer
                        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                    }
                    for id in app.infos.map(\.id) where batch.checked.contains(id) || batch.timedOut || batch.checked.isEmpty {
                        let callbacks = self.demands.removeValue(forKey: id) ?? []
                        let fresh = batch.windows.first { $0.id == id }
                        callbacks.forEach { $0(fresh) }
                    }
                    self.scheduleUpdate()
                    if self.demands.keys.contains(where: { self.snapshots[$0]?.pid == pid }), !self.waiting.contains(pid) {
                        self.waiting.insert(pid, at: 0)
                    }
                    self.pump()
                }
            }
        }
    }

    private func scheduleUpdate() {
        guard updateDelivery == nil else { return }
        let epoch = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == epoch else { return }
            self.updateDelivery = nil
            self.didUpdate?()
        }
        updateDelivery = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0, execute: work)
    }

    private func invalidate() {
        guard !isSuspended, didUpdate != nil, invalidation == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.invalidation = nil
            if self.didUpdate != nil { self.refresh() }
        }
        invalidation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private static func scan(_ application: Application, observe: Bool, context: UnsafeMutableRawPointer,
                             preferred: AXUIElement?, cancellation: Cancellation) -> Batch {
        guard !cancellation.isCancelled else { return Batch(windows: [], checked: [], timedOut: false) }
        let reader = AccessibilityReadBatch(budget: 0.15)
        let app = AXUIElementCreateApplication(application.pid)
        guard let elements = reader.value(app, kAXWindowsAttribute) as? [AXUIElement] else {
            return Batch(windows: [], checked: [], timedOut: true)
        }
        var result: [LayoutHelperWindowSnapshot] = [], checked = Set<CGWindowID>(), matched = Set<CGWindowID>()
        let ordered = preferred.map { p in [p] + elements.filter { !CFEqual($0, p) } } ?? elements
        for element in ordered {
            guard reader.available, !cancellation.isCancelled else { break }
            let id = reader.windowID(element)
            guard let info = application.infos.first(where: { $0.id == id }) else { continue }
            matched.insert(info.id)
            defer { if reader.available { checked.insert(info.id) } }
            guard reader.value(element, kAXRoleAttribute) as? String == kAXWindowRole else { continue }
            let subrole = reader.value(element, kAXSubroleAttribute) as? String
            if subrole == kAXSystemDialogSubrole || subrole == kAXFloatingWindowSubrole { continue }
            let minimized = reader.value(element, kAXMinimizedAttribute) as? Bool
            guard Self.admits(onScreen: info.isOnScreen, minimized: minimized) else { continue }
            if reader.value(element, "AXFullScreen") as? Bool == true { continue }
            guard let position: CGPoint = reader.wrapped(element, kAXPositionAttribute, type: .cgPoint),
                  let size: CGSize = reader.wrapped(element, kAXSizeAttribute, type: .cgSize) else { continue }
            let frame = CGRect(origin: position, size: size)
            guard LayoutHelperGeometry.valid(frame) else { continue }
            let title = reader.value(element, kAXTitleAttribute) as? String
            let resizable = reader.settable(element, kAXSizeAttribute)
            let isMainWindow = reader.value(element, kAXMainAttribute) as? Bool
            guard reader.available, !cancellation.isCancelled else { break }
            result.append(LayoutHelperWindowSnapshot(
                id: info.id, pid: application.pid, bundleID: application.bundle,
                title: title.flatMap { $0.isEmpty ? nil : $0 } ?? application.name,
                frame: frame, resizable: resizable, element: element,
                isMinimized: minimized == true,
                isLayoutWindow: subrole == kAXStandardWindowSubrole || (subrole == nil && isMainWindow == true)
            ))
        }
        if reader.available { checked.formUnion(application.infos.map(\.id).filter { !matched.contains($0) }) }
        var observer: AXObserver?
        if observe, reader.available, !cancellation.isCancelled {
            let callback: AXObserverCallback = { _, _, _, context in
                guard let context else { return }
                Unmanaged<LayoutHelperWindowCatalog>.fromOpaque(context).takeUnretainedValue().invalidate()
            }
            if AXObserverCreate(application.pid, callback, &observer) == .success, let observer {
                for note in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                             kAXWindowMovedNotification, kAXWindowResizedNotification] where reader.available {
                    reader.observe(observer, app, note, context: context)
                }
            }
        }
        return Batch(windows: result, checked: checked, timedOut: reader.timedOut, observer: observer)
    }
}
