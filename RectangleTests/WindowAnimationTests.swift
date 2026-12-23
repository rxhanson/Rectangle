/// WindowAnimationTests.swift

import XCTest
@testable import Rectangle

class WindowAnimationPlacementTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 29, width: 1403, height: 869)

    private func placement(for zone: CGRect, screen: CGRect? = nil) -> WindowAnimationPlacement {
        let s = screen ?? self.screen
        return WindowAnimationPlacement(screenFrame: s, sharedEdges: zone.sharedEdges(withRect: s), constrainToScreen: true, gap: 0)
    }

    func testConstrainedPlacementAndBounds() {
        let edgeCases: [(CGRect, CGSize, CGPoint)] = [
            (CGRect(x: 702, y: 29, width: 701, height: 869), CGSize(width: 913, height: 869), CGPoint(x: 490, y: 29)),
            (CGRect(x: 0, y: 29, width: 701, height: 869), CGSize(width: 913, height: 869), CGPoint(x: 0, y: 29)),
            (CGRect(x: 0, y: 29, width: 1403, height: 434), CGSize(width: 1403, height: 600), CGPoint(x: 0, y: 29)),
            (CGRect(x: 0, y: 464, width: 1403, height: 434), CGSize(width: 1403, height: 600), CGPoint(x: 0, y: 298)),
            (CGRect(x: 0, y: 29, width: 701, height: 434), CGSize(width: 913, height: 600), CGPoint(x: 0, y: 29)),
            (CGRect(x: 702, y: 29, width: 701, height: 434), CGSize(width: 913, height: 600), CGPoint(x: 490, y: 29)),
            (CGRect(x: 0, y: 464, width: 701, height: 434), CGSize(width: 913, height: 600), CGPoint(x: 0, y: 298)),
            (CGRect(x: 702, y: 464, width: 701, height: 434), CGSize(width: 913, height: 600), CGPoint(x: 490, y: 298))
        ]
        for (zone, size, expected) in edgeCases {
            let r = placement(for: zone).frame(for: zone, actualSize: size, origin: screen, progress: 1)
            XCTAssertEqual(r, CGRect(origin: expected, size: size))
        }

        let rightHalf = CGRect(x: 702, y: 29, width: 701, height: 869)
        for size in [CGSize(width: 600, height: 400), CGSize(width: 600, height: 450)] {
            let r = placement(for: rightHalf).frame(for: rightHalf, actualSize: size, origin: screen, progress: 1)
            XCTAssertEqual(r.maxX, screen.maxX); XCTAssertEqual(r.midY, screen.midY, accuracy: 0.5); XCTAssertEqual(r.size, size)
        }
        let centered = CGRect(x: 351, y: 129, width: 702, height: 669)
        let cr = placement(for: centered).frame(for: centered, actualSize: CGSize(width: 913, height: 400), origin: screen, progress: 1)
        XCTAssertEqual(cr.midX, centered.midX, accuracy: 0.5); XCTAssertEqual(cr.midY, centered.midY, accuracy: 0.5)

        for workArea in [CGRect(x: 45, y: 29, width: 1395, height: 869), screen,
                         CGRect(x: 0, y: 29, width: 1440, height: 831), CGRect(x: -1600, y: -870, width: 1600, height: 900)] {
            let t = CGRect(x: workArea.midX, y: workArea.minY, width: workArea.width / 2, height: workArea.height)
            let r = placement(for: t, screen: workArea).frame(for: t, actualSize: CGSize(width: 913, height: 600), origin: workArea, progress: 1)
            XCTAssertEqual(r.maxX, workArea.maxX); XCTAssertEqual(r.midY, workArea.midY, accuracy: 0.5)
        }

        // First frame does not clip an out-of-bounds origin; width-limited motion stays monotonic.
        let outOrigin = CGRect(x: 600, y: 29, width: 913, height: 700)
        XCTAssertEqual(placement(for: rightHalf).frame(for: outOrigin, actualSize: outOrigin.size, origin: outOrigin, progress: 0), outOrigin)
        var prev = CGRect(x: 100, y: 100, width: 1100, height: 650)
        let start = prev
        for step in 1...100 {
            let t = CGFloat(step) / 100
            let req = CGRect(x: start.minX + (rightHalf.minX - start.minX) * t, y: start.minY + (rightHalf.minY - start.minY) * t,
                             width: start.width + (rightHalf.width - start.width) * t, height: start.height + (rightHalf.height - start.height) * t)
            let r = placement(for: rightHalf).frame(for: req, actualSize: CGSize(width: max(913, req.width), height: req.height), origin: start, progress: t)
            XCTAssertGreaterThanOrEqual(r.minX, prev.minX - 0.001); XCTAssertLessThan(abs(r.minX - prev.minX), 7)
            prev = r
        }
        XCTAssertEqual(prev.minX, 490, accuracy: 0.001)
        XCTAssertEqual(WindowFrameBounds.constrained(CGRect(x: 1000, y: 0, width: 600, height: 500), to: screen, gap: 10).origin, CGPoint(x: 793, y: 39))
        XCTAssertTrue(WindowFrameBounds.constrained(.null, to: screen, gap: 10).isNull)
    }
}

final class WindowAnimationEngineTests: XCTestCase {
    private final class MockTarget: WindowAnimationTarget {
        enum Op: Equatable { case pos, size, read, fullScreen }
        var current: CGRect
        var minClamp: CGSize?
        var quantizeOrigin = false
        var transientFailures = 0
        var simulatedResizeCost: TimeInterval = 0
        var observedMinimumSize: CGSize?
        var ops: [Op] = []

        init(_ frame: CGRect, clamp: CGSize? = nil, quantizeOrigin: Bool = false) {
            current = frame; minClamp = clamp; self.quantizeOrigin = quantizeOrigin
        }
        var isWriteCancelled: Bool { false }
        var lastResizeCost: TimeInterval { simulatedResizeCost }
        func resetResizeCost() { simulatedResizeCost = 0 }
        func readIsFullScreen() -> Bool { ops.append(.fullScreen); return false }
        func readFrame() -> CGRect { ops.append(.read); return current }
        func readMinimumSizeHint() -> CGSize? { nil }
        func beginAdjustment() -> () -> Void { {} }
        func writePosition(_ p: CGPoint) -> AXError {
            if transientFailures > 0 { transientFailures -= 1; return .cannotComplete }
            ops.append(.pos)
            current.origin = quantizeOrigin ? CGPoint(x: p.x.rounded(), y: p.y.rounded()) : p
            return .success
        }
        func writeSize(_ s: CGSize) -> AXError {
            if transientFailures > 0 { transientFailures -= 1; return .cannotComplete }
            ops.append(.size)
            current.size = minClamp.map { CGSize(width: max(s.width, $0.width), height: max(s.height, $0.height)) } ?? s
            return .success
        }
    }

    func testWriteOrdering() {
        var now: TimeInterval = 0
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let visible = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        let dockVisible = CGRect(x: 0, y: 30, width: 1870, height: 1050)
        let freeCtx = WindowAnimationScreenContext(screenFrame: screen, systemVisibleFrame: visible, otherScreenFrames: [])
        let dockCtx = WindowAnimationScreenContext(screenFrame: screen, systemVisibleFrame: dockVisible, otherScreenFrames: [])
        let engine = WindowAnimationEngine(clock: { now }, environmentIsSafe: { true })

        // Pure translation: position-only writes, zero mid-flight reads.
        let mover = MockTarget(CGRect(x: 0, y: 30, width: 960, height: 1050))
        var done: CGRect?
        let rightP = WindowAnimationPlacement(screenFrame: visible, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 0)
        engine.start(mover, to: CGRect(x: 960, y: 30, width: 960, height: 1050), placement: rightP, profile: .keyboard, screenContext: freeCtx) { done = $0 }
        mover.ops.removeAll()
        for step in 1...4 { now = Double(step) * 0.03; engine.advance(at: now) }
        XCTAssertTrue(mover.ops.allSatisfy { $0 == .pos })
        now = 0.2; engine.advance(at: now)
        XCTAssertEqual(done, CGRect(x: 960, y: 30, width: 960, height: 1050))

        let cases: [(CGRect, CGRect, WindowAnimationPlacement?, WindowAnimationScreenContext, TimeInterval, [MockTarget.Op])] = [
            (visible, CGRect(x: 960, y: 30, width: 960, height: 1050), rightP, freeCtx, 0.04, [.pos, .size]),
            (CGRect(x: 10, y: 40, width: 1900, height: 1030), CGRect(x: 965, y: 40, width: 945, height: 1030),
             WindowAnimationPlacement(screenFrame: visible, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 10), freeCtx, 0.04, [.size, .pos]),
            (CGRect(x: 460, y: 180, width: 1000, height: 700), visible,
             WindowAnimationPlacement(screenFrame: visible, sharedEdges: [.left, .right, .top, .bottom], constrainToScreen: true, gap: 0), freeCtx, 0.02, [.size, .pos]),
            (dockVisible, CGRect(x: 935, y: 30, width: 935, height: 1050),
             WindowAnimationPlacement(screenFrame: dockVisible, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 0), dockCtx, 0.04, [.size, .pos]),
            (CGRect(x: 960, y: 30, width: 960, height: 1050), CGRect(x: 360, y: 150, width: 1200, height: 750), nil, freeCtx, 0.04, [.pos, .size])
        ]
        for (origin, target, placement, ctx, t, expected) in cases {
            now = 0
            let w = MockTarget(origin)
            engine.start(w, to: target, placement: placement, profile: .keyboard, screenContext: ctx) { _ in }
            w.ops.removeAll()
            now = t; engine.advance(at: now)
            XCTAssertEqual(w.ops, expected)
            engine.cancel()
        }
    }

    func testRoundingAdaptiveDurationFractionalGapAndSlowFinish() {
        let rounded = WindowAnimationMotion.edgeRounded(CGRect(x: 360.5, y: 29.5, width: 1079.5, height: 870.5))
        XCTAssertEqual(rounded.maxX, 1440); XCTAssertEqual(rounded.maxY, 900)
        XCTAssertLessThan(WindowAnimationMotion.duration(for: .keyboard, from: CGRect(x: 0, y: 30, width: 500, height: 500), to: CGRect(x: 60, y: 30, width: 500, height: 500)), 0.14)
        let largeDur = WindowAnimationMotion.duration(for: .keyboard, from: CGRect(x: 960, y: 30, width: 960, height: 1050), to: CGRect(x: 0, y: 30, width: 1920, height: 1050))
        XCTAssertTrue(largeDur > 0.17 && largeDur <= 0.20)

        var now: TimeInterval = 0
        let engine = WindowAnimationEngine(clock: { now }, environmentIsSafe: { true })
        let visible = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        let slow = MockTarget(CGRect(x: 960, y: 30, width: 960, height: 1050))
        var done: CGRect?
        engine.start(slow, to: visible, placement: WindowAnimationPlacement(screenFrame: visible, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 0), profile: .keyboard) { done = $0 }
        slow.simulatedResizeCost = 0.025
        now = 0.175; engine.advance(at: now, frameInterval: 1.0 / 60)
        XCTAssertEqual(done, visible)

        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let oddTarget = GapCalculation.applyGaps(CGRect(x: 500, y: 0, width: 500, height: 800), sharedEdges: .left, gapSize: 7)
        let quantized = MockTarget(CGRect(x: 0, y: 7, width: 490, height: 786), quantizeOrigin: true)
        now = 0; done = nil
        engine.start(quantized, to: oddTarget, placement: WindowAnimationPlacement(screenFrame: screen, sharedEdges: .right, constrainToScreen: true, gap: 7), profile: .keyboard) { done = $0 }
        now = 0.2; engine.advance(at: now)
        XCTAssertEqual(done, CGRect(x: 504, y: 7, width: oddTarget.width, height: oddTarget.height))
    }

    func testRetargetingReleasedSnapAndSharedSeams() {
        var now: TimeInterval = 0
        let engine = WindowAnimationEngine(clock: { now }, environmentIsSafe: { true })
        let screen = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        let rightP = WindowAnimationPlacement(screenFrame: screen, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 0)
        let w = MockTarget(CGRect(x: 0, y: 30, width: 960, height: 1050))
        var done: CGRect?
        engine.start(w, to: CGRect(x: 960, y: 30, width: 960, height: 1050), placement: rightP, profile: .keyboard) { _ in }
        now = 0.05; engine.advance(at: now, presentationTime: 0.058, frameInterval: 1.0 / 60)
        let opsAfterFirst = w.ops.count
        engine.advance(at: 0.052, presentationTime: 0.055, frameInterval: 1.0 / 60)
        XCTAssertEqual(w.ops.count, opsAfterFirst)
        w.ops.removeAll()
        let second = CGRect(x: 960, y: 30, width: 960, height: 525)
        engine.start(w, to: second, placement: rightP, profile: .keyboard) { done = $0 }
        XCTAssertFalse(w.ops.contains(.read)); XCTAssertFalse(w.ops.contains(.fullScreen))
        now = 0.3; engine.advance(at: now)
        XCTAssertEqual(done, second)

        let upper = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let lower = CGRect(x: 178, y: 1080, width: 1440, height: 932)
        let sideRight = CGRect(x: 1920, y: 0, width: 1440, height: 932)
        let lowerVisible = CGRect(x: 178, y: 1108, width: 1440, height: 904)
        let offOrigin = CGRect(x: -750, y: 2020, width: 900, height: 700)
        let lowerTarget = CGRect(x: 178, y: 1108, width: 720, height: 452)
        XCTAssertFalse(WindowDisplayTransition.crossesDisplays(from: offOrigin, to: lowerTarget, displays: [upper, lower]))
        XCTAssertTrue(WindowDisplayTransition.crossesDisplays(from: CGRect(x: 100, y: 100, width: 800, height: 600), to: lowerTarget, displays: [upper, lower]))
        XCTAssertFalse(WindowDisplayTransition.crossesDisplays(from: CGRect(x: 450, y: 1062, width: 900, height: 680), to: CGRect(x: 0, y: 540, width: 1920, height: 515), displays: [upper, lower]))
        XCTAssertTrue(WindowDisplayTransition.crossesDisplays(from: CGRect(x: 450, y: 900, width: 900, height: 680), to: CGRect(x: 178, y: 1108, width: 720, height: 878), displays: [upper, lower]))
        XCTAssertFalse(WindowDisplayTransition.crossesDisplays(from: CGRect(x: 1182, y: 200, width: 900, height: 680), to: CGRect(x: 1920, y: 29, width: 720, height: 878), displays: [upper, sideRight]))

        let snap = MockTarget(offOrigin); snap.transientFailures = 1
        now = 0; done = nil
        engine.start(snap, to: lowerTarget, releasedSnap: true,
                     placement: WindowAnimationPlacement(screenFrame: lowerVisible, sharedEdges: [.left, .top], constrainToScreen: true, gap: 0),
                     profile: .standard, displays: [upper, lower],
                     screenContext: WindowAnimationScreenContext(screenFrame: lower, systemVisibleFrame: lowerVisible, otherScreenFrames: [upper])) { done = $0 }
        snap.ops.removeAll()
        now = 0.002; engine.advance(at: now, frameInterval: 1.0 / 60); XCTAssertTrue(snap.ops.isEmpty)
        now = 0.016; engine.advance(at: now, frameInterval: 1.0 / 60); XCTAssertTrue(snap.ops.isEmpty)
        now = 0.033; engine.advance(at: now, frameInterval: 1.0 / 60)
        XCTAssertEqual(snap.ops.filter { $0 != .read }.count, 2)
        XCTAssertLessThan((snap.current.minX - offOrigin.minX) / (lowerTarget.minX - offOrigin.minX), 0.25)
        now = 0.30; engine.advance(at: now, frameInterval: 1.0 / 60)
        XCTAssertEqual(done, lowerTarget)
    }

    func testUnreportedMinimumSizeClampAndCache() {
        var now: TimeInterval = 0
        let leftScreen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let leftVisible = CGRect(x: -1440, y: 29, width: 1440, height: 871)
        let ctx = WindowAnimationScreenContext(screenFrame: leftScreen, systemVisibleFrame: leftVisible, otherScreenFrames: [CGRect(x: 0, y: 0, width: 1920, height: 1080)])
        let target = CGRect(x: -480, y: 29, width: 480, height: 871)
        let placement = WindowAnimationPlacement(screenFrame: leftVisible, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 0)
        let engine = WindowAnimationEngine(clock: { now }, environmentIsSafe: { true })

        for minWidth in [CGFloat(800), CGFloat(500)] {
            let w = MockTarget(leftVisible, clamp: CGSize(width: minWidth, height: 400))
            var achieved: CGRect?
            now = 0
            engine.start(w, to: target, placement: placement, profile: .keyboard, screenContext: ctx) { achieved = $0 }
            for step in 1...15 {
                now = Double(step) * 0.017; engine.advance(at: now, frameInterval: 1.0 / 60)
                XCTAssertLessThanOrEqual(w.current.maxX, 0.5)
            }
            XCTAssertEqual(achieved, CGRect(x: -minWidth, y: 29, width: minWidth, height: 871))
            XCTAssertEqual(w.observedMinimumSize?.width, minWidth)

            // Subsequent shrink reuses observedMinimumSize with zero mid-motion reads.
            w.current = leftVisible; now = 0; achieved = nil
            engine.start(w, to: target, placement: placement, profile: .keyboard, screenContext: ctx) { achieved = $0 }
            w.ops.removeAll()
            for step in 1...8 { now = Double(step) * 0.017; engine.advance(at: now, frameInterval: 1.0 / 60) }
            XCTAssertFalse(w.ops.contains(.read))
            now = 0.25; engine.advance(at: now, frameInterval: 1.0 / 60)
            XCTAssertEqual(achieved, CGRect(x: -minWidth, y: 29, width: minWidth, height: 871))
        }
    }
}

final class WindowAnimationRequestCancellationTests: XCTestCase {
    private final class QueuedWindow: AccessibilityElement {
        private(set) var minimumSizeReads = 0
        init() { super.init(AXUIElementCreateApplication(getpid())) }
        override var windowId: CGWindowID? { .max }
        override var pid: pid_t? { getpid() }
        override var bundleIdentifier: String? { nil }
        override var minimumSize: CGSize? { minimumSizeReads += 1; return nil }
    }

    func testRequestLifecycle() {
        var cancellations = 0
        var request: WindowAnimationRequest!
        request = WindowAnimationRequest(cancellation: { XCTAssertFalse(request.isCurrent); cancellations += 1 })
        request.cancel(); request.cancel(); request.complete()
        XCTAssertEqual(cancellations, 1)

        let completed = WindowAnimationRequest(cancellation: { cancellations += 1 })
        completed.complete(); completed.cancel()
        XCTAssertFalse(completed.isCurrent); XCTAssertEqual(cancellations, 1)
    }

    func testLookupOutcomesAndWorkerCancellation() throws {
        let saved = Defaults.experimentalWindowAnimations.enabled
        Defaults.experimentalWindowAnimations.enabled = true
        defer { Defaults.experimentalWindowAnimations.enabled = saved }
        try XCTSkipUnless(WindowAnimator.enabled, "Window animations are disabled by accessibility settings")

        let animation = WindowMoveAnimation(destination: CGRect(x: 100, y: 100, width: 500, height: 400), placement: nil, releasedSnap: false, profile: .standard)
        for (result, expectsCancel) in [(WindowAccessibilityLookup.Result.timedOut, true), (.cancelled, true), (.unavailable, false)] {
            let done = expectation(description: "Lookup completed")
            let executor = WindowAnimator(lookupWindow: { _, _, _, _, _ in XCTAssertFalse(Thread.isMainThread); return result })
            let w = QueuedWindow()
            var cancels = 0, completes = 0
            executor.animate(w, animation: animation,
                             cancellation: { XCTAssertTrue(Thread.isMainThread); cancels += 1; done.fulfill() }) { frame in
                XCTAssertTrue(Thread.isMainThread); XCTAssertTrue(frame.isNull); completes += 1; done.fulfill()
            }
            wait(for: [done], timeout: 1)
            XCTAssertEqual(cancels, expectsCancel ? 1 : 0); XCTAssertEqual(completes, expectsCancel ? 0 : 1)
            XCTAssertNil(executor.destination(for: w)); XCTAssertEqual(w.minimumSizeReads, 0)
        }

        let queue = DispatchQueue(label: "RectangleTests.Animation")
        let executor = WindowAnimator(queue: queue)
        let started = expectation(description: "occupied"), drained = expectation(description: "drained"), pendingCancelled = expectation(description: "cancelled")
        let release = DispatchSemaphore(value: 0)
        queue.async { started.fulfill(); _ = release.wait(timeout: .now() + 2) }
        wait(for: [started], timeout: 1)
        let w = QueuedWindow()
        var cancels = 0, completes = 0
        executor.animate(w, animation: animation, cancellation: { cancels += 1 }) { _ in completes += 1 }
        XCTAssertEqual(executor.destination(for: w), animation.destination)
        XCTAssertEqual(w.minimumSizeReads, 0)
        executor.afterPendingWrites(cancellation: { pendingCancelled.fulfill() }) { completes += 1 }
        executor.cancel()
        queue.async { drained.fulfill() }
        release.signal()
        wait(for: [pendingCancelled, drained], timeout: 1)
        XCTAssertEqual(cancels, 1); XCTAssertEqual(completes, 0); XCTAssertEqual(w.minimumSizeReads, 0)
    }
}

@MainActor
final class FootprintGeometrySynchronizationTests: XCTestCase {
    func testColdAndRepeatedPreviewKeepsMaterialInsideSurface() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a screen") }
        let blur = Defaults.footprintBlur.toCodable()
        let alpha = Defaults.footprintAlpha.value
        // A round trip through toCodable() would save an unset alpha as an explicit 0.
        let storedAlpha = UserDefaults.standard.object(forKey: Defaults.footprintAlpha.key)
        let duration = Defaults.footprintAnimationDurationMultiplier.toCodable()
        let fade = Defaults.footprintFade.toCodable()
        defer {
            Defaults.footprintBlur.load(from: blur)
            Defaults.footprintAlpha.value = alpha
            UserDefaults.standard.set(storedAlpha, forKey: Defaults.footprintAlpha.key)
            Defaults.footprintAnimationDurationMultiplier.load(from: duration)
            Defaults.footprintFade.load(from: fade)
        }
        Defaults.footprintAlpha.value = 0.3
        Defaults.footprintAnimationDurationMultiplier.value = 1
        Defaults.footprintFade.enabled = false
        let area = screen.visibleFrame.insetBy(dx: 40, dy: 20)
        let target = CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
        for blurred in [true, false] {
            Defaults.footprintBlur.enabled = blurred
            let window = FootprintWindow(accessibility: { .init(reduceMotion: false, reduceTransparency: false) })
            defer { window.close() }
            let surface = try XCTUnwrap(window.contentView?.subviews.last)
            let material = try XCTUnwrap(surface.subviews.first)
            for _ in 0..<2 {
                window.showPreview(in: target, from: CGPoint(x: target.minX + 4, y: target.midY), duration: 0.24)
                let until = CACurrentMediaTime() + 0.32
                while CACurrentMediaTime() < until {
                    try await Task.sleep(nanoseconds: 8_000_000)
                    let bounds = surface.layer?.presentation()?.bounds ?? surface.bounds
                    let inner = material.layer?.presentation()?.frame ?? material.frame
                    XCTAssertEqual(inner.width, bounds.width, accuracy: 1)
                    XCTAssertEqual(inner.height, bounds.height, accuracy: 1)
                }
                let settlementDeadline = CACurrentMediaTime() + 2
                while window.isAnimating && CACurrentMediaTime() < settlementDeadline {
                    try await Task.sleep(nanoseconds: 8_000_000)
                }
                XCTAssertEqual(surface.frame.width, target.width, accuracy: 1)
                XCTAssertEqual(surface.frame.height, target.height, accuracy: 1)
                XCTAssertFalse(window.isAnimating)
                window.orderOut(nil)
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }
    }

    func testRetargetAndCloseDoNotLeavePreviewGeometryRunning() async throws {
        guard let screen = NSScreen.main else { throw XCTSkip("Requires a screen") }
        let duration = Defaults.footprintAnimationDurationMultiplier.toCodable()
        let fade = Defaults.footprintFade.toCodable()
        defer {
            Defaults.footprintAnimationDurationMultiplier.load(from: duration)
            Defaults.footprintFade.load(from: fade)
        }
        Defaults.footprintAnimationDurationMultiplier.value = 1
        Defaults.footprintFade.enabled = false
        let window = FootprintWindow(accessibility: { .init(reduceMotion: false, reduceTransparency: false) })
        defer { window.close() }
        let area = screen.visibleFrame.insetBy(dx: 40, dy: 20)
        let left = CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
        window.showPreview(in: left, from: CGPoint(x: left.minX + 4, y: left.midY), duration: 0.24)
        try await Task.sleep(nanoseconds: 50_000_000)
        window.movePreview(to: left.offsetBy(dx: left.width, dy: 0), duration: 0.24)
        try await Task.sleep(nanoseconds: 50_000_000)
        window.close()
        let surface = try XCTUnwrap(window.contentView?.subviews.last)
        let closedFrame = surface.frame
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(surface.frame, closedFrame)
        XCTAssertFalse(window.realIsVisible)
        XCTAssertFalse(window.isAnimating)
    }
}

final class WindowMoveAnimationOwnProcessTests: XCTestCase {
    private final class TestWindow: AccessibilityElement {
        private let processIdentifier: pid_t
        init(pid: pid_t) {
            processIdentifier = pid
            super.init(AXUIElementCreateApplication(pid))
        }
        override var pid: pid_t? { processIdentifier }
        override var windowId: CGWindowID? { 1 }
        override func isResizable() -> Bool { true }
    }

    func testRectangleOwnWindowsMoveWithoutAnimating() throws {
        let saved = Defaults.experimentalWindowAnimations.enabled
        Defaults.experimentalWindowAnimations.enabled = true
        defer { Defaults.experimentalWindowAnimations.enabled = saved }
        try XCTSkipUnless(WindowAnimator.enabled, "Window animations are disabled by settings or accessibility")
        let screen = try XCTUnwrap(NSScreen.main, "Requires a screen")

        let own = TestWindow(pid: getpid())
        let other = TestWindow(pid: 1)
        let target = CGRect(x: 100, y: 100, width: 400, height: 300)
        let calcResult = WindowCalculationResult(rect: target, screen: screen, resultingAction: .leftHalf)
        func move(_ window: AccessibilityElement) -> WindowMoveAnimation? {
            WindowMoveAnimation.forMove(of: window, action: .leftHalf, calcResult: calcResult,
                                        screenFrame: screen.visibleFrame, isFixedSize: false,
                                        isMovedAcrossDisplays: false, source: .keyboardShortcut)
        }

        XCTAssertNil(move(own))
        XCTAssertNil(WindowMoveAnimation.forRestore(to: target, of: own, source: .keyboardShortcut))
        XCTAssertNotNil(move(other))
        XCTAssertNotNil(WindowMoveAnimation.forRestore(to: target, of: other, source: .keyboardShortcut))
    }
}
