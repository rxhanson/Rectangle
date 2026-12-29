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

    /// How long the chooser waits after a snap before checking the window's frame and appearing.
    private static let dragSnapSettleDelay = 0.05
    private static let commandSnapSettleDelay = 0.08
    /// How often an open session checks that its screen and placed windows are unchanged.
    private static let validationInterval = 0.8

    private(set) var token = UUID()
    private(set) var panel = LayoutHelperPanel()
    private var snapGeneration: UInt64 = 0
    private var pendingSnap: PendingSnap?
    private var sizeWarning: WindowSizeWarning?
    private var pending: DispatchWorkItem?
    private let previews = LayoutHelperPreviewStore()
    private let catalog = LayoutHelperWindowCatalog()
    private lazy var delivery: LayoutHelperPreviewDelivery = {
        let delivery = LayoutHelperPreviewDelivery(store: previews, panel: panel)
        delivery.onInitialPreviewsReady = { [weak self] in self?.showNext() }
        return delivery
    }()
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

    /// SnappingManager calls this first for every event, before any drag handling.
    /// Returns true when the event belongs to the open chooser and must not start a snap.
    /// Any other mouse-down ends the session before a new drag looks up its window.
    func filter(_ event: NSEvent) -> Bool {
        if panel.containsPointerEvent(event) { return true }
        if event.type == .leftMouseDown { cancel() }
        return false
    }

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
        LayoutHelperCapturePermission.refresh()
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
                self.delivery.cancelQueuedImages()
                self.previews.clear()
            }
            if self.layout != nil, !self.selecting { self.showNext() }
        }
    }

    private static func resolveSnapScreen(explicit: NSScreen?, axFrame: CGRect?) -> NSScreen? {
        explicit
            ?? axFrame.flatMap { ScreenDetection().screenContaining($0, screens: NSScreen.screens) }
            ?? NSScreen.main
    }

    static func allows(_ source: ExecutionSource) -> Bool {
        switch source {
        case .dragToSnap: return true
        case .keyboardShortcut, .menuItem: return Defaults.layoutHelperKeyboard.enabled
        case .url: return Defaults.layoutHelperUrl.enabled
        default: return false
        }
    }

    private func handleWindowActionWillExecute(_ parameters: ExecutionParameters?) {
        // Only actions with a grid in LayoutHelperLayout start a session; any other action closes the chooser.
        guard let parameters, Self.enabled, Self.allows(parameters.source),
              LayoutHelperLayout.supports(action: parameters.action,
                                          includeDenseGrids: Defaults.layoutHelperDenseGrids.enabled) else {
            cancel()
            return
        }
        if panel.hasActiveSession { cancel() }
        LayoutHelperCapturePermission.refresh()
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
            let prefetchTarget = Self.resolveSnapScreen(explicit: parameters.screen, axFrame: element?.logicalFrame)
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
        guard let targetScreen = Self.resolveSnapScreen(explicit: pending.screen, axFrame: achievedFrame) else {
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
        delivery.reset()
        if !Self.enabled { previews.clear() }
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
            self.refreshTimer = Timer.scheduledTimer(withTimeInterval: Self.validationInterval, repeats: true) { [weak self] _ in
                self?.validateSession()
            }
            if self.catalog.hasCurrentInventory && !self.catalog.isEnumerating {
                self.showNext()
            }
        }
        pending = work
        let delay = source == .dragToSnap ? Self.dragSnapSettleDelay : Self.commandSnapSettleDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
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
        if currentCell != next { delivery.reset() }
        currentCell = next
        let target = layout.target(for: layout.cells[next])
        let candidateWindows = windows.filter { candidates[$0.id] != nil }
        let currentWindowID = candidateWindows.first { !$0.isMinimized && LayoutHelperLayout.matches($0.frame, target) }?.id
        let appOrderedIDs = appOrder.ordered(candidateWindows.map { ($0.id, $0.bundleID.isEmpty ? "pid:\($0.pid)" : $0.bundleID) })
        let orderedIDs = appOrderedIDs.filter { $0 == currentWindowID } + appOrderedIDs.filter { $0 != currentWindowID }
        delivery.keys = Dictionary(uniqueKeysWithValues: candidateWindows.map { ($0.id, $0.previewKey.on(screen)) })
        let items = orderedIDs.compactMap { id -> LayoutHelperPanel.Item? in
            guard let snapshot = candidates[id] else { return nil }
            if icons[snapshot.pid] == nil { icons[snapshot.pid] = NSRunningApplication(processIdentifier: snapshot.pid)?.icon }
            return LayoutHelperPanel.Item(id: id, title: snapshot.title, icon: icons[snapshot.pid],
                                          sourceSize: snapshot.frame.size,
                                          isCurrentWindow: id == currentWindowID,
                                          previewKey: delivery.keys[id], isMinimized: snapshot.isMinimized)
        }
        let offerPermission = !LayoutHelperCapturePermission.previewsAllowed
        let waitForPreviews = !offerPermission
        let remaining = openCells.dropFirst()
            .map { layout.target(for: layout.cells[$0]).screenFlipped }
        let images = offerPermission ? [:] : delivery.cachedImages(for: items.map(\.id))
        if !panel.isVisible && !delivery.revealed && waitForPreviews && images.isEmpty {
            delivery.requestInitialPreviews(for: orderedIDs, targetCount: min(4, items.count))
            return
        }
        delivery.markRevealed()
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
        delivery.cancelQueuedImages()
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
                AppDelegate.windowHistory.onRecord?(snapshot.id, frame)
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
        LayoutHelperCapturePermission.refresh()
        if !LayoutHelperCapturePermission.previewsAllowed { previews.clear() }
        previews.removeClosedWindows(live: Set(WindowUtil.getWindowList(all: true, forceRefresh: true).map(\.id)))
        catalog.refresh()
    }

    private func refreshPreviews() {
        guard Self.enabled else {
            cancel()
            return
        }
        delivery.requestVisiblePreviews()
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
        LayoutHelperCapturePermission.refresh()
        let requestPrefetchPreviews: () -> Void = { [weak self] in
            guard let self, Self.enabled, !self.panel.isVisible, self.layout == nil,
                  self.prefetchTarget?.screen === screen, self.prefetchTarget?.excludedID == id,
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
