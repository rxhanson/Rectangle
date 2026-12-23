import Cocoa

/// Keyboard retargeting and standard snaps use distinct motion profiles.
enum WindowAnimationProfile {
    case standard, keyboard
}

/// Unified critically damped spring trajectory operating on the four window edges
/// (minX, minY, maxX, maxY), with C1 velocity carry-over and bounded reverse braking.
struct WindowAnimationMotion {
    static let stiffness: CGFloat = 5.2

    static func duration(for profile: WindowAnimationProfile, from origin: CGRect, to destination: CGRect) -> TimeInterval {
        let maxEdgeDelta = max(
            abs(destination.minX - origin.minX),
            abs(destination.minY - origin.minY),
            abs(destination.maxX - origin.maxX),
            abs(destination.maxY - origin.maxY)
        )
        let root = sqrt(Double(maxEdgeDelta))
        if profile == .keyboard {
            return min(0.20, max(0.11, 0.10 + 0.0028 * root))
        }
        return min(0.22, max(0.13, 0.12 + 0.0030 * root))
    }

    struct Sample {
        let frame: CGRect
        let velocity: [CGFloat]
        let progress: CGFloat
    }

    struct Axis {
        let origin: CGFloat
        let destination: CGFloat
        let initialVelocity: CGFloat
        let brakingDuration: TimeInterval
        let duration: TimeInterval

        init(origin: CGFloat, destination: CGFloat, velocity: CGFloat, duration: TimeInterval,
             maximumDrift: CGFloat = 2) {
            self.origin = origin
            self.destination = destination
            self.duration = duration
            let delta = destination - origin
            let velocity = velocity.isFinite && delta != 0 ? velocity : 0
            if velocity * delta < 0, maximumDrift > 0 {
                initialVelocity = velocity
                brakingDuration = min(0.03, Double(3 * maximumDrift / abs(velocity)))
            } else {
                // Clamp incoming speed so the critically damped trajectory remains strictly monotonic.
                let limit = WindowAnimationMotion.stiffness * abs(delta) / CGFloat(max(0.001, duration))
                initialVelocity = velocity * delta > 0 ? min(abs(velocity), limit) * (delta < 0 ? -1 : 1) : 0
                brakingDuration = 0
            }
        }

        func sample(at elapsed: TimeInterval) -> (position: CGFloat, velocity: CGFloat) {
            if elapsed >= duration { return (destination, 0) }
            let elapsed = max(0, elapsed)
            if brakingDuration > 0, elapsed < brakingDuration {
                let u = CGFloat(elapsed / brakingDuration)
                let displacement = initialVelocity * CGFloat(brakingDuration) * (u - u * u + u * u * u / 3)
                return (origin + displacement, initialVelocity * (1 - u) * (1 - u))
            }
            let start = origin + initialVelocity * CGFloat(brakingDuration) / 3
            let seconds = CGFloat(max(0.001, duration - brakingDuration))
            let u = CGFloat((elapsed - brakingDuration) / (duration - brakingDuration))
            let delta = destination - start
            let vU = brakingDuration > 0 ? 0 : initialVelocity * seconds
            let k = WindowAnimationMotion.stiffness
            let decay = exp(-k * u)
            let decay1 = exp(-k)
            let residual = (-delta * (1 + k * u) + vU * u) * decay
            let r1 = (-delta * (1 + k) + vU) * decay1
            let smooth = u * u * (3 - 2 * u)
            let position = destination + residual - r1 * smooth
            let velocity = ((vU + k * (k * delta - vU) * u) * decay - r1 * 6 * u * (1 - u)) / seconds
            return (position, velocity)
        }
    }

    let origin: CGRect
    let destination: CGRect
    var startedAt: TimeInterval
    let duration: TimeInterval
    private let axes: [Axis]

    init(from origin: CGRect, to destination: CGRect, velocity: [CGFloat] = [0, 0, 0, 0],
         at time: TimeInterval, duration: TimeInterval, driftLimits: [CGFloat] = [2, 2, 2, 2]) {
        self.origin = origin
        self.destination = destination
        self.startedAt = time
        self.duration = duration
        let starts = [origin.minX, origin.minY, origin.maxX, origin.maxY]
        let ends = [destination.minX, destination.minY, destination.maxX, destination.maxY]
        axes = starts.indices.map {
            Axis(origin: starts[$0], destination: ends[$0], velocity: velocity[$0],
                 duration: duration, maximumDrift: driftLimits[$0])
        }
    }

    func sample(at time: TimeInterval) -> Sample {
        let elapsed = max(0, time - startedAt)
        let values = axes.map { $0.sample(at: elapsed) }
        let minX = values[0].position
        let minY = values[1].position
        let maxX = max(minX + 1, values[2].position)
        let maxY = max(minY + 1, values[3].position)
        return Sample(
            frame: CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY),
            velocity: values.map(\.velocity),
            progress: duration > 0 ? CGFloat(min(1, elapsed / duration)) : 1
        )
    }

    /// Rounds the four edges independently so anchored far edges never jitter by +-1pt.
    static func edgeRounded(_ frame: CGRect) -> CGRect {
        let minX = frame.minX.rounded()
        let minY = frame.minY.rounded()
        let maxX = max(minX + 1, frame.maxX.rounded())
        let maxY = max(minY + 1, frame.maxY.rounded())
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

struct WindowAnimationPlacement: Equatable {
    let screenFrame: CGRect
    let sharedEdges: Edge?
    let constrainToScreen: Bool
    let gap: CGFloat

    /// True when growing on an axis would overflow the screen unless origin moves first.
    func needsRoomBeforeGrowing(from previous: CGRect, to requested: CGRect) -> Bool {
        guard constrainToScreen else { return false }
        let growX = requested.width > previous.width + 1
            && previous.minX + requested.width > screenFrame.maxX + 1
            && requested.minX < previous.minX
        let growY = requested.height > previous.height + 1
            && previous.minY + requested.height > screenFrame.maxY + 1
            && requested.minY < previous.minY
        return growX || growY
    }

    /// Defaults to size-first (minimizing intermediate frame exposure to ~T(pos)),
    /// switching to position-first only when growing needs room or shrinking flush against a free bezel.
    func shouldMoveBeforeResizing(from previous: CGRect, to next: CGRect,
                                  screenContext: WindowAnimationScreenContext?) -> Bool {
        let safeMove = screenContext?.allowsMovingBeforeResizing(from: previous, to: next) ?? true
        if needsRoomBeforeGrowing(from: previous, to: next) {
            return safeMove
        }
        guard constrainToScreen, gap == 0, safeMove else { return false }
        let shrinkRightBezel = next.minX > previous.minX + 0.5
            && next.width < previous.width - 0.5
            && abs(next.maxX - previous.maxX) <= 1
            && previous.maxX >= screenFrame.maxX - 1
            && next.maxY <= previous.maxY + 1
        let shrinkBottomBezel = next.minY > previous.minY + 0.5
            && next.height < previous.height - 0.5
            && abs(next.maxY - previous.maxY) <= 1
            && previous.maxY >= screenFrame.maxY - 1
            && next.maxX <= previous.maxX + 1
        return shrinkRightBezel || shrinkBottomBezel
    }

    func frame(for requested: CGRect, actualSize: CGSize, origin: CGRect, progress: CGFloat) -> CGRect {
        var frame = CGRect(origin: requested.origin, size: actualSize)
        if let sharedEdges {
            frame = ClampedWindowAligner.aligned(window: frame, inZone: requested, sharedEdges: sharedEdges)
        }
        guard constrainToScreen else { return frame }

        // Bring an initially out-of-bounds window back gradually instead of clipping its first frame.
        let initialBounds = screenFrame.union(origin)
        let progress = min(1, max(0, progress))
        let bounds = CGRect(x: initialBounds.minX + (screenFrame.minX - initialBounds.minX) * progress,
                            y: initialBounds.minY + (screenFrame.minY - initialBounds.minY) * progress,
                            width: initialBounds.width + (screenFrame.width - initialBounds.width) * progress,
                            height: initialBounds.height + (screenFrame.height - initialBounds.height) * progress)
        return WindowFrameBounds.constrained(frame, to: bounds, gap: gap)
    }
}

/// Real WindowServer Dock and sibling-display bounds used to validate position-first steps.
struct WindowAnimationScreenContext: Equatable {
    let screenFrame: CGRect
    let systemVisibleFrame: CGRect
    let otherScreenFrames: [CGRect]

    func allowsMovingBeforeResizing(from previous: CGRect, to next: CGRect) -> Bool {
        let tol: CGFloat = 1
        let moved = CGRect(origin: next.origin, size: previous.size)
        if systemVisibleFrame.minX > screenFrame.minX + tol && moved.minX < systemVisibleFrame.minX - tol {
            return false
        }
        if systemVisibleFrame.minY > screenFrame.minY + tol && moved.minY < systemVisibleFrame.minY - tol {
            return false
        }
        if systemVisibleFrame.maxX < screenFrame.maxX - tol && moved.maxX > systemVisibleFrame.maxX + tol {
            return false
        }
        if systemVisibleFrame.maxY < screenFrame.maxY - tol && moved.maxY > systemVisibleFrame.maxY + tol {
            return false
        }
        if !screenFrame.insetBy(dx: -tol, dy: -tol).contains(moved) {
            for other in otherScreenFrames {
                let after = moved.intersection(other)
                if !after.isNull && after.width > tol && after.height > tol {
                    let before = previous.intersection(other)
                    let beforeArea = before.isNull ? 0 : before.width * before.height
                    if after.width * after.height > beforeArea + tol {
                        return false
                    }
                }
            }
        }
        return true
    }

    func shouldMoveBeforeResizing(from previous: CGRect, to next: CGRect) -> Bool {
        let growX = next.width > previous.width + 1
            && previous.minX + next.width > systemVisibleFrame.maxX + 1
            && next.minX < previous.minX
        let growY = next.height > previous.height + 1
            && previous.minY + next.height > systemVisibleFrame.maxY + 1
            && next.minY < previous.minY
        return (growX || growY) && allowsMovingBeforeResizing(from: previous, to: next)
    }
}

enum WindowAnimationSize {
    static func animationSize(_ requested: CGSize, origin: CGSize, hint: CGSize?) -> CGSize {
        guard let hint else { return requested }
        func axis(_ requested: CGFloat, _ origin: CGFloat, _ hint: CGFloat) -> CGFloat {
            guard hint.isFinite, hint > 0, hint <= origin + 2, requested < origin else { return requested }
            return max(requested, min(origin, hint))
        }
        return CGSize(width: axis(requested.width, origin.width, hint.width),
                      height: axis(requested.height, origin.height, hint.height))
    }
}

enum WindowDisplayTransition {
    static func display(containing frame: CGRect, displays: [CGRect], preferTitleBar: Bool = false) -> CGRect? {
        let top = CGRect(x: frame.minX, y: frame.minY + 1, width: frame.width, height: 1)
        return displays.filter { $0.intersects(frame) }.max { a, b in
            let ta = preferTitleBar ? a.intersection(top) : .null
            let tb = preferTitleBar ? b.intersection(top) : .null
            let taArea = ta.isNull ? 0 : ta.width * ta.height
            let tbArea = tb.isNull ? 0 : tb.width * tb.height
            if taArea != tbArea { return taArea < tbArea }
            let ia = a.intersection(frame), ib = b.intersection(frame)
            return ia.width * ia.height < ib.width * ib.height
        }
    }

    static func crossesDisplays(from source: CGRect, to destination: CGRect, displays: [CGRect]) -> Bool {
        guard let sourceDisplay = display(containing: source, displays: displays, preferTitleBar: true),
              let destDisplay = display(containing: destination, displays: displays) else { return false }
        if sourceDisplay == destDisplay { return false }
        // A horizontal shared-seam drag already overlapping the destination display below its top edge
        // animates cleanly into that display without crossing a menu-bar boundary.
        if destDisplay.intersects(source), source.minY >= destDisplay.minY - 2 {
            let overlap = destDisplay.intersection(source)
            if !overlap.isNull, overlap.width >= 8, overlap.height >= 8 { return false }
        }
        return true
    }
}
