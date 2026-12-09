import Cocoa

final class SnappedWindowFitPreviewController {
    enum Update: Equatable {
        case unchanged
        case show(CGRect)
        case hide
    }

    private let refreshInterval: TimeInterval
    private let enabled: () -> Bool
    private let session: () -> SnappedWindowFitSession
    private let resolveBoxRect: (SnapArea, Window, AccessibilityElement?, inout SnappedWindowFitPreview?) -> CGRect?

    private var geometry: SnappedWindowFitPreview?
    private var sample: (time: TimeInterval, rect: CGRect?)?

    init(refreshInterval: TimeInterval = 0.15,
         enabled: @escaping () -> Bool = { Defaults.fitBesideSnappedWindows.enabled },
         session: @escaping () -> SnappedWindowFitSession = { .shared },
         resolveBoxRect: @escaping (SnapArea, Window, AccessibilityElement?, inout SnappedWindowFitPreview?) -> CGRect? = {
             SnappedWindowFitPreviewController.boxRect(hotSpot: $0, currentWindow: $1, windowElement: $2, preview: &$3)
         }) {
        self.refreshInterval = refreshInterval
        self.enabled = enabled
        self.session = session
        self.resolveBoxRect = resolveBoxRect
    }

    func reset() {
        geometry = nil
        sample = nil
    }

    func invalidate(windowID: CGWindowID?) {
        if enabled() {
            session().invalidate(windowID: windowID)
        }
    }

    func shouldRefresh(for snapArea: SnapArea, at timestamp: TimeInterval) -> Bool {
        guard isCheckingFit(for: snapArea) || sample != nil else { return false }
        if let sample, timestamp - sample.time < refreshInterval { return false }
        return true
    }

    func update(for snapArea: SnapArea, sameArea: Bool, at timestamp: TimeInterval,
                window: Window, element: AccessibilityElement?,
                fallback: (SnapArea, Window) -> CGRect?) -> Update {
        if !sameArea {
            reset()
        }
        let checkingFit = isCheckingFit(for: snapArea)
        let rect = checkingFit
            ? resolveBoxRect(snapArea, window, element, &geometry)
            : fallback(snapArea, window)
        let previousRect = sample?.rect
        if isCheckingFit(for: snapArea) {
            sample = (timestamp, rect)
        } else {
            sample = nil
            geometry = nil
        }

        if let rect {
            return (!sameArea || previousRect != rect) ? .show(rect) : .unchanged
        }
        return (!sameArea || previousRect != nil) ? .hide : .unchanged
    }

    private func isCheckingFit(for snapArea: SnapArea) -> Bool {
        enabled() && SnappedWindowFitAxis(action: snapArea.action) != nil && session().hasPotentialAnchor
    }

    static func boxRect(hotSpot: SnapArea, currentWindow: Window, windowElement: AccessibilityElement?,
                        preview: inout SnappedWindowFitPreview?) -> CGRect? {
        guard let calculation = WindowCalculationFactory.calculationsByAction[hotSpot.action] else { return nil }
        let screenFrame: CGRect
        if let existing = preview, existing.matches(area: hotSpot, windowID: currentWindow.id) {
            screenFrame = existing.screenFrame
        } else {
            let ignoreTodo = currentWindow.id.map { TodoManager.isTodoWindow($0) } ?? false
            screenFrame = hotSpot.screen.adjustedVisibleFrame(ignoreTodo)
            preview = SnappedWindowFitPreview(area: hotSpot, windowID: currentWindow.id, screenFrame: screenFrame)
        }
        let parameters = RectCalculationParameters(window: currentWindow, visibleFrameOfScreen: screenFrame,
                                                   action: hotSpot.action, lastAction: nil)
        let base = calculation.calculateRect(parameters)
        var target = WindowCalculationResult(rect: base.rect, screen: hotSpot.screen,
                                             resultingAction: hotSpot.action, resultingSubAction: base.subAction)
        GapTargetAdjuster().adjust(&target, action: hotSpot.action, windowId: currentWindow.id)
        guard let geometry = preview else { return target.rect }
        return SnappedWindowFit.previewRect(for: target, window: currentWindow, screenFrame: screenFrame) {
            geometry.adjustedRect(for: target) {
                guard windowElement?.isResizable() == true, windowElement?.isSystemDialog != true else { return nil }
                var adjusted = target
                OverlapOffsetTargetAdjuster().adjust(&adjusted, action: hotSpot.action, windowId: currentWindow.id)
                return adjusted.rect
            }
        }
    }
}

/// Caches AX hover geometry while the cursor stays in one snap area.
final class SnappedWindowFitPreview {
    private let area: SnapArea
    private let windowID: CGWindowID?
    private let displayFrame: CGRect
    private let visibleFrame: CGRect
    let screenFrame: CGRect

    private struct AdjustmentInputs: Equatable {
        let raw: CGRect
        let padded: CGRect
        let offset: Float?
        let maxCascade: Int
    }
    private var adjustment: (inputs: AdjustmentInputs, rect: CGRect?)?

    init(area: SnapArea, windowID: CGWindowID?, screenFrame: CGRect) {
        self.area = area
        self.windowID = windowID
        self.screenFrame = screenFrame
        displayFrame = area.screen.frame
        visibleFrame = area.screen.visibleFrame
    }

    func matches(area: SnapArea, windowID: CGWindowID?) -> Bool {
        self.area == area && self.windowID == windowID
            && displayFrame == area.screen.frame && visibleFrame == area.screen.visibleFrame
    }

    func adjustedRect(for target: WindowCalculationResult, measure: () -> CGRect?) -> CGRect? {
        let inputs = AdjustmentInputs(raw: target.initialRect, padded: target.rect,
                                      offset: Defaults.cyclingOverlapOffset.userEnabled ? Defaults.cyclingOverlapOffsetSize.value : nil,
                                      maxCascade: Defaults.cyclingOverlapMaxCascade.value)
        if let adjustment, adjustment.inputs == inputs { return adjustment.rect }
        let rect = measure()
        adjustment = (inputs, rect)
        return rect
    }
}
