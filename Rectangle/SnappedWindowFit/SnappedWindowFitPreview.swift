import Cocoa

extension SnappedWindowFit {
    /// How the drag-to-snap preview for `hotSpot` changes to fit beside the last snapped window.
    /// Resolved when the cursor enters an area; the move itself resolves again on release.
    static func preview(hotSpot: SnapArea, currentWindow: Window, windowElement: AccessibilityElement?,
                        opportunity: SnappedWindowFitOpportunity? = SnappedWindowFitSession.shared.current,
                        windowList: () -> [WindowInfo] = { WindowUtil.getWindowList(forceRefresh: true) }) -> Resolution {
        let action = hotSpot.action
        guard Defaults.fitBesideSnappedWindows.enabled, SnappedWindowFitAxis(action: action) != nil,
              let opportunity, let id = currentWindow.id,
              windowElement?.isResizable() == true, windowElement?.isSystemDialog != true,
              let calculation = WindowCalculationFactory.calculationsByAction[action] else { return .unchanged }
        let screenFrame = hotSpot.screen.adjustedVisibleFrame(TodoManager.isTodoWindow(id))
        guard opportunity.accepts(action: action, movingWindowID: id, bounds: effectiveBounds(screenFrame)) else {
            return .unchanged
        }

        let base = calculation.calculateRect(RectCalculationParameters(window: currentWindow, visibleFrameOfScreen: screenFrame,
                                                                       action: action, lastAction: nil))
        var target = WindowCalculationResult(rect: base.rect, screen: hotSpot.screen,
                                             resultingAction: action, resultingSubAction: base.subAction)
        GapTargetAdjuster().adjust(&target, action: action, windowId: id)
        let initialTarget = target.initialRect
        OverlapOffsetTargetAdjuster().adjust(&target, action: action, windowId: id)
        return resolve(action: action, window: currentWindow, initialTarget: initialTarget, target: target.rect,
                       screenFrame: screenFrame, opportunity: opportunity, windowList: windowList)
    }
}
