import Carbon.HIToolbox
import Cocoa

final class LayoutHelperManager {
    private static var instance: LayoutHelperManager?
    /// Created on first use; monitoring then follows the setting through `refreshMonitoring()`.
    static var shared: LayoutHelperManager {
        if let instance { return instance }
        let manager = LayoutHelperManager()
        instance = manager
        manager.updateMonitoring()
        return manager
    }

    /// Ends any open session without creating the manager when the feature has never run.
    static func cancelSession() { instance?.cancel() }

    static var enabled: Bool {
        Defaults.layoutHelper.userEnabled && !(StageUtil.stageCapable && StageUtil.stageEnabled)
    }

    private struct PendingSnap {
        let generation: UInt64
        let source: ExecutionSource
        let action: WindowAction
        let windowElement: AccessibilityElement?
        let windowId: CGWindowID?
        let screen: NSScreen?
        let previousAction: RectangleAction?
    }

    /// A window already placed in the layout, with the frame it must keep for the session to stay valid.
    private struct RetainedWindow {
        let id: CGWindowID
        let pid: pid_t
        var frame: CGRect
    }

    private struct PrefetchTarget {
        let screen: NSScreen
        let excludedID: CGWindowID?
    }

    private(set) var token = UUID()
    private(set) var panel = LayoutHelperPanel()
    private var snapGeneration: UInt64 = 0
    private var pendingSnap: PendingSnap?
    private var sizeWarning: WindowSizeWarning?
    private var pending: DispatchWorkItem?
    private let previews = LayoutHelperPreviewStore()
    private let catalog = LayoutHelperWindowCatalog()
    private var pendingImages: [LayoutHelperPreviewKey: NSImage] = [:]
    private var imageDelivery: DispatchWorkItem?
    private var initialReveal: DispatchWorkItem?
    private var initialRevealCompleted = false
    private var failedInitialKeys = Set<LayoutHelperPreviewKey>()
    private var previewKeys: [CGWindowID: LayoutHelperPreviewKey] = [:]
    private var icons: [pid_t: NSImage] = [:]
    private var appOrder = LayoutHelperWindowOrder()
    private var anchorWindowID: CGWindowID?
    private var keyboardTriggered = false
    private var layout: LayoutHelperLayout?
    private var screen: NSScreen?
    private var retained: [AccessibilityElement: RetainedWindow] = [:]
    private var candidates: [CGWindowID: LayoutHelperWindowSnapshot] = [:]
    private var completedCells: Set<Int> = []
    private var currentCell: Int?
    private var selecting = false
    private var statusMessage: String?
    private var placingWindow: AccessibilityElement?
    private var refreshTimer: Timer?
    private var globalMonitor: Any?, localMonitor: Any?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var stageObservation: NSObject?
    private var monitoring = false
    private var prefetchTarget: PrefetchTarget?

    private init() {}

    private var retainedIDs: Set<CGWindowID> { Set(retained.values.map(\.id)) }
    private var anchorIDs: Set<CGWindowID> { Set([anchorWindowID].compactMap { $0 }) }

    func containsPointerEvent(_ event: NSEvent) -> Bool { panel.containsPointerEvent(event) }

    static func refreshMonitoring() {
        (Defaults.layoutHelper.userEnabled ? shared : instance)?.updateMonitoring()
    }

    private func updateMonitoring() {
        if Defaults.layoutHelper.userEnabled {
            if !monitoring { startMonitoring() }
        } else if monitoring {
            monitoring = false
            cancel()
            stageObservation = nil
            observers.forEach { $0.0.removeObserver($0.1) }
            observers.removeAll()
        }
    }

    private static func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         queue: OperationQueue? = .main, _ block: @escaping (Notification) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: queue, using: block)))
    }

    private func startMonitoring() {
        monitoring = true
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()

        // Window actions can post from any thread. Handle them synchronously when already on main,
        // so the snap is recorded before the action runs.
        observe(center, .windowActionWillExecute, queue: nil) { [weak self] note in
            let params = note.object as? ExecutionParameters
            Self.onMain { self?.handleWindowActionWillExecute(params) }
        }
        observe(center, .windowActionCompleted, queue: nil) { [weak self] _ in
            Self.onMain { self?.finishPendingSnap() }
        }
        stageObservation = StageUtil.observeEnabled { [weak self] in if !Self.enabled { self?.cancel() } }

        panel.onVisiblePreviewsChanged = { [weak self] in self?.refreshPreviews() }
        panel.onDismiss = { [weak self] in self?.cancel() }
        panel.onSelect = { [weak self] id in self?.select(id) }
        panel.onPermission = { [weak self] in
            self?.cancel()
            LayoutHelperCapturePermission.requestHelperPreviews()
        }

        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { [weak self] _ in
            self?.cancel()
            self?.previews.suspend("lock")
        }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { [weak self] _ in self?.previews.resume("lock") }
        observe(workspace, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in
            self?.cancel()
            self?.catalog.clear()
        }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { [weak self] _ in
            self?.cancel()
            self?.catalog.clear()
            self?.previews.suspend("session")
        }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] _ in self?.previews.resume("session") }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] _ in
            self?.cancel()
            self?.previews.suspend("screen")
        }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] _ in self?.previews.resume("screen") }
        observe(workspace, NSWorkspace.didTerminateApplicationNotification) { [weak self] _ in
            self?.previews.removeClosedWindows(live: Set(WindowUtil.getWindowList(all: true, forceRefresh: true).map(\.id)))
        }
        observe(center, NSApplication.didChangeScreenParametersNotification) { [weak self] _ in
            self?.cancel()
            self?.catalog.clear()
        }
        observe(center, LayoutHelperCapturePermission.changed) { [weak self] _ in
            guard let self else { return }
            if !LayoutHelperCapturePermission.previewsAllowed {
                self.cancelImageDelivery()
                self.previews.clear()
            }
            if self.layout != nil, !self.selecting { self.showNext() }
        }
    }

    static func allows(_ source: ExecutionSource) -> Bool {
        switch source {
        case .dragToSnap: return true
        case .keyboardShortcut, .menuItem: return Defaults.layoutHelperKeyboard.enabled
        default: return false
        }
    }

    private static func bypassesPlacement(_ action: WindowAction) -> Bool {
        switch action {
        case .reverseAll, .tileAll, .tileRows, .tileColumns, .cascadeAll, .cascadeActiveApp,
             .tileActiveApp, .cycleStackedWindows, .cycleStackedWindowsBackward, .leftTodo, .rightTodo, .restore:
            return true
        default: return false
        }
    }

    private func handleWindowActionWillExecute(_ parameters: ExecutionParameters?) {
        guard let parameters, Self.enabled, !Self.bypassesPlacement(parameters.action),
              Self.allows(parameters.source) else {
            cancel()
            return
        }
        if panel.hasActiveSession { cancel() }
        let element = parameters.windowElement ?? AccessibilityElement.getFrontWindowElement()
        let windowID = parameters.windowId ?? element?.getWindowId()
        snapGeneration &+= 1
        let generation = snapGeneration
        pendingSnap = PendingSnap(
            generation: generation, source: parameters.source, action: parameters.action,
            windowElement: element, windowId: windowID, screen: parameters.screen,
            previousAction: windowID.flatMap { AppDelegate.windowHistory.lastRectangleActions[$0] }
        )
        if parameters.source != .dragToSnap {
            let prefetchTarget = parameters.screen
                ?? element.flatMap { ScreenDetection().screenContaining($0.frame.screenFlipped, screens: NSScreen.screens) }
                ?? NSScreen.main
            if let prefetchTarget {
                prefetch(on: prefetchTarget, action: parameters.action, excluding: windowID)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingSnap?.generation == generation, WindowAnimator.shared.isIdle else { return }
                self.finishPendingSnap()
            }
        }
    }

    func handleDragSnapCompleted() {
        guard pendingSnap?.source == .dragToSnap else { return }
        finishPendingSnap()
    }

    private func finishPendingSnap() {
        guard let pending = pendingSnap else { return }
        pendingSnap = nil
        guard Self.enabled, Self.allows(pending.source),
              let window = pending.windowElement,
              let windowID = pending.windowId ?? window.getWindowId(),
              let record = AppDelegate.windowHistory.lastRectangleActions[windowID],
              record.action != pending.previousAction?.action
                  || record.count != pending.previousAction?.count
                  || record.rect != pending.previousAction?.rect else {
            cancel()
            return
        }
        let achievedFrame = record.rect
        guard let targetScreen = pending.screen
            ?? ScreenDetection().screenContaining(achievedFrame.screenFlipped, screens: NSScreen.screens)
            ?? NSScreen.main else {
            cancel()
            return
        }
        let workArea = Self.workArea(on: targetScreen, anchor: windowID)
        let isFixedSize = (!window.isResizable() && record.action.resizes) || window.isSystemDialog == true
        didSnap(action: record.action, subAction: record.subAction, window: window, windowID: windowID,
                screen: targetScreen, workArea: workArea, achievedFrame: achievedFrame,
                source: pending.source, isFixedSize: isFixedSize)
    }

    @discardableResult func cancel(preservePrefetch: Bool = false) -> UUID {
        token = UUID()
        pendingSnap = nil
        anchorWindowID = nil
        if !preservePrefetch {
            prefetchTarget = nil
            catalog.stop()
            previews.stop()
        }
        if let placingWindow {
            LayoutHelperPlacement.shared.cancel(placingWindow)
            WindowAnimator.shared.cancel(for: placingWindow)
        }
        placingWindow = nil
        pending?.cancel()
        pending = nil
        cancelImageDelivery()
        cancelInitialReveal()
        initialRevealCompleted = false
        if !Self.enabled { previews.clear() }
        previewKeys.removeAll()
        icons.removeAll()
        appOrder = LayoutHelperWindowOrder()
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        panel.dismiss()
        layout = nil
        screen = nil
        currentCell = nil
        selecting = false
        statusMessage = nil
        retained.removeAll()
        candidates.removeAll()
        completedCells.removeAll()
        return token
    }

    private func didSnap(action: WindowAction, subAction: SubWindowAction? = nil,
                 window: AccessibilityElement, windowID: CGWindowID,
                 screen: NSScreen, workArea: CGRect, achievedFrame: CGRect,
                 source: ExecutionSource, isFixedSize: Bool = false) {
        let keepPrefetch = prefetchTarget?.screen === screen && !panel.isVisible && layout == nil
        let requestToken = cancel(preservePrefetch: keepPrefetch)
        guard Self.enabled, Self.allows(source), !isFixedSize,
              let plan = LayoutHelperLayout.make(action: action, subAction: subAction,
                                                 achievedFrame: achievedFrame, visibleFrameOfScreen: workArea,
                                                 gap: Defaults.gapSize.value, skipTopGap: Defaults.skipGapTopEdge.enabled,
                                                 includeDenseGrids: Defaults.layoutHelperDenseGrids.enabled)
        else {
            cancel()
            return
        }
        installInputMonitors()
        if !keepPrefetch { catalog.refresh() }
        let owner = window.pid
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.token == requestToken else { return }
            guard Self.enabled, let owner,
                  Self.workAreaMatches(plan.screen, on: screen, for: windowID),
                  let actual = WindowUtil.getWindowList(ids: [windowID], forceRefresh: true)
                    .first(where: { $0.id == windowID && $0.pid == owner }), actual.isOnScreen,
                  LayoutHelperLayout.matches(actual.frame, achievedFrame) else {
                self.cancel()
                return
            }
            self.prefetchTarget = nil
            self.anchorWindowID = windowID
            self.keyboardTriggered = source == .keyboardShortcut
            self.layout = plan
            self.screen = screen
            self.retained = [window: RetainedWindow(id: windowID, pid: owner, frame: achievedFrame)]
            self.catalog.didUpdate = { [weak self] in
                guard let self, self.token == requestToken, !self.selecting else { return }
                self.showNext()
            }
            self.catalog.refresh()
            self.refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
                self?.validateSession()
            }
            if self.catalog.hasCurrentInventory && !self.catalog.isEnumerating {
                self.showNext()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (source == .dragToSnap ? 0.05 : 0.08), execute: work)
    }

    private func installInputMonitors() {
        guard globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return }
            if event.type != .keyDown || Int(event.keyCode) == kVK_Escape || self.placingWindow != nil { self.cancel() }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown, Int(event.keyCode) == kVK_Escape {
                self.cancel()
                return nil
            }
            if event.type == .keyDown, self.placingWindow != nil { self.cancel() }
            if event.type != .keyDown, !self.panel.owns(event.window) { self.cancel() }
            return event
        }
    }

    /// The Todo sidebar normally reserves part of its screen, unless the anchor is the Todo window itself.
    static func effectiveWorkArea(for anchorID: CGWindowID?, todoWindowID: () -> CGWindowID?,
                                  frame: (_ ignoringTodo: Bool) -> CGRect) -> CGRect {
        frame(anchorID != nil && todoWindowID() == anchorID)
    }

    private static func workArea(on screen: NSScreen, anchor anchorID: CGWindowID?) -> CGRect {
        effectiveWorkArea(for: anchorID, todoWindowID: {
            guard Defaults.todo.userEnabled, Defaults.todoMode.enabled, TodoManager.todoScreen == screen else { return nil }
            return TodoManager.cachedWindowID
        }, frame: { screen.adjustedVisibleFrame($0) })
    }

    private static func workAreaMatches(_ bounds: CGRect, on screen: NSScreen, for anchorID: CGWindowID?) -> Bool {
        NSScreen.screens.contains(screen)
            && LayoutHelperLayout.matches(workArea(on: screen, anchor: anchorID).screenFlipped, bounds)
    }

    private func visibleOccupants(in plan: LayoutHelperLayout, on screen: NSScreen,
                                  excluding ids: Set<CGWindowID>, requireQualification: Bool = false,
                                  excludingOccupants: Set<CGWindowID> = []) -> [WindowInfo]? {
        let infos = WindowUtil.getWindowList(forceRefresh: true)
        let snapshots = catalog.snapshots
        var apps: [pid_t: Bool] = [:]
        func isActiveApp(_ pid: pid_t) -> Bool {
            if let cached = apps[pid] { return cached }
            let app = NSRunningApplication(processIdentifier: pid)
            let active = app.map { !$0.isHidden && !$0.isTerminated && $0.activationPolicy == .regular } ?? false
            apps[pid] = active
            return active
        }
        let relevant = LayoutHelperOccupancy.relevantWindowIDs(in: plan, windows: infos, ignoring: ids, excludingOccupants: excludingOccupants)
        if requireQualification || catalog.isRefreshing, infos.contains(where: {
            relevant.contains($0.id) && $0.pid != getpid() && isActiveApp($0.pid)
                && catalog.layoutWindowQualification(for: $0.id) == nil
        }) { return nil }
        let normalIDs = Set(infos.compactMap { info -> CGWindowID? in
            guard let snapshot = snapshots[info.id], snapshot.pid == info.pid,
                  snapshot.isLayoutWindow == true, isActiveApp(info.pid) else { return nil }
            return info.id
        })
        let detection = ScreenDetection()
        return LayoutHelperOccupancy.occupants(in: plan, windows: infos, normalWindowIDs: normalIDs,
                                               ignoring: ids.union([CGWindowID(panel.windowNumber)]),
                                               excludingOccupants: excludingOccupants)
            .filter { LayoutHelperWindowCatalog.matchesScreen(detection.screenContaining($0.frame, screens: NSScreen.screens), requested: screen) }
    }

    private func selectionTargetIsAvailable(_ cell: Int, excluding id: CGWindowID) -> Bool {
        guard let layout, let screen, currentCell == cell,
              Self.workAreaMatches(layout.screen, on: screen, for: anchorWindowID),
              let occupants = visibleOccupants(in: layout, on: screen,
                                               excluding: anchorIDs, requireQualification: true,
                                               excludingOccupants: retainedIDs.union([id]))
        else { return false }
        return !occupants.contains { layout.occupiedCells(by: $0.frame).contains(cell) }
    }

    private func retainedIsValid() -> Bool {
        let live = retained.isEmpty ? [] : WindowUtil.getWindowList(ids: Array(retainedIDs), forceRefresh: true)
        return retained.values.allSatisfy { window in
            guard let info = live.first(where: { $0.id == window.id && $0.pid == window.pid }),
                  info.isOnScreen else { return false }
            return LayoutHelperLayout.matches(info.frame, window.frame)
        }
    }

    private func showNext(message: String? = nil) {
        guard Self.enabled else {
            cancel()
            return
        }
        guard let layout, let screen else { return }
        guard Self.workAreaMatches(layout.screen, on: screen, for: anchorWindowID) else {
            cancel()
            return
        }
        if let message { statusMessage = message }

        let windows = catalog.windows(on: screen)
        var occupied = completedCells.union([layout.anchorIndex])
        for window in retained.values { occupied.formUnion(layout.occupiedCells(by: window.frame)) }
        guard let occupants = visibleOccupants(in: layout, on: screen, excluding: anchorIDs,
                                               excludingOccupants: retainedIDs) else { return }
        for window in occupants { occupied.formUnion(layout.occupiedCells(by: window.frame)) }
        let openCells = layout.remaining(excluding: occupied)
        guard let next = openCells.first else {
            cancel()
            return
        }

        let occupiedIDs = retainedIDs.union(occupants.map(\.id))
        candidates = Dictionary(uniqueKeysWithValues: windows.filter { !occupiedIDs.contains($0.id) }.map { ($0.id, $0) })
        guard !candidates.isEmpty else {
            if !catalog.isRefreshing { cancel() }
            return
        }
        if currentCell != next {
            cancelImageDelivery()
            cancelInitialReveal()
            initialRevealCompleted = false
        }
        currentCell = next
        let target = layout.target(for: layout.cells[next])
        let candidateWindows = windows.filter { candidates[$0.id] != nil }
        let currentWindowID = candidateWindows.first { !$0.isMinimized && LayoutHelperLayout.matches($0.frame, target) }?.id
        let appOrderedIDs = appOrder.ordered(candidateWindows.map { ($0.id, $0.bundleID.isEmpty ? "pid:\($0.pid)" : $0.bundleID) })
        let orderedIDs = appOrderedIDs.filter { $0 == currentWindowID } + appOrderedIDs.filter { $0 != currentWindowID }
        previewKeys = Dictionary(uniqueKeysWithValues: candidateWindows.map { ($0.id, $0.previewKey.on(screen)) })
        let items = orderedIDs.compactMap { id -> LayoutHelperPanel.Item? in
            guard let snapshot = candidates[id] else { return nil }
            if icons[snapshot.pid] == nil { icons[snapshot.pid] = NSRunningApplication(processIdentifier: snapshot.pid)?.icon }
            return LayoutHelperPanel.Item(id: id, title: snapshot.title, icon: icons[snapshot.pid],
                                          sourceSize: snapshot.frame.size,
                                          isCurrentWindow: id == currentWindowID,
                                          previewKey: previewKeys[id], isMinimized: snapshot.isMinimized)
        }
        let offerPermission = LayoutHelperCapturePermission.previewsSupported && !LayoutHelperCapturePermission.previewsAllowed
        let waitForPreviews = LayoutHelperCapturePermission.previewsSupported && !offerPermission
        let remaining = openCells.dropFirst()
            .map { layout.target(for: layout.cells[$0]).screenFlipped }
        let deferQueued = panel.isVisible && imageDelivery != nil
        let images: [CGWindowID: NSImage] = offerPermission ? [:] : Dictionary(uniqueKeysWithValues: items.compactMap { item in
            guard let key = previewKeys[item.id], !(deferQueued && pendingImages[key] != nil),
                  let image = previews.cached(key) else { return nil }
            return (item.id, image)
        })
        if !panel.isVisible && !initialRevealCompleted && waitForPreviews && images.isEmpty {
            requestInitialPreviews(for: orderedIDs.compactMap { previewKeys[$0] },
                                   targetCount: min(4, items.count), cell: next)
            return
        }
        cancelInitialReveal()
        initialRevealCompleted = true
        let usesKeyboard = panel.hasActiveSession ? panel.keyboardSelection : keyboardTriggered
        panel.show(in: target.screenFlipped, items: items, offerPermission: offerPermission, message: statusMessage,
                   remainingRegions: remaining, keyboardTriggered: usesKeyboard, images: images,
                   waitForPreviews: waitForPreviews)
        refreshPreviews()
    }

    private func select(_ id: CGWindowID) {
        guard Self.enabled else {
            cancel()
            return
        }
        guard !selecting, let layout, let screen, let selectedCell = currentCell,
              candidates[id] != nil else { return }
        guard selectionTargetIsAvailable(selectedCell, excluding: id) else {
            catalog.refresh()
            showNext()
            return
        }

        selecting = true
        statusMessage = nil
        panel.showSelection(inProgress: id)
        let selectionToken = token
        let target = layout.target(for: layout.cells[selectedCell])

        catalog.resolve(id) { [weak self] snapshot in
            guard let self, self.token == selectionToken else { return }
            guard let snapshot, let window = snapshot.accessibilityElement(),
                  self.retainedIsValid(), self.selectionTargetIsAvailable(selectedCell, excluding: id) else {
                self.selecting = false
                self.catalog.refresh()
                self.showNext(message: snapshot == nil
                    ? String(localized: "That window is not responding. Try again.")
                    : String(localized: "That window could not be placed. Try again."))
                return
            }
            self.place(window, snapshot: snapshot, target: target, cell: selectedCell,
                       layout: layout, screen: screen, selectionToken: selectionToken)
        }
    }

    private func place(_ window: LayoutHelperWindowElement, snapshot: LayoutHelperWindowSnapshot,
                       target: CGRect, cell selectedCell: Int, layout: LayoutHelperLayout,
                       screen: NSScreen, selectionToken: UUID) {
        let original = snapshot.frame
        placingWindow = window
        panel.beginPlacement()
        previews.stop()
        cancelImageDelivery()
        catalog.suspendForPlacement()

        let bounds = layout.screen, initial = layout.cells[selectedCell]
        var calculation = WindowCalculationResult(rect: initial.screenFlipped, screen: screen, resultingAction: .specified)
        calculation.rect = target.screenFlipped
        let result = ResultParameters(
            windowId: snapshot.id, action: .specified, windowElement: window, calcResult: calculation,
            usableScreens: UsableScreens(currentScreen: ScreenDetection().screenContaining(original, screens: NSScreen.screens) ?? screen,
                                         numScreens: NSScreen.screens.count),
            visibleFrameOfScreen: bounds.screenFlipped, source: .menuItem, isFixedSize: snapshot.resizable == false
        )
        let placement = ImmediateWindowPlacement(
            screenFrame: bounds, sharedEdges: Defaults.moveFixedSizeToEdge.value.alignmentEdges(for: initial, in: bounds),
            constrainToScreen: true, gap: CGFloat(Defaults.gapSize.value)
        )
        let animated = !snapshot.isMinimized && WindowAnimator.enabled && !result.isFixedSize
        let isCurrent: () -> Bool = { [weak self] in
            guard let self, Self.enabled, self.token == selectionToken, self.placingWindow == window else { return false }
            return self.retainedIsValid()
        }

        LayoutHelperPlacement.shared.place(result, placement: placement, animated: animated,
                                           minimized: snapshot.isMinimized, isCurrent: isCurrent) { [weak self] outcome in
            guard let self, self.token == selectionToken else { return }
            self.placingWindow = nil
            self.selecting = false
            switch outcome {
            case .placed(let frame):
                if AppDelegate.windowHistory.restoreRects[snapshot.id] == nil
                    || AppDelegate.windowHistory.lastRectangleActions[snapshot.id]?.rect != original {
                    AppDelegate.windowHistory.restoreRects[snapshot.id] = original
                }
                AppDelegate.windowHistory.lastRectangleActions[snapshot.id] = RectangleAction(action: .specified, subAction: nil, rect: frame, count: 1)
                self.completedCells.insert(selectedCell)
                self.retained[window] = RetainedWindow(id: snapshot.id, pid: snapshot.pid, frame: frame)
                if Defaults.showMinimumWindowSizeWarning.userEnabled,
                   WindowSizeConstraint.isExceeded(requested: target, actual: frame, action: .specified, bundleId: { snapshot.bundleID }) {
                    if self.sizeWarning == nil { self.sizeWarning = WindowSizeWarning() }
                    self.sizeWarning?.show(on: screen)
                }
                self.catalog.resumeAfterPlacement()
                self.showNext()
            case .failed:
                self.catalog.resumeAfterPlacement()
                self.showNext(message: snapshot.isMinimized
                    ? String(localized: "That window could not be restored. Try again.")
                    : String(localized: "That window could not be placed. Try again."))
            case .cancelled:
                self.cancel()
            }
        }
    }

    private func validateSession() {
        guard Self.enabled else {
            cancel()
            return
        }
        guard !selecting else { return }
        guard let layout, let screen,
              Self.workAreaMatches(layout.screen, on: screen, for: anchorWindowID), retainedIsValid() else {
            cancel()
            return
        }
        if !LayoutHelperCapturePermission.previewsAllowed { previews.clear() }
        previews.removeClosedWindows(live: Set(WindowUtil.getWindowList(all: true, forceRefresh: true).map(\.id)))
        catalog.refresh()
    }

    private static let previewBatchInterval: TimeInterval = 0.095
    private static let initialRevealGraceInterval: TimeInterval = 0.14

    private func requestInitialPreviews(for keys: [LayoutHelperPreviewKey], targetCount: Int, cell: Int) {
        let captureToken = token
        if initialReveal == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.token == captureToken, self.currentCell == cell, !self.panel.isVisible else { return }
                self.initialReveal = nil
                self.initialRevealCompleted = true
                self.showNext()
            }
            initialReveal = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.initialRevealGraceInterval, execute: work)
        }
        let checkReady: () -> Void = { [weak self] in
            guard let self, self.token == captureToken, self.currentCell == cell, !self.panel.isVisible else { return }
            let settledCount = keys.prefix(max(1, targetCount)).filter {
                self.previews.cached($0) != nil || self.failedInitialKeys.contains($0)
            }.count
            if settledCount >= max(1, targetCount) {
                self.cancelInitialReveal()
                self.initialRevealCompleted = true
                self.showNext()
            }
        }
        previews.request(keys, waitForFootprint: false, onFailure: { [weak self] key in
            self?.failedInitialKeys.insert(key)
            checkReady()
        }) { _, _ in
            checkReady()
        }
    }

    private func cancelInitialReveal() {
        initialReveal?.cancel()
        initialReveal = nil
        failedInitialKeys.removeAll()
    }

    private func refreshPreviews() {
        guard Self.enabled else {
            cancel()
            return
        }
        guard panel.isVisible else { return }
        let captureToken = token, cell = currentCell
        previews.request(panel.previewRequestIDs.compactMap { previewKeys[$0] }, onFailure: { [weak self] key in
            guard let self, self.token == captureToken, self.currentCell == cell,
                  self.panel.isVisible, self.previewKeys[key.id] == key else { return }
            self.panel.previewFailed(for: key.id)
        }) { [weak self] key, image in
            guard let self, self.token == captureToken, self.currentCell == cell,
                  self.previewKeys[key.id] == key else { return }
            self.pendingImages[key] = image
            let missing = self.panel.missingVisiblePreviewIDs
            let readyIDs = Set(self.pendingImages.keys.filter { self.previewKeys[$0.id] == $0 }.map(\.id))
            if !missing.isEmpty, Set(missing).isSubset(of: readyIDs) {
                self.flushPendingImages(token: captureToken, cell: cell)
                return
            }
            guard self.imageDelivery == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                self?.flushPendingImages(token: captureToken, cell: cell)
            }
            self.imageDelivery = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewBatchInterval, execute: work)
        }
    }

    private func flushPendingImages(token captureToken: UUID, cell: Int?) {
        imageDelivery?.cancel()
        imageDelivery = nil
        let images = pendingImages
        pendingImages.removeAll()
        guard self.token == captureToken, self.currentCell == cell, panel.isVisible else { return }
        panel.updateImages(Dictionary(uniqueKeysWithValues: images.compactMap { k, img in
            previewKeys[k.id] == k ? (k.id, img) : nil
        }))
    }

    private func cancelImageDelivery() {
        imageDelivery?.cancel()
        imageDelivery = nil
        pendingImages.removeAll()
    }

    func cancelPrefetch() {
        prefetchTarget = nil
        if !panel.isVisible && layout == nil {
            previews.stop()
            catalog.stop()
        }
    }

    func prefetch(on screen: NSScreen, action: WindowAction, excluding id: CGWindowID?) {
        guard Self.enabled, !panel.isVisible, layout == nil,
              LayoutHelperLayout.supports(action: action, includeDenseGrids: Defaults.layoutHelperDenseGrids.enabled) else {
            cancelPrefetch()
            return
        }
        if let prefetchTarget, prefetchTarget.screen === screen, prefetchTarget.excludedID == id { return }
        prefetchTarget = PrefetchTarget(screen: screen, excludedID: id)
        let requestPrefetchPreviews: () -> Void = { [weak self] in
            guard let self, Self.enabled, !self.panel.isVisible, self.layout == nil,
                  self.prefetchTarget?.screen === screen, self.prefetchTarget?.excludedID == id,
                  LayoutHelperCapturePermission.previewsSupported,
                  LayoutHelperCapturePermission.previewsAllowed else { return }
            let keys = self.catalog.windows(on: screen)
                .filter { $0.id != id }
                .prefix(12)
                .map { $0.previewKey.on(screen) }
            if !keys.isEmpty { self.previews.request(Array(keys), waitForFootprint: false) }
        }
        catalog.didUpdate = requestPrefetchPreviews
        requestPrefetchPreviews()
        catalog.refresh()
    }
}
