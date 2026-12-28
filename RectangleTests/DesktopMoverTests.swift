import XCTest
@testable import Rectangle

final class DesktopMoverTests: XCTestCase {
    private let spaces: [[String: Any]] = [
        ["ManagedSpaceID": UInt64(99), "type": 0],
        ["ManagedSpaceID": UInt64(11), "type": 4],
        ["ManagedSpaceID": UInt64(7), "type": 0],
        ["ManagedSpaceID": UInt64(25), "type": 0]
    ]

    func testUsesDisplayOrderAndSkipsFullScreenSpaces() {
        XCTAssertEqual(DesktopDirection.next.destination(from: 99, in: spaces), 7)
        XCTAssertEqual(DesktopDirection.previous.destination(from: 7, in: spaces), 99)
        XCTAssertEqual(DesktopDirection.next.destination(from: 7, in: spaces), 25)
    }

    func testNeverWrapsOrMovesAnUnknownOrFullScreenSource() {
        XCTAssertNil(DesktopDirection.previous.destination(from: 99, in: spaces))
        XCTAssertNil(DesktopDirection.next.destination(from: 25, in: spaces))
        XCTAssertNil(DesktopDirection.next.destination(from: 11, in: spaces))
        XCTAssertNil(DesktopDirection.previous.destination(from: 90, in: spaces))
        XCTAssertNil(DesktopDirection.next.destination(from: 7, in: []))
    }

    func testDesktopActionsAreAccessibleWithoutChangingGeometry() {
        for action in [WindowAction.previousDesktop, .nextDesktop] {
            XCTAssertTrue(WindowAction.active.contains(action))
            XCTAssertNotNil(action.displayName)
            XCTAssertFalse(action.excludedFromMenu)
            XCTAssertFalse(action.isDragSnappable)
            XCTAssertFalse(action.resizes)
            XCTAssertFalse(action.positionCycles)
        }
    }
}

final class DesktopFollowTests: XCTestCase {
    private func step(_ window: UInt64?, _ active: UInt64?, requested: Bool = false) -> DesktopFollow {
        DesktopFollow.step(source: 10, target: 15, windowSpace: window,
                           activeSpace: active, requestedSwitch: requested)
    }

    func testWaitForWindowBeforeSwitchingAndForDesktopBeforeFocusing() {
        XCTAssertEqual(step(10, 10), .wait)
        XCTAssertEqual(step(nil, 10), .wait)
        XCTAssertEqual(step(15, 10), .switchDesktop)
        XCTAssertEqual(step(15, 10, requested: true), .wait)
        XCTAssertEqual(step(15, 15, requested: true), .focus)
        XCTAssertEqual(step(15, 15), .focus)
    }

    func testDoNotOverrideAnUnrelatedSwitchOrFocusADifferentWindow() {
        XCTAssertEqual(step(15, 77, requested: true), .stop)
        XCTAssertEqual(step(77, 10), .stop)
        XCTAssertEqual(step(10, nil), .stop)
    }
}
