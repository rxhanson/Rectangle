import Cocoa

enum LayoutHelperGeometry {
    static func matches(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 3) -> Bool {
        !lhs.isNull && !rhs.isNull
            && abs(lhs.minX - rhs.minX) <= tolerance && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.maxX - rhs.maxX) <= tolerance && abs(lhs.maxY - rhs.maxY) <= tolerance
    }

    /// Finite dimensions larger than `minimum` on both axes.
    static func valid(_ size: CGSize, minimum: CGFloat = 0) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > minimum && size.height > minimum
    }

    static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && rect.minX.isFinite && rect.minY.isFinite && valid(rect.size)
    }
}

/// Uses Accessibility top-left coordinates; cells are ordered left-to-right, top-to-bottom.
struct LayoutHelperLayout {
    let screen: CGRect
    let cells: [CGRect]
    let anchorIndex: Int
    let gap: CGFloat
    let skipTopGap: Bool

    /// Strips originating gap padding from the observed AX frame so neighbor cells stay accurate.
    static func make(action: WindowAction, subAction: SubWindowAction? = nil,
                     achievedFrame: CGRect, visibleFrameOfScreen: CGRect,
                     gap: Float, skipTopGap: Bool, includeDenseGrids: Bool) -> LayoutHelperLayout? {
        guard let calculation = WindowCalculationFactory.calculationsByAction[action] else { return nil }
        let window = Window(id: nil, rect: achievedFrame.screenFlipped)
        let parameters = RectCalculationParameters(window: window, visibleFrameOfScreen: visibleFrameOfScreen,
                                                   action: action, lastAction: nil)
        let original = calculation.calculateRect(parameters).rect
        let edges = subAction?.gapSharedEdge ?? action.gapSharedEdge
        let initial = original.screenFlipped
        let padded = GapCalculation.applyGaps(original, dimension: action.gapsApplicable, sharedEdges: edges,
                                              gapSize: gap, skipTopGap: skipTopGap).screenFlipped
        let anchor = CGRect(x: achievedFrame.minX - (padded.minX - initial.minX),
                            y: achievedFrame.minY - (padded.minY - initial.minY),
                            width: achievedFrame.width + initial.width - padded.width,
                            height: achievedFrame.height + initial.height - padded.height)
        guard let layout = make(action: action, screen: visibleFrameOfScreen.screenFlipped,
                                anchor: anchor, gap: CGFloat(gap), skipTopGap: skipTopGap,
                                includeDenseGrids: includeDenseGrids),
              matches(layout.target(for: layout.cells[layout.anchorIndex]), achievedFrame) else { return nil }
        return layout
    }

    static func supports(action: WindowAction, includeDenseGrids: Bool) -> Bool {
        gridSpec(for: action, portrait: false, includeDenseGrids: includeDenseGrids) != nil
    }

    private static func gridSpec(for action: WindowAction, portrait: Bool,
                                 includeDenseGrids: Bool) -> (columns: Int, rows: Int, complement: Bool)? {
        switch action {
        case .leftHalf, .rightHalf: return (2, 1, false)
        case .topHalf, .bottomHalf: return (1, 2, false)
        case .topLeft, .topRight, .bottomLeft, .bottomRight: return (2, 2, false)
        case .firstThird, .centerThird, .lastThird: return (portrait ? 1 : 3, portrait ? 3 : 1, false)
        case .topVerticalThird, .middleVerticalThird, .bottomVerticalThird: return (1, 3, false)
        case .firstTwoThirds, .lastTwoThirds, .firstThreeFourths, .lastThreeFourths:
            return (portrait ? 1 : 2, portrait ? 2 : 1, true)
        case .topVerticalTwoThirds, .bottomVerticalTwoThirds: return (1, 2, true)
        case .centerHalf, .centerTwoThirds: return (portrait ? 1 : 3, portrait ? 3 : 1, true)
        case .firstFourth, .secondFourth, .thirdFourth, .lastFourth: return (portrait ? 1 : 4, portrait ? 4 : 1, false)
        case .topLeftSixth, .topCenterSixth, .topRightSixth,
             .bottomLeftSixth, .bottomCenterSixth, .bottomRightSixth:
            return (portrait ? 2 : 3, portrait ? 3 : 2, false)
        case .topLeftEighth, .topCenterLeftEighth, .topCenterRightEighth, .topRightEighth,
             .bottomLeftEighth, .bottomCenterLeftEighth, .bottomCenterRightEighth, .bottomRightEighth:
            return includeDenseGrids ? (portrait ? 2 : 4, portrait ? 4 : 2, false) : nil
        case .topLeftNinth, .topCenterNinth, .topRightNinth,
             .middleLeftNinth, .middleCenterNinth, .middleRightNinth,
             .bottomLeftNinth, .bottomCenterNinth, .bottomRightNinth:
            return includeDenseGrids ? (3, 3, false) : nil
        case .topLeftTwelfth, .topCenterLeftTwelfth, .topCenterRightTwelfth, .topRightTwelfth,
             .middleLeftTwelfth, .middleCenterLeftTwelfth, .middleCenterRightTwelfth, .middleRightTwelfth,
             .bottomLeftTwelfth, .bottomCenterLeftTwelfth, .bottomCenterRightTwelfth, .bottomRightTwelfth:
            return includeDenseGrids ? (portrait ? 3 : 4, portrait ? 4 : 3, false) : nil
        case .topLeftSixteenth, .topCenterLeftSixteenth, .topCenterRightSixteenth, .topRightSixteenth,
             .upperMiddleLeftSixteenth, .upperMiddleCenterLeftSixteenth,
             .upperMiddleCenterRightSixteenth, .upperMiddleRightSixteenth,
             .lowerMiddleLeftSixteenth, .lowerMiddleCenterLeftSixteenth,
             .lowerMiddleCenterRightSixteenth, .lowerMiddleRightSixteenth,
             .bottomLeftSixteenth, .bottomCenterLeftSixteenth, .bottomCenterRightSixteenth, .bottomRightSixteenth:
            return includeDenseGrids ? (4, 4, false) : nil
        default:
            return nil
        }
    }

    static func make(action: WindowAction, screen: CGRect, anchor: CGRect,
                     gap: CGFloat = 0, skipTopGap: Bool = false,
                     includeDenseGrids: Bool = false) -> LayoutHelperLayout? {
        guard screen.width > 0, screen.height > 0, anchor.width > 0, anchor.height > 0,
              screen.insetBy(dx: -2, dy: -2).contains(anchor),
              let spec = gridSpec(for: action, portrait: screen.height > screen.width,
                                  includeDenseGrids: includeDenseGrids) else { return nil }

        func cuts(min: CGFloat, max: CGFloat, start: CGFloat, end: CGFloat, count: Int) -> [CGFloat]? {
            if count == 1 {
                guard abs(start - min) <= 2, abs(end - max) <= 2 else { return nil }
                return [min, max]
            }
            if spec.complement {
                return [min] + (start > min + 2 ? [start] : []) + (end < max - 2 ? [end] : []) + [max]
            }
            let index = Swift.min(count - 1, Swift.max(0, Int(((start + end) / 2 - min) / (max - min) * CGFloat(count))))
            guard (index != 0 || abs(start - min) <= 2),
                  (index != count - 1 || abs(end - max) <= 2) else { return nil }
            return (0...count).map { i in
                if i <= index {
                    return index == 0 ? min : min + (start - min) * CGFloat(i) / CGFloat(index)
                }
                let remaining = count - index - 1
                return remaining == 0 ? max : end + (max - end) * CGFloat(i - index - 1) / CGFloat(remaining)
            }
        }

        guard let xs = cuts(min: screen.minX, max: screen.maxX, start: anchor.minX, end: anchor.maxX, count: spec.columns),
              let ys = cuts(min: screen.minY, max: screen.maxY, start: anchor.minY, end: anchor.maxY, count: spec.rows)
        else { return nil }

        var cells: [CGRect] = []
        for row in 0..<ys.count - 1 {
            for column in 0..<xs.count - 1 {
                let cell = CGRect(x: xs[column].rounded(), y: ys[row].rounded(),
                                  width: xs[column + 1].rounded() - xs[column].rounded(),
                                  height: ys[row + 1].rounded() - ys[row].rounded())
                guard cell.width > gap * 2 + 1, cell.height > gap * 2 + 1 else { return nil }
                cells.append(cell)
            }
        }
        guard let anchorIndex = cells.firstIndex(where: { matches($0, anchor, tolerance: 2) }),
              cells.count > 1 else { return nil }
        return LayoutHelperLayout(screen: screen, cells: cells, anchorIndex: anchorIndex,
                                  gap: max(0, gap), skipTopGap: skipTopGap)
    }

    func target(for cell: CGRect) -> CGRect {
        let left = abs(cell.minX - screen.minX) < 2 ? gap : gap / 2
        let right = abs(cell.maxX - screen.maxX) < 2 ? gap : gap / 2
        let top = abs(cell.minY - screen.minY) < 2 ? (skipTopGap ? 0 : gap) : gap / 2
        let bottom = abs(cell.maxY - screen.maxY) < 2 ? gap : gap / 2
        return CGRect(x: cell.minX + left, y: cell.minY + top,
                      width: cell.width - left - right, height: cell.height - top - bottom)
    }

    /// A retained window may occupy a rectangular union of cells (e.g. right half beside two left quarters).
    func occupiedCells(by frame: CGRect) -> Set<Int> {
        let indices = cells.indices.filter { target(for: cells[$0]).intersects(frame) }
        guard !indices.isEmpty else { return [] }
        let union = indices.reduce(CGRect.null) { $0.union(cells[$1]) }
        let area = indices.reduce(CGFloat(0)) { $0 + cells[$1].width * cells[$1].height }
        guard abs(area - union.width * union.height) < 2,
              Self.matches(target(for: union), frame) else { return [] }
        return Set(indices)
    }

    func remaining(excluding occupied: Set<Int>) -> [Int] {
        cells.indices.filter { $0 != anchorIndex && !occupied.contains($0) }
    }

    static func matches(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 3) -> Bool {
        LayoutHelperGeometry.matches(lhs, rhs, tolerance: tolerance)
    }
}

/// Normal windows occupy matching cell unions while exposed; floating overlap only occludes.
enum LayoutHelperOccupancy {
    static func relevantWindowIDs(in layout: LayoutHelperLayout, windows: [WindowInfo],
                                  ignoring: Set<CGWindowID>,
                                  excludingOccupants: Set<CGWindowID> = []) -> Set<CGWindowID> {
        let eligible = windows.enumerated().filter {
            !ignoring.contains($0.element.id) && $0.element.level == 0 && $0.element.isOnScreen
                && $0.element.alpha > 0 && LayoutHelperGeometry.valid($0.element.frame)
        }
        let matching = eligible.filter {
            let cells = layout.occupiedCells(by: $0.element.frame)
            return !excludingOccupants.contains($0.element.id) && !cells.isEmpty && !cells.contains(layout.anchorIndex)
        }
        return Set(eligible.filter { entry in
            matching.contains { candidate in
                entry.offset <= candidate.offset && entry.element.frame.intersects(candidate.element.frame)
            }
        }.map { $0.element.id })
    }

    static func occupants(in layout: LayoutHelperLayout, windows: [WindowInfo],
                          normalWindowIDs: Set<CGWindowID>, ignoring: Set<CGWindowID>,
                          excludingOccupants: Set<CGWindowID> = []) -> [WindowInfo] {
        var covering: [CGRect] = []
        var result: [WindowInfo] = []
        for window in windows where normalWindowIDs.contains(window.id) && !ignoring.contains(window.id)
            && window.level == 0 && window.isOnScreen && window.alpha > 0
            && LayoutHelperGeometry.valid(window.frame) {
            let cells = layout.occupiedCells(by: window.frame)
            let content = window.frame.insetBy(dx: min(3, window.frame.width / 4),
                                               dy: min(3, window.frame.height / 4))
            if !excludingOccupants.contains(window.id), !cells.isEmpty,
               !cells.contains(layout.anchorIndex), isExposed(content, behind: covering) {
                result.append(window)
            }
            covering.append(window.frame)
        }
        return result
    }

    static func isExposed(_ rect: CGRect, behind covering: [CGRect]) -> Bool {
        var exposed = [rect]
        for frame in covering {
            exposed = exposed.flatMap { piece -> [CGRect] in
                let cut = piece.intersection(frame)
                guard !cut.isNull, !cut.isEmpty else { return [piece] }
                return [CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: cut.minY - piece.minY),
                        CGRect(x: piece.minX, y: cut.maxY, width: piece.width, height: piece.maxY - cut.maxY),
                        CGRect(x: piece.minX, y: cut.minY, width: cut.minX - piece.minX, height: cut.height),
                        CGRect(x: cut.maxX, y: cut.minY, width: piece.maxX - cut.maxX, height: cut.height)]
                    .filter { $0.width > 0 && $0.height > 0 }
            }
            if exposed.isEmpty { return false }
        }
        return !exposed.isEmpty
    }
}
