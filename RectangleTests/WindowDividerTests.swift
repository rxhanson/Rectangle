import XCTest
@testable import Rectangle

final class WindowDividerTests: XCTestCase {
    func testPairDiscoveryUsesEffectiveWorkAreaOnBothAxes() {
        for axis in [WindowDividerSplitAxis.horizontal, .vertical] {
            let area = CGRect(x: 110, y: 60, width: 1010, height: 500)
            let left = CGRect(x: 110, y: 60, width: 650, height: 500)
            let right = CGRect(x: 770, y: 60, width: 350, height: 500)
            XCTAssertEqual(WindowDividerGeometry.axis(for: axis.rect(left), in: axis.rect(area)), axis)
            XCTAssertEqual(WindowDividerGeometry.axis(for: axis.rect(right), in: axis.rect(area)), axis)
            XCTAssertNil(WindowDividerGeometry.axis(for: axis.rect(left.insetBy(dx: 0, dy: 10)), in: axis.rect(area)))
        }
    }

    func testDragPreviewAndPlacementPreserveGapAndOuterEdges() throws {
        let preview = try XCTUnwrap(WindowDividerResize(left: CGRect(x: 0, y: 0, width: 400, height: 600),
                                                       right: CGRect(x: 400, y: 0, width: 600, height: 600),
                                                       minimumLeft: 100, minimumRight: 100))
        preview.preview(to: preview.divider)
        XCTAssertNil(preview.takePreview())
        preview.preview(to: preview.divider + 40)
        XCTAssertEqual(preview.takePreview(), 440)

        for axis in [WindowDividerSplitAxis.horizontal, .vertical] {
            var frames = [axis.rect(CGRect(x: 0, y: 0, width: 510, height: 800)),
                          axis.rect(CGRect(x: 520, y: 0, width: 480, height: 800))]
            var time: TimeInterval = 0
            let placement = try XCTUnwrap(WindowDividerPlacement(left: frames[0], right: frames[1], axis: axis,
                divider: 405, minimumLeft: 100, minimumRight: 100,
                write: { left, requested, attribute in
                    let i = left ? 0 : 1
                    if attribute == .size {
                        var size = axis.size(requested.size)
                        if left { size.width = floor(size.width / 17) * 17 }
                        frames[i].size = axis.size(size)
                    } else { frames[i].origin = requested.origin }
                    return true
                }, read: { frames[$0 ? 0 : 1] }))
            let result = try XCTUnwrap(placement.settle(isCurrent: { true }, now: { time }, pause: { time += 0.025 }))
            XCTAssertEqual(axis.rect(result.left).minX, 0)
            XCTAssertEqual(axis.rect(result.left).width, 391)
            XCTAssertEqual(axis.rect(result.right).minX, 401)
            XCTAssertEqual(axis.rect(result.right).maxX, 1000)
            XCTAssertFalse(result.minimumSizeReached)
        }
    }

    func testMinimumSizeAndUnreportedMinimumProbeWarn() throws {
        var frames = [CGRect(x: 0, y: 0, width: 500, height: 800), CGRect(x: 500, y: 0, width: 500, height: 800)]
        var writes: [CGFloat] = []
        var time: TimeInterval = 0
        let placement = try XCTUnwrap(WindowDividerPlacement(left: frames[0], right: frames[1], axis: .horizontal,
            divider: 300, minimumLeft: 100, minimumRight: 100,
            write: { left, target, _ in
                var frame = target
                writes.append(frame.width)
                frame.size.width = max(500, frame.width)
                frames[left ? 0 : 1] = frame
                return true
            }, read: { frames[$0 ? 0 : 1] }, acknowledged: { left, target in frames[left ? 0 : 1] == target }))
        let result = try XCTUnwrap(placement.settle(isCurrent: { true }, now: { time }, pause: { time += 0.025 }))
        XCTAssertTrue(result.minimumSizeReached)
        XCTAssertFalse(result.rolledBack)
        XCTAssertTrue(writes.contains { $0 > 500 })
    }

    func testEscapeCancelsOrRollsBackBothWindows() throws {
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))
        XCTAssertEqual(WindowDividerManager.interruption(escape, placingMembers: [1, 2]), .rollback)
        XCTAssertEqual(WindowDividerManager.interruption(escape, placingMembers: nil), .cancel)

        let originals = [CGRect(x: 0, y: 0, width: 500, height: 800), CGRect(x: 510, y: 0, width: 490, height: 800)]
        var frames = originals
        var time: TimeInterval = 0
        var writes = 0
        let placement = try XCTUnwrap(WindowDividerPlacement(left: frames[0], right: frames[1], axis: .horizontal,
            divider: 405, minimumLeft: 100, minimumRight: 100,
            write: { left, target, _ in writes += 1; frames[left ? 0 : 1] = target; return true },
            read: { frames[$0 ? 0 : 1] }))
        let result = try XCTUnwrap(placement.settle(isCurrent: { true }, shouldRollback: { writes > 0 },
            now: { time }, pause: { time += 0.025 }))
        XCTAssertTrue(result.rolledBack)
        XCTAssertEqual(frames, originals)
    }

    func testHistoryReconcileAndStandardCapturePermissionGate() {
        let history = WindowHistory()
        let left = CGRect(x: 0, y: 0, width: 300, height: 400)
        let right = CGRect(x: 300, y: 0, width: 500, height: 400)
        history.recordAction(windowId: 8, resultingRect: left, action: .leftHalf, subAction: nil)
        history.recordAction(windowId: 9, resultingRect: right, action: .rightHalf, subAction: nil)
        history.restoreRects[9] = left
        WindowDividerManager.reconcileAfterFailure(id: 8, original: left, observed: left, history: history)
        WindowDividerManager.reconcileAfterFailure(id: 9, original: right, observed: right.offsetBy(dx: 60, dy: 0), history: history)
        XCTAssertEqual(history.lastRectangleActions[8]?.count, 1)
        XCTAssertNil(history.lastRectangleActions[9])
        XCTAssertEqual(history.restoreRects[9], left)

        let shouldCapture = WindowDividerSnapshot.shouldCapture(enhanced: false) {
            XCTFail("Standard dragging should not query Screen Recording permission")
            return false
        }
        XCTAssertFalse(shouldCapture)
        XCTAssertFalse(WindowDividerSnapshot.shouldCapture(enhanced: true) { false })
    }

    @MainActor
    func testNewCommandNotificationAdvancesGenerationsWhileMonitoring() {
        let notifications = NotificationCenter()
        let manager = WindowDividerManager(windowHistory: WindowHistory(), notifications: notifications)
        let saved = Defaults.windowDivider.enabled
        let stored = UserDefaults.standard.object(forKey: Defaults.windowDivider.key)
        defer {
            Defaults.windowDivider.enabled = false
            manager.refreshMonitoring()
            Defaults.windowDivider.enabled = saved
            UserDefaults.standard.set(stored, forKey: Defaults.windowDivider.key)
        }
        Defaults.windowDivider.enabled = true
        manager.start()
        XCTAssertTrue(manager.monitoring)
        let initialOp = manager.operationGeneration
        let initialRecord = manager.recordGeneration
        notifications.post(name: .windowActionWillExecute, object: ExecutionParameters(.leftHalf, windowId: 42))
        XCTAssertEqual(manager.operationGeneration, initialOp + 1)
        XCTAssertEqual(manager.recordGeneration, initialRecord + 1)
    }
}
