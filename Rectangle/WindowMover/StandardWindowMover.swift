/// StandardWindowMover.swift

import Cocoa

class StandardWindowMover: WindowMover {
    func moveWindow(toRect rect: CGRect, resultParameters: ResultParameters) {
        let windowElement = resultParameters.windowElement
        let before = windowElement.frame
        if before.isNull { return }
        let target = rect.screenFlipped
        let bounds = resultParameters.visibleFrameOfScreen.screenFlipped
        let destScreen = resultParameters.calcResult.screen
        let screens = NSScreen.screens
        let dockSnapshot = DockUtil.snapshot(for: screens)
        var rawVisible = DockUtil.correctedVisibleFrame(for: destScreen, snapshot: dockSnapshot)
        if Defaults.ignoreMenuBar.userEnabled {
            rawVisible = MenuBarUtil.frameIgnoringMenuBar(
                rawVisible,
                screenFrame: destScreen.frame,
                topSafeAreaInset: destScreen.safeAreaInsets.top
            )
        }
        let systemVisibleFrame = rawVisible.screenFlipped
        let screenFrame = destScreen.frame.screenFlipped
        let otherScreenFrames = resultParameters.usableScreens.screensOrdered
            .filter { $0 !== destScreen }
            .map { $0.frame.screenFlipped }

        let sizeFirst = ImmediateFrameOrder.sizeFirst(
            from: before,
            to: target,
            screenFrame: screenFrame,
            systemVisibleFrame: systemVisibleFrame,
            otherScreenFrames: otherScreenFrames,
            acrossScreens: resultParameters.usableScreens.currentScreen !== destScreen,
            preferSizeFirst: shouldAdjustSizeFirst(resultParameters.action,
                                                   screenFrame: resultParameters.visibleFrameOfScreen)
        )
        let placement = ImmediateWindowPlacement(screenFrame: bounds,
            sharedEdges: resultParameters.action.resizes ? Defaults.moveFixedSizeToEdge.value.alignmentEdges(
                for: resultParameters.calcResult.initialRect.screenFlipped, in: bounds) : nil,
            constrainToScreen: !(resultParameters.action.allowedToExtendOutsideCurrentScreenArea && !NSScreen.screensHaveSeparateSpaces),
            gap: CGFloat(Defaults.gapSize.value))
        windowElement.setImmediateFrame(target, from: before, sizeFirst: sizeFirst, placement: placement)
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
    /// Chooses whether to mutate size before position (`true`) or position before size (`false`)
    /// so intermediate AX frames never clip against WindowServer Dock/display limits and minimize
    /// transient uncovered background within the destination screen.
    static func sizeFirst(from current: CGRect,
                          to target: CGRect,
                          screenFrame: CGRect,
                          systemVisibleFrame: CGRect,
                          otherScreenFrames: [CGRect],
                          acrossScreens: Bool,
                          preferSizeFirst: Bool) -> Bool {
        let tol: CGFloat = 1
        // Moving an off-screen or cross-display window first can make WindowServer clamp it against the old display or Dock.
        if acrossScreens || !systemVisibleFrame.insetBy(dx: -tol, dy: -tol).contains(current) {
            return true
        }

        let resized = CGRect(origin: current.origin, size: target.size)
        let moved = CGRect(origin: target.origin, size: current.size)
        let hasVisibleRightDock = systemVisibleFrame.maxX < screenFrame.maxX - tol
        let hasVisibleBottomDock = systemVisibleFrame.maxY < screenFrame.maxY - tol

        func isSafe(_ candidate: CGRect, isSizeFirst: Bool) -> Bool {
            if candidate.minX < systemVisibleFrame.minX - tol || candidate.minY < systemVisibleFrame.minY - tol {
                return false
            }
            if hasVisibleRightDock && candidate.maxX > systemVisibleFrame.maxX + tol {
                return false
            }
            if hasVisibleBottomDock && candidate.maxY > systemVisibleFrame.maxY + tol {
                return false
            }
            if !screenFrame.insetBy(dx: -tol, dy: -tol).contains(candidate) {
                for other in otherScreenFrames {
                    let overlap = candidate.intersection(other)
                    if !overlap.isNull && overlap.width > tol && overlap.height > tol {
                        return false
                    }
                }
            }
            if isSizeFirst {
                if target.width > current.width + tol && candidate.maxX > systemVisibleFrame.maxX + tol {
                    return false
                }
                if target.height > current.height + tol && candidate.maxY > systemVisibleFrame.maxY + tol {
                    return false
                }
            }
            return true
        }

        let pSafe = isSafe(moved, isSizeFirst: false)
        let sSafe = isSafe(resized, isSizeFirst: true)
        if pSafe != sSafe {
            return sSafe
        }

        if !pSafe && !sSafe {
            func overflow(_ frame: CGRect) -> CGFloat {
                max(0, systemVisibleFrame.minX - frame.minX) + max(0, frame.maxX - systemVisibleFrame.maxX)
                    + max(0, systemVisibleFrame.minY - frame.minY) + max(0, frame.maxY - systemVisibleFrame.maxY)
            }
            let resizedOverflow = overflow(resized)
            let movedOverflow = overflow(moved)
            if abs(resizedOverflow - movedOverflow) > tol {
                return resizedOverflow < movedOverflow
            }
            return preferSizeFirst
        }

        func area(_ rect: CGRect) -> CGFloat {
            rect.isNull || rect.isEmpty ? 0 : rect.width * rect.height
        }

        let visP = moved.intersection(screenFrame)
        let visS = resized.intersection(screenFrame)
        let preserved = current.intersection(target)
        let preservedArea = area(preserved)
        let uncoveredP = preservedArea - area(preserved.intersection(visP))
        let uncoveredS = preservedArea - area(preserved.intersection(visS))
        if abs(uncoveredP - uncoveredS) > tol {
            return uncoveredS < uncoveredP
        }

        let outsideP = area(visP) - area(visP.intersection(target))
        let outsideS = area(visS) - area(visS.intersection(target))
        if abs(outsideP - outsideS) > tol {
            return outsideS < outsideP
        }

        // Position writes are typically 3-10x faster than size reflows, shrinking the multi-frame window.
        return false
    }
}
