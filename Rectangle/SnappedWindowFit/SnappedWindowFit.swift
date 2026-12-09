import Cocoa

enum SnappedWindowFitGeometry {
    static func matches(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 3) -> Bool {
        !lhs.isNull && !rhs.isNull && abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance && abs(lhs.maxX - rhs.maxX) <= tolerance
            && abs(lhs.maxY - rhs.maxY) <= tolerance
    }

    static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite
            && rect.height.isFinite && rect.width > 0 && rect.height > 0
    }
}

enum SnappedWindowFitAxis {
    case horizontal, vertical

    init?(action: WindowAction) {
        switch action {
        case .leftHalf, .rightHalf: self = .horizontal
        case .topHalf, .bottomHalf: self = .vertical
        default: return nil
        }
    }

    func rect(_ r: CGRect) -> CGRect {
        self == .horizontal ? r : CGRect(x: r.minY, y: r.minX, width: r.height, height: r.width)
    }
}

/// Target and neighbor frames are in AX (top-left) coordinates.
struct SnappedWindowFit: Equatable {
    let target: CGRect
    let neighbor: SnappedWindowFitOpportunity

    enum Resolution: Equatable {
        case unchanged
        case fit(SnappedWindowFit)
        case noRoom
    }

    static func resolve(action: WindowAction, window: Window, initialTarget: CGRect, target: CGRect,
                        screenFrame: CGRect, opportunity: SnappedWindowFitOpportunity?,
                        windowList: () -> [WindowInfo] = { WindowUtil.getWindowList(forceRefresh: true) }) -> Resolution {
        guard Defaults.fitBesideSnappedWindows.enabled, let id = window.id, let opportunity,
              let calculation = WindowCalculationFactory.calculationsByAction[action] else { return .unchanged }
        let gap = max(0, CGFloat(Defaults.gapSize.value))
        let bounds = effectiveBounds(screenFrame)
        guard opportunity.accepts(action: action, movingWindowID: id, bounds: bounds) else { return .unchanged }

        // An explicitly cycled fraction should keep the target the user chose.
        let ordinary = calculation.calculateRect(RectCalculationParameters(window: window,
            visibleFrameOfScreen: screenFrame, action: action, lastAction: nil)).rect
        guard SnappedWindowFitGeometry.matches(initialTarget, ordinary, tolerance: 1) else { return .unchanged }
        let windows = windowList()
        guard let index = windows.firstIndex(where: { $0.id == opportunity.id }) else {
            SnappedWindowFitSession.shared.invalidate(opportunity)
            return .unchanged
        }
        let windowInfo = windows[index]
        guard isExposed(windowInfo, inFront: windows[..<index], ignoring: id,
                        ignoredPID: ProcessInfo.processInfo.processIdentifier),
              windowInfo.pid == opportunity.pid,
              SnappedWindowFitGeometry.matches(windowInfo.frame, opportunity.frame) else {
            SnappedWindowFitSession.shared.invalidate(opportunity)
            return .unchanged
        }
        return resolve(action: action, movingWindowID: id, target: target.screenFlipped, bounds: bounds,
                       gap: gap, anchor: opportunity)
    }

    static func previewRect(for target: WindowCalculationResult, window: Window, screenFrame: CGRect,
                            opportunity: SnappedWindowFitOpportunity? = SnappedWindowFitSession.shared.current,
                            windowList: @escaping () -> [WindowInfo] = { WindowUtil.getWindowList(forceRefresh: true) },
                            adjustedTarget: () -> CGRect?) -> CGRect? {
        let ordinaryPreview = target.rect
        let action = target.resultingAction
        guard Defaults.fitBesideSnappedWindows.enabled,
              SnappedWindowFitAxis(action: action) != nil,
              let opportunity,
              let id = window.id,
              opportunity.accepts(action: action, movingWindowID: id,
                                  bounds: effectiveBounds(screenFrame)),
              let fittedInput = adjustedTarget()
        else { return ordinaryPreview }

        switch resolve(action: action, window: window,
                       initialTarget: target.initialRect, target: fittedInput,
                       screenFrame: screenFrame, opportunity: opportunity,
                       windowList: windowList) {
        case .fit(let plan):
            return plan.target.screenFlipped
        case .unchanged:
            return ordinaryPreview
        case .noRoom:
            return nil
        }
    }

    static func effectiveBounds(_ screenFrame: CGRect) -> CGRect {
        GapCalculation.applyGaps(screenFrame, gapSize: max(0, Defaults.gapSize.value),
                                 skipTopGap: Defaults.skipGapTopEdge.enabled).screenFlipped
    }

    static func resolve(action: WindowAction, movingWindowID: CGWindowID, target: CGRect,
                        bounds: CGRect, gap: CGFloat, anchor: SnappedWindowFitOpportunity) -> Resolution {
        guard let axis = SnappedWindowFitAxis(action: action), gap.isFinite, gap >= 0 else { return .unchanged }
        // Transposing a vertical split lets all four directions share the same edge and tolerance rules.
        let bounds = axis.rect(bounds)
        let target = axis.rect(target)
        let anchorRect = axis.rect(anchor.frame)
        let incomingTrails = action == .rightHalf || action == .bottomHalf
        guard SnappedWindowFitGeometry.valid(bounds), SnappedWindowFitGeometry.valid(target),
              SnappedWindowFitGeometry.valid(anchorRect),
              fullHeight(target, in: bounds),
              abs(incomingTrails ? target.maxX - bounds.maxX : target.minX - bounds.minX) <= 3,
              anchor.id != movingWindowID, fullHeight(anchorRect, in: bounds),
              anchorRect.width < bounds.width - 1, anchorRect.minX >= bounds.minX - 3,
              anchorRect.maxX <= bounds.maxX + 3,
              abs(incomingTrails ? anchorRect.minX - bounds.minX : anchorRect.maxX - bounds.maxX) <= 3
        else { return .unchanged }

        let start = incomingTrails ? anchorRect.maxX + gap : bounds.minX
        let end = incomingTrails ? bounds.maxX : anchorRect.minX - gap
        // Compare signed edges before constructing CGRect, which standardizes negative widths.
        guard end > start else { return .noRoom }
        return .fit(Self(target: axis.rect(CGRect(x: start, y: bounds.minY, width: end - start, height: bounds.height)),
                         neighbor: anchor))
    }

    static func isExposed(_ anchor: WindowInfo, inFront windows: ArraySlice<WindowInfo>,
                          ignoring movingWindowID: CGWindowID, ignoredPID: pid_t) -> Bool {
        guard anchor.id != movingWindowID, anchor.pid != ignoredPID, anchor.level == 0,
              anchor.isOnScreen, anchor.alpha > 0 else { return false }
        let interior = anchor.frame.insetBy(dx: 2, dy: 2)
        guard !interior.isNull, interior.size.width > 0, interior.size.height > 0 else { return false }
        return !windows.contains {
            $0.id != movingWindowID && $0.pid != ignoredPID && $0.level == 0
                && $0.isOnScreen && $0.alpha > 0 && $0.frame.contains(interior)
        }
    }

    private static func fullHeight(_ frame: CGRect, in bounds: CGRect) -> Bool {
        abs(frame.minY - bounds.minY) <= 3 && abs(frame.maxY - bounds.maxY) <= 3
    }

    /// Removes gap padding from the target to match WindowCalculationResult.initialRect.
    func unpaddedTarget(for result: WindowCalculationResult) -> CGRect {
        let initial = result.initialRect
        var gapOnly = result
        gapOnly.rect = initial
        GapTargetAdjuster().adjust(&gapOnly, action: result.resultingAction, windowId: nil)
        let padded = gapOnly.rect
        let frame = target.screenFlipped
        return CGRect(x: frame.minX - (padded.minX - initial.minX),
                      y: frame.minY - (padded.minY - initial.minY),
                      width: frame.width + initial.width - padded.width,
                      height: frame.height + initial.height - padded.height)
    }
}

struct SnappedWindowFitOpportunity: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let action: WindowAction
    let frame: CGRect
    let bounds: CGRect

    func accepts(action incoming: WindowAction, movingWindowID: CGWindowID, bounds: CGRect) -> Bool {
        guard movingWindowID != id,
              SnappedWindowFitGeometry.matches(self.bounds, bounds, tolerance: 0.5) else { return false }
        switch (action, incoming) {
        case (.leftHalf, .rightHalf), (.rightHalf, .leftHalf), (.topHalf, .bottomHalf), (.bottomHalf, .topHalf): return true
        default: return false
        }
    }
}
