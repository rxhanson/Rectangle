import XCTest
@testable import Rectangle

final class TrackpadGestureTests: XCTestCase {
    private func touch(_ id: Int, _ x: Double, _ y: Double = 0.5,
                       vx: Double = 2, vy: Double = 0) -> TrackpadTouch {
        .init(identifier: id, position: .init(x: x, y: y), velocity: .init(x: vx, y: vy))
    }

    private func frame(_ count: Int, x: Double, y: Double = 0.5, time: Double) -> TrackpadTouchFrame {
        .init(timestamp: time, touches: (0..<count).map { touch($0, x, y) })
    }

    func testThreeAndFourFingerSwipeOncePerSession() {
        var recognizer = TrackpadGestureRecognizer()
        XCTAssertNil(recognizer.process(frame(3, x: 0.2, time: 1)))
        XCTAssertEqual(recognizer.process(frame(3, x: 0.5, time: 1.1))?.direction, .right)
        XCTAssertNil(recognizer.process(frame(4, x: 0.5, time: 1.2)))
        XCTAssertNil(recognizer.process(frame(4, x: 0.9, time: 1.3)))
        XCTAssertNil(recognizer.process(frame(0, x: 0, time: 2)))
        XCTAssertNil(recognizer.process(frame(4, x: 0.2, time: 2.1)))
        XCTAssertEqual(recognizer.process(frame(4, x: 0.6, time: 2.2))?.fingers, 4)
    }

    func testFingerDropRestingPalmAndOpposingMotionRejected() {
        var drop = TrackpadGestureRecognizer()
        XCTAssertNil(drop.process(frame(4, x: 0.2, time: 1)))
        XCTAssertNil(drop.process(frame(3, x: 0.3, time: 1.1)))
        XCTAssertNil(drop.process(frame(3, x: 0.8, time: 1.2)))

        var palm = TrackpadGestureRecognizer()
        let stationary = touch(9, 0.96, 0.04, vx: 0)
        _ = palm.process(.init(timestamp: 1, touches: [touch(1, 0.1), touch(2, 0.2), stationary]))
        XCTAssertNil(palm.process(.init(timestamp: 1.1, touches: [touch(1, 0.5), touch(2, 0.6), stationary])))
        XCTAssertTrue(palm.rejected)

        var opposing = TrackpadGestureRecognizer()
        _ = opposing.process(.init(timestamp: 1, touches: [touch(1, 0.1), touch(2, 0.1), touch(3, 0.1)]))
        XCTAssertNil(opposing.process(.init(timestamp: 1.1, touches: [touch(1, 0.4), touch(2, 0.4), touch(3, 0.4, vx: -2)])))

        for bad in [[touch(1, 0.1), touch(1, 0.2), touch(3, 0.3)],
                    [touch(1, .nan), touch(2, 0.2), touch(3, 0.3)]] {
            var invalid = TrackpadGestureRecognizer()
            XCTAssertNil(invalid.process(.init(timestamp: 1, touches: bad)))
            XCTAssertTrue(invalid.rejected)
        }
    }

    func testScrollGatePassthroughAndLeakedScrollOwnership() {
        var gate = TrackpadScrollGate()
        gate.setAllowedFingerCounts([4])
        gate.setEnabled(true)

        gate.observeContactCount(2)
        XCTAssertFalse(gate.shouldSuppressScroll(phase: .active))
        XCTAssertTrue(gate.hasLeakedScrollInSession)

        gate.observeContactCount(4)
        gate.observeMotion(eligible: true, committed: true)
        XCTAssertFalse(gate.shouldSuppressScroll(phase: .active))
        XCTAssertTrue(gate.hasLeakedScrollInSession)

        gate.observeContactCount(0)
        gate.observeContactCount(4)
        gate.observeMotion(eligible: true, committed: true)
        XCTAssertTrue(gate.shouldSuppressScroll(phase: .active))
        gate.setEnabled(false)
        XCTAssertFalse(gate.shouldSuppressScroll(phase: .active))
    }

    func testScrollGateDrainsMomentumUntilFreshTwoFingerScroll() {
        var now: TimeInterval = 0
        var gate = TrackpadScrollGate(now: { now })
        gate.setAllowedFingerCounts([4])
        gate.setEnabled(true)
        gate.observeContactCount(4)
        gate.observeMotion(eligible: true, committed: true)
        gate.observeContactCount(0)

        now = 0.10
        XCTAssertTrue(gate.shouldSuppressScroll(phase: .active))
        now = 0.20
        XCTAssertTrue(gate.shouldSuppressScroll(phase: .momentumEnded))
        XCTAssertFalse(gate.shouldSuppressScroll(phase: .none))

        gate.observeContactCount(4)
        gate.observeMotion(eligible: true, committed: true)
        gate.observeContactCount(0)
        now = 0.02
        gate.observeContactCount(2)
        XCTAssertFalse(gate.shouldSuppressScroll(phase: .active))
    }

    func testSettingsValidationExcludesBatchActionsAndPersists() throws {
        var settings = TrackpadGestureSettings()
        settings.fingers = 5
        settings.left = WindowAction.tileAll.rawValue
        settings.up = Int.max
        settings.right = WindowAction.rightHalf.rawValue
        let validated = settings.validated
        XCTAssertEqual(validated.fingers, 4)
        XCTAssertEqual(validated.left, TrackpadGestureAction.none)
        XCTAssertEqual(validated.up, TrackpadGestureAction.none)
        XCTAssertEqual(validated.right, WindowAction.rightHalf.rawValue)

        XCTAssertTrue(Defaults.array.contains { $0.key == Defaults.trackpadGestures.key })
        let previous = UserDefaults.standard.object(forKey: Defaults.trackpadGestures.key)
        let previousTyped = Defaults.trackpadGestures.typedValue
        defer {
            UserDefaults.standard.set(previous, forKey: Defaults.trackpadGestures.key)
            Defaults.trackpadGestures.typedValue = previousTyped
        }

        var custom = TrackpadGestureSettings()
        custom.enabled = true
        custom.fingers = 3
        custom.sensitivity = .medium
        custom.left = WindowAction.firstThird.rawValue
        Defaults.trackpadGestures.typedValue = custom

        let config = try XCTUnwrap(Defaults.convert(jsonString: try XCTUnwrap(Defaults.encoded())))
        Defaults.trackpadGestures.typedValue = TrackpadGestureSettings()
        Defaults.trackpadGestures.load(from: try XCTUnwrap(config.defaults[Defaults.trackpadGestures.key]))
        XCTAssertEqual(Defaults.trackpadGestures.typedValue, custom)
    }

    func testAppExclusionsAndIdentityRecheck() {
        XCTAssertFalse(TrackpadGestureManager.allowsGestures(for: "com.install4j.runtime", disabledApps: ["org.example.Exact"], fullIgnorePrefixes: nil))
        XCTAssertFalse(TrackpadGestureManager.allowsGestures(for: "org.example.Exact", disabledApps: ["org.example.Exact"], fullIgnorePrefixes: nil))
        XCTAssertTrue(TrackpadGestureManager.allowsGestures(for: "org.example.Exact.Child", disabledApps: ["org.example.Exact"], fullIgnorePrefixes: nil))

        let window = FakeTargetWindow(getpid())
        let notifications = NotificationCenter()
        let observer = WindowAction.leftHalf.notificationName.onPost(center: notifications) { _ in
            XCTFail("Stale identity must not submit action")
        }
        TrackpadGestureManager.apply(WindowAction.leftHalf.rawValue, to: window, pid: 321, windowID: 433,
                                     isCurrent: { true }, notifications: notifications)
        notifications.removeObserver(observer)

        let dispatched = expectation(description: "Submitted action")
        let validObserver = WindowAction.leftHalf.notificationName.onPost(center: notifications) { note in
            let req = note.object as? ExecutionParameters
            XCTAssertEqual(req?.source, .trackpadGesture)
            XCTAssertEqual(req?.windowId, 432)
            dispatched.fulfill()
        }
        TrackpadGestureManager.apply(WindowAction.leftHalf.rawValue, to: window, pid: 321, windowID: 432,
                                     isCurrent: { true }, notifications: notifications)
        notifications.removeObserver(validObserver)
        wait(for: [dispatched], timeout: 0)
    }

    func testKeyboardAnimationProfileAndCooperativeResizeIntegration() throws {
        let saved = Defaults.experimentalWindowAnimations.enabled
        Defaults.experimentalWindowAnimations.enabled = true
        defer { Defaults.experimentalWindowAnimations.enabled = saved }
        try XCTSkipUnless(WindowAnimator.enabled, "Requires window animations")

        let screen = try XCTUnwrap(NSScreen.main)
        let window = FakeTargetWindow(getpid())
        let target = CGRect(x: 150, y: 200, width: 500, height: 400)
        let result = WindowCalculationResult(rect: target, screen: screen, resultingAction: .leftHalf)
        let move = WindowMoveAnimation.forMove(of: window, action: .leftHalf, calcResult: result,
                                               screenFrame: screen.visibleFrame, isFixedSize: false,
                                               isMovedAcrossDisplays: false, source: .trackpadGesture)
        XCTAssertEqual(move?.profile, .keyboard)
        XCTAssertEqual(move?.releasedSnap, false)
        XCTAssertTrue(CooperativeResizeCoordinator.allowsResize(from: .trackpadGesture))
        XCTAssertFalse(CooperativeResizeCoordinator.allowsResize(from: .newWindow))
    }
}

private final class FakeTargetWindow: AccessibilityElement {
    override var pid: pid_t? { 321 }
    override func getWindowId() -> CGWindowID? { 432 }
    override var isMinimized: Bool? { false }
    override func isResizable() -> Bool { true }
}
