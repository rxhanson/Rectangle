import Cocoa

final class WindowDividerManager {
    static let shared = WindowDividerManager()

    private struct Entry {
        let id: CGWindowID
        let element: AccessibilityElement
        let identity: WindowDividerPreparedPair.Input
        let app: NSRunningApplication
        let screen: NSScreen
        let workArea: CGRect
        var frame: CGRect
        let recordedAt = ProcessInfo.processInfo.systemUptime
    }
    private final class Pair {
        var left: Entry
        var right: Entry
        let axis: WindowDividerSplitAxis
        var settleUntil: TimeInterval = 0
        var observedAt: TimeInterval = 0
        var prepared: WindowDividerPreparedPair?
        var divider: CGFloat { (axis.rect(left.frame).maxX + axis.rect(right.frame).minX) / 2 }
        var center: CGPoint { point(at: divider) }
        func point(at value: CGFloat) -> CGPoint { axis.point(value, cross: axis.rect(left.frame).midY) }
        var hoverFrame: CGRect {
            axis.rect(CGRect(x: divider - 24, y: axis.rect(left.frame).midY - 54, width: 48, height: 108))
        }
        init(left: Entry, right: Entry, axis: WindowDividerSplitAxis) {
            self.left = left; self.right = right; self.axis = axis
        }
    }

    private let windowHistory: WindowHistory
    private let notifications: NotificationCenter
    private var entries: [CGWindowID: Entry] = [:]
    private var observedHistory: [CGWindowID: RectangleAction] = [:]
    private var pairs: [UInt32: Pair] = [:]
    private var shown: Pair?
    private var active: Pair?
    private var resize: WindowDividerResize?
    private var operation: WindowDividerOperation?
    private(set) var operationGeneration = 0
    private var observationRunning = false
    private var observationGeneration = 0
    private(set) var recordGeneration = 0
    private var recordRequests: [CGWindowID: UUID] = [:]
    private var recordRunning = false
    private var pendingRecords: [CGWindowID: () -> Void] = [:]
    private var hoverTimer: Timer?
    private var pointerOffset: CGFloat = 0
    private var snapshotTask: Task<Void, Never>?
    private var snapshotRequest: UUID?
    private let snapshot = WindowDividerSnapshot()
    private var sizeWarning: WindowSizeWarning?
    private var dragging = false
    private lazy var panel = WindowDividerPanel()
    private lazy var overlay = WindowDividerOverlay()
    private var observations: [NSObjectProtocol] = []
    private var mouseMonitor: Any?
    private var localMonitor: Any?

    private var started = false
    private(set) var monitoring = false

    init(windowHistory: WindowHistory = AppDelegate.windowHistory,
         notifications: NotificationCenter = .default) {
        self.windowHistory = windowHistory
        self.notifications = notifications
    }

    func start() {
        guard !started else { return }
        started = true
        refreshMonitoring()
    }

    func refreshMonitoring() {
        guard started else { return }
        if monitoring { clear() }
        if Defaults.windowDivider.enabled {
            if !monitoring { startMonitoring() }
        } else if monitoring {
            monitoring = false
            for token in observations {
                notifications.removeObserver(token)
                NSWorkspace.shared.notificationCenter.removeObserver(token)
            }
            observations.removeAll()
            if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor); self.mouseMonitor = nil }
        }
    }

    private func startMonitoring() {
        monitoring = true
        if Defaults.windowDividerEnhanced.enabled { _ = WindowDividerCapturePermission.previewsAllowed }

        observations.append(Notification.Name.windowActionCompleted.onPost(center: notifications, queue: .main) { [weak self] _ in
            self?.recordCompletedActions()
        })
        observations.append(Notification.Name.windowActionWillExecute.onPost(center: notifications, queue: .main) { [weak self] note in
            self?.handleWindowActionWillExecute(note.object as? ExecutionParameters)
        })
        panel.onBegin = { [weak self] x in self?.begin(pointerX: x) ?? false }
        panel.onDrag = { [weak self] x in
            guard let self, self.dragging, let pair = self.active,
                  let preview = self.resize?.preview(to: x - self.pointerOffset) else { return }
            self.panel.show(at: pair.point(at: preview).screenFlipped, axis: pair.axis)
            self.overlay.show(in: pair.left.frame.union(pair.right.frame).screenFlipped, divider: preview,
                              gap: self.resize?.geometry.gap ?? 0, axis: pair.axis, below: self.panel)
        }
        panel.onEnd = { [weak self] in self?.endDrag() }
        panel.onReset = { [weak self] in self?.reset() }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            self?.handleInterruption(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            if event.type == .keyDown || self?.panel.containsPointerEvent(event) != true { self?.handleInterruption(event) }
            return event
        }
        for name in [NSApplication.didChangeScreenParametersNotification, NSApplication.willTerminateNotification] {
            observations.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.clear() })
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
            observations.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.interrupt(animated: false) })
        }
        observations.append(workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                self?.recordGeneration &+= 1
                self?.pendingRecords.removeAll()
                self?.recordRequests.removeAll()
                self?.interrupt(animated: false)
            })
    }

    private func screenID(_ screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    func containsPointerEvent(_ event: NSEvent) -> Bool {
        return monitoring && (dragging || panel.containsPointerEvent(event))
    }

    private func handleWindowActionWillExecute(_ parameters: ExecutionParameters?) {
        guard monitoring else { return }
        recordGeneration &+= 1
        pendingRecords.removeAll()
        recordRequests.removeAll()
        let targetID = parameters?.windowId
            ?? parameters?.windowElement?.windowId
            ?? AccessibilityElement.getFrontWindowElement()?.windowId
        if parameters?.action == .restore {
            if let targetID {
                observedHistory.removeValue(forKey: targetID)
                retire(id: targetID)
            } else {
                observedHistory.removeAll()
            }
        } else if let targetID {
            observedHistory.removeValue(forKey: targetID)
        }
        interrupt()
    }

    private func recordCompletedActions() {
        guard Defaults.windowDivider.enabled else { return }
        let current = windowHistory.lastRectangleActions
        for id in Array(observedHistory.keys) where current[id] == nil {
            observedHistory.removeValue(forKey: id)
            retire(id: id)
        }
        for (id, recorded) in current {
            let previous = observedHistory[id]
            if previous == nil || previous?.rect != recorded.rect
                || previous?.action != recorded.action
                || previous?.subAction != recorded.subAction
                || previous?.count != recorded.count {
                observedHistory[id] = recorded
                record(id: id, frame: recorded.rect)
            }
        }
    }

    private func record(id: CGWindowID, frame: CGRect) {
        guard Defaults.windowDivider.enabled else { return }
        recordRequests.removeValue(forKey: id)
        pendingRecords.removeValue(forKey: id)

        guard let screen = ScreenDetection().screenContaining(frame, screens: NSScreen.screens) else {
            retire(id: id)
            return
        }
        let area = screen.adjustedVisibleFrame(TodoManager.isTodoWindow(id))
        if let old = entries[id],
           !WindowDividerGeometry.matches(old.frame, frame, tolerance: 1)
               || old.screen != screen || old.workArea != area {
            retire(id: id)
        }
        guard let pid = WindowUtil.getWindowList(ids: [id], forceRefresh: true).first?.pid,
              let app = NSRunningApplication(processIdentifier: pid), !app.isHidden, !app.isTerminated else {
            return
        }
        let identity = WindowDividerPreparedPair.Input(id: id, pid: pid)
        let gap = max(0, CGFloat(Defaults.gapSize.value))
        let bounds = GapCalculation.applyGaps(area, gapSize: Float(gap),
            skipTopGap: Defaults.skipGapTopEdge.enabled).screenFlipped
        guard let axis = WindowDividerGeometry.axis(for: frame, in: bounds) else {
            return
        }
        let extent = axis.rect(bounds)
        let requestID = UUID()
        recordRequests[id] = requestID
        entries = entries.filter { !$0.value.app.isTerminated }
        let generation = recordGeneration
        pendingRecords[id] = { [weak self] in
            guard let self else { return }
            self.recordRunning = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var resolvedElement: AXUIElement?
                let visibleOrder = Self.settledInventory(id: id, pid: pid, frame: frame,
                    isCurrent: { NSRunningApplication(processIdentifier: pid)?.isTerminated == false },
                    eligible: {
                        if resolvedElement == nil, let resolved = WindowDividerPreparedPair.read(identity) {
                            resolvedElement = resolved.element
                        }
                        return resolvedElement != nil
                    }, inventory: { WindowUtil.getWindowList(all: false, forceRefresh: true) })
                let existing = visibleOrder == nil ? [] : WindowUtil.getWindowList(all: true, forceRefresh: true)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    defer { self.recordRunning = false; self.pumpRecord() }
                    guard self.recordGeneration == generation, self.recordRequests[id] == requestID else { return }
                    self.recordRequests.removeValue(forKey: id)
                    guard Defaults.windowDivider.enabled, let visibleOrder, let resolvedElement else {
                        return
                    }
                    let element = AccessibilityElement(resolvedElement)
                    let entry = Entry(id: id, element: element, identity: identity, app: app, screen: screen,
                                      workArea: area, frame: frame)
                    self.entries[id] = entry
                    self.recordPair(entry, visibleOrder: visibleOrder, existing: existing,
                        axis: axis, extent: extent, gap: gap)
                }
            }
        }
        pumpRecord()
    }

    /// Wait until the window server list reflects the settled AX frame.
    static func settledInventory(id: CGWindowID, pid: pid_t, frame: CGRect, isCurrent: () -> Bool,
                                 eligible: () -> Bool, inventory: () -> [WindowInfo],
                                 now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                 pause: () -> Void = { Thread.sleep(forTimeInterval: 0.025) }) -> [WindowInfo]? {
        let deadline = now() + 0.25
        repeat {
            guard isCurrent() else { return nil }
            if eligible() {
                let visible = inventory()
                if let member = visible.first(where: { $0.id == id }) {
                    guard member.pid == pid else { return nil }
                    if member.isOnScreen && WindowDividerGeometry.matches(member.frame, frame), isCurrent() { return visible }
                }
            }
            guard now() < deadline else { return nil }
            pause()
        } while now() <= deadline
        return nil
    }

    private func pumpRecord() {
        guard !recordRunning, let next = pendingRecords.first else { return }
        pendingRecords.removeValue(forKey: next.key)
        next.value()
    }

    private func retire(id: CGWindowID) {
        entries.removeValue(forKey: id)
        pendingRecords.removeValue(forKey: id)
        recordRequests.removeValue(forKey: id)
        if let active, active.left.id == id || active.right.id == id { interrupt() }
        for (display, pair) in pairs where pair.left.id == id || pair.right.id == id {
            if shown === pair { interrupt() }
            pairs.removeValue(forKey: display)
        }
    }

    private func workAreaIsCurrent(_ pair: Pair) -> Bool {
        guard let screen = NSScreen.screens.first(where: { screenID($0) == screenID(pair.left.screen) }) else { return false }
        return [pair.left, pair.right].allSatisfy {
            screen.adjustedVisibleFrame(TodoManager.isTodoWindow($0.id)) == $0.workArea
        }
    }

    private func recordPair(_ entry: Entry, visibleOrder: [WindowInfo],
                            existing: [WindowInfo], axis: WindowDividerSplitAxis,
                            extent: CGRect, gap: CGFloat) {
        let id = entry.id
        let normalized = axis.rect(entry.frame)
        let liveIDs = Self.retainedWindowIDs(recorded: Set(entries.keys), existing: existing, recording: id)
        entries = entries.filter { liveIDs.contains($0.key) }
        if entries.count > 32, let oldest = entries.values.filter({ $0.id != id }).min(by: { $0.recordedAt < $1.recordedAt }) { entries.removeValue(forKey: oldest.id) }
        let orderedEntries = entries.values.sorted { a, b in
            (visibleOrder.firstIndex(where: { $0.id == a.id }) ?? Int.max)
                < (visibleOrder.firstIndex(where: { $0.id == b.id }) ?? Int.max)
        }
        for other in orderedEntries where other.id != id && screenID(other.screen) == screenID(entry.screen) && other.workArea == entry.workArea {
            guard !other.app.isTerminated, visibleOrder.contains(where: {
                $0.id == other.id && $0.pid == other.app.processIdentifier
                    && WindowDividerGeometry.matches($0.frame, other.frame)
            }) else { continue }
            let left = normalized.minX < axis.rect(other.frame).minX ? entry : other
            let right = left.id == id ? other : entry
            guard abs(axis.rect(left.frame).minX - extent.minX) <= 3,
                  abs(axis.rect(right.frame).maxX - extent.maxX) <= 3,
                  let geometry = WindowDividerGeometry(left: left.frame, right: right.frame, axis: axis),
                  abs(geometry.gap - gap) <= 3 else { continue }
            let key = screenID(entry.screen)
            if let current = pairs[key], current.left.id == left.id, current.right.id == right.id,
               WindowDividerGeometry.matches(current.left.frame, left.frame),
               WindowDividerGeometry.matches(current.right.frame, right.frame) { return }
            if let previous = pairs[key], active == nil, shown === previous { interrupt() }
            pairs[key] = Pair(left: left, right: right, axis: axis)
            startHoverTimer()
            return
        }
    }

    private func startHoverTimer() {
        guard hoverTimer == nil else { return }
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in self?.poll() }
        hoverTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func poll() {
        guard Defaults.windowDivider.enabled else { clear(); return }
        pairs = pairs.filter { !$0.value.left.app.isTerminated && !$0.value.right.app.isTerminated }
        guard !pairs.isEmpty else { interrupt(); hoverTimer?.invalidate(); hoverTimer = nil; return }
        let point = NSEvent.mouseLocation.screenFlipped
        guard let pair = active ?? pairs.values.first(where: { $0.hoverFrame.contains(point) }) else { panel.hide(); shown = nil; return }
        guard workAreaIsCurrent(pair) else {
            retire(id: pair.left.id)
            retire(id: pair.right.id)
            return
        }
        guard active == nil else { return }
        guard !observationRunning else { return }
        let left = pair.left.identity, right = pair.right.identity
        observationRunning = true
        let generation = observationGeneration
        let ownedPIDs: Set<pid_t> = [pair.left.app.processIdentifier, pair.right.app.processIdentifier, getpid()]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let infos = WindowUtil.getWindowList(all: false, forceRefresh: true)
            let preparation = WindowDividerPreparedPair(left: left, right: right)
            let passive = WindowDividerPreparedPair.passiveCaptureOverlayIDs(in: infos, at: point, ownedPIDs: ownedPIDs)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.observationRunning = false
                guard self.observationGeneration == generation, self.active == nil,
                      self.pairs[self.screenID(pair.left.screen)] === pair,
                      pair.hoverFrame.contains(NSEvent.mouseLocation.screenFlipped) else { return }
                guard let preparation, self.visible(pair, in: infos, ignoring: passive) else {
                    pair.prepared = nil
                    self.panel.hide(); self.shown = nil
                    return
                }
                guard let l = infos.first(where: { $0.id == pair.left.id })?.frame,
                      let r = infos.first(where: { $0.id == pair.right.id })?.frame,
                      let original = WindowDividerGeometry(left: pair.left.frame, right: pair.right.frame, axis: pair.axis),
                      original.containsPair(left: l, right: r) else {
                    if ProcessInfo.processInfo.systemUptime < pair.settleUntil { return }
                    self.pairs.removeValue(forKey: self.screenID(pair.left.screen))
                    self.interrupt(); return
                }
                pair.left.frame = l; pair.right.frame = r
                pair.prepared = preparation
                pair.observedAt = ProcessInfo.processInfo.systemUptime
                self.shown = pair
                self.showHandle(pair)
            }
        }
    }

    private func visible(_ pair: Pair, in infos: [WindowInfo], ignoring: Set<CGWindowID> = []) -> Bool {
        guard !pair.left.app.isTerminated, !pair.right.app.isTerminated,
              infos.contains(where: { $0.id == pair.left.id && $0.pid == pair.left.app.processIdentifier }),
              infos.contains(where: { $0.id == pair.right.id && $0.pid == pair.right.app.processIdentifier }) else { return false }
        return WindowDividerGeometry.unobscured(left: pair.left.id, right: pair.right.id,
                                                in: infos, near: pair.hoverFrame,
                                                ignoring: ignoring.union(Set([panel, overlay].compactMap { CGWindowID(exactly: $0.windowNumber) })))
    }

    private func begin(pointerX: CGFloat? = nil, resetting: Bool = false) -> Bool {
        sizeWarning?.hide()
        finishMovement()
        guard let pair = shown, pairs[screenID(pair.left.screen)] === pair,
              let prepared = pair.prepared, workAreaIsCurrent(pair),
              (resetting || ProcessInfo.processInfo.systemUptime - pair.observedAt < 0.3) else { panel.hide(); poll(); return false }
        let l = pair.left.element, r = pair.right.element
        guard WindowAnimator.shared.destination(for: l) == nil,
              WindowAnimator.shared.destination(for: r) == nil,
              let engine = WindowDividerResize(left: pair.left.frame, right: pair.right.frame, axis: pair.axis,
                  minimumLeft: WindowDividerGeometry.minimumExtent(reported: prepared.left.minimum,
                      current: pair.left.frame.size, axis: pair.axis),
                  minimumRight: WindowDividerGeometry.minimumExtent(reported: prepared.right.minimum,
                      current: pair.right.frame.size, axis: pair.axis)) else { return false }
        active = pair; resize = engine; dragging = true
        panel.holdVisible()
        let captureEnabled = WindowDividerSnapshot.enabled
        overlay.snapshotScreenFrame = captureEnabled ? pair.left.screen.frame : nil
        pointerOffset = (pointerX ?? pair.divider) - pair.divider
        overlay.show(in: engine.geometry.outer.screenFlipped, divider: pair.divider, gap: engine.geometry.gap, axis: pair.axis, below: panel)
        if captureEnabled { captureBackground(engine: engine, pair: pair) }
        return true
    }

    private func transition(to x: CGFloat) {
        guard let engine = resize, let pair = active,
              let target = engine.geometry.frames(at: x, minimumLeft: engine.minimumLeft, minimumRight: engine.minimumRight) else { interrupt(); return }
        dragging = false
        engine.cancelPreview()

        snapshotRequest = nil
        snapshotTask?.cancel(); snapshotTask = nil
        snapshot.clear()
        panel.hide(animated: false)
        overlay.show(in: engine.geometry.outer.screenFlipped,
                     divider: pair.axis.rect(target.left).maxX + engine.geometry.gap / 2,
                     gap: engine.geometry.gap, axis: pair.axis, below: panel)
        place(engine: engine, pair: pair, divider: x)
    }

    private func captureBackground(engine: WindowDividerResize, pair: Pair) {
        let request = UUID()
        snapshotRequest = request
        snapshot.prepare()
        snapshotTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let image = await self.snapshot.capture(frame: self.overlay.frame.screenFlipped,
                displayID: self.screenID(pair.left.screen), scale: pair.left.screen.backingScaleFactor)
            guard !Task.isCancelled, self.snapshotRequest == request, self.active === pair,
                  self.resize === engine, self.dragging else { return }
            self.snapshotRequest = nil
            self.snapshotTask = nil
            self.snapshot.clear()
            if let image, WindowDividerSnapshot.enabled { self.overlay.freeze(image) }
        }
    }

    private func place(engine: WindowDividerResize, pair: Pair, divider x: CGFloat) {
        guard let prepared = pair.prepared, workAreaIsCurrent(pair) else { interrupt(); return }
        operationGeneration &+= 1
        let generation = operationGeneration
        let operation = WindowDividerOperation()
        self.operation = operation
        let ignoring = Set([panel, overlay].compactMap { CGWindowID(exactly: $0.windowNumber) })
        let hoverFrame = pair.hoverFrame
        let policy = Defaults.enhancedUI.value
        let assistive = NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        let left = engine.left, right = engine.right, axis = pair.axis

        WindowAnimator.shared.cancel(for: pair.left.element)
        WindowAnimator.shared.cancel(for: pair.right.element)
        WindowAnimator.shared.afterPendingWrites(cancellation: { [weak self] in
            guard let self, self.operationGeneration == generation, self.operation === operation else { return }
            self.interrupt()
        }) { [weak self] in
            guard let self, self.operationGeneration == generation, self.operation === operation,
                  self.active === pair, self.workAreaIsCurrent(pair) else {
                self?.interrupt()
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = prepared.place(left: left, right: right, axis: axis, divider: x,
                    ignoring: ignoring, hoverFrame: hoverFrame, policy: policy, assistive: assistive, operation: operation)
                let observed = result == nil && operation.isCurrent ? prepared.observedFrames() : (left: nil, right: nil)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.operationGeneration == generation, self.operation === operation,
                          self.active === pair, self.resize === engine else { return }
                    self.operation = nil
                    guard let result else {
                        let display = self.screenID(pair.left.screen)
                        if self.pairs[display] === pair { self.pairs.removeValue(forKey: display) }
                        for (entry, actual) in [(pair.left, observed.left), (pair.right, observed.right)] {
                            self.entries.removeValue(forKey: entry.id)
                            Self.reconcileAfterFailure(id: entry.id, original: entry.frame, observed: actual,
                                                       history: self.windowHistory)
                            if self.windowHistory.lastRectangleActions[entry.id] == nil {
                                self.observedHistory.removeValue(forKey: entry.id)
                            }
                        }
                        self.interrupt()
                        return
                    }
                    engine.accept(left: result.left, right: result.right)
                    pair.left.frame = result.left
                    pair.right.frame = result.right
                    pair.observedAt = ProcessInfo.processInfo.systemUptime
                    pair.settleUntil = pair.observedAt + 0.5
                    for entry in [pair.left, pair.right] {
                        self.entries[entry.id] = entry
                        if !result.rolledBack && (result.left != left || result.right != right) {
                            self.windowHistory.recordAction(windowId: entry.id, resultingRect: entry.frame,
                                                            action: .specified, subAction: nil)
                            if let recorded = self.windowHistory.lastRectangleActions[entry.id] {
                                self.observedHistory[entry.id] = recorded
                            }
                        }
                    }
                    self.overlay.show(in: engine.geometry.outer.screenFlipped, divider: engine.divider,
                                      gap: engine.geometry.gap, axis: pair.axis, below: self.panel)
                    self.reveal(pair: pair, minimumSizeReached: result.minimumSizeReached)
                }
            }
        }
    }

    static func reconcileAfterFailure(id: CGWindowID, original: CGRect, observed: CGRect?, history: WindowHistory) {
        guard let previous = history.lastRectangleActions[id],
              WindowDividerGeometry.matches(previous.rect, original, tolerance: 1) else { return }
        if observed.map({ WindowDividerGeometry.matches($0, original, tolerance: 1) }) != true {
            history.lastRectangleActions.removeValue(forKey: id)
        }
    }

    private func reveal(pair: Pair, minimumSizeReached: Bool) {
        overlay.fadeOut { [weak self] in
            guard let self, self.active === pair else { return }
            self.finishMovement()
            if minimumSizeReached, Defaults.showMinimumWindowSizeWarning.userEnabled {
                if self.sizeWarning == nil { self.sizeWarning = WindowSizeWarning() }
                self.sizeWarning?.show(on: pair.left.screen)
            }
            guard self.pairs[self.screenID(pair.left.screen)] === pair else { return }
            self.shown = pair
            if pair.hoverFrame.contains(NSEvent.mouseLocation.screenFlipped) { self.showHandle(pair) }
        }
    }

    private func reset() {
        guard begin(resetting: true), let engine = resize else { return }
        transition(to: engine.geometry.axis.rect(engine.geometry.outer).midX)
    }

    private func endDrag() {
        guard dragging else { return }
        if let x = resize?.takePreview() { transition(to: x) }
        else { finishMovement() }
    }

    private func showHandle(_ pair: Pair) {
        if Defaults.windowDividerEnhanced.enabled { _ = WindowDividerCapturePermission.previewsAllowed }
        panel.show(at: pair.center.screenFlipped, axis: pair.axis)
    }

    private func finishMovement() {
        snapshotRequest = nil
        snapshotTask?.cancel(); snapshotTask = nil
        snapshot.clear()
        let wasPlacing = operation != nil
        if let operation {
            self.operation = nil
            operation.cancel()
        }
        overlay.dismiss()
        dragging = false
        if let pair = active, wasPlacing {
            let display = screenID(pair.left.screen)
            if pairs[display] === pair { pairs.removeValue(forKey: display) }
        }
        active = nil
        resize = nil
    }

    enum Interruption { case ignore, rollback, cancel }

    static func interruption(_ event: NSEvent, placingMembers: Set<CGWindowID>?) -> Interruption {
        if event.type == .keyDown {
            guard event.keyCode == 53 else { return .ignore }
            return placingMembers == nil ? .cancel : .rollback
        }
        guard let members = placingMembers else { return .cancel }
        // Inspect the event recipient window, not the click-through overlay above it.
        let raw = event.cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) ?? 0
        guard raw > 0, let id = CGWindowID(exactly: raw) else { return .cancel }
        return members.contains(id) ? .cancel : .ignore
    }

    static func retainedWindowIDs(recorded: Set<CGWindowID>, existing: [WindowInfo], recording: CGWindowID) -> Set<CGWindowID> {
        let live = Set(existing.map(\.id))
        guard live.contains(recording) else { return recorded }
        return recorded.intersection(live)
    }

    func handleInterruption(_ event: NSEvent) {
        let members = operation == nil ? nil : active.map { Set([$0.left.id, $0.right.id]) }
        switch Self.interruption(event, placingMembers: members) {
        case .ignore: return
        case .rollback: operation?.requestRollback()
        case .cancel: interrupt()
        }
    }

    func interrupt(animated: Bool = true) {
        guard monitoring else { return }
        operationGeneration &+= 1
        observationGeneration &+= 1
        resize?.cancelPreview()
        finishMovement()
        panel.hide(animated: animated); shown = nil
    }

    private func clear() {
        recordGeneration &+= 1
        pendingRecords.removeAll()
        recordRequests.removeAll()
        observedHistory.removeAll()
        interrupt(animated: false)
        entries.removeAll(); pairs.removeAll()
        hoverTimer?.invalidate(); hoverTimer = nil
    }
}
