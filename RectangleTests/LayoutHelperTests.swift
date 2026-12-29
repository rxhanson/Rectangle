import MASShortcut
import XCTest
@testable import Rectangle

final class LayoutHelperTests: XCTestCase {
    private final class Bindings: ShortcutBindingStore {
        func configure() {}
        func registerDefaultShortcuts(_ shortcuts: [String: MASShortcut]) {}
        func bindShortcut(withDefaultsKey defaultsKey: String, toAction action: @escaping () -> Void) {}
        func breakBinding(withDefaultsKey defaultsKey: String) {}
    }

    private final class WindowManagerSpy: WindowManager {
        var received: ExecutionParameters?
        override func execute(_ parameters: ExecutionParameters) { received = parameters }
    }

    private final class MissingStackWindow: AccessibilityElement {
        init() { super.init(AXUIElementCreateApplication(getpid())) }
        override func getWindowId() -> CGWindowID? { nil }
    }

    private final class ConstrainedWindow: AccessibilityElement {
        var actual: CGRect
        let canResize: Bool
        let maximum: CGSize
        var resizeRequests = 0

        init(frame: CGRect, canResize: Bool = true, maximum: CGSize = CGSize(width: 420, height: 360)) {
            actual = frame
            self.canResize = canResize
            self.maximum = maximum
            super.init(AXUIElementCreateSystemWide())
        }

        override var frame: CGRect { actual }
        override func isResizable() -> Bool { canResize }
        override var isSystemDialog: Bool? { false }
        override var isWindow: Bool? { false }

        override func setImmediateFrame(
            _ target: CGRect,
            from before: CGRect,
            sizeFirst: Bool,
            placement: ImmediateWindowPlacement? = nil
        ) {
            setFrame(target, adjustSizeFirst: sizeFirst)
        }

        override func setFrame(_ target: CGRect, adjustSizeFirst: Bool = true, adjustPosition: Bool = true) {
            let before = actual
            if adjustPosition { actual.origin = target.origin }
            if canResize, target.size != before.size {
                resizeRequests += 1
                actual.size = CGSize(
                    width: min(maximum.width, target.width),
                    height: min(maximum.height, target.height)
                )
            }
        }
    }

    @MainActor
    func testCommandTriggerPreferenceAndStackCycleDismissal() {
        let savedHelper = Defaults.layoutHelper.enabled
        let savedKeyboard = Defaults.layoutHelperKeyboard.enabled
        let savedSubsequent = Defaults.subsequentExecutionMode.value
        Defaults.layoutHelper.enabled = true
        Defaults.layoutHelperKeyboard.enabled = true
        Defaults.subsequentExecutionMode.value = .none
        LayoutHelperManager.refreshMonitoring()
        let helper = LayoutHelperManager.shared
        defer {
            helper.cancel()
            Defaults.layoutHelper.enabled = savedHelper
            Defaults.layoutHelperKeyboard.enabled = savedKeyboard
            Defaults.subsequentExecutionMode.value = savedSubsequent
            LayoutHelperManager.refreshMonitoring()
        }

        for keyboardEnabled in [false, true] {
            Defaults.layoutHelperKeyboard.enabled = keyboardEnabled
            XCTAssertTrue(LayoutHelperManager.allows(.dragToSnap))
            XCTAssertEqual(LayoutHelperManager.allows(.keyboardShortcut), keyboardEnabled)
            XCTAssertEqual(LayoutHelperManager.allows(.menuItem), keyboardEnabled)
            XCTAssertFalse(LayoutHelperManager.allows(.newWindow))
            XCTAssertFalse(LayoutHelperManager.allows(.url))
            XCTAssertFalse(LayoutHelperManager.allows(.titleBar))
        }
        Defaults.layoutHelperKeyboard.enabled = true

        let manager = WindowManagerSpy()
        let router = ShortcutManager(
            windowManager: manager,
            bindingStore: Bindings(),
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            shortcutsProvider: { [:] },
            activeStateProvider: { false },
            missionControlActiveProvider: { false },
            frontmostAppAllowedProvider: { true },
            todoSessionStateChanged: { _ in }
        )

        let cycleToken = helper.cancel()
        let cycleParams = ExecutionParameters(.cycleStackedWindows, windowElement: MissingStackWindow(), source: .keyboardShortcut)
        router.windowActionTriggered(notification: NSNotification(name: WindowAction.cycleStackedWindows.notificationName, object: cycleParams))
        XCTAssertNotEqual(helper.token, cycleToken)
        XCTAssertNil(manager.received)

        let snapToken = helper.cancel()
        let snapParams = ExecutionParameters(.leftHalf, source: .keyboardShortcut)
        router.windowActionTriggered(notification: NSNotification(name: WindowAction.leftHalf.notificationName, object: snapParams))
        XCTAssertEqual(manager.received?.action, .leftHalf)
        XCTAssertEqual(helper.token, snapToken)
    }

    @MainActor
    func testDragEventFilterClaimsChooserEventsAndEndsSessionOnOtherClicks() throws {
        let savedHelper = Defaults.layoutHelper.enabled
        Defaults.layoutHelper.enabled = true
        LayoutHelperManager.refreshMonitoring()
        let helper = LayoutHelperManager.shared
        defer {
            helper.cancel()
            Defaults.layoutHelper.enabled = savedHelper
            LayoutHelperManager.refreshMonitoring()
        }

        func mouseEvent(_ type: NSEvent.EventType, location: NSPoint, windowNumber: Int = 0) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                             windowNumber: windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: 1))
        }

        // A click away from any chooser ends the session and is left for drag snapping.
        var token = helper.cancel()
        XCTAssertFalse(helper.filter(try mouseEvent(.leftMouseDown, location: NSPoint(x: 5, y: 5))))
        XCTAssertNotEqual(helper.token, token)

        // Events that cannot start a drag leave the session alone.
        token = helper.token
        XCTAssertFalse(helper.filter(try mouseEvent(.leftMouseDragged, location: NSPoint(x: 5, y: 5))))
        XCTAssertFalse(helper.filter(try mouseEvent(.leftMouseUp, location: NSPoint(x: 5, y: 5))))
        XCTAssertEqual(helper.token, token)

        // While the chooser is open, clicks on it are claimed and keep the session.
        let region = CGRect(x: 40, y: 40, width: 640, height: 480)
        helper.panel.configure(in: region, items: [.init(id: 1, title: "First", icon: nil)], offerPermission: false)
        helper.panel.orderFrontRegardless()
        XCTAssertTrue(helper.panel.isVisible)
        token = helper.token
        let onChooser = try mouseEvent(.leftMouseDown, location: NSPoint(x: 20, y: 20),
                                       windowNumber: helper.panel.windowNumber)
        XCTAssertTrue(helper.filter(onChooser))
        XCTAssertEqual(helper.token, token)
    }

    func testCatalogReportsExcludedTodoWindowAsNotALayoutWindow() {
        // The Todo window is never scanned. Reporting it as unknown made every selection beside it wait forever.
        let catalog = LayoutHelperWindowCatalog(windowList: { [] }, excludedWindowID: { 42 })
        XCTAssertNil(catalog.layoutWindowQualification(for: 42))
        catalog.refresh()
        XCTAssertEqual(catalog.layoutWindowQualification(for: 42), false)
        XCTAssertNil(catalog.layoutWindowQualification(for: 43))
        catalog.clear()
        XCTAssertNil(catalog.layoutWindowQualification(for: 42))
    }

    func testLayoutOccupancyAndOcclusionDetermineRemainingCells() throws {
        let bounds = CGRect(x: -178, y: -1050, width: 1920, height: 1025)
        let plan = try XCTUnwrap(LayoutHelperLayout.make(
            action: .topLeft,
            screen: bounds,
            anchor: CGRect(x: bounds.minX, y: bounds.minY, width: 960, height: 512),
            gap: 0,
            skipTopGap: false
        ))
        let rightFrame = plan.target(for: plan.cells[1].union(plan.cells[3]))
        let info = { (id: CGWindowID, frame: CGRect, onScreen: Bool, alpha: CGFloat, level: CGWindowLevel) in
            WindowInfo(id: id, level: level, frame: frame, pid: 42, processName: nil, alpha: alpha, isOnScreen: onScreen)
        }

        let withAuxiliary = [info(9, rightFrame, true, 1, 0), info(1, plan.target(for: plan.cells[0]), true, 1, 0), info(2, rightFrame, true, 1, 0)]
        let found = LayoutHelperOccupancy.occupants(in: plan, windows: withAuxiliary, normalWindowIDs: [1, 2], ignoring: [1])
        XCTAssertEqual(found.map(\.id), [2])
        XCTAssertEqual(plan.remaining(excluding: plan.occupiedCells(by: found[0].frame)), [2])

        let topCover = CGRect(x: rightFrame.minX - 5, y: rightFrame.minY - 5, width: rightFrame.width + 10, height: rightFrame.height / 2 + 5)
        let bottomCover = CGRect(x: rightFrame.minX - 5, y: rightFrame.midY, width: rightFrame.width + 10, height: rightFrame.height / 2 + 5)
        XCTAssertTrue(LayoutHelperOccupancy.occupants(
            in: plan,
            windows: [info(4, topCover, true, 1, 0), info(5, bottomCover, true, 1, 0), info(2, rightFrame, true, 1, 0)],
            normalWindowIDs: [2, 4, 5],
            ignoring: [1]
        ).isEmpty)
        XCTAssertEqual(LayoutHelperOccupancy.occupants(
            in: plan,
            windows: [info(4, topCover, true, 1, 0), info(2, rightFrame, true, 1, 0)],
            normalWindowIDs: [2, 4],
            ignoring: [1]
        ).map(\.id), [2])

        for ignored in [info(3, rightFrame, false, 1, 0), info(3, rightFrame, true, 0, 0), info(3, rightFrame, true, 1, 1)] {
            XCTAssertEqual(LayoutHelperOccupancy.occupants(
                in: plan,
                windows: [ignored, info(2, rightFrame, true, 1, 0)],
                normalWindowIDs: [2, 3],
                ignoring: [1]
            ).map(\.id), [2])
        }
    }

    func testAchievedSplitAndTodoEffectiveWorkArea() throws {
        let workArea = CGRect(x: -120, y: 39, width: 1000, height: 620)
        let finalCell = CGRect(x: -120, y: 39, width: 630, height: 620)
        let achieved = CGRect(x: -110, y: 39, width: 615, height: 610)
        let layout = try XCTUnwrap(LayoutHelperLayout.make(
            action: .leftHalf,
            subAction: nil,
            achievedFrame: achieved,
            visibleFrameOfScreen: workArea.screenFlipped,
            gap: 10,
            skipTopGap: true,
            includeDenseGrids: false
        ))
        XCTAssertEqual(layout.cells[layout.anchorIndex], finalCell)
        XCTAssertEqual(layout.target(for: layout.cells[1]), CGRect(x: 515, y: 39, width: 355, height: 610))

        let full = CGRect(x: -1280, y: 30, width: 1280, height: 800)
        let reserved = CGRect(x: -1090, y: 30, width: 1090, height: 800)
        XCTAssertEqual(LayoutHelperManager.effectiveWorkArea(for: 25, todoWindowID: { 25 }, frame: { $0 ? full : reserved }), full)
        XCTAssertEqual(LayoutHelperManager.effectiveWorkArea(for: 71, todoWindowID: { 25 }, frame: { $0 ? full : reserved }), reserved)
    }

    func testFixedSizeAndConstrainedPlacementAlignWithoutUnwantedResize() throws {
        let savedAlignment = Defaults.moveFixedSizeToEdge.value
        let savedGap = Defaults.gapSize.value
        Defaults.moveFixedSizeToEdge.value = .edgesAndCorners
        Defaults.gapSize.value = 0
        defer {
            Defaults.moveFixedSizeToEdge.value = savedAlignment
            Defaults.gapSize.value = savedGap
        }

        let screen = try XCTUnwrap(NSScreen.screens.first)
        let bounds = CGRect(x: 0, y: 29, width: 1400, height: 900)
        let target = CGRect(x: 700, y: 29, width: 700, height: 900)
        let service = LayoutHelperPlacement(animator: WindowAnimator(), activate: { _ in })

        func place(_ window: ConstrainedWindow) throws -> CGRect {
            var calculation = WindowCalculationResult(rect: target.screenFlipped, screen: screen, resultingAction: .specified)
            calculation.rect = target.screenFlipped
            let result = ResultParameters(
                windowId: nil,
                action: .specified,
                windowElement: window,
                calcResult: calculation,
                usableScreens: UsableScreens(currentScreen: screen, numScreens: 1),
                visibleFrameOfScreen: bounds.screenFlipped,
                source: .menuItem,
                isFixedSize: !window.canResize
            )
            let placement = ImmediateWindowPlacement(
                screenFrame: bounds,
                sharedEdges: Defaults.moveFixedSizeToEdge.value.alignmentEdges(for: target, in: bounds),
                constrainToScreen: true,
                gap: 0
            )
            var placed: CGRect?
            service.place(result, placement: placement, animated: false, isCurrent: { true }) { outcome in
                if case .placed(let frame) = outcome { placed = frame }
            }
            return try XCTUnwrap(placed)
        }

        let fixed = ConstrainedWindow(frame: CGRect(x: 100, y: 100, width: 420, height: 360), canResize: false)
        let fixedActual = try place(fixed)
        XCTAssertEqual(fixed.resizeRequests, 0)
        XCTAssertEqual(fixedActual.maxX, bounds.maxX)

        let maxConstrained = ConstrainedWindow(frame: CGRect(x: 100, y: 100, width: 420, height: 360), canResize: true)
        let constrainedActual = try place(maxConstrained)
        XCTAssertEqual(constrainedActual.maxX, bounds.maxX)
        XCTAssertEqual(constrainedActual.midY, target.midY, accuracy: 0.5)
    }

    @MainActor
    func testWindowAdmissionAndMinimizedPreviewFallback() throws {
        XCTAssertTrue(LayoutHelperWindowCatalog.admits(onScreen: true, minimized: false))
        XCTAssertTrue(LayoutHelperWindowCatalog.admits(onScreen: false, minimized: true))
        XCTAssertFalse(LayoutHelperWindowCatalog.admits(onScreen: false, minimized: false))
        XCTAssertFalse(LayoutHelperWindowCatalog.admits(onScreen: false, minimized: nil))

        let panel = LayoutHelperPanel()
        defer { panel.dismiss() }
        let minimized = LayoutHelperPanel.Item(
            id: 7,
            title: "Small minimized window",
            icon: nil,
            sourceSize: CGSize(width: 90, height: 60),
            isMinimized: true
        )
        panel.configure(in: CGRect(x: 30, y: 30, width: 640, height: 480), items: [minimized], offerPermission: false, waitForPreviews: true)
        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { (($0 as? NSButton).map { [$0] } ?? []) + buttons(in: $0) }
        }
        let card = try XCTUnwrap(buttons(in: try XCTUnwrap(panel.contentView)).first { $0.title == minimized.title })
        XCTAssertTrue(card.isHidden)

        panel.previewFailed(for: 7)
        XCTAssertFalse(card.isHidden)
        XCTAssertTrue(card.accessibilityLabel()?.contains("Thumbnail unavailable") == true)
        var selected: CGWindowID?
        panel.onSelect = { selected = $0 }
        card.performClick(nil)
        XCTAssertEqual(selected, 7)

        panel.updateImages([7: NSImage(size: CGSize(width: 180, height: 120))])
        XCTAssertFalse(card.accessibilityLabel()?.contains("Thumbnail unavailable") == true)
    }

    @MainActor
    func testPanelKeyboardNavigationAndSelection() throws {
        let panel = LayoutHelperPanel()
        defer { panel.close() }
        let items: [LayoutHelperPanel.Item] = [
            .init(id: 1, title: "First", icon: nil),
            .init(id: 2, title: "Second", icon: nil)
        ]
        let region = CGRect(x: 40, y: 40, width: 640, height: 520)

        func pressRight() throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: 124
            ))
            panel.sendEvent(event)
        }

        panel.configure(in: region, items: items, offerPermission: false)
        panel.makeFirstResponder(panel.initialFirstResponder)
        XCTAssertFalse(panel.keyboardSelection)
        try pressRight()
        XCTAssertTrue(panel.keyboardSelection)
        XCTAssertEqual((panel.firstResponder as? NSButton)?.title, "First")
        try pressRight()
        XCTAssertEqual((panel.firstResponder as? NSButton)?.title, "Second")

        panel.configure(in: region, items: items, offerPermission: false, keyboardTriggered: true)
        panel.makeFirstResponder(panel.initialFirstResponder)
        XCTAssertEqual((panel.firstResponder as? NSButton)?.title, "First")
        try pressRight()
        XCTAssertEqual((panel.firstResponder as? NSButton)?.title, "Second")
    }

    @MainActor
    func testCaptureQueueCancelsAndDiscardsStaleResults() async {
        let initial = expectation(description: "Both captures started")
        initial.expectedFulfillmentCount = 2
        let restarted = expectation(description: "Latest request starts after old slot returns")
        let delivered = expectation(description: "Only latest capture is delivered")
        var pending: [Int: CheckedContinuation<Int?, Never>] = [:]
        var started: [Int] = []
        var values: [Int] = []

        let queue = LayoutHelperCaptureQueue<Int, Int> { key in
            await withCheckedContinuation { continuation in
                pending[key] = continuation
                started.append(key)
                if started.count <= 2 { initial.fulfill() } else { restarted.fulfill() }
            }
        }
        queue.completed = { _, value in
            values.append(value)
            delivered.fulfill()
        }

        queue.replace(with: [1, 2])
        await fulfillment(of: [initial], timeout: 2)
        queue.stop()
        queue.replace(with: [1])
        XCTAssertEqual(queue.activeCount, 2)

        pending.removeValue(forKey: 1)?.resume(returning: 10)
        await fulfillment(of: [restarted], timeout: 2)
        pending.removeValue(forKey: 1)?.resume(returning: 11)
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(values, [11])

        queue.stop()
        for continuation in pending.values { continuation.resume(returning: nil) }
    }

    @MainActor
    func testPanelBackgroundRespectsBlurFootprintAndReduceTransparency() throws {
        let savedBlur = Defaults.footprintBlur.enabled
        let savedAppearance = Defaults.blurAppearance.value
        let savedCloseButton = Defaults.layoutHelperCloseButton.enabled
        defer {
            Defaults.footprintBlur.enabled = savedBlur
            Defaults.blurAppearance.value = savedAppearance
            Defaults.layoutHelperCloseButton.enabled = savedCloseButton
        }

        let notifications = NotificationCenter()
        Defaults.footprintBlur.enabled = false
        Defaults.blurAppearance.value = .dark
        Defaults.layoutHelperCloseButton.enabled = true

        var reduced = false
        let panel = LayoutHelperPanel(notifications: notifications, reduceTransparency: { reduced })
        defer { panel.close() }
        panel.configure(in: CGRect(x: 40, y: 40, width: 640, height: 480),
                        items: [.init(id: 1, title: "First", icon: nil)], offerPermission: false)

        func descendants(of view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants(of: $0) }
        }
        let root = try XCTUnwrap(panel.contentView)
        let solid = try XCTUnwrap(root.subviews.compactMap { $0 as? LayoutHelperSolidBackdrop }.first)
        let blur = try XCTUnwrap(root.subviews.compactMap { $0 as? BlurSurfaceView }.first)
        let closeButton = try XCTUnwrap(descendants(of: root).compactMap { $0 as? LayoutHelperCloseButton }.first)
        let closeBlur = try XCTUnwrap(closeButton.superview?.subviews.compactMap { $0 as? BlurSurfaceView }.first)

        XCTAssertFalse(panel.usesBlur)
        XCTAssertFalse(solid.isHidden)
        XCTAssertTrue(blur.isHidden)
        XCTAssertNil(panel.appearance)
        XCTAssertTrue(closeButton.drawsSolidBackground)
        XCTAssertTrue(closeBlur.isHidden)

        Defaults.footprintBlur.enabled = true
        notifications.post(name: .blurStyleChanged, object: nil)
        XCTAssertTrue(panel.usesBlur)
        XCTAssertTrue(solid.isHidden)
        XCTAssertFalse(blur.isHidden)
        XCTAssertEqual(panel.appearance?.name, .darkAqua)
        XCTAssertFalse(closeButton.drawsSolidBackground)
        XCTAssertFalse(closeBlur.isHidden)

        reduced = true
        panel.updateAppearance()
        XCTAssertFalse(panel.usesBlur)
        XCTAssertFalse(solid.isHidden)
        XCTAssertTrue(blur.isHidden)
        XCTAssertNil(panel.appearance)
        XCTAssertTrue(closeButton.drawsSolidBackground)
        XCTAssertTrue(closeBlur.isHidden)
    }
}
