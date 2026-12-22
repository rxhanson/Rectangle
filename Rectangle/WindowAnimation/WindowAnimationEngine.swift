import Cocoa

/// Pure, synchronous window animation state machine driven by `WindowAnimator` on its serial worker queue.
final class WindowAnimationEngine {
    private static let maxConsecutiveWriteFailures = 3

    private final class Session {
        let target: WindowAnimationTarget
        var motion: WindowAnimationMotion
        var placement: WindowAnimationPlacement?
        var screenContext: WindowAnimationScreenContext?
        let releasedSnap: Bool
        let nativeResize: Bool
        let profile: WindowAnimationProfile
        var nativeResizeAccepted = false
        var minimumHint: CGSize?
        var currentFrame: CGRect
        var currentVelocity: [CGFloat] = [0, 0, 0, 0]
        var hadResize = false
        var hasWrittenStep = false
        var lastSampleTime: TimeInterval?
        var consecutiveWriteFailures = 0
        let cleanup: () -> Void
        var completion: (CGRect) -> Void

        init(target: WindowAnimationTarget, motion: WindowAnimationMotion, placement: WindowAnimationPlacement?,
             screenContext: WindowAnimationScreenContext?, releasedSnap: Bool, nativeResize: Bool,
             profile: WindowAnimationProfile, minimumHint: CGSize?,
             cleanup: @escaping () -> Void, completion: @escaping (CGRect) -> Void) {
            self.target = target
            self.motion = motion
            self.placement = placement
            self.screenContext = screenContext
            self.releasedSnap = releasedSnap
            self.nativeResize = nativeResize
            self.profile = profile
            self.minimumHint = minimumHint
            self.currentFrame = motion.origin
            self.cleanup = cleanup
            self.completion = completion
        }
    }

    private var session: Session?
    private var lastEnvironmentCheck: TimeInterval = 0
    private let clock: () -> TimeInterval
    private let environmentIsSafe: () -> Bool

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         environmentIsSafe: @escaping () -> Bool = { !MissionControl.isActive }) {
        self.clock = clock
        self.environmentIsSafe = environmentIsSafe
    }

    func destination(for target: WindowAnimationTarget) -> CGRect? {
        session?.target === target ? session?.motion.destination : nil
    }

    func cancel() {
        guard let active = session else { return }
        session = nil
        active.cleanup()
    }

    func start(_ target: WindowAnimationTarget, to destination: CGRect, releasedSnap: Bool = false,
               placement: WindowAnimationPlacement? = nil, profile: WindowAnimationProfile = .standard,
               displays: [CGRect] = [], screenContext: WindowAnimationScreenContext? = nil,
               nativeResizeApp: Bool = false, completion: @escaping (CGRect) -> Void) {
        guard environmentIsSafe(), destination.isValidWindowFrame else {
            completion(.null)
            return
        }

        let isKeyboard = profile == .keyboard && !releasedSnap && !nativeResizeApp

        // Seamless zero-readback keyboard retargeting (skips fullscreen + frame reads).
        if isKeyboard, let active = session, active.target === target, active.profile == .keyboard, !active.nativeResize {
            active.completion = completion
            active.screenContext = screenContext
            if active.motion.destination == destination, active.placement == placement { return }
            let now = clock()
            let actual = active.currentFrame
            var driftLimits: [CGFloat] = [2, 2, 2, 2]
            if let placement, placement.constrainToScreen {
                let bounds = placement.screenFrame.insetBy(dx: placement.gap, dy: placement.gap)
                let v = active.currentVelocity
                driftLimits[0] = min(2, max(0, v[0] < 0 ? actual.minX - bounds.minX : bounds.maxX - actual.maxX))
                driftLimits[1] = min(2, max(0, v[1] < 0 ? actual.minY - bounds.minY : bounds.maxY - actual.maxY))
                driftLimits[2] = min(2, max(0, v[2] > 0 ? bounds.maxX - actual.maxX : actual.minX - bounds.minX))
                driftLimits[3] = min(2, max(0, v[3] > 0 ? bounds.maxY - actual.maxY : actual.minY - bounds.minY))
            }
            let duration = WindowAnimationMotion.duration(for: .keyboard, from: actual, to: destination)
            active.motion = WindowAnimationMotion(from: actual, to: destination, velocity: active.currentVelocity,
                                                  at: now, duration: duration, driftLimits: driftLimits)
            active.placement = placement
            active.lastSampleTime = nil
            if active.minimumHint == nil, placement != nil,
               destination.width < actual.width - 1 || destination.height < actual.height - 1 {
                active.minimumHint = effectiveMinimumHint(for: target, reported: target.readMinimumSizeHint())
            }
            return
        }

        cancel()

        guard !target.readIsFullScreen() else {
            completion(.null)
            return
        }

        target.resetResizeCost()
        let origin = target.readFrame()
        guard origin.isValidWindowFrame else {
            completion(.null)
            return
        }
        if releasedSnap && WindowDisplayTransition.crossesDisplays(from: origin, to: destination, displays: displays) {
            completion(.null)
            return
        }
        if origin == destination {
            completion(origin)
            return
        }

        let nativeResize = origin.size != destination.size && nativeResizeApp
        let needsShrink = placement != nil && !nativeResize
            && (destination.width < origin.width - 1 || destination.height < origin.height - 1)
        let hint = needsShrink ? effectiveMinimumHint(for: target, reported: target.readMinimumSizeHint()) : nil
        let cleanup = target.beginAdjustment()

        // Capture startedAt after blocking setup IPCs so setup latency does not consume motion duration.
        let startedAt = clock()
        let duration = WindowAnimationMotion.duration(for: profile, from: origin, to: destination)
        let motion = WindowAnimationMotion(from: origin, to: destination, at: startedAt, duration: duration)

        let newSession = Session(target: target, motion: motion, placement: placement, screenContext: screenContext,
                                 releasedSnap: releasedSnap, nativeResize: nativeResize, profile: profile,
                                 minimumHint: hint, cleanup: cleanup, completion: completion)
        session = newSession
        lastEnvironmentCheck = startedAt

        if nativeResize {
            newSession.nativeResizeAccepted = writeStep(destination, from: origin, to: target,
                                                        placement: placement, screenContext: screenContext) != nil
        }
    }

    func advance(at time: TimeInterval, presentationTime: TimeInterval? = nil, frameInterval: TimeInterval = 1.0 / 60) {
        guard let active = session else { return }

        if time - lastEnvironmentCheck >= 0.1 {
            lastEnvironmentCheck = time
            guard environmentIsSafe() else { cancel(); return }
        }
        guard !active.target.isWriteCancelled else { return }

        if active.releasedSnap, !active.hasWrittenStep,
           time - active.motion.startedAt < frameInterval * 0.5 {
            return
        }

        let sampleTime = presentationTime ?? time
        if active.releasedSnap, !active.hasWrittenStep {
            // Re-anchor after drag-release grace/refusal so frame 1 advances smoothly by one interval.
            active.motion.startedAt = sampleTime - frameInterval
        }

        let endTime = active.motion.startedAt + active.motion.duration
        if time - active.motion.startedAt >= max(0.6, active.motion.duration * 2.5) || sampleTime >= endTime {
            finish()
            return
        }
        if active.nativeResize { return }

        // Prevent backward steps or sub-quarter-frame double-writes between immediate start and first VSync.
        if let last = active.lastSampleTime, sampleTime <= last + frameInterval * 0.25 {
            return
        }

        // On slow-reflow resizing apps, finish holistically instead of paying a late 20-35ms tail reflow.
        let slowResize = active.target.lastResizeCost > frameInterval
            && (active.hadResize || active.motion.origin.size != active.motion.destination.size)
        if slowResize {
            let rem = max(
                abs(active.motion.destination.minX - active.currentFrame.minX),
                abs(active.motion.destination.minY - active.currentFrame.minY),
                abs(active.motion.destination.maxX - active.currentFrame.maxX),
                abs(active.motion.destination.maxY - active.currentFrame.maxY)
            )
            if rem < 4 || sampleTime + active.target.lastResizeCost * 0.75 >= endTime {
                finish()
                return
            }
        }

        let sample = active.motion.sample(at: sampleTime)
        if sample.progress >= 1 {
            finish()
            return
        }

        let resolved: CGRect
        if let placement = active.placement {
            let rounded = WindowAnimationMotion.edgeRounded(sample.frame)
            let plannedSize = WindowAnimationSize.animationSize(rounded.size, origin: active.motion.origin.size, hint: active.minimumHint)
            let constrained = placement.frame(for: rounded, actualSize: plannedSize, origin: active.motion.origin, progress: sample.progress)
            resolved = WindowAnimationMotion.edgeRounded(constrained)
        } else {
            resolved = WindowAnimationMotion.edgeRounded(sample.frame)
        }

        guard resolved != active.currentFrame else {
            active.lastSampleTime = sampleTime
            return
        }

        // Preserve holistic motion on slow apps: skip the entire step rather than moving position without size.
        if active.target.lastResizeCost > frameInterval,
           resolved.size != active.currentFrame.size,
           abs(resolved.width - active.currentFrame.width) < 4,
           abs(resolved.height - active.currentFrame.height) < 4 {
            return
        }

        // Probe unreported minimum-size clamps during narrow shrinks so clamped edges align before
        // writePosition can poke onto a sibling display; once clamped, minimumHint disables further reads.
        let probeClamp = active.placement != nil
            && active.minimumHint == nil
            && active.target.lastResizeCost <= frameInterval
            && ((resolved.width < active.currentFrame.width - 0.5 && resolved.width < 900)
                || (resolved.height < active.currentFrame.height - 0.5 && resolved.height < 650))

        if let written = writeStep(resolved, from: active.currentFrame, to: active.target,
                                   placement: active.placement, screenContext: active.screenContext,
                                   probeClamp: probeClamp ? { [self] requested, actual in
                                       self.recordObservedClamp(requested: requested, actual: actual, on: active)
                                       guard let placement = active.placement else { return nil }
                                       return WindowAnimationMotion.edgeRounded(
                                           placement.frame(for: resolved, actualSize: actual,
                                                           origin: active.motion.origin, progress: sample.progress)
                                       ).origin
                                   } : nil) {
            if written.size != active.currentFrame.size { active.hadResize = true }
            active.currentFrame = written
            active.currentVelocity = sample.velocity
            active.hasWrittenStep = true
            active.lastSampleTime = sampleTime
            active.consecutiveWriteFailures = 0
        } else if !active.target.isWriteCancelled {
            active.consecutiveWriteFailures += 1
            if active.consecutiveWriteFailures >= Self.maxConsecutiveWriteFailures {
                finish()
            }
        }
    }

    func finish() {
        guard let active = session else { return }
        session = nil

        let achieved = finalizePlacement(active, target: active.motion.destination)
        active.cleanup()
        active.completion(achieved)
    }

    private func effectiveMinimumHint(for target: WindowAnimationTarget, reported: CGSize?) -> CGSize? {
        let observed = target.observedMinimumSize
        let w = max(reported?.width ?? 0, observed?.width ?? 0)
        let h = max(reported?.height ?? 0, observed?.height ?? 0)
        return (w > 0 || h > 0) ? CGSize(width: w, height: h) : nil
    }

    private func recordObservedClamp(requested: CGSize, actual: CGSize, on active: Session) {
        let clampedW = actual.width > requested.width + 1.5 ? actual.width : 0
        let clampedH = actual.height > requested.height + 1.5 ? actual.height : 0
        guard clampedW > 0 || clampedH > 0 else { return }
        let prevObs = active.target.observedMinimumSize
        let updated = CGSize(width: max(prevObs?.width ?? 0, clampedW),
                             height: max(prevObs?.height ?? 0, clampedH))
        active.target.observedMinimumSize = updated
        active.minimumHint = effectiveMinimumHint(for: active.target, reported: active.minimumHint)
    }

    private func writeStep(_ target: CGRect, from previous: CGRect, to element: WindowAnimationTarget,
                           placement: WindowAnimationPlacement?,
                           screenContext: WindowAnimationScreenContext?,
                           probeClamp: ((CGSize, CGSize) -> CGPoint?)? = nil) -> CGRect? {
        let needsPos = target.origin != previous.origin
        let needsSize = target.size != previous.size
        guard needsPos || needsSize else { return previous }

        if needsPos && needsSize {
            let posFirst = placement?.shouldMoveBeforeResizing(from: previous, to: target, screenContext: screenContext)
                ?? screenContext?.shouldMoveBeforeResizing(from: previous, to: target)
                ?? false
            if posFirst {
                guard element.writePosition(target.origin) == .success else { return nil }
                let sizeOK = element.writeSize(target.size) == .success
                var appliedSize = sizeOK ? target.size : previous.size
                var appliedOrigin = target.origin
                if sizeOK, let probeClamp {
                    let actual = element.readFrame()
                    if actual.isValidWindowFrame,
                       actual.width > target.width + 1.5 || actual.height > target.height + 1.5 {
                        appliedSize = actual.size
                        if let aligned = probeClamp(target.size, actual.size), aligned != appliedOrigin,
                           element.writePosition(aligned) == .success {
                            appliedOrigin = aligned
                        }
                    }
                }
                return CGRect(origin: appliedOrigin, size: appliedSize)
            } else {
                guard element.writeSize(target.size) == .success else { return nil }
                var appliedSize = target.size
                var desiredOrigin = target.origin
                if let probeClamp {
                    let actual = element.readFrame()
                    if actual.isValidWindowFrame,
                       actual.width > target.width + 1.5 || actual.height > target.height + 1.5 {
                        appliedSize = actual.size
                        if let aligned = probeClamp(target.size, actual.size) {
                            desiredOrigin = aligned
                        }
                    }
                }
                let posOK = element.writePosition(desiredOrigin) == .success
                return CGRect(origin: posOK ? desiredOrigin : previous.origin, size: appliedSize)
            }
        }
        if needsPos {
            guard element.writePosition(target.origin) == .success else { return nil }
            return CGRect(origin: target.origin, size: previous.size)
        }
        guard element.writeSize(target.size) == .success else { return nil }
        return CGRect(origin: previous.origin, size: target.size)
    }

    private func finalizePlacement(_ active: Session, target: CGRect) -> CGRect {
        let element = active.target
        if active.nativeResize {
            guard active.nativeResizeAccepted else { return .null }
            let actual = element.readFrame()
            guard actual.isValidWindowFrame else { return .null }
            if active.placement?.sharedEdges == nil,
               abs(actual.width - target.width) > 1 || abs(actual.height - target.height) > 1 { return .null }
            let aligned = active.placement?.frame(for: target, actualSize: actual.size, origin: active.motion.origin, progress: 1)
                ?? CGRect(origin: target.origin, size: actual.size)
            if aligned.origin != actual.origin {
                guard element.writePosition(aligned.origin) == .success else { return .null }
            }
            let settled = element.readFrame()
            guard settled.isValidWindowFrame,
                  abs(settled.minX - aligned.minX) <= 1, abs(settled.minY - aligned.minY) <= 1,
                  abs(settled.width - aligned.width) <= 1, abs(settled.height - aligned.height) <= 1 else { return .null }
            return settled
        }

        guard let placement = active.placement else {
            let posFirst = active.screenContext?.shouldMoveBeforeResizing(from: active.currentFrame, to: target) ?? false
            if posFirst {
                _ = element.writePosition(target.origin)
                _ = element.writeSize(target.size)
            } else {
                _ = element.writeSize(target.size)
                _ = element.writePosition(target.origin)
            }
            var achieved = element.readFrame()
            guard achieved.isValidWindowFrame else { return .null }
            if !posFirst, abs(achieved.width - target.width) > 1 || abs(achieved.height - target.height) > 1 {
                _ = element.writeSize(target.size)
                achieved = element.readFrame()
                guard achieved.isValidWindowFrame else { return .null }
            }
            let sizeOK = abs(achieved.width - target.width) <= 1 && abs(achieved.height - target.height) <= 1
            let posOK = abs(achieved.minX - target.minX) <= 1 && abs(achieved.minY - target.minY) <= 1
            return sizeOK && posOK ? achieved : .null
        }

        let predictedSize = WindowAnimationSize.animationSize(target.size, origin: active.motion.origin.size, hint: active.minimumHint)
        let predictedOrigin = predictedSize != target.size
            ? placement.frame(for: target, actualSize: predictedSize, origin: active.motion.origin, progress: 1).origin
            : target.origin
        let needsSize = active.hadResize || active.currentFrame.size != target.size
        let needsPos = active.currentFrame.origin != predictedOrigin || needsSize
        let posFirst = placement.shouldMoveBeforeResizing(from: active.currentFrame, to: target, screenContext: active.screenContext)

        if posFirst {
            if needsPos { _ = element.writePosition(predictedOrigin) }
            if needsSize { _ = element.writeSize(target.size) }
        } else {
            if needsSize { _ = element.writeSize(target.size) }
            var finalOrigin = predictedOrigin
            let unpredictedShrink = (target.width < active.motion.origin.width - 1 && predictedSize.width <= target.width + 1)
                || (target.height < active.motion.origin.height - 1 && predictedSize.height <= target.height + 1)
            if needsSize, needsPos, unpredictedShrink {
                let afterSize = element.readFrame()
                if afterSize.isValidWindowFrame,
                   afterSize.width > predictedSize.width + 1.5 || afterSize.height > predictedSize.height + 1.5 {
                    finalOrigin = placement.frame(for: target, actualSize: afterSize.size, origin: active.motion.origin, progress: 1).origin
                }
            }
            if needsPos { _ = element.writePosition(finalOrigin) }
        }

        var achieved = element.readFrame()
        guard achieved.isValidWindowFrame else { return .null }

        if !posFirst, needsSize,
           abs(achieved.width - target.width) > 1 || abs(achieved.height - target.height) > 1 {
            let feasible = CGSize(width: max(target.width, active.minimumHint?.width ?? 0),
                                  height: max(target.height, active.minimumHint?.height ?? 0))
            if abs(achieved.width - feasible.width) > 1 || abs(achieved.height - feasible.height) > 1 {
                _ = element.writeSize(feasible)
                achieved = element.readFrame()
                guard achieved.isValidWindowFrame else { return .null }
            }
        }

        if needsSize {
            recordObservedClamp(requested: target.size, actual: achieved.size, on: active)
            if var obs = element.observedMinimumSize {
                if target.width < obs.width - 1.5, achieved.width <= target.width + 1 { obs.width = 0 }
                if target.height < obs.height - 1.5, achieved.height <= target.height + 1 { obs.height = 0 }
                element.observedMinimumSize = (obs.width > 0 || obs.height > 0) ? obs : nil
            }
        }

        let aligned = placement.frame(for: target, actualSize: achieved.size, origin: active.motion.origin, progress: 1)
        if abs(achieved.minX - aligned.minX) > 0.501 || abs(achieved.minY - aligned.minY) > 0.501 {
            guard element.writePosition(aligned.origin) == .success else { return .null }
            achieved = element.readFrame()
            guard achieved.isValidWindowFrame else { return .null }
        }

        return abs(achieved.minX - aligned.minX) <= 1 && abs(achieved.minY - aligned.minY) <= 1 ? achieved : .null
    }
}
