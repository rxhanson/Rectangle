/// MultiWindowManager.swift

import Cocoa
import MASShortcut

class MultiWindowManager {
    typealias BandDirection = GridTiling.Direction
    typealias BandConstraint = GridTiling.Constraint
    typealias BackingPixelBounds = GridTiling.Bounds

    private static var gridStates = [NSScreen: GridTiling.State<AccessibilityElement>]()

    struct TilingWindow {
        let element: AccessibilityElement
        let frame: CGRect
        let windowId: CGWindowID?
        let pid: pid_t?
        let isFocused: Bool
    }

    static func execute(parameters: ExecutionParameters) -> Bool {
        // TODO: Protocol and factory for all multi-window positioning algorithms
        switch parameters.action {
        case .reverseAll:
            ReverseAllManager.reverseAll(windowElement: parameters.windowElement)
            return true
        case .tileAll:
            tileAllWindowsOnScreen(windowElement: parameters.windowElement)
            return true
        case .tileRows:
            tileWindowsInBands(.rows, windowElement: parameters.windowElement)
            return true
        case .tileColumns:
            tileWindowsInBands(.columns, windowElement: parameters.windowElement)
            return true
        case .cascadeAll:
            cascadeAllWindowsOnScreen(windowElement: parameters.windowElement)
            return true
        case .cascadeActiveApp:
            cascadeActiveAppWindowsOnScreen(windowElement: parameters.windowElement)
            return true
        case .tileActiveApp:
            tileActiveAppWindowsOnScreen(windowElement: parameters.windowElement)
            return true
        case .cycleStackedWindows:
            StackCycleManager.cycle(forward: true, windowElement: parameters.windowElement, windowIsFocused: !parameters.preservesFocus)
            return true
        case .cycleStackedWindowsBackward:
            StackCycleManager.cycle(forward: false, windowElement: parameters.windowElement, windowIsFocused: !parameters.preservesFocus)
            return true
        case .stackAll:
            // Taken before the alert: once it is up, Rectangle is frontmost.
            let target = parameters.windowElement ?? AccessibilityElement.getFrontWindowElement()
            if restoreStackedWindowsOnScreen(windowElement: target) {
                return true
            }
            if confirmStackAll() {
                stackAllWindowsOnScreen(windowElement: target)
            }
            return true
        default:
            return false
        }
    }

    private static func allWindowsOnScreen(windowElement: AccessibilityElement? = nil, sortByPID: Bool = false) -> (screens: UsableScreens, windows: [AccessibilityElement])? {
        let screenDetection = ScreenDetection()

        guard let windowElement = windowElement ?? AccessibilityElement.getFrontWindowElement(),
              let screens = screenDetection.detectScreens(using: windowElement)
        else {
            NSSound.beep()
            Logger.log("Can't detect screen for multiple windows")
            return nil
        }

        return windowsOnScreen(screens: screens, windows: AccessibilityElement.getAllWindowElements(),
                               sortByPID: sortByPID,
                               screenFor: { screenDetection.detectScreens(using: $0)?.currentScreen })
    }

    private static func isActiveTodoWindow(_ window: AccessibilityElement) -> Bool {
        Defaults.todo.userEnabled && TodoManager.isTodoWindow(window)
    }

    static func windowsOnScreen(screens: UsableScreens, windows: [AccessibilityElement],
                                focusedWindow: AccessibilityElement? = nil,
                                sortByPID: Bool = false, combineScreens: Bool = false,
                                isActiveTodoWindow: (AccessibilityElement) -> Bool = MultiWindowManager.isActiveTodoWindow,
                                screenFor: (AccessibilityElement) -> NSScreen?) -> (screens: UsableScreens, windows: [AccessibilityElement]) {
        var windows = windows
        // Focus is known even when CG omits its app, but still obeys the display
        // and Todo exclusions applied to every other candidate.
        if let focusedWindow, !windows.contains(focusedWindow) {
            windows.append(focusedWindow)
        }
        if sortByPID {
            windows.sort(by: { (w1: AccessibilityElement, w2: AccessibilityElement) -> Bool in
                w1.pid ?? pid_t(0) > w2.pid ?? pid_t(0)
            })
        }

        var actualWindows = [AccessibilityElement]()
        for w in windows {
            if isActiveTodoWindow(w) { continue }
            if combineScreens || screenFor(w) == screens.currentScreen,
               w.isWindow == true,
               w.isSheet != true,
               w.isMinimized != true,
               w.isHidden != true,
               w.isSystemDialog != true
            {
                actualWindows.append(w)
            }
        }

        return (screens, actualWindows)
    }

    static func tilingContext(focusedWindow: AccessibilityElement?,
                              screenDetection: ScreenDetection) -> (focusedWindow: AccessibilityElement?, screens: UsableScreens)? {
        let eligibleFocus: AccessibilityElement?
        if let focusedWindow,
              focusedWindow.isWindow == true,
              focusedWindow.isSheet != true,
              focusedWindow.isMinimized != true,
              focusedWindow.isHidden != true,
              focusedWindow.isSystemDialog != true,
              !focusedWindow.frame.isNull {
            eligibleFocus = focusedWindow
        } else {
            eligibleFocus = nil
        }

        let screens: UsableScreens?
        if let eligibleFocus {
            screens = screenDetection.detectScreens(using: eligibleFocus)
        } else {
            screens = screenDetection.detectScreensAtCursor()
        }

        return screens.map { (eligibleFocus, $0) }
    }

    private static func tileWindowsInBands(_ direction: BandDirection, windowElement: AccessibilityElement?) {
        let screenDetection = ScreenDetection()
        guard let context = tilingContext(focusedWindow: windowElement ?? AccessibilityElement.getFocusedWindowElement(),
                                          screenDetection: screenDetection) else { return }

        // Reuse this new on-screen snapshot for AX app discovery and for Space
        // membership, even when another tiling action just moved windows.
        let visibleInfo = WindowUtil.getWindowList(forceRefresh: true)
        let windows = windowsOnScreen(screens: context.screens,
                                      windows: AccessibilityElement.getAllWindowElements(from: visibleInfo),
                                      focusedWindow: context.focusedWindow,
                                      combineScreens: !NSScreen.screensHaveSeparateSpaces && Defaults.combinedDisplayMode.userEnabled,
                                      screenFor: { screenDetection.detectScreens(using: $0)?.currentScreen }).windows

        tileWindowsInBands(direction, focusedWindow: context.focusedWindow, windows: windows,
                           visibleWindowInfo: visibleInfo, screen: context.screens.currentScreen,
                           visibleFrame: context.screens.currentScreen.adjustedVisibleFrame())
    }

    static func tileWindowsInBands(_ direction: BandDirection, focusedWindow: AccessibilityElement?,
                                    windows: [AccessibilityElement], visibleWindowInfo: [WindowInfo],
                                    screen: NSScreen, visibleFrame: CGRect) {
        guard focusedWindow?.frame.screenFlipped.intersects(screen.frame) != false else { return }

        let snapshots = windows.compactMap { window -> TilingWindow? in
            let frame = window.frame
            guard !frame.isNull else { return nil }
            return TilingWindow(element: window,
                                frame: frame,
                                windowId: window.windowId,
                                pid: window.pid,
                                isFocused: window == focusedWindow)
        }

        let currentSpaceWindows = selectCurrentSpaceWindows(snapshots, visibleWindowInfo: visibleWindowInfo,
                                                           frameTolerance: 1 / max(1, screen.backingScaleFactor))
        let ordered = orderForBandTiling(currentSpaceWindows, direction: direction)
        guard !ordered.isEmpty else { return }

        let bounds = BackingPixelBounds(screen.convertRectToBacking(visibleFrame))
        guard bounds.extent(.rows) > 0, bounds.extent(.columns) > 0 else { return }

        let constraints = ordered.map { candidate -> GridTiling.WindowConstraints in
            let isResizable = candidate.element.isResizable()
            let size = isResizable ? (candidate.element.minimumSize ?? .zero) : candidate.frame.size
            let backingSize = screen.convertRectToBacking(CGRect(origin: .zero, size: size)).size
            func constraint(_ size: CGFloat, maximum: Int) -> GridTiling.Constraint {
                let pixels = max(0, Int(isResizable ? ceil(size) : size.rounded()))
                return isResizable ? .resizable(minimum: pixels, maximum: maximum) : .fixed(pixels)
            }
            return GridTiling.WindowConstraints(width: constraint(backingSize.width, maximum: bounds.extent(.columns)),
                                                height: constraint(backingSize.height, maximum: bounds.extent(.rows)))
        }

        let limit = direction == .rows ? Defaults.tileRowsMaxWindows.value : Defaults.tileColumnsMaxWindows.value
        let observed = ordered.map { BackingPixelBounds(screen.convertRectToBacking($0.frame.screenFlipped)).rect }
        gridStates[screen] = GridTiling.perform(windows: ordered.map(\.element), observedFrames: observed,
                                               bounds: bounds, direction: direction, limit: limit,
                                               constraints: constraints, previous: gridStates[screen]) { index, frame in
            let window = ordered[index].element
            window.setFrame(screen.convertRectFromBacking(frame).screenFlipped)
            let achieved = window.frame
            return achieved.isNull ? .null : BackingPixelBounds(screen.convertRectToBacking(achieved.screenFlipped)).rect
        }
    }

    /// On-screen CG records supply current-Space evidence. Raw IDs are exact;
    /// ID-less windows enter only if every maximum one-to-one PID/frame match
    /// uses them. Focus is independently known but still competes for CG evidence.
    /// Identical PID/frame records without IDs cannot prove actual identity.
    static func selectCurrentSpaceWindows(_ snapshots: [TilingWindow], visibleWindowInfo: [WindowInfo],
                                          frameTolerance: CGFloat = 1) -> [TilingWindow] {
        let visibleIds = Set(visibleWindowInfo.map(\.id))
        let identifiedIds = Set(snapshots.compactMap(\.windowId)).intersection(visibleIds)
        var seenVisibleIds = Set<CGWindowID>()
        let unmatchedVisible = visibleWindowInfo.filter {
            !identifiedIds.contains($0.id) && seenVisibleIds.insert($0.id).inserted
        }
        let idlessIndices = snapshots.indices.filter {
            snapshots[$0].windowId == nil && snapshots[$0].pid != nil
        }
        let matches = idlessIndices.map { index in
            unmatchedVisible.indices.filter { cgIndex in
                let info = unmatchedVisible[cgIndex]
                return info.pid == snapshots[index].pid
                    && framesMatch(info.frame, snapshots[index].frame, tolerance: frameTolerance)
            }
        }

        // -1 marks a vertex that has no partner in the current matching.
        var matchedAXForCG = [Int](repeating: -1, count: unmatchedVisible.count)
        func augment(_ ax: Int, seenCG: inout [Bool], matchedAXForCG: inout [Int]) -> Bool {
            for cg in matches[ax] {
                if seenCG[cg] {
                    continue
                } else {
                    seenCG[cg] = true
                    let previousAX = matchedAXForCG[cg]
                    if previousAX == -1 || augment(previousAX, seenCG: &seenCG, matchedAXForCG: &matchedAXForCG) {
                        matchedAXForCG[cg] = ax
                        return true
                    }
                }
            }
            return false
        }
        for ax in matches.indices {
            var seenCG = [Bool](repeating: false, count: unmatchedVisible.count)
            _ = augment(ax, seenCG: &seenCG, matchedAXForCG: &matchedAXForCG)
        }

        var matchedCGForAX = [Int](repeating: -1, count: matches.count)
        for (cg, ax) in matchedAXForCG.enumerated() where ax >= 0 {
            matchedCGForAX[ax] = cg
        }

        // Alternating paths from unmatched AX windows reach every AX window
        // that another equally large assignment could leave unmatched.
        var optionalAX = [Bool](repeating: false, count: matches.count)
        var queue = matches.indices.filter { matchedCGForAX[$0] == -1 }
        for ax in queue {
            optionalAX[ax] = true
        }
        var next = 0
        while next < queue.count {
            let ax = queue[next]
            next += 1
            for cg in matches[ax] where cg != matchedCGForAX[ax] {
                let otherAX = matchedAXForCG[cg]
                if otherAX >= 0 && !optionalAX[otherAX] {
                    optionalAX[otherAX] = true
                    queue.append(otherAX)
                }
            }
        }

        var established = [Bool](repeating: false, count: snapshots.count)
        for ax in matches.indices where matchedCGForAX[ax] >= 0 && !optionalAX[ax] {
            established[idlessIndices[ax]] = true
        }
        return snapshots.enumerated().compactMap { index, candidate in
            if candidate.isFocused {
                return candidate
            } else if let windowId = candidate.windowId {
                return visibleIds.contains(windowId) ? candidate : nil
            } else if established[index] {
                return candidate
            } else {
                return nil
            }
        }
    }

    private static func framesMatch(_ first: CGRect, _ second: CGRect, tolerance: CGFloat) -> Bool {
        let tolerance = max(0, tolerance)
        // AX and CG can round position and size independently. Comparing far
        // edges would add those errors and reject an otherwise matching frame.
        return abs(first.minX - second.minX) <= tolerance
            && abs(first.minY - second.minY) <= tolerance
            && abs(first.width - second.width) <= tolerance
            && abs(first.height - second.height) <= tolerance
    }

    static func orderForBandTiling(_ windows: [TilingWindow], direction: BandDirection) -> [TilingWindow] {
        windows.sorted { first, second in
            let firstPrimary = direction == .rows ? first.frame.minY : first.frame.minX
            let secondPrimary = direction == .rows ? second.frame.minY : second.frame.minX
            let firstSecondary = direction == .rows ? first.frame.minX : first.frame.minY
            let secondSecondary = direction == .rows ? second.frame.minX : second.frame.minY
            if firstPrimary != secondPrimary {
                return firstPrimary < secondPrimary
            } else {
                return firstSecondary < secondSecondary
            }
        }
    }

    static func tileAllWindowsOnScreen(windowElement: AccessibilityElement? = nil) {
        let screenDetection = ScreenDetection()
        guard let context = tilingContext(focusedWindow: windowElement ?? AccessibilityElement.getFocusedWindowElement(),
                                          screenDetection: screenDetection) else { return }
        let windows = windowsOnScreen(screens: context.screens,
                                      windows: AccessibilityElement.getAllWindowElements(),
                                      sortByPID: true,
                                      screenFor: { screenDetection.detectScreens(using: $0)?.currentScreen }).windows
        tileAllWindowsOnScreen(windows: windows, screen: context.screens.currentScreen)
    }

    static func tileAllWindowsOnScreen(windows: [AccessibilityElement], screen: NSScreen) {
        guard !windows.isEmpty else { return }

        let screenFrame = screen.adjustedVisibleFrame().screenFlipped
        let count = windows.count

        let columns = Int(ceil(sqrt(CGFloat(count))))
        let rows = Int(ceil(CGFloat(count) / CGFloat(columns)))
        let size = CGSize(width: (screenFrame.maxX - screenFrame.minX) / CGFloat(columns), height: (screenFrame.maxY - screenFrame.minY) / CGFloat(rows))

        for (ind, w) in windows.enumerated() {
            let column = ind % Int(columns)
            let row = ind / Int(columns)
            tileWindow(w, screenFrame: screenFrame, size: size, column: column, row: row)
        }
    }

    private static func tileWindow(_ w: AccessibilityElement, screenFrame: CGRect, size: CGSize, column: Int, row: Int) {
        var rect = w.frame

        // TODO: save previous position in history

        rect.origin.x = screenFrame.origin.x + size.width * CGFloat(column)
        rect.origin.y = screenFrame.origin.y + size.height * CGFloat(row)
        rect.size = size

        w.setFrame(rect)
    }

    static func cascadeAllWindowsOnScreen(windowElement: AccessibilityElement? = nil) {
        guard let (screens, windows) = allWindowsOnScreen(windowElement: windowElement, sortByPID: true) else {
            return
        }

        let screenFrame = screens.currentScreen.adjustedVisibleFrame().screenFlipped

        let delta = CGFloat(Defaults.cascadeAllDeltaSize.value)

        for (ind, w) in windows.enumerated() {
            cascadeWindow(w, screenFrame: screenFrame, delta: delta, index: ind)
        }
    }

    /// Moves every window on the screen to its top-left corner, keeping each
    /// window's size, so they form one stack the stacked-window list can show.
    /// The stack is in the list's alphabetical order with the first name on
    /// top, so taking the top window off always uncovers the next name in the
    /// list. Windows are raised last name first, which leaves the first on top.
    /// Each window's history records the stack and where it came from, which
    /// is what lets a second run, or Restore, put it back.
    static func stackAllWindowsOnScreen(windowElement: AccessibilityElement? = nil) {
        guard let (screens, windows) = allWindowsOnScreen(windowElement: windowElement) else {
            return
        }
        let history = AppDelegate.windowHistory
        let screenFrame = screens.currentScreen.adjustedVisibleFrame().screenFlipped
        for w in Array(stackOrder(windows).reversed()) {
            let original = w.frame
            var rect = original
            rect.origin = screenFrame.origin
            rect.size.width = min(rect.size.width, screenFrame.size.width)
            rect.size.height = min(rect.size.height, screenFrame.size.height)
            w.setFrame(rect)
            w.bringToFront()
            guard let id = w.windowId else { continue }
            if history.restoreRects[id] == nil || history.lastRectangleActions[id]?.rect != original {
                history.restoreRects[id] = original
            }
            // Read back: an app can adjust the frame it was given, and the
            // restore has to recognise the window where it actually is.
            history.recordAction(windowId: id, resultingRect: w.frame, action: .stackAll,
                                 subAction: nil, incrementCount: false)
        }
    }

    /// The repeat of Stack All: windows on this screen whose last action is
    /// still that stack, and that have not moved since, go back to their
    /// restore frames. A window moved, resized or opened since is left alone.
    /// Each restored window is recorded with the stackAllRestore sub-action,
    /// so the run after this one stacks again. Returns false when no window is
    /// still stacked, so the caller stacks instead.
    static func restoreStackedWindowsOnScreen(windowElement: AccessibilityElement? = nil) -> Bool {
        guard let (_, windows) = allWindowsOnScreen(windowElement: windowElement) else {
            return false
        }
        let history = AppDelegate.windowHistory
        let stillStacked = windows.compactMap { w -> (AccessibilityElement, CGWindowID, CGRect)? in
            guard let id = w.windowId,
                  let last = history.lastRectangleActions[id],
                  last.action == .stackAll, last.subAction == nil,
                  framesMatch(w.frame, last.rect, tolerance: 2),
                  let restoreRect = history.restoreRects[id]
            else { return nil }
            return (w, id, restoreRect)
        }
        guard !stillStacked.isEmpty else { return false }
        for (w, id, restoreRect) in stillStacked {
            w.setFrame(restoreRect)
            history.recordAction(windowId: id, resultingRect: w.frame, action: .stackAll,
                                 subAction: .stackAllRestore, incrementCount: false)
        }
        return true
    }

    /// Stacking every window on a screen moves a lot at once, so it asks
    /// first. Running Stack All again puts the pile back, and the alert says so.
    private static func confirmStackAll() -> Bool {
        AlertUtil.suppressibleAlert(
            question: String(localized: "Stack all windows on this screen?"),
            text: String(localized: "Every window on this screen moves to its top-left corner, in alphabetical order. Run Stack All Windows again to put them back; any window you move in the meantime stays where you put it."),
            confirmText: String(localized: "Stack Windows"),
            suppressedBy: Defaults.stackAllSkipConfirmation)
    }

    /// Windows in the stacked-window list's order: by list title, Finder's
    /// name sort, window id breaking ties.
    static func stackOrder(_ windows: [AccessibilityElement]) -> [AccessibilityElement] {
        let keyed = windows.map { w -> (AccessibilityElement, String, CGWindowID) in
            let appName = w.pid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }
            return (w, StackBadgeStackedWindow.listTitle(w.title, processName: appName), w.windowId ?? 0)
        }
        return keyed.sorted { lhs, rhs in
            let comparison = lhs.1.localizedStandardCompare(rhs.1)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            return lhs.2 < rhs.2
        }.map { $0.0 }
    }

    private struct CascadeActiveAppParameters {
        let right: Bool
        let bottom: Bool
        let numWindows: Int
        let size: CGSize

        init(windowFrame: CGRect, screenFrame: CGRect, numWindows: Int, size: CGSize, delta: CGFloat) {
            right = windowFrame.midX > screenFrame.midX
            bottom = windowFrame.midY > screenFrame.midY
            self.numWindows = numWindows
            let maxSize = CGSize(width: screenFrame.width - CGFloat(numWindows - 1) * delta, height: screenFrame.height - CGFloat(numWindows - 1) * delta)
            self.size = CGSize(width: min(size.width, maxSize.width), height: min(size.height, maxSize.height))
        }
    }

    static func cascadeActiveAppWindowsOnScreen(windowElement: AccessibilityElement? = nil) {
        guard let (screens, windows) = allWindowsOnScreen(windowElement: windowElement, sortByPID: true),
              let frontWindowElement = windowElement ?? AccessibilityElement.getFrontWindowElement()
        else {
            return
        }

        let screenFrame = screens.currentScreen.adjustedVisibleFrame().screenFlipped

        let delta = CGFloat(Defaults.cascadeAllDeltaSize.value)

        // keep windows with a pid equal to the front window's pid
        var filtered = windows.filter(hasFrontWindowPid(_:))

        // parameters for cascading active app windows
        var cascadeParameters: CascadeActiveAppParameters?

        if let first = filtered.first, let size = first.size {
            // move the first to become the last (top)
            filtered.append(filtered.removeFirst())
            // set up parameters
            cascadeParameters = CascadeActiveAppParameters(windowFrame: first.frame, screenFrame: screenFrame, numWindows: filtered.count, size: size, delta: delta)
        }

        // cascade the filtered windows
        for (ind, w) in filtered.enumerated() {
            cascadeWindow(w, screenFrame: screenFrame, delta: delta, index: ind, cascadeParameters: cascadeParameters)
        }

        // return true for a w pid equal to the front window's pid
        func hasFrontWindowPid(_ w: AccessibilityElement) -> Bool {
            return w.pid == frontWindowElement.pid
        }
    }

    private static func cascadeWindow(_ w: AccessibilityElement, screenFrame: CGRect, delta: CGFloat, index: Int, cascadeParameters: CascadeActiveAppParameters? = nil) {
        var rect = w.frame

        // TODO: save previous position in history

        rect.origin.x = screenFrame.origin.x + delta * CGFloat(index)
        rect.origin.y = screenFrame.origin.y + delta * CGFloat(index)

        if let cascadeParameters {
            rect.size.width = cascadeParameters.size.width
            rect.size.height = cascadeParameters.size.height

            if cascadeParameters.right {
                rect.origin.x = screenFrame.origin.x + screenFrame.size.width - cascadeParameters.size.width - delta * CGFloat(index)
            }
            if cascadeParameters.bottom {
                rect.origin.y = screenFrame.origin.y + screenFrame.size.height - cascadeParameters.size.height - delta * CGFloat(cascadeParameters.numWindows - 1 - index)
            }
        }

        w.setFrame(rect)
        w.bringToFront()
    }

    static func tileActiveAppWindowsOnScreen(windowElement: AccessibilityElement? = nil) {
        guard let (screens, windows) = allWindowsOnScreen(windowElement: windowElement, sortByPID: true),
              let frontWindowElement = windowElement ?? AccessibilityElement.getFrontWindowElement()
        else {
            return
        }

        // keep windows with a pid equal to the front window's pid
        let filtered = windows.filter { $0.pid == frontWindowElement.pid }

        tileAllWindowsOnScreen(windows: filtered, screen: screens.currentScreen)
    }
}
