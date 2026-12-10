// WindowLayoutGuardTests.swift

import XCTest
@testable import Rectangle

class WindowLayoutGuardTests: XCTestCase {

    private func saved(id: CGWindowID? = 1,
                       pid: pid_t = 42,
                       title: String? = "Document",
                       screen: String = "UP405K",
                       frame: CGRect = CGRect(x: 0, y: 0, width: 400, height: 300)) -> WindowLayoutGuard.SavedWindowLayout {
        .init(windowId: id, pid: pid, title: title, screenName: screen, frame: frame)
    }

    private func current(id: CGWindowID? = 1,
                         pid: pid_t = 42,
                         title: String? = "Document",
                         frame: CGRect = CGRect(x: 0, y: 0, width: 400, height: 300)) -> WindowLayoutGuard.CurrentWindowFrame {
        .init(windowId: id, pid: pid, title: title, frame: frame)
    }

    func testPlanRestorePutsBackWindowDriftedOntoAnotherDisplay() {
        let entry = saved(frame: CGRect(x: 5000, y: 100, width: 400, height: 300))
        let drifted = current(frame: CGRect(x: 0, y: 100, width: 400, height: 300))
        let plan = WindowLayoutGuard.planRestore(saved: [entry],
                                                  current: [drifted],
                                                  availableScreens: ["UP405K"])
        XCTAssertEqual(plan, [entry])
    }

    func testPlanRestoreSkipsWindowAlreadyInPlaceWithinTolerance() {
        let entry = saved(frame: CGRect(x: 5000, y: 100, width: 400, height: 300))
        // macOS and AX round positions independently; sub-tolerance drift is
        // not worth another setFrame.
        let inPlace = current(frame: CGRect(x: 5000.5, y: 101, width: 401, height: 300))
        let plan = WindowLayoutGuard.planRestore(saved: [entry],
                                                  current: [inPlace],
                                                  availableScreens: ["UP405K"])
        XCTAssertTrue(plan.isEmpty)
    }

    func testPlanRestoreSkipsWindowOnDisplayThatIsStillMissing() {
        let entry = saved(screen: "UP40R2")
        let drifted = current(frame: CGRect(x: 0, y: 100, width: 400, height: 300))
        let plan = WindowLayoutGuard.planRestore(saved: [entry],
                                                  current: [drifted],
                                                  availableScreens: ["UP405K"])
        XCTAssertTrue(plan.isEmpty)
    }

    func testPlanRestoreSkipsClosedWindow() {
        let entry = saved(id: 7)
        let other = current(id: 8)
        let plan = WindowLayoutGuard.planRestore(saved: [entry],
                                                  current: [other],
                                                  availableScreens: ["UP405K"])
        XCTAssertTrue(plan.isEmpty)
    }

    func testPlanRestoreMatchesFallbackOnPidAndTitleWhenIdChanged() {
        let entry = saved(id: 7, frame: CGRect(x: 5000, y: 100, width: 400, height: 300))
        let relaunched = current(id: 9, frame: CGRect(x: 0, y: 100, width: 400, height: 300))
        let plan = WindowLayoutGuard.planRestore(saved: [entry],
                                                  current: [relaunched],
                                                  availableScreens: ["UP405K"])
        XCTAssertEqual(plan, [entry])
    }

    func testPlanRestoreKeepsGoingWhenOneDisplayIsMissing() {
        let onMain = saved(id: 1, screen: "UP405K", frame: CGRect(x: 10, y: 10, width: 100, height: 100))
        let onGone = saved(id: 2, screen: "UP40R2", frame: CGRect(x: 10, y: 10, width: 100, height: 100))
        let drifted = [
            current(id: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100)),
            current(id: 2, frame: CGRect(x: 0, y: 0, width: 100, height: 100)),
        ]
        let plan = WindowLayoutGuard.planRestore(saved: [onMain, onGone],
                                                  current: drifted,
                                                  availableScreens: ["UP405K"])
        XCTAssertEqual(plan, [onMain])
    }

    func testConstrainedKeepsFrameInsideScreen() {
        let screenFrame = CGRect(x: 0, y: 0, width: 5120, height: 2160)
        let saved = CGRect(x: -50, y: 2100, width: 400, height: 300)
        let constrained = WindowLayoutGuard.constrained(saved, to: screenFrame)
        XCTAssertEqual(constrained.origin.x, 0)
        XCTAssertEqual(constrained.origin.y, 2160 - 300)
    }

    func testConstrainedLeavesInsideFrameUntouched() {
        let screenFrame = CGRect(x: 0, y: 0, width: 5120, height: 2160)
        let saved = CGRect(x: 100, y: 100, width: 400, height: 300)
        XCTAssertEqual(WindowLayoutGuard.constrained(saved, to: screenFrame), saved)
    }
}