import Cocoa

enum WindowDividerSplitAxis {
    case horizontal, vertical

    func rect(_ r: CGRect) -> CGRect {
        self == .horizontal ? r : CGRect(x: r.minY, y: r.minX, width: r.height, height: r.width)
    }

    func size(_ s: CGSize) -> CGSize {
        self == .horizontal ? s : CGSize(width: s.height, height: s.width)
    }

    func coordinate(_ p: CGPoint) -> CGFloat {
        self == .horizontal ? p.x : p.y
    }

    func point(_ primary: CGFloat, cross: CGFloat) -> CGPoint {
        self == .horizontal ? CGPoint(x: primary, y: cross) : CGPoint(x: cross, y: primary)
    }
}

/// All pair geometry uses top-left Accessibility coordinates.
struct WindowDividerGeometry {
    let outer: CGRect
    let gap: CGFloat
    let axis: WindowDividerSplitAxis

    static func matches(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 3) -> Bool {
        !lhs.isNull && !rhs.isNull && abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance && abs(lhs.maxX - rhs.maxX) <= tolerance
            && abs(lhs.maxY - rhs.maxY) <= tolerance
    }

    static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite
            && rect.height.isFinite && rect.width > 0 && rect.height > 0
    }

    static func axis(for frame: CGRect, in bounds: CGRect) -> WindowDividerSplitAxis? {
        guard valid(frame), valid(bounds) else { return nil }
        return [WindowDividerSplitAxis.horizontal, .vertical].first { axis in
            let member = axis.rect(frame), area = axis.rect(bounds)
            return abs(member.minY - area.minY) <= 3 && abs(member.maxY - area.maxY) <= 3
                && member.width < area.width - 10
                && (abs(member.minX - area.minX) <= 3 || abs(member.maxX - area.maxX) <= 3)
        }
    }

    static func minimumExtent(reported: CGSize?, current: CGSize, axis: WindowDividerSplitAxis) -> CGFloat {
        let extent = axis.size(current).width
        let reported = reported.map { axis.size($0).width } ?? 0
        return reported.isFinite && reported > 0 ? reported : min(120, extent)
    }

    init?(left: CGRect, right: CGRect, axis: WindowDividerSplitAxis = .horizontal) {
        self.axis = axis
        let left = axis.rect(left), right = axis.rect(right)
        guard Self.valid(left), Self.valid(right),
              abs(left.minY - right.minY) <= 2,
              abs(left.maxY - right.maxY) <= 2,
              right.minX >= left.maxX - 1 else { return nil }
        outer = axis.rect(left.union(right))
        gap = max(0, right.minX - left.maxX)
    }

    func frames(at divider: CGFloat, minimumLeft: CGFloat, minimumRight: CGFloat) -> (left: CGRect, right: CGRect)? {
        guard divider.isFinite, minimumLeft.isFinite, minimumRight.isFinite else { return nil }
        let outer = axis.rect(outer)
        let lower = outer.minX + max(1, minimumLeft) + gap / 2
        let upper = outer.maxX - max(1, minimumRight) - gap / 2
        guard lower <= upper else { return nil }
        // Round the window edge rather than the gap center to avoid fractional AX sizes with odd gaps.
        let x = min(upper, max(lower, (divider - gap / 2).rounded() + gap / 2))
        return (axis.rect(CGRect(x: outer.minX, y: outer.minY, width: x - gap / 2 - outer.minX, height: outer.height)),
                axis.rect(CGRect(x: x + gap / 2, y: outer.minY, width: outer.maxX - x - gap / 2, height: outer.height)))
    }

    func containsPair(left: CGRect, right: CGRect) -> Bool {
        guard let actual = WindowDividerGeometry(left: left, right: right, axis: axis) else { return false }
        return Self.matches(actual.outer, outer) && abs(actual.gap - gap) <= 3
    }

    static func passiveCaptureOverlayIDs(in infos: [WindowInfo], at point: CGPoint,
                                         hitPID: pid_t?, ownedPIDs: Set<pid_t>, capturePIDs: Set<pid_t>) -> Set<CGWindowID> {
        guard let hitPID, ownedPIDs.contains(hitPID) else { return [] }
        return Set(infos.filter {
            capturePIDs.contains($0.pid) && $0.isOnScreen && $0.alpha > 0 && $0.frame.contains(point)
        }.map(\.id))
    }

    static func unobscured(left: CGWindowID, right: CGWindowID, in infos: [WindowInfo],
                           near region: CGRect? = nil, ignoring: Set<CGWindowID> = []) -> Bool {
        guard let li = infos.firstIndex(where: { $0.id == left }),
              let ri = infos.firstIndex(where: { $0.id == right }) else { return false }
        let leftRegion = region.map { infos[li].frame.intersection($0) } ?? infos[li].frame.insetBy(dx: 2, dy: 2)
        let rightRegion = region.map { infos[ri].frame.intersection($0) } ?? infos[ri].frame.insetBy(dx: 2, dy: 2)
        for (index, info) in infos.enumerated() where info.id != left && info.id != right
            && !ignoring.contains(info.id) && info.level >= 0 && info.isOnScreen && info.alpha > 0 {
            if info.processName == "Window Server", info.level == CGWindowLevelForKey(.cursorWindow) { continue }
            if index < li && info.frame.intersects(leftRegion) { return false }
            if index < ri && info.frame.intersects(rightRegion) { return false }
        }
        return true
    }
}

final class WindowDividerResize {
    let geometry: WindowDividerGeometry
    private(set) var left: CGRect
    private(set) var right: CGRect
    let minimumLeft: CGFloat
    let minimumRight: CGFloat
    private(set) var pendingDivider: CGFloat?
    private var requestedDivider: CGFloat?

    private var axis: WindowDividerSplitAxis { geometry.axis }
    var divider: CGFloat { (axis.rect(left).maxX + axis.rect(right).minX) / 2 }

    @discardableResult func preview(to requested: CGFloat) -> CGFloat? {
        guard let frames = geometry.frames(at: requested, minimumLeft: minimumLeft, minimumRight: minimumRight) else { return nil }
        requestedDivider = requested
        pendingDivider = (axis.rect(frames.left).maxX + axis.rect(frames.right).minX) / 2
        return pendingDivider
    }

    func takePreview() -> CGFloat? {
        let requested = requestedDivider
        cancelPreview()
        guard let requested, abs(requested - divider) > 0.5 else { return nil }
        return requested
    }

    func cancelPreview() { pendingDivider = nil; requestedDivider = nil }

    func accept(left: CGRect, right: CGRect) {
        self.left = left; self.right = right
    }

    init?(left: CGRect, right: CGRect, axis: WindowDividerSplitAxis = .horizontal, minimumLeft: CGFloat, minimumRight: CGFloat) {
        guard let geometry = WindowDividerGeometry(left: left, right: right, axis: axis) else { return nil }
        self.geometry = geometry
        self.left = left; self.right = right
        self.minimumLeft = max(1, minimumLeft); self.minimumRight = max(1, minimumRight)
    }
}
