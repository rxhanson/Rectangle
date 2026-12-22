import XCTest
@testable import Rectangle

final class ImmediateMoveTests: XCTestCase {
    private var savedLogging = false

    override func setUp() {
        super.setUp()
        savedLogging = Logger.logging
        Logger.logging = false
    }

    override func tearDown() {
        Logger.logging = savedLogging
        super.tearDown()
    }

    private final class RecordingElement: AccessibilityElement {
        enum Op: Equatable { case pos(CGPoint), size(CGSize), readFrame }

        var current: CGRect
        var reportedMin: CGSize?
        var minClamp: CGSize?
        var offscreenMax: (bounds: CGRect, max: CGSize)?
        var ops: [Op] = []
        var adjustments = 0

        init(_ current: CGRect, min reportedMin: CGSize? = nil, clamp: CGSize? = nil,
             offscreenMax: (CGRect, CGSize)? = nil) {
            self.current = current
            self.reportedMin = reportedMin
            self.minClamp = clamp
            self.offscreenMax = offscreenMax
            super.init(AXUIElementCreateSystemWide())
        }

        override var frame: CGRect { ops.append(.readFrame); return current }
        override var minimumSize: CGSize? { reportedMin }
        override func writePosition(_ point: CGPoint) { ops.append(.pos(point)); current.origin = point }
        override func writeSize(_ size: CGSize) {
            ops.append(.size(size))
            var accepted = size
            if let minClamp {
                accepted = CGSize(width: max(accepted.width, minClamp.width), height: max(accepted.height, minClamp.height))
            }
            if let offscreenMax, !offscreenMax.bounds.contains(current.origin) {
                accepted = CGSize(width: min(accepted.width, offscreenMax.max.width), height: min(accepted.height, offscreenMax.max.height))
            }
            current.size = accepted
        }
        override func performFrameAdjustment(_ adjustment: () -> Void) { adjustments += 1; adjustment() }
    }

    func testFrameOrderGuardsDockAndDisplays() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let full = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        func order(_ from: CGRect, _ to: CGRect, visible: CGRect = full, others: [CGRect] = [], across: Bool = false) -> Bool {
            ImmediateFrameOrder.sizeFirst(from: from, to: to, screenFrame: screen,
                systemVisibleFrame: visible, otherScreenFrames: others, acrossScreens: across, preferSizeFirst: true)
        }

        XCTAssertFalse(order(full, CGRect(x: 960, y: 30, width: 960, height: 1050)))
        XCTAssertFalse(order(CGRect(x: 420, y: 30, width: 1100, height: 1050), CGRect(x: 0, y: 30, width: 960, height: 1050)))
        XCTAssertFalse(order(CGRect(x: 960, y: 30, width: 960, height: 1050), full))
        let leftDock = CGRect(x: 50, y: 30, width: 1870, height: 1050)
        XCTAssertFalse(order(leftDock, CGRect(x: 985, y: 30, width: 935, height: 1050), visible: leftDock))

        let rightDock = CGRect(x: 0, y: 30, width: 1870, height: 1050)
        XCTAssertTrue(order(rightDock, CGRect(x: 935, y: 30, width: 935, height: 1050), visible: rightDock))
        let bottomDock = CGRect(x: 0, y: 30, width: 1920, height: 990)
        XCTAssertTrue(order(bottomDock, CGRect(x: 0, y: 525, width: 1920, height: 495), visible: bottomDock))
        XCTAssertTrue(order(full, CGRect(x: 0, y: 555, width: 1920, height: 525), others: [CGRect(x: 178, y: 1080, width: 1440, height: 932)]))
        XCTAssertTrue(order(full, CGRect(x: 960, y: 30, width: 960, height: 1050), others: [CGRect(x: 1920, y: 0, width: 1920, height: 1080)]))
        XCTAssertTrue(order(CGRect(x: 200, y: 1120, width: 1000, height: 800), CGRect(x: 960, y: 30, width: 960, height: 1050), across: true))
    }

    func testImmediateFrameWritesWithoutMidReadback() {
        let full = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        let target = CGRect(x: 960, y: 30, width: 960, height: 1050)
        let placement = ImmediateWindowPlacement(screenFrame: full, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 0)

        let posFirst = RecordingElement(full)
        posFirst.setImmediateFrame(target, from: full, sizeFirst: false, placement: placement)
        XCTAssertEqual(posFirst.ops, [.pos(target.origin), .size(target.size), .readFrame])
        XCTAssertEqual(posFirst.adjustments, 1)

        let sizeFirst = RecordingElement(full)
        sizeFirst.setImmediateFrame(target, from: full, sizeFirst: true, placement: placement)
        XCTAssertEqual(sizeFirst.ops, [.size(target.size), .pos(target.origin), .readFrame])
        XCTAssertEqual(sizeFirst.adjustments, 1)
    }

    func testImmediateFrameAlignsClampedAndRetriesCrossDisplay() {
        let full = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        let target = CGRect(x: 1440, y: 30, width: 480, height: 1050)
        let clamp = CGSize(width: 600, height: 400)
        let placement = ImmediateWindowPlacement(screenFrame: full, sharedEdges: [.right, .top, .bottom], constrainToScreen: true, gap: 0)

        let predicted = RecordingElement(full, min: clamp, clamp: clamp)
        predicted.setImmediateFrame(target, from: full, sizeFirst: false, placement: placement)
        XCTAssertEqual(predicted.ops, [.pos(CGPoint(x: 1320, y: 30)), .size(target.size), .readFrame])

        let hiddenClamp = RecordingElement(full, clamp: clamp)
        hiddenClamp.setImmediateFrame(target, from: full, sizeFirst: false, placement: placement)
        XCTAssertEqual(hiddenClamp.ops, [.pos(target.origin), .size(target.size), .readFrame, .pos(CGPoint(x: 1320, y: 30))])

        let offscreen = CGRect(x: 200, y: 1120, width: 800, height: 600)
        let crossDisplay = RecordingElement(offscreen, offscreenMax: (full, CGSize(width: 1440, height: 900)))
        crossDisplay.setImmediateFrame(full, from: offscreen, sizeFirst: true, placement: placement)
        XCTAssertEqual(crossDisplay.current, full)
        XCTAssertEqual(crossDisplay.ops, [.size(full.size), .pos(full.origin), .readFrame, .size(full.size), .readFrame])
    }

    func testLoggerSkipsEvaluationWhenDisabled() {
        var evaluated = false
        func expensive() -> String { evaluated = true; return "log" }
        Logger.log("ignored \(expensive())")
        XCTAssertFalse(evaluated)
    }
}
