/// StandardWindowMover.swift

import Foundation

class StandardWindowMover: WindowMover {
    func moveWindow(toRect rect: CGRect, resultParameters: ResultParameters) {
        let windowElement = resultParameters.windowElement
        let axBefore = windowElement.frame
        let before = windowElement.reconciledFrame(from: axBefore)
        if before.isNull { return }
        let target = rect.screenFlipped
        let bounds = resultParameters.visibleFrameOfScreen.screenFlipped
        let sizeFirst = ImmediateFrameOrder.sizeFirst(from: before, to: target, bounds: bounds,
            acrossScreens: resultParameters.usableScreens.currentScreen != resultParameters.calcResult.screen,
            preferSizeFirst: shouldAdjustSizeFirst(resultParameters.action,
                                                   screenFrame: resultParameters.visibleFrameOfScreen))
        let placement = ImmediateWindowPlacement(screenFrame: bounds,
            sharedEdges: resultParameters.action.resizes ? Defaults.moveFixedSizeToEdge.value.alignmentEdges(
                for: resultParameters.calcResult.initialRect.screenFlipped, in: bounds) : nil,
            constrainToScreen: !(resultParameters.action.allowedToExtendOutsideCurrentScreenArea && !NSScreen.screensHaveSeparateSpaces),
            gap: CGFloat(Defaults.gapSize.value))
        let effectiveBefore = Self.effectiveBeforeFrame(reconciled: before, accessibility: axBefore, target: target)
        windowElement.setImmediateFrame(target, from: effectiveBefore, sizeFirst: sizeFirst, placement: placement)
    }

    /// When Accessibility was stale relative to WindowServer, preserve whichever component
    /// still differs from `target` so `setImmediateFrame` writes it through AX and resyncs
    /// the app instead of skipping an apparently unchanged origin or size.
    static func effectiveBeforeFrame(reconciled: CGRect, accessibility: CGRect, target: CGRect) -> CGRect {
        guard reconciled != accessibility, !accessibility.isNull else { return reconciled }
        let origin = reconciled.origin == target.origin && accessibility.origin != target.origin
            ? accessibility.origin
            : reconciled.origin
        let size = reconciled.size == target.size && accessibility.size != target.size
            ? accessibility.size
            : reconciled.size
        return CGRect(origin: origin, size: size)
    }
    
    private func shouldAdjustSizeFirst(_ action: WindowAction, screenFrame: CGRect) -> Bool {
        let axis = Defaults.cornerCycleExpansionAxis.value.axis(for: screenFrame)
        switch (action, axis) {
        case (.topRight, .horizontal),
             (.bottomRight, .horizontal),
             (.bottomLeft, .vertical),
             (.bottomRight, .vertical):
            return false
        default:
            return true
        }
    }
}

enum ImmediateFrameOrder {
    static func sizeFirst(from current: CGRect, to target: CGRect, bounds: CGRect,
                          acrossScreens: Bool, preferSizeFirst: Bool) -> Bool {
        // Moving an off-screen window first can make the system resize it against the Dock.
        if acrossScreens || !bounds.insetBy(dx: -1, dy: -1).contains(current) { return true }
        func overflow(_ frame: CGRect) -> CGFloat {
            max(0, bounds.minX - frame.minX) + max(0, frame.maxX - bounds.maxX)
                + max(0, bounds.minY - frame.minY) + max(0, frame.maxY - bounds.maxY)
        }
        let resized = overflow(CGRect(origin: current.origin, size: target.size))
        let moved = overflow(CGRect(origin: target.origin, size: current.size))
        if abs(resized - moved) > 1 { return resized < moved }
        return preferSizeFirst
    }
}
