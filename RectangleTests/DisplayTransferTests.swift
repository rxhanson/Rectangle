import XCTest
import CoreGraphics
@testable import Rectangle

final class DisplayTransferTests: XCTestCase {
    /// A built-in display, and a larger external display placed to the right of it and lower down,
    /// so that a transfer that forgets to translate coordinates is caught.
    private let laptop = CGRect(x: 0, y: 0, width: 1512, height: 945)
    private let external = CGRect(x: 1512, y: -235, width: 2560, height: 1415)
    /// A portrait display to the left of the laptop, for moves that change orientation.
    private let portrait = CGRect(x: -1440, y: -800, width: 1440, height: 2560)

    /// The tolerance is passed in so that the tests don't depend on the user's gap size.
    private func transfer(_ window: CGRect, from source: CGRect, to destination: CGRect,
                          edgeTolerance: CGFloat = 4) -> CGRect {
        DisplayTransfer.transferredRect(window: window, source: source, destination: destination,
                                        edgeTolerance: edgeTolerance).rect
    }

    private func assertRect(_ rect: CGRect, _ expected: CGRect, accuracy: CGFloat = 0.001,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(rect.minX, expected.minX, accuracy: accuracy, "minX", file: file, line: line)
        XCTAssertEqual(rect.minY, expected.minY, accuracy: accuracy, "minY", file: file, line: line)
        XCTAssertEqual(rect.width, expected.width, accuracy: accuracy, "width", file: file, line: line)
        XCTAssertEqual(rect.height, expected.height, accuracy: accuracy, "height", file: file, line: line)
    }

    // MARK: - Against both edges: the window follows both, so it spans the destination

    func testMaximizedWindowFillsTheLargerDestination() {
        assertRect(transfer(laptop, from: laptop, to: external), external)
    }

    func testMaximizedWindowFillsTheSmallerDestination() {
        assertRect(transfer(external, from: external, to: laptop), laptop)
    }

    func testTheDistanceFromTheEdgesIsCarriedOverSoGapsSurvive() {
        // What a maximize looks like with a 10pt gap: never flush, so the tolerance has to allow
        // for it, and the same gap has to come out the other side.
        let window = laptop.insetBy(dx: 10, dy: 10)
        assertRect(transfer(window, from: laptop, to: external, edgeTolerance: 14),
                   external.insetBy(dx: 10, dy: 10))
    }

    // MARK: - Against one edge: the window keeps its size and stays against that edge

    func testLeftHalfKeepsItsWidthAndStaysOnTheLeft() {
        let window = CGRect(x: 0, y: 0, width: 756, height: 945)
        assertRect(transfer(window, from: laptop, to: external),
                   CGRect(x: 1512, y: -235, width: 756, height: 1415))
    }

    func testRightHalfKeepsItsWidthAndStaysOnTheRight() {
        let window = CGRect(x: 756, y: 0, width: 756, height: 945)
        assertRect(transfer(window, from: laptop, to: external),
                   CGRect(x: 3316, y: -235, width: 756, height: 1415))
    }

    func testRightHalfOfTheLargerDisplayStaysOnTheRightOfTheSmallerOne() {
        let window = CGRect(x: 2792, y: -235, width: 1280, height: 1415)
        assertRect(transfer(window, from: external, to: laptop),
                   CGRect(x: 232, y: 0, width: 1280, height: 945))
    }

    func testQuarterArrivesInTheSameCorner() {
        let window = CGRect(x: 756, y: 472.5, width: 756, height: 472.5)
        assertRect(transfer(window, from: laptop, to: external),
                   CGRect(x: 3316, y: 707.5, width: 756, height: 472.5))
    }

    func testWindowHangingOffTheEdgeIsBroughtBackOn() {
        let window = CGRect(x: -200, y: 0, width: 500, height: 400)
        assertRect(transfer(window, from: laptop, to: external),
                   CGRect(x: 1512, y: -235, width: 500, height: 400))
    }

    // MARK: - Against neither edge: the window keeps its size and its relative spot

    func testCenteredWindowStaysCenteredAtTheSameSize() {
        let window = CGRect(x: 556, y: 300, width: 400, height: 345)
        assertRect(transfer(window, from: laptop, to: external),
                   CGRect(x: 2592, y: 300, width: 400, height: 345))
    }

    func testWindowInTheRightThirdArrivesInTheRightThird() {
        let window = CGRect(x: 1000, y: 300, width: 400, height: 345)
        let transferred = transfer(window, from: laptop, to: external)
        XCTAssertEqual((transferred.midX - external.minX) / external.width,
                       (window.midX - laptop.minX) / laptop.width, accuracy: 0.001)
        XCTAssertEqual(transferred.size, window.size)
    }

    func testTheTwoAxesAreIndependent() {
        // Against the left edge, floating vertically.
        let window = CGRect(x: 0, y: 300, width: 400, height: 345)
        assertRect(transfer(window, from: laptop, to: external),
                   CGRect(x: 1512, y: 300, width: 400, height: 345))
    }

    func testWindowTooLargeForTheDestinationIsCutDownToFit() {
        let window = CGRect(x: 1612, y: -135, width: 2360, height: 1215)
        assertRect(transfer(window, from: external, to: laptop), laptop)
    }

    // MARK: - Against three edges, changing orientation: centered along the middle edge

    func testLeftHalfMovedToPortraitIsCenteredAlongTheLeftEdge() {
        let window = CGRect(x: 1512, y: -235, width: 1280, height: 1415)
        assertRect(transfer(window, from: external, to: portrait),
                   CGRect(x: -1440, y: -227.5, width: 1280, height: 1415))
    }

    func testRightHalfMovedToPortraitIsCenteredAlongTheRightEdge() {
        let window = CGRect(x: 2792, y: -235, width: 1280, height: 1415)
        assertRect(transfer(window, from: external, to: portrait),
                   CGRect(x: -1280, y: -227.5, width: 1280, height: 1415))
    }

    func testTopHalfMovedToLandscapeIsCenteredAlongTheTopEdge() {
        let window = CGRect(x: -1440, y: -800, width: 1440, height: 1280)
        assertRect(transfer(window, from: portrait, to: external),
                   CGRect(x: 2072, y: -235, width: 1440, height: 1280))
    }

    func testBottomHalfMovedToLandscapeIsCenteredAlongTheBottomEdge() {
        let window = CGRect(x: -1440, y: 480, width: 1440, height: 1280)
        assertRect(transfer(window, from: portrait, to: external),
                   CGRect(x: 2072, y: -100, width: 1440, height: 1280))
    }

    func testCenteringAlongTheMiddleEdgeKeepsTheGapAgainstIt() {
        let window = CGRect(x: 1522, y: -225, width: 1270, height: 1395)
        assertRect(transfer(window, from: external, to: portrait, edgeTolerance: 14),
                   CGRect(x: -1430, y: -217.5, width: 1270, height: 1395))
    }

    func testThreeEdgeWindowTooLongToCenterStillSpans() {
        // A left half of the portrait display is taller than the whole laptop display.
        let window = CGRect(x: -1440, y: -800, width: 720, height: 2560)
        assertRect(transfer(window, from: portrait, to: laptop),
                   CGRect(x: 0, y: 0, width: 720, height: 945))
    }

    func testMaximizedWindowStillFillsADisplayOfTheOtherOrientation() {
        assertRect(transfer(external, from: external, to: portrait), portrait)
        assertRect(transfer(portrait, from: portrait, to: laptop), laptop)
    }

    func testWindowAgainstOnlyTwoOppositeEdgesStillSpansAcrossOrientations() {
        // Full height but floating horizontally: two edges, not three, so the usual rule applies.
        let window = CGRect(x: 2200, y: -235, width: 1000, height: 1415)
        assertRect(transfer(window, from: external, to: portrait),
                   CGRect(x: -1271.75, y: -800, width: 1000, height: 2560))
    }

    // MARK: - The #1723 geometries, which relativePositionedRect maps proportionally instead

    func testIssue1723RightThirdStaysAgainstTheRightEdge() {
        // Full height, so it spans the destination vertically; against the right edge only, so it
        // keeps its 1000pt width. Proportionally it would be (1000, 0, 500, 1000).
        let window = CGRect(x: 2000, y: 0, width: 1000, height: 2000)
        assertRect(transfer(window, from: CGRect(x: 0, y: 0, width: 3000, height: 2000),
                            to: CGRect(x: 0, y: 0, width: 1500, height: 1000)),
                   CGRect(x: 500, y: 0, width: 1000, height: 1000))
    }

    func testIssue1723CenteredQuarterKeepsItsSize() {
        // Proportionally it would be (480, 180, 320, 360).
        let window = CGRect(x: 960, y: 360, width: 640, height: 720)
        assertRect(transfer(window, from: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                            to: CGRect(x: 0, y: 0, width: 1280, height: 720)),
                   CGRect(x: 320, y: 0, width: 640, height: 720))
    }

    func testIssue1723OverflowIsCutDownToFit() {
        // Proportionally it would be (200, 0, 300, 500).
        let destination = CGRect(x: 0, y: 0, width: 500, height: 500)
        let window = CGRect(x: 500, y: 0, width: 600, height: 1000)
        assertRect(transfer(window, from: CGRect(x: 0, y: 0, width: 1000, height: 1000), to: destination),
                   destination)
    }

    // MARK: - Edge cases

    func testMovingBetweenIdenticalDisplaysLeavesTheWindowAlone() {
        for window in [laptop,
                       CGRect(x: 0, y: 0, width: 756, height: 945),
                       CGRect(x: 556, y: 300, width: 400, height: 345),
                       CGRect(x: 1000, y: 300, width: 400, height: 345)] {
            assertRect(transfer(window, from: laptop, to: laptop), window)
        }
    }

    func testEmptyFrameIsLeftAlone() {
        let window = CGRect(x: 556, y: 300, width: 400, height: 345)
        assertRect(transfer(window, from: .zero, to: external), window)
        assertRect(transfer(window, from: laptop, to: .zero), window)
    }

    func testTheResultAlwaysFitsOnTheDestination() {
        let windows = [laptop,
                       laptop.insetBy(dx: 10, dy: 10),
                       CGRect(x: 0, y: 0, width: 756, height: 945),
                       CGRect(x: 756, y: 472.5, width: 756, height: 472.5),
                       CGRect(x: -200, y: -100, width: 500, height: 400),
                       CGRect(x: 1400, y: 800, width: 400, height: 345),
                       CGRect(x: 556, y: 300, width: 400, height: 345)]
        for window in windows {
            for (source, destination) in [(laptop, external), (external, laptop),
                                          (laptop, portrait), (portrait, laptop)] {
                let transferred = transfer(window, from: source, to: destination)
                XCTAssertTrue(destination.insetBy(dx: -0.001, dy: -0.001).contains(transferred),
                              "\(transferred) does not fit on \(destination)")
            }
        }
    }
}

/// A maximized window moved to a specific display ends up like one moved with Next Display.
final class SpecificDisplayMaximizeTests: XCTestCase {
    private let laptop = RepeatedMaximizeTestScreen(frame: CGRect(x: 0, y: 0, width: 1512, height: 945))
    private let external = RepeatedMaximizeTestScreen(frame: CGRect(x: 1512, y: -235, width: 2560, height: 1415))
    private var savedDefaults: [(Default, CodableDefault)] = []

    override func setUp() {
        super.setUp()
        let optional = [Defaults.autoMaximize, Defaults.centerAcrossDisplays,
                        Defaults.attemptMatchOnNextPrevDisplay, Defaults.applyGapsToMaximize]
        savedDefaults = (optional + [Defaults.gapSize, Defaults.skipGapTopEdge] as [Default]).map { ($0, $0.toCodable()) }
        optional.forEach { $0.enabled = nil }
        Defaults.gapSize.value = 0
        Defaults.skipGapTopEdge.enabled = false
    }

    override func tearDown() {
        savedDefaults.forEach { $0.load(from: $1) }
        super.tearDown()
    }

    private func move(_ window: CGRect, from source: NSScreen, with action: WindowAction,
                      lastAction: WindowAction? = .maximize) throws -> WindowCalculationResult {
        let other = source === laptop ? external : laptop
        let screens = UsableScreens(currentScreen: source, adjacentScreens: AdjacentScreens(prev: other, next: other),
                                    numScreens: 2, screensOrdered: [laptop, external])
        var result = try XCTUnwrap(WindowCalculationFactory.calculationsByAction[action]?.calculate(
            WindowCalculationParameters(window: Window(id: nil, rect: window), usableScreens: screens, action: action,
                                        lastAction: lastAction.map { RectangleAction(action: $0, rect: window) },
                                        ignoreTodo: true)))
        XCTAssertTrue(result.screen === other)
        GapTargetAdjuster().adjust(&result, action: action, windowId: nil)
        return result
    }

    private func frame(of screen: NSScreen) -> CGRect { screen.adjustedVisibleFrame(true) }

    func testMaximizedWindowIsMaximizedOnALargerAndASmallerDisplay() throws {
        for (source, destination, action) in [(laptop, external, WindowAction.displayTwo), (external, laptop, .displayOne)] {
            for lastAction in [WindowAction.maximize, nil] {
                let result = try move(frame(of: source), from: source, with: action, lastAction: lastAction)
                XCTAssertEqual(result.rect, frame(of: destination))
                XCTAssertEqual(result.resultingAction, .maximize)

                let next = try move(frame(of: source), from: source, with: .nextDisplay, lastAction: lastAction)
                XCTAssertEqual(result.rect, next.rect)
                XCTAssertEqual(result.resultingAction, next.resultingAction)
            }
        }
    }

    func testMaximizedWindowKeepsItsGaps() throws {
        Defaults.gapSize.value = 10
        let window = frame(of: laptop).insetBy(dx: 10, dy: 10)
        let result = try move(window, from: laptop, with: .displayTwo)
        XCTAssertEqual(result.rect, frame(of: external).insetBy(dx: 10, dy: 10))
        XCTAssertEqual(result.rect, try move(window, from: laptop, with: .nextDisplay).rect)
    }

    func testMaximizedWindowKeepsItsSizeWithAutoMaximizeOff() throws {
        Defaults.autoMaximize.enabled = false
        let result = try move(frame(of: laptop), from: laptop, with: .displayTwo)
        XCTAssertEqual(result.rect.size, frame(of: laptop).size)
        XCTAssertEqual(result.resultingAction, .displayTwo)
        XCTAssertEqual(result.rect, try move(frame(of: laptop), from: laptop, with: .nextDisplay).rect)
    }

    func testWindowThatIsNotMaximizedKeepsItsSizeAndEdges() throws {
        var window = frame(of: laptop)
        window.size = CGSize(width: 700, height: 500)
        let result = try move(window, from: laptop, with: .displayTwo, lastAction: nil)
        XCTAssertEqual(result.rect, CGRect(origin: frame(of: external).origin, size: window.size))
        XCTAssertEqual(result.resultingAction, .displayTwo)
    }

    func testMaximizedWindowIsCenteredWithCenterAcrossDisplaysOn() throws {
        Defaults.centerAcrossDisplays.enabled = true
        let result = try move(frame(of: laptop), from: laptop, with: .displayTwo)
        XCTAssertEqual(result.rect.size, frame(of: laptop).size)
        XCTAssertEqual(result.rect.midX, frame(of: external).midX, accuracy: 1)
        XCTAssertEqual(result.resultingAction, .displayTwo)
    }
}
