import Cocoa
import XCTest
@testable import Rectangle

final class SnappedWindowFitTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 1_200, height: 800)

    func testHorizontalAndVerticalFitWithGaps() {
        let oldGap = Defaults.gapSize.value
        let oldSkip = Defaults.skipGapTopEdge.enabled
        defer {
            Defaults.gapSize.value = oldGap
            Defaults.skipGapTopEdge.enabled = oldSkip
        }
        let screen = RepeatedMaximizeTestScreen(frame: bounds)
        for action: WindowAction in [.rightHalf, .bottomHalf] {
            let axis = SnappedWindowFitAxis(action: action)!
            let frame = axis.rect(bounds)
            let anchor = SnappedWindowFitOpportunity(id: 1, pid: 123,
                action: axis == .horizontal ? .leftHalf : .topHalf,
                frame: axis.rect(CGRect(x: 0, y: 0, width: 720, height: 800)), bounds: frame)
            guard case .fit(let fit) = SnappedWindowFit.resolve(action: action, movingWindowID: 2,
                target: axis.rect(CGRect(x: 600, y: 0, width: 600, height: 800)),
                bounds: frame, gap: 0, anchor: anchor) else {
                return XCTFail("Expected fit for \(action)")
            }
            XCTAssertEqual(fit.target, axis.rect(CGRect(x: 720, y: 0, width: 480, height: 800)))
        }

        Defaults.gapSize.value = 8
        Defaults.skipGapTopEdge.enabled = true
        let anchor = SnappedWindowFitOpportunity(id: 1, pid: 123, action: .leftHalf,
            frame: CGRect(x: 0, y: 0, width: 720, height: 800), bounds: bounds)
        var result = WindowCalculationResult(rect: CGRect(x: 600, y: 0, width: 600, height: 800),
                                           screen: screen, resultingAction: .rightHalf)
        GapTargetAdjuster().adjust(&result, action: .rightHalf, windowId: 2)
        let achieved = GapCalculation.applyGaps(CGRect(x: 720, y: 0, width: 480, height: 800),
                                                sharedEdges: .left, gapSize: 8, skipTopGap: true)
        let fit = SnappedWindowFit(target: achieved.screenFlipped, neighbor: anchor)
        XCTAssertEqual(fit.unpaddedTarget(for: result), CGRect(x: 720, y: 0, width: 480, height: 800))
    }

    func testNoRoomAndMismatchedTargets() {
        let fullAnchor = SnappedWindowFitOpportunity(id: 1, pid: 123, action: .leftHalf,
            frame: CGRect(x: 0, y: 0, width: 1_195, height: 800), bounds: bounds)
        XCTAssertEqual(SnappedWindowFit.resolve(action: .rightHalf, movingWindowID: 2,
            target: CGRect(x: 600, y: 0, width: 600, height: 800), bounds: bounds, gap: 10, anchor: fullAnchor), .noRoom)

        let anchor = SnappedWindowFitOpportunity(id: 1, pid: 123, action: .leftHalf,
            frame: CGRect(x: 0, y: 0, width: 720, height: 800), bounds: bounds)
        XCTAssertEqual(SnappedWindowFit.resolve(action: .rightHalf, movingWindowID: 2,
            target: CGRect(x: 595, y: -5, width: 600, height: 800), bounds: bounds, gap: 0, anchor: anchor), .unchanged)
        XCTAssertFalse(anchor.accepts(action: .leftHalf, movingWindowID: 2, bounds: bounds))
        XCTAssertFalse(anchor.accepts(action: .rightHalf, movingWindowID: 1, bounds: bounds))
        XCTAssertFalse(anchor.accepts(action: .rightHalf, movingWindowID: 2, bounds: bounds.offsetBy(dx: 10, dy: 0)))
    }

    func testAnchorExposureAndOcclusion() {
        let frame = CGRect(x: 0, y: 29, width: 840, height: 878)
        let visible = WindowInfo(id: 1, level: 0, frame: frame, pid: 123, processName: "Fixture")
        let hidden = WindowInfo(id: 1, level: 0, frame: frame, pid: 123, processName: "Fixture", alpha: 0)
        let offscreen = WindowInfo(id: 1, level: 0, frame: frame, pid: 123, processName: "Fixture", isOnScreen: false)
        let floating = WindowInfo(id: 1, level: 3, frame: frame, pid: 123, processName: "Fixture")
        XCTAssertTrue(SnappedWindowFit.isExposed(visible, inFront: [], ignoring: 2, ignoredPID: 999))
        XCTAssertFalse(SnappedWindowFit.isExposed(hidden, inFront: [], ignoring: 2, ignoredPID: 999))
        XCTAssertFalse(SnappedWindowFit.isExposed(offscreen, inFront: [], ignoring: 2, ignoredPID: 999))
        XCTAssertFalse(SnappedWindowFit.isExposed(floating, inFront: [], ignoring: 2, ignoredPID: 999))

        let fullCover = WindowInfo(id: 3, level: 0, frame: frame, pid: 123, processName: "Fixture")
        let partialCover = WindowInfo(id: 3, level: 0, frame: CGRect(x: 0, y: 29, width: 420, height: 878), pid: 123, processName: "Fixture")
        XCTAssertFalse(SnappedWindowFit.isExposed(visible, inFront: [fullCover], ignoring: 2, ignoredPID: 999))
        XCTAssertTrue(SnappedWindowFit.isExposed(visible, inFront: [partialCover], ignoring: 2, ignoredPID: 999))
    }

    func testSessionLifecycleAndSourceFiltering() throws {
        let setting = Defaults.fitBesideSnappedWindows
        let saved = setting.enabled
        defer { setting.enabled = saved }
        setting.enabled = true

        let notifications = NotificationCenter()
        let session = SnappedWindowFitSession(observeWorkspace: false)
        let provider = SnappedWindowFitProvider(enabled: { true }, session: { session },
            resolve: { req, opp in .fit(SnappedWindowFit(target: req.calcResult.rect.screenFlipped, neighbor: opp)) },
            notifications: notifications)
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let element = AccessibilityElement(getpid())
        let calculation = try XCTUnwrap(WindowCalculationFactory.calculationsByAction[.leftHalf])
        let leftRect = calculation.calculateRect(RectCalculationParameters(window: Window(id: 1, rect: CGRect(x: 200, y: 200, width: 350, height: 350)),
            visibleFrameOfScreen: bounds, action: .leftHalf, lastAction: nil)).rect

        for (source, eligible): (ExecutionSource, Bool) in [
            (.dragToSnap, true), (.keyboardShortcut, true), (.menuItem, true),
            (.titleBar, false), (.url, false), (.newWindow, false)
        ] {
            session.clear()
            let calc = WindowCalculationResult(rect: leftRect, screen: screen, resultingAction: .leftHalf)
            let snapReq = WindowMoveRequest(calcResult: calc, windowId: 1, isFixedSize: false,
                windowElement: element, action: .leftHalf, source: source,
                currentFrame: CGRect(x: 200, y: 200, width: 350, height: 350), screenFrame: bounds,
                sourceScreens: UsableScreens(currentScreen: screen, numScreens: 1),
                destinationScreenIsCurrentScreen: true, lastRectangleAction: nil)
            XCTAssertNil(provider.delegate(for: snapReq))
            let result = ResultParameters(windowId: 1, action: .leftHalf, windowElement: element,
                calcResult: calc, usableScreens: UsableScreens(currentScreen: screen, numScreens: 1),
                visibleFrameOfScreen: bounds, source: source, isFixedSize: false)
            Notification.Name.windowActionCompleted.post(center: notifications,
                object: WindowActionCompletion(result: result, achievedFrame: leftRect.screenFlipped))
            XCTAssertEqual(session.hasPotentialAnchor, eligible, "Source \(source)")
        }

        session.record(SnappedWindowFitOpportunity(id: 1, pid: 123, action: .leftHalf,
            frame: CGRect(x: 0, y: 0, width: 700, height: 800), bounds: bounds))
        let req = WindowMoveRequest(
            calcResult: WindowCalculationResult(rect: CGRect(x: 600, y: 0, width: 600, height: 800),
                                                screen: screen, resultingAction: .rightHalf),
            windowId: 2, isFixedSize: false, windowElement: element, action: .rightHalf, source: .keyboardShortcut,
            currentFrame: CGRect(x: 100, y: 100, width: 400, height: 400), screenFrame: bounds,
            sourceScreens: UsableScreens(currentScreen: screen, numScreens: 1),
            destinationScreenIsCurrentScreen: true, lastRectangleAction: nil)
        let move = try XCTUnwrap(provider.delegate(for: req))
        let completed = ResultParameters(windowId: 2, action: .rightHalf, windowElement: element,
            calcResult: move.calcResult, usableScreens: req.sourceScreens,
            visibleFrameOfScreen: bounds, source: .keyboardShortcut, isFixedSize: false)
        Notification.Name.windowActionCompleted.post(center: notifications,
            object: WindowActionCompletion(result: completed, achievedFrame: move.calcResult.rect.screenFlipped))
        XCTAssertFalse(session.hasPotentialAnchor)
    }

    func testPreviewControllerFallbackHideAndInvalidate() {
        let screen = RepeatedMaximizeTestScreen(frame: bounds)
        let rightArea = SnapArea(screen: screen, directional: .r, action: .rightHalf)
        let window = Window(id: 2, rect: CGRect(x: 50, y: 50, width: 360, height: 480))
        let ordinaryRect = CGRect(x: 600, y: 0, width: 600, height: 800)
        let fittedRect = CGRect(x: 720, y: 0, width: 480, height: 800)
        let session = SnappedWindowFitSession(observeWorkspace: false)
        session.record(SnappedWindowFitOpportunity(id: 1, pid: 123, action: .leftHalf,
            frame: CGRect(x: 0, y: 0, width: 720, height: 800), bounds: bounds))

        var resolved: CGRect? = fittedRect
        let controller = SnappedWindowFitPreviewController(refreshInterval: 0.15, enabled: { true }, session: { session },
            resolveBoxRect: { _, _, _, _ in resolved })

        XCTAssertEqual(controller.update(for: rightArea, sameArea: false, at: 1.0, window: window,
                                         element: nil, fallback: { _, _ in ordinaryRect }), .show(fittedRect))
        resolved = nil
        XCTAssertTrue(controller.shouldRefresh(for: rightArea, at: 1.2))
        XCTAssertEqual(controller.update(for: rightArea, sameArea: true, at: 1.2, window: window,
                                         element: nil, fallback: { _, _ in ordinaryRect }), .hide)
        controller.invalidate(windowID: 1)
        XCTAssertNil(session.current)
        XCTAssertEqual(controller.update(for: rightArea, sameArea: true, at: 1.4, window: window,
                                         element: nil, fallback: { _, _ in ordinaryRect }), .show(ordinaryRect))
        controller.reset()
    }

    func testAcceptsPlacementRejectionPreservesRestoreAndHistory() {
        let windowId: CGWindowID = 620_010
        let savedRestore = AppDelegate.windowHistory.restoreRects
        let savedActions = AppDelegate.windowHistory.lastRectangleActions
        let savedFit = Defaults.fitBesideSnappedWindows.enabled
        let savedAnim = Defaults.experimentalWindowAnimations.enabled
        defer {
            AppDelegate.windowHistory.restoreRects = savedRestore
            AppDelegate.windowHistory.lastRectangleActions = savedActions
            Defaults.fitBesideSnappedWindows.enabled = savedFit
            Defaults.experimentalWindowAnimations.enabled = savedAnim
        }
        Defaults.fitBesideSnappedWindows.enabled = true
        Defaults.experimentalWindowAnimations.enabled = false

        let priorFrame = CGRect(x: 50, y: 50, width: 500, height: 350)
        let priorRestore = CGRect(x: 20, y: 60, width: 500, height: 300)
        AppDelegate.windowHistory.lastRectangleActions[windowId] = RectangleAction(action: .centerHalf, rect: priorFrame, count: 2)
        AppDelegate.windowHistory.restoreRects[windowId] = priorRestore

        let screen = RepeatedMaximizeTestScreen(frame: bounds)
        let window = FakeWindow(id: windowId, frame: CGRect(x: 100, y: 100, width: 400, height: 400))
        let session = SnappedWindowFitSession(observeWorkspace: false)
        session.record(SnappedWindowFitOpportunity(id: 620_011, pid: 500, action: .leftHalf,
            frame: CGRect(x: 0, y: 0, width: 1_195, height: 800), bounds: bounds))
        let fit = SnappedWindowFitProvider(enabled: { true }, session: { session }, resolve: { _, _ in .noRoom })
        let manager = WindowManager(screenDetection: FixedScreenDetection(screen: screen), delegateProviders: [fit])

        manager.execute(ExecutionParameters(.rightHalf, windowElement: window))
        XCTAssertEqual(window.writeCount, 0)
        XCTAssertEqual(AppDelegate.windowHistory.lastRectangleActions[windowId]?.action, .centerHalf)
        XCTAssertEqual(AppDelegate.windowHistory.restoreRects[windowId], priorRestore)
    }

    func testFitTogglePersistsAndExports() throws {
        let setting = Defaults.fitBesideSnappedWindows
        let savedValue = setting.enabled
        let savedObject = UserDefaults.standard.object(forKey: setting.key)
        defer {
            setting.enabled = savedValue
            UserDefaults.standard.set(savedObject, forKey: setting.key)
        }
        setting.enabled = false
        let model = BehaviorSettingsViewModel()
        model.fitBesideSnappedWindows = true
        XCTAssertTrue(BehaviorSettingsViewModel().fitBesideSnappedWindows)
        let config = try XCTUnwrap(Defaults.convert(jsonString: try XCTUnwrap(Defaults.encoded())))
        XCTAssertEqual(config.defaults["fitBesideSnappedWindows"]?.bool, true)
    }
}

private final class FakeWindow: AccessibilityElement {
    private let id: CGWindowID
    private let fixedFrame: CGRect
    private(set) var writeCount = 0

    init(id: CGWindowID, frame: CGRect) {
        self.id = id
        self.fixedFrame = frame.screenFlipped
        super.init(AXUIElementCreateApplication(pid_t(20_000 + Int(id) % 10_000)))
    }

    override var frame: CGRect { fixedFrame }
    override var isWindow: Bool? { true }
    override var isSheet: Bool? { false }
    override var isMinimized: Bool? { false }
    override var isFullScreen: Bool? { false }
    override var isHidden: Bool? { false }
    override var isSystemDialog: Bool? { false }
    override func getWindowId() -> CGWindowID? { id }
    override func isResizable() -> Bool { true }
    override func setFrame(_ frame: CGRect, adjustSizeFirst: Bool = true, adjustPosition: Bool = true) { writeCount += 1 }
}

private final class FixedScreenDetection: ScreenDetection {
    let screen: NSScreen
    init(screen: NSScreen) { self.screen = screen }
    override func detectScreens(using frontmostWindowElement: AccessibilityElement?) -> UsableScreens? {
        UsableScreens(currentScreen: screen, numScreens: 1)
    }
}
