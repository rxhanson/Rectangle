import Carbon.HIToolbox
import MASShortcut
import XCTest
@testable import Rectangle

final class RecentWindowsTests: XCTestCase {
    func testWindowsComeMostRecentlyUsedFirst() {
        var recent = RecentWindows<String>()
        ["a", "b", "c"].forEach { recent.focus($0) }
        XCTAssertEqual(recent.ordered(["a", "b", "c"]), ["c", "b", "a"])
    }

    func testWindowsNeverFocusedFollowFrontToBack() {
        var recent = RecentWindows<String>()
        recent.focus("b")
        XCTAssertEqual(recent.ordered(["x", "b", "y"]), ["b", "x", "y"])
    }

    func testWindowsThatAreGoneAreLeftOut() {
        var recent = RecentWindows<String>()
        ["a", "b"].forEach { recent.focus($0) }
        XCTAssertEqual(recent.ordered(["a"]), ["a"])
    }

    func testFocusingAgainMovesToTheFront() {
        var recent = RecentWindows<String>()
        ["a", "b", "a"].forEach { recent.focus($0) }
        XCTAssertEqual(recent.ordered(["a", "b"]), ["a", "b"])
    }

    func testKeepOnlyForgetsClosedWindows() {
        var recent = RecentWindows<String>()
        ["a", "b"].forEach { recent.focus($0) }
        recent.keep(only: ["b"])
        XCTAssertEqual(recent.ordered(["a", "b"]), ["b", "a"])
    }
}

final class SwitcherEntriesTests: XCTestCase {
    func testWithoutGroupsEveryWindowIsItsOwnEntry() {
        XCTAssertEqual(switcherEntries(["a", "b", "c"], groups: []).map(\.members), [["a"], ["b"], ["c"]])
    }

    func testAGroupIsOneEntryWhereItsMostRecentMemberStands() {
        let entries = switcherEntries(["a", "b", "c", "d"], groups: [["d", "b"]])
        XCTAssertEqual(entries.map(\.members), [["a"], ["b", "d"], ["c"]])
    }

    func testAGroupWithOneListedMemberIsNoGroup() {
        let entries = switcherEntries(["a", "b"], groups: [["b", "gone"]])
        XCTAssertEqual(entries.map(\.members), [["a"], ["b"]])
    }

    func testTwoGroupsBecomeTwoEntries() {
        let entries = switcherEntries(["a", "b", "c", "d"], groups: [["a", "c"], ["b", "d"]])
        XCTAssertEqual(entries.map(\.members), [["a", "c"], ["b", "d"]])
    }

    func testThreeMembersAreOneEntry() {
        let entries = switcherEntries(["x", "c", "a", "b"], groups: [["a", "b", "c"]])
        XCTAssertEqual(entries.map(\.members), [["x"], ["c", "a", "b"]])
    }

    /// Regression: inside an opened group each window filled its tile, so two quarters looked larger than a half.
    func testAMemberTileDrawsTheWholeGroupWithTheMemberOnTop() {
        XCTAssertEqual(memberTile(["half", "top", "bottom"], showing: "top"), ["top", "half", "bottom"])
        XCTAssertEqual(memberTile(["half", "top"], showing: "half"), ["half", "top"])
    }

    func testGroupTitleJoinsAppNamesOnce() {
        XCTAssertEqual(switcherGroupTitle(["Code", "Brave"]), "Code + Brave")
        XCTAssertEqual(switcherGroupTitle(["Ghostty", "Code", "Ghostty"]), "Ghostty + Code")
    }
}

final class SwitcherLayoutTests: XCTestCase {
    func testTwoHalvesKeepTheirPlacesAndProportions() {
        let fitted = fitLayout([("l", CGRect(x: 1470, y: 30, width: 960, height: 1050)),
                                ("r", CGRect(x: 2430, y: 30, width: 960, height: 1050))],
                               into: CGSize(width: 300, height: 120))
        let scale = 120.0 / 1050
        XCTAssertEqual(fitted.size.height, 120, accuracy: 0.001)
        XCTAssertEqual(fitted.size.width, 1920 * scale, accuracy: 0.001)
        XCTAssertEqual(fitted.places[0].id, "l")
        XCTAssertEqual(fitted.places[0].rect.minX, 0)
        XCTAssertEqual(fitted.places[1].rect.minX, 960 * scale, accuracy: 0.001)
    }

    func testAWideLayoutIsLimitedByTheWidth() {
        let fitted = fitLayout([("w", CGRect(x: 0, y: 0, width: 3440, height: 1410))], into: CGSize(width: 200, height: 120))
        XCTAssertEqual(fitted.size.width, 200, accuracy: 0.001)
        XCTAssertEqual(fitted.size.height, 1410 * 200 / 3440, accuracy: 0.001)
    }

    func testAWindowLowerOnScreenIsDrawnLower() {
        let fitted = fitLayout([("top", CGRect(x: 0, y: 0, width: 100, height: 50)),
                                ("bottom", CGRect(x: 0, y: 50, width: 100, height: 50))],
                               into: CGSize(width: 100, height: 100))
        XCTAssertEqual(fitted.places[1].rect.minY, 50)
    }

    func testAnEmptyOrFlatLayoutFitsNothing() {
        XCTAssertTrue(fitLayout([(id: String, frame: CGRect)](), into: CGSize(width: 100, height: 100)).places.isEmpty)
        XCTAssertTrue(fitLayout([("z", CGRect(x: 0, y: 0, width: 0, height: 10))], into: CGSize(width: 100, height: 100)).places.isEmpty)
    }

    func testTheGridFitsAsManyTilesAsTheAreaHolds() {
        let grid = switcherGrid(area: CGSize(width: 1000, height: 400), tile: CGSize(width: 236, height: 168), padding: 8, spacing: 6)
        XCTAssertEqual(grid.columns, 4)  // 8 + 4 * 236 + 3 * 6 + 8 = 978
        XCTAssertEqual(grid.rows, 2)     // 8 + 2 * 168 + 6 + 8 = 358
    }

    func testTheGridHoldsAtLeastOneTile() {
        let grid = switcherGrid(area: CGSize(width: 100, height: 50), tile: CGSize(width: 236, height: 168), padding: 8, spacing: 6)
        XCTAssertEqual(grid.columns, 1)
        XCTAssertEqual(grid.rows, 1)
    }
}

final class ThumbnailDueTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 1000)
    private let half = CGSize(width: 960, height: 1055)

    func testAWindowWithoutAPictureIsDue() {
        XCTAssertTrue(thumbnailIsDue(captured: nil, size: half, now: now))
    }

    func testARecentPictureAtTheSameSizeIsKept() {
        XCTAssertFalse(thumbnailIsDue(captured: (now.addingTimeInterval(-1), half), size: half, now: now))
    }

    func testAnOldPictureIsDue() {
        XCTAssertTrue(thumbnailIsDue(captured: (now.addingTimeInterval(-4), half), size: half, now: now))
    }

    /// Regression: a window re-tiled to another size kept its old picture, stretched, for three seconds.
    func testARecentPictureAtAnotherSizeIsDue() {
        let twoThirds = CGSize(width: 1280, height: 1055)
        XCTAssertTrue(thumbnailIsDue(captured: (now.addingTimeInterval(-1), half), size: twoThirds, now: now))
    }
}

final class SwitcherKeysTests: XCTestCase {
    private func started(_ count: Int, backwards: Bool = false) -> SwitcherKeys {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: backwards), count: count)
        return keys
    }

    func testFirstPressStartsOnThePreviousWindowAndFurtherPressesWrap() {
        var keys = SwitcherKeys()
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: false), count: 3), .started(.all, selection: 1))
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: false), count: 3), .selected(2))
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: false), count: 3), .selected(0))
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: true), count: 3), .selected(2))
    }

    func testStartingBackwardsSelectsTheLastEntry() {
        var keys = SwitcherKeys()
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: true), count: 4), .started(.all, selection: 3))
    }

    /// After clicking the desktop, the first entry is the previous window: preselecting the second would skip it.
    func testWhenTheFirstEntryIsNotTheCurrentWindowTheFirstPressSelectsIt() {
        var keys = SwitcherKeys()
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: false), count: 3, currentFirst: false), .started(.all, selection: 0))
    }

    func testWithOneWindowTheFirstPressSelectsIt() {
        var keys = SwitcherKeys()
        XCTAssertEqual(keys.handle(.trigger(.sameApp, backwards: false), count: 1), .started(.sameApp, selection: 0))
    }

    func testWithNoWindowsNothingStarts() {
        var keys = SwitcherKeys()
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: false), count: 0), .ignored)
        XCTAssertEqual(keys.handle(.release, count: 0), .ignored)
    }

    func testReleasingPicksAndEnds() {
        var keys = started(3)
        XCTAssertEqual(keys.handle(.release, count: 3), .picked(1))
        XCTAssertEqual(keys.handle(.release, count: 3), .ignored)
    }

    func testEscapeCancelsWithoutPicking() {
        var keys = started(3)
        XCTAssertEqual(keys.handle(.cancel, count: 3), .cancelled)
        XCTAssertEqual(keys.handle(.release, count: 3), .ignored)
    }

    func testArrowsMoveByOneOrARowClampedAndReturnPicks() {
        var keys = started(7)
        XCTAssertEqual(keys.handle(.move(.right), count: 7, columns: 3), .selected(2))
        XCTAssertEqual(keys.handle(.move(.down), count: 7, columns: 3), .selected(5))
        XCTAssertEqual(keys.handle(.move(.down), count: 7, columns: 3), .selected(5))
        XCTAssertEqual(keys.handle(.move(.left), count: 7, columns: 3), .selected(4))
        XCTAssertEqual(keys.handle(.move(.up), count: 7, columns: 3), .selected(1))
        XCTAssertEqual(keys.handle(.pick, count: 7), .picked(1))
    }

    func testAClickPicksTheClickedEntry() {
        var keys = started(3)
        XCTAssertEqual(keys.handle(.click(2), count: 3), .picked(2))
    }

    func testTheOtherShortcutStepsTheOpenSession() {
        var keys = started(3)
        XCTAssertEqual(keys.handle(.trigger(.sameApp, backwards: false), count: 3), .selected(2))
    }

    func testEnterOnAGroupOpensItOnTheMemberUsedLast() {
        var keys = started(4)
        XCTAssertEqual(keys.handle(.expand(members: 3), count: 4), .expanded(selection: 0))
        XCTAssertTrue(keys.inGroup)
        XCTAssertEqual(keys.handle(.trigger(.all, backwards: false), count: 3), .selected(1))
    }

    func testEnterOnASingleWindowOrInsideAGroupDoesNothing() {
        var keys = started(4)
        XCTAssertEqual(keys.handle(.expand(members: 1), count: 4), .ignored)
        XCTAssertFalse(keys.inGroup)
        _ = keys.handle(.expand(members: 2), count: 4)
        XCTAssertEqual(keys.handle(.expand(members: 1), count: 2), .ignored)
    }

    func testEscapeInAGroupGoesBackAndASecondEscapeCloses() {
        var keys = started(4)
        _ = keys.handle(.move(.right), count: 4)
        _ = keys.handle(.expand(members: 2), count: 4)
        _ = keys.handle(.move(.right), count: 2)
        XCTAssertEqual(keys.handle(.cancel, count: 2), .collapsed(selection: 2))
        XCTAssertFalse(keys.inGroup)
        XCTAssertTrue(keys.isActive)
        XCTAssertEqual(keys.handle(.cancel, count: 4), .cancelled)
    }

    func testReleasingOrClickingInAGroupPicksOneOfItsWindows() {
        var keys = started(4)
        _ = keys.handle(.expand(members: 3), count: 4)
        _ = keys.handle(.trigger(.all, backwards: true), count: 3)
        XCTAssertEqual(keys.handle(.release, count: 3), .pickedMember(2))
        XCTAssertFalse(keys.isActive)
        XCTAssertFalse(keys.inGroup)
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        _ = keys.handle(.expand(members: 3), count: 4)
        XCTAssertEqual(keys.handle(.click(1), count: 3), .pickedMember(1))
    }

    func testQuitAsksToQuitTheSelectionAndKeepsTheSwitcherOpen() {
        var keys = SwitcherKeys()
        XCTAssertEqual(keys.handle(.quit, count: 3), .ignored)
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)
        XCTAssertEqual(keys.handle(.quit, count: 3), .quit(1))
        XCTAssertTrue(keys.isActive)
    }

    func testWhenEntriesGoAwayTheSelectionStaysOnTheEntryAfterThem() {
        var keys = started(5)
        _ = keys.handle(.move(.right), count: 5)
        _ = keys.handle(.move(.right), count: 5)  // on entry 3
        // Entries 1 and 3 belonged to the quit app: entry 4 is now at index 2.
        keys.remove([1, 3], from: 5)
        XCTAssertEqual(keys.selection, 2)
        XCTAssertEqual(keys.handle(.release, count: 3), .picked(2))
    }

    func testWhenTheLastEntriesGoAwayTheSelectionMovesToTheNewLast() {
        var keys = started(3, backwards: true)  // on entry 2
        keys.remove([2], from: 3)
        XCTAssertEqual(keys.selection, 1)
    }

    /// A window that appears while the switcher is open, such as a just launched app's first, joins in front.
    func testWhenEntriesJoinInFrontTheSelectionStaysOnItsEntry() {
        var keys = started(3)  // on entry 1
        keys.insertInFront(1, count: 4)
        XCTAssertEqual(keys.selection, 2)
        XCTAssertEqual(keys.handle(.release, count: 4), .picked(2))
    }

    func testWhenEntriesJoinInFrontAnOpenedGroupComesBackToItsPlace() {
        var keys = started(3)  // on entry 1
        _ = keys.handle(.expand(members: 2), count: 3)
        keys.insertInFront(2, count: 5)
        XCTAssertEqual(keys.handle(.cancel, count: 2), .collapsed(selection: 3))
    }

    func testANewSessionStartsInTheFullList() {
        var keys = started(4)
        _ = keys.handle(.expand(members: 2), count: 4)
        _ = keys.handle(.cancel, count: 2)
        _ = keys.handle(.cancel, count: 4)
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        XCTAssertFalse(keys.inGroup)
    }

    func testKeysOtherThanTriggersDoNothingWithoutASession() {
        var keys = SwitcherKeys()
        XCTAssertEqual(keys.handle(.move(.right), count: 3), .ignored)
        XCTAssertEqual(keys.handle(.cancel, count: 3), .ignored)
        XCTAssertEqual(keys.handle(.click(0), count: 3), .ignored)
        XCTAssertFalse(keys.isActive)
    }

    /// A held Q must not quit the next app once the first has quit.
    func testOnlySteppingRepeatsWhileAKeyIsHeld() {
        XCTAssertTrue(SwitcherKeys.Input.trigger(.all, backwards: false).repeatsWhenHeld)
        XCTAssertTrue(SwitcherKeys.Input.move(.right).repeatsWhenHeld)
        XCTAssertFalse(SwitcherKeys.Input.quit.repeatsWhenHeld)
        XCTAssertFalse(SwitcherKeys.Input.cancel.repeatsWhenHeld)
        XCTAssertFalse(SwitcherKeys.Input.expand(members: 0).repeatsWhenHeld)
        XCTAssertFalse(SwitcherKeys.Input.pick.repeatsWhenHeld)
    }
}

final class BusyAppsTests: XCTestCase {
    func testAnAppThatTimedOutIsSkippedForTwoSeconds() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        XCTAssertTrue(busy.isBusy(7, at: 101.9))
        XCTAssertFalse(busy.isBusy(7, at: 102.1))
        XCTAssertFalse(busy.isBusy(8, at: 101))
    }

    func testAnAppThatKeepsTimingOutIsSkippedLongerUpToTenSeconds() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)    // 2 s
        busy.markBusy(7, at: 102.5)  // 4 s
        XCTAssertTrue(busy.isBusy(7, at: 106.4))
        busy.markBusy(7, at: 107)    // 8 s
        busy.markBusy(7, at: 115.5)  // capped at 10 s
        XCTAssertTrue(busy.isBusy(7, at: 125.4))
        XCTAssertFalse(busy.isBusy(7, at: 125.6))
    }

    func testAnAppThatAnswersAgainStartsOver() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        busy.markBusy(7, at: 103)
        busy.markResponsive(7)
        busy.markBusy(7, at: 110)
        XCTAssertFalse(busy.isBusy(7, at: 112.1))
    }

    /// One timeout from a look at windows hid an app's window on screen from the switcher until it was
    /// clicked.
    func testABusyAppWithAWindowOnScreenIsStillAsked() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        XCTAssertFalse(busy.skips(7, at: 101, showingWindow: true))
        XCTAssertTrue(busy.skips(7, at: 101, showingWindow: false))
        XCTAssertFalse(busy.skips(7, at: 102.1, showingWindow: false))
    }

    func testAVisibleAppThatTimesOutAgainIsSkippedLikeAnyOther() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        busy.markBusy(7, at: 101)
        XCTAssertTrue(busy.skips(7, at: 102, showingWindow: true))
        busy.markResponsive(7)
        busy.markBusy(7, at: 110)
        XCTAssertFalse(busy.skips(7, at: 111, showingWindow: true))
    }
}

final class BusyAppListTests: XCTestCase {
    /// A launching app fails or times out on Accessibility calls until it is ready; skipping it then hid
    /// its first window.
    func testAnAppThatJustLaunchedIsNotSkipped() {
        let list = BusyAppList()
        list.record(7, .cannotComplete, launched: Date(timeIntervalSinceNow: -1))
        XCTAssertFalse(list.skips(7, showingWindow: false))
    }

    func testAnAppThatTimesOutLongAfterItsLaunchIsSkipped() {
        let list = BusyAppList()
        list.record(7, .cannotComplete, launched: Date(timeIntervalSinceNow: -60))
        list.record(8, .cannotComplete, launched: nil)
        XCTAssertTrue(list.skips(7, showingWindow: false))
        XCTAssertTrue(list.skips(8, showingWindow: false))
    }
}

final class SwitcherShortcutTests: XCTestCase {
    private let command = UInt(NSEvent.ModifierFlags.command.rawValue)
    private let option = UInt(NSEvent.ModifierFlags.option.rawValue)
    private let shift = UInt(NSEvent.ModifierFlags.shift.rawValue)
    private var commandTab: SwitcherShortcut { .commandTab }

    func testCommandTabTriggersForwardsAndWithShiftBackwards() {
        XCTAssertEqual(commandTab.trigger(Int64(kVK_Tab), [.maskCommand]), false)
        XCTAssertEqual(commandTab.trigger(Int64(kVK_Tab), [.maskCommand, .maskShift]), true)
    }

    func testOtherModifiersOrKeysDoNotTrigger() {
        XCTAssertNil(commandTab.trigger(Int64(kVK_Tab), [.maskCommand, .maskControl]))
        XCTAssertNil(commandTab.trigger(Int64(kVK_Tab), [.maskAlternate]))
        XCTAssertNil(commandTab.trigger(Int64(kVK_ANSI_Q), [.maskCommand]))
    }

    func testFlagsThatAreNoModifierKeysDoNotMatter() {
        XCTAssertEqual(commandTab.trigger(Int64(kVK_Tab), [.maskCommand, .maskAlphaShift, .maskNonCoalesced]), false)
    }

    func testARecordedShortcutWithShiftNeedsShiftAndCannotStepBackwards() {
        let shortcut = SwitcherShortcut(keyCode: kVK_ANSI_X, modifierFlags: option | shift)
        XCTAssertEqual(shortcut?.trigger(Int64(kVK_ANSI_X), [.maskAlternate, .maskShift]), false)
        XCTAssertNil(shortcut?.trigger(Int64(kVK_ANSI_X), [.maskAlternate]))
    }

    func testAShortcutWithoutCommandOptionOrControlCannotBeHeld() {
        XCTAssertNil(SwitcherShortcut(keyCode: kVK_ANSI_X, modifierFlags: shift))
        XCTAssertNil(SwitcherShortcut(keyCode: kVK_ANSI_X, modifierFlags: 0))
    }

    func testTheSessionLastsWhileAllItsModifiersAreHeld() {
        let shortcut = SwitcherShortcut(keyCode: kVK_ANSI_Grave, modifierFlags: command | option)!
        XCTAssertTrue(shortcut.isHeld([.maskCommand, .maskAlternate, .maskShift]))
        XCTAssertFalse(shortcut.isHeld([.maskCommand]))
    }

    func testItReadsTheRecordedShortcutFromItsDefaultsDictionary() {
        let shortcut = SwitcherShortcut(recorded: ["keyCode": kVK_ANSI_Grave, "modifierFlags": command])
        XCTAssertEqual(shortcut, SwitcherShortcut(keyCode: kVK_ANSI_Grave, modifierFlags: command))
        XCTAssertNil(SwitcherShortcut(recorded: nil))
    }
}

final class SymbolicHotKeysTests: XCTestCase {
    private let command = 1_048_576
    private let option = 524_288

    private func entry(_ keyCode: Int, _ modifiers: Int, enabled: Bool = true) -> [String: Any] {
        ["enabled": enabled, "value": ["parameters": [65535, keyCode, modifiers], "type": "standard"]]
    }

    func testCommandTabIsMacOSsAppSwitcherBothWays() {
        XCTAssertEqual(SymbolicHotKeys.matching(.commandTab, in: nil), [1, 2])
    }

    /// Command-< on a German keyboard is the key code of Command-`, macOS's "Move focus to next window".
    func testCommandGraveIsMacOSsNextWindowShortcutWhenUnchanged() {
        let shortcut = SwitcherShortcut(keyCode: kVK_ANSI_Grave, modifierFlags: UInt(command))!
        XCTAssertEqual(SymbolicHotKeys.matching(shortcut, in: [:]), [27])
    }

    func testAShortcutTheUserMovedElsewhereNoLongerMatches() {
        let shortcut = SwitcherShortcut(keyCode: kVK_ANSI_Grave, modifierFlags: UInt(command))!
        XCTAssertEqual(SymbolicHotKeys.matching(shortcut, in: ["27": entry(kVK_ANSI_Grave, command | option)]), [])
    }

    func testAnyOtherMacOSShortcutWithTheSameKeysMatches() {
        let shortcut = SwitcherShortcut(keyCode: kVK_ANSI_X, modifierFlags: UInt(option))!
        XCTAssertEqual(SymbolicHotKeys.matching(shortcut, in: ["60": entry(kVK_ANSI_X, option), "61": entry(kVK_ANSI_Y, option)]), [60])
    }

    func testAShortcutUsedByNothingMatchesNothing() {
        let shortcut = SwitcherShortcut(keyCode: kVK_ANSI_X, modifierFlags: UInt(option))!
        XCTAssertEqual(SymbolicHotKeys.matching(shortcut, in: nil), [])
    }
}

final class WindowSwitcherSettingTests: XCTestCase {
    func testTheToggleIsOffByDefaultPersistsAndExports() throws {
        let setting = Defaults.windowSwitcher
        let savedValue = setting.enabled
        let savedObject = UserDefaults.standard.object(forKey: setting.key)
        defer {
            setting.enabled = savedValue
            UserDefaults.standard.set(savedObject, forKey: setting.key)
        }

        setting.enabled = false
        let model = BehaviorSettingsViewModel()
        XCTAssertFalse(model.windowSwitcher)
        model.windowSwitcher = true
        XCTAssertTrue(BehaviorSettingsViewModel().windowSwitcher)

        let json = try XCTUnwrap(Defaults.encoded())
        let config = try XCTUnwrap(Defaults.convert(jsonString: json))
        XCTAssertEqual(try XCTUnwrap(config.defaults["windowSwitcher"]).bool, true)
    }

    /// The export left the front-app shortcut out, so an imported setup came back without it.
    func testTheFrontAppShortcutExportsAndImports() throws {
        let key = WindowSwitcher.sameAppShortcutKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let transformer = try XCTUnwrap(ValueTransformer(forName: NSValueTransformerName(rawValue: MASDictionaryTransformerName)))
        let shortcut = MASShortcut(keyCode: kVK_ANSI_Grave, modifierFlags: .option)
        UserDefaults.standard.set(transformer.reverseTransformedValue(shortcut), forKey: key)

        let json = try XCTUnwrap(Defaults.encoded())
        XCTAssertEqual(try XCTUnwrap(Defaults.convert(jsonString: json)?.shortcuts[key]).keyCode, kVK_ANSI_Grave)

        UserDefaults.standard.removeObject(forKey: key)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-shortcut-\(UUID()).json")
        try json.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        Defaults.load(fileUrl: file, notificationCenter: NotificationCenter())
        let imported = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: key))
        XCTAssertEqual((transformer.transformedValue(imported) as? MASShortcut)?.keyCode, kVK_ANSI_Grave)
    }
}

final class SwitcherTileViewTests: XCTestCase {
    /// A fade from the icon to the arriving screenshot stretched the icon to the window's shape on the way.
    func testAPictureReplacesTheIconWithoutAnimating() {
        let entry = SwitcherPanelEntry(title: "Calculator", icons: [],
                                       windows: [(number: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 300), pictured: true, icon: nil)])
        let tile = SwitcherTileView(entry: entry)
        let window = NSWindow(contentRect: tile.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = tile
        CATransaction.flush()
        func layers(in layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(layers) }
        // The members are the layers inside the flipped picture area.
        let members = layers(in: tile.layer!).filter { $0.superlayer?.isGeometryFlipped == true }
        XCTAssertFalse(members.isEmpty)
        for member in members {
            member.contents = NSImage(named: NSImage.cautionName)
            CATransaction.flush()
            XCTAssertNil(member.animationKeys())
        }
    }
}

final class CornerIconTests: XCTestCase {
    private let picture = CGRect(x: 8, y: 20, width: 220, height: 124)
    private let tile = CGRect(x: 0, y: 0, width: 236, height: 160)

    func testOneIconOverlapsThePicturesBottomRightCornerInsideTheTile() {
        let frames = cornerIconFrames(count: 1, picture: picture, size: 44, within: tile)
        XCTAssertEqual(frames.count, 1)
        XCTAssertTrue(frames[0].contains(CGPoint(x: picture.maxX - 1, y: picture.minY + 1)))
        XCTAssertTrue(tile.contains(frames[0]))
    }

    func testAGroupsIconsSitSideBySideEndingAtTheCorner() {
        let frames = cornerIconFrames(count: 3, picture: picture, size: 44, within: tile)
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(frames.map(\.minX), frames.map(\.minX).sorted())
        for (left, right) in zip(frames, frames.dropFirst()) { XCTAssertLessThanOrEqual(left.maxX, right.minX) }
        XCTAssertEqual(frames.last, cornerIconFrames(count: 1, picture: picture, size: 44, within: tile).first)
    }

    func testIconsNeverLeaveTheTileForASmallPicture() {
        let small = CGRect(x: 100, y: 60, width: 30, height: 30)
        for frame in cornerIconFrames(count: 4, picture: small, size: 44, within: tile) {
            XCTAssertTrue(tile.contains(frame))
        }
    }
}

final class SwitcherPanelTitleTests: XCTestCase {
    func testOnlyTheSelectedEntrysTitleIsShown() {
        let panel = SwitcherPanel()
        let entries = ["Mail", "Notes"].enumerated().map { index, title in
            SwitcherPanelEntry(title: title, icons: [], windows: [(number: CGWindowID(index + 1), frame: CGRect(x: 0, y: 0, width: 400, height: 300), pictured: false, icon: nil)])
        }
        panel.arrange(entries, columns: 2, on: CGMainDisplayID())
        panel.select(1)
        XCTAssertEqual(panel.selectedTitle, "Notes")
        panel.select(0)
        XCTAssertEqual(panel.selectedTitle, "Mail")
    }
}
