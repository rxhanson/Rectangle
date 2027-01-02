import XCTest
@testable import Rectangle

final class RaiseTiledWindowsTests: XCTestCase {
    private let left = CGRect(x: 0, y: 25, width: 960, height: 1055)
    private let right = CGRect(x: 960, y: 25, width: 960, height: 1055)
    private let topRight = CGRect(x: 960, y: 25, width: 960, height: 527)
    private let bottomRight = CGRect(x: 960, y: 552, width: 960, height: 528)

    /// Windows tiled one after another; each tile goes in front, like a window Rectangle just placed.
    private struct Desk {
        var tiles: [(id: CGWindowID, frame: CGRect)] = []  // front to back
        var groups: [Set<CGWindowID>] = []
        var tolerance: CGFloat = 2

        mutating func tile(_ id: CGWindowID, _ frame: CGRect) {
            tiles.removeAll { $0.id == id }
            groups = TiledWindowGroup.join(id, at: frame, tiles: tiles, groups: groups, tolerance: tolerance)
            tiles.insert((id, frame), at: 0)
        }

        mutating func focus(_ id: CGWindowID) {
            guard let index = tiles.firstIndex(where: { $0.id == id }) else { return }
            tiles.insert(tiles.remove(at: index), at: 0)
        }

        /// Tiled while the setting was off: on its tile, but in no group.
        mutating func place(_ id: CGWindowID, _ frame: CGRect) {
            tiles.insert((id, frame), at: 0)
        }

        /// Moved by hand, closed or minimized: no longer at its tile.
        mutating func takeAway(_ id: CGWindowID) {
            tiles.removeAll { $0.id == id }
        }

        func partners(of id: CGWindowID) -> Set<CGWindowID> {
            Set(TiledWindowGroup.partners(of: id, groups: groups, tiles: tiles.map(\.id)))
        }
    }

    func testTwoHalvesTiledTogetherArePartners() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, right)
        XCTAssertEqual(desk.partners(of: 1), [2])
        XCTAssertEqual(desk.partners(of: 2), [1])
    }

    func testASecondPairOnTheSameTilesKeepsTheFirstPair() {
        var desk = Desk()
        desk.tile(1, left)   // A
        desk.tile(2, right)  // B
        desk.tile(3, left)   // C lands on A's spot, so it does not join A and B
        XCTAssertEqual(desk.partners(of: 3), [])
        desk.tile(4, right)  // D lands on B's spot and pairs with C, which is free
        XCTAssertEqual(desk.partners(of: 1), [2])
        XCTAssertEqual(desk.partners(of: 2), [1])
        XCTAssertEqual(desk.partners(of: 3), [4])
        XCTAssertEqual(desk.partners(of: 4), [3])
    }

    func testAFreeWindowBehindAGroupMemberStillPairs() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, right)
        desk.tile(3, left)
        desk.focus(1)  // A is now in front of C on the left
        desk.tile(4, right)
        XCTAssertEqual(desk.partners(of: 4), [3])
        XCTAssertEqual(desk.partners(of: 1), [2])
    }

    func testAWindowFillingAnEmptySpotNextToAGroupJoinsIt() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, topRight)
        desk.tile(3, bottomRight)
        XCTAssertEqual(desk.partners(of: 1), [2, 3])
        XCTAssertEqual(desk.partners(of: 3), [1, 2])
    }

    func testOnlyAMemberOfTheGroupOnTheSameSpotKeepsAWindowOut() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, topRight)
        desk.place(9, bottomRight)  // in no group
        desk.tile(3, bottomRight)
        XCTAssertEqual(desk.partners(of: 3), [1, 2])
    }

    func testTilingAWindowAgainPairsItAnew() {
        var desk = Desk()
        desk.tile(1, left)   // A
        desk.tile(2, right)  // B
        desk.tile(3, left)   // C, in front of A
        desk.tile(2, right)  // B again: it leaves A and pairs with C, the window in front
        XCTAssertEqual(desk.partners(of: 2), [3])
        XCTAssertEqual(desk.partners(of: 1), [])
    }

    func testTilingAMemberAgainOnItsOwnSpotKeepsTheGroup() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, topRight)
        desk.tile(3, bottomRight)
        desk.tile(2, topRight)  // a repeated shortcut, or an animated move recorded twice
        XCTAssertEqual(desk.partners(of: 1), [2, 3])
    }

    func testMaximizingAMemberEndsThePair() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, right)
        desk.tile(1, CGRect(x: 0, y: 25, width: 1920, height: 1055))
        XCTAssertEqual(desk.partners(of: 1), [])
        XCTAssertEqual(desk.partners(of: 2), [])
    }

    func testAMemberNoLongerAtItsTileIsNotRaised() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, right)
        desk.takeAway(2)
        XCTAssertEqual(desk.partners(of: 1), [])
    }

    func testAQuitWindowStillNamesItsPartner() {
        var desk = Desk()
        desk.tile(1, left)   // Brave
        desk.tile(2, right)  // Dispatch
        desk.takeAway(2)     // Dispatch quits: its partner should get the focus
        XCTAssertEqual(desk.partners(of: 2), [1])
    }

    func testWindowsClosingWhileAnAppQuitsDoNotChangeTheWindowTheUserWasIn() {
        let start = Date()
        var focus = LastFocus(1, at: start)
        focus.focus(2, onScreen: [2, 3], at: start + 0.1)  // window 1 closed, the focus moved on
        focus.focus(3, onScreen: [3], at: start + 0.2)     // and again
        XCTAssertEqual(focus.atQuit(start + 0.3), 1)
    }

    func testAWindowTheUserSwitchedToCounts() {
        let start = Date()
        var focus = LastFocus(1, at: start)
        focus.focus(2, onScreen: [1, 2], at: start + 0.1)
        XCTAssertEqual(focus.atQuit(start + 0.2), 2)
    }

    func testAWindowTheFocusMovedToAfterACloseCountsOnceTheUserStays() {
        let start = Date()
        var focus = LastFocus(1, at: start)
        focus.focus(2, onScreen: [2], at: start + 0.1)  // window 1 closed with Cmd-W
        XCTAssertEqual(focus.atQuit(start + 10), 2)
    }

    func testWindowsTouchingOnlyAtACornerDoNotPair() {
        var desk = Desk()
        desk.tile(1, left)
        desk.tile(2, CGRect(x: 960, y: 1080, width: 400, height: 300))
        XCTAssertEqual(desk.partners(of: 1), [])
    }

    func testTheGapBetweenTilesCountsAsTouching() {
        let gapped = CGRect(x: 970, y: 25, width: 950, height: 1055)
        var wide = Desk(tolerance: 12)
        wide.tile(1, left)
        wide.tile(2, gapped)
        XCTAssertEqual(wide.partners(of: 1), [2])
        var narrow = Desk()
        narrow.tile(1, left)
        narrow.tile(2, gapped)
        XCTAssertEqual(narrow.partners(of: 1), [])
    }

    func testATileAFewPointsShortStillTouches() {
        var desk = Desk(tolerance: 20)
        desk.tile(1, CGRect(x: 0, y: 25, width: 953, height: 1055))  // a terminal that resizes in whole characters
        desk.tile(2, right)
        XCTAssertEqual(desk.partners(of: 1), [2])
    }

    func testOnlyWindowsStillWhereRectangleTiledThemCount() {
        let windows = [
            WindowInfo(id: 1, level: 0, frame: left, pid: 10, processName: nil),
            WindowInfo(id: 2, level: 0, frame: CGRect(x: 900, y: 25, width: 960, height: 1055), pid: 11, processName: nil),  // moved by hand
            WindowInfo(id: 4, level: 3, frame: bottomRight, pid: 13, processName: nil),  // a floating panel
            WindowInfo(id: 5, level: 0, frame: bottomRight, pid: 14, processName: nil),  // never tiled by Rectangle
            WindowInfo(id: 6, level: 0, frame: right.insetBy(dx: 1, dy: 1), pid: 15, processName: nil),
        ]
        let recorded: [CGWindowID: RectangleAction] = [
            1: RectangleAction(action: .leftHalf, rect: left),
            2: RectangleAction(action: .rightHalf, rect: right),
            4: RectangleAction(action: .bottomRight, rect: bottomRight),
            6: RectangleAction(action: .rightHalf, rect: right),
        ]
        XCTAssertEqual(TiledWindowGroup.tiled(windows, recorded: recorded).map(\.id), [1, 6])
    }

    func testOnlyTilesOnTheGivenDisplayCount() {
        let secondDisplay = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let tiles = [
            WindowInfo(id: 1, level: 0, frame: left, pid: 10, processName: nil),
            WindowInfo(id: 2, level: 0, frame: left.offsetBy(dx: 1920, dy: 0), pid: 11, processName: nil),
        ]
        XCTAssertEqual(TiledWindowGroup.on(display: secondDisplay, tiles).map(\.id), [2])
    }

    func testAPartnerIsRaisedOnlyWhenAnotherWindowLiesOverIt() {
        let mail = CGRect(x: 1200, y: 200, width: 600, height: 400)
        let windows = [
            WindowInfo(id: 1, level: 0, frame: left, pid: 10, processName: nil),
            WindowInfo(id: 9, level: 0, frame: mail, pid: 19, processName: nil),
            WindowInfo(id: 2, level: 0, frame: right, pid: 11, processName: nil),
        ]
        XCTAssertEqual(TiledWindowGroup.covered([2], focused: 1, windows: windows), [2])

        let mailBehind = [windows[0], windows[2], windows[1]]
        XCTAssertEqual(TiledWindowGroup.covered([2], focused: 1, windows: mailBehind), [])
    }

    func testSwitchingToAnAppDoesNotBuryItsOwnWindowsUnderAPartner() {
        let terminalTiled = WindowInfo(id: 1, level: 0, frame: left, pid: 10, processName: nil)  // tiled with Safari
        let terminalOther = WindowInfo(id: 3, level: 0, frame: CGRect(x: 1100, y: 100, width: 700, height: 500), pid: 10, processName: nil)
        let mail = WindowInfo(id: 9, level: 0, frame: CGRect(x: 1200, y: 600, width: 600, height: 400), pid: 19, processName: nil)
        let safari = WindowInfo(id: 2, level: 0, frame: right, pid: 11, processName: nil)

        // Cmd-Tab to Terminal brings both its windows in front of every other app: Safari stays behind them.
        let cmdTab = [terminalTiled, terminalOther, mail, safari]
        XCTAssertEqual(TiledWindowGroup.covered([2], focused: 1, windows: cmdTab, appSwitch: true), [])
        // Picking the tiled Terminal window itself, with Cmd-`, brings Safari forward.
        XCTAssertEqual(TiledWindowGroup.covered([2], focused: 1, windows: cmdTab), [2])
        // A click brings only the clicked window forward; the other Terminal window is no reason to wait.
        let click = [terminalTiled, mail, terminalOther, safari]
        XCTAssertEqual(TiledWindowGroup.covered([2], focused: 1, windows: click, appSwitch: true), [2])
    }

    func testAPartnerRaisedOnCmdTabDoesNotLetTheSecondLookBuryTheApp() {
        let terminalTiled = WindowInfo(id: 1, level: 0, frame: left, pid: 10, processName: nil)
        let terminalOther = WindowInfo(id: 3, level: 0, frame: topRight.insetBy(dx: 50, dy: 50), pid: 10, processName: nil)
        let mail = WindowInfo(id: 9, level: 0, frame: bottomRight.insetBy(dx: 50, dy: 50), pid: 19, processName: nil)
        let safariTop = WindowInfo(id: 2, level: 0, frame: topRight, pid: 11, processName: nil)
        let safariBottom = WindowInfo(id: 4, level: 0, frame: bottomRight, pid: 11, processName: nil)
        // The first look raised the bottom Safari window over Mail and left the top one under Terminal.
        let afterFirstLook = [terminalTiled, safariBottom, terminalOther, mail, safariTop]
        XCTAssertEqual(TiledWindowGroup.covered([2, 4], focused: 1, windows: afterFirstLook, appSwitch: true), [])
    }

    func testWindowsThatDoNotHideAPartnerAreIgnored() {
        let windows = [
            WindowInfo(id: 1, level: 0, frame: left.insetBy(dx: -1, dy: 0), pid: 10, processName: nil),  // the focused tile, a point wider
            WindowInfo(id: 3, level: 0, frame: topRight, pid: 12, processName: nil),  // another member of the group
            WindowInfo(id: 7, level: 3, frame: right, pid: 17, processName: nil),  // a floating panel
            WindowInfo(id: 8, level: 0, frame: right, pid: 18, processName: nil, alpha: 0),  // an invisible window
            WindowInfo(id: 9, level: 0, frame: CGRect(x: 959, y: 600, width: 2, height: 100), pid: 19, processName: nil),  // touches the edge
            WindowInfo(id: 2, level: 0, frame: right, pid: 11, processName: nil),
        ]
        XCTAssertEqual(TiledWindowGroup.covered([3, 2], focused: 1, windows: windows), [])
    }

    func testRaiseTogetherTogglePersistsAndExports() throws {
        let setting = Defaults.raiseTiledWindowsTogether
        let savedValue = setting.enabled
        let savedObject = UserDefaults.standard.object(forKey: setting.key)
        defer {
            setting.enabled = savedValue
            UserDefaults.standard.set(savedObject, forKey: setting.key)
        }

        setting.enabled = false
        let model = BehaviorSettingsViewModel()
        XCTAssertFalse(model.raiseTiledWindowsTogether)
        model.raiseTiledWindowsTogether = true
        XCTAssertTrue(BehaviorSettingsViewModel().raiseTiledWindowsTogether)

        let json = try XCTUnwrap(Defaults.encoded())
        let config = try XCTUnwrap(Defaults.convert(jsonString: json))
        XCTAssertEqual(try XCTUnwrap(config.defaults["raiseTiledWindowsTogether"]).bool, true)
    }
}
