/// WindowSwitcherModel.swift

import Carbon.HIToolbox
import Cocoa

/// The order in which windows were last used, for the switcher's list.
struct RecentWindows<ID: Hashable> {
    private var stamps: [ID: Int] = [:]
    private var clock = 0

    mutating func focus(_ window: ID) {
        clock += 1
        stamps[window] = clock
    }

    /// The present windows, most recently used first. Windows never seen focused follow in the order
    /// given, which is front to back, so a window used before Rectangle started keeps its place.
    func ordered(_ present: [ID]) -> [ID] {
        let known = present.filter { stamps[$0] != nil }.sorted { stamps[$0]! > stamps[$1]! }
        return known + present.filter { stamps[$0] == nil }
    }

    /// Drops windows that no longer exist, so the record does not grow with every window ever opened.
    mutating func keep(only present: Set<ID>) {
        stamps = stamps.filter { present.contains($0.key) }
    }
}

/// One entry in the switcher: a single window, or windows tiled together shown as one.
/// The first member is the one to focus: the member used last.
struct SwitcherEntry<ID: Hashable>: Equatable {
    let members: [ID]
}

/// The switcher's entries for windows listed most recently used first. A group with at least two
/// listed members becomes one entry, standing where its most recently used member stands.
func switcherEntries<ID: Hashable>(_ recent: [ID], groups: [Set<ID>]) -> [SwitcherEntry<ID>] {
    var taken = Set<ID>()
    var entries: [SwitcherEntry<ID>] = []
    for window in recent where !taken.contains(window) {
        let group = groups.first { $0.contains(window) } ?? []
        let members = recent.filter { group.contains($0) && !taken.contains($0) }
        let entry = members.count >= 2 ? members : [window]
        taken.formUnion(entry)
        entries.append(SwitcherEntry(members: entry))
    }
    return entries
}

/// The windows a tile inside an opened group draws: the whole group, so each member keeps its size and
/// place, with `member` first, drawn on top.
func memberTile<ID: Equatable>(_ group: [ID], showing member: ID) -> [ID] {
    [member] + group.filter { $0 != member }
}

/// The title of a group entry: its apps' names in member order, each app once.
func switcherGroupTitle(_ appNames: [String]) -> String {
    var seen = Set<String>()
    return appNames.filter { seen.insert($0).inserted }.joined(separator: " + ")
}

/// Fits windows into a thumbnail of at most `box`, keeping where they sit relative to each other.
/// Frames and the returned places use top-left coordinates. Nothing fits a layout without an area.
func fitLayout<ID>(_ windows: [(id: ID, frame: CGRect)], into box: CGSize) -> (size: CGSize, places: [(id: ID, rect: CGRect)]) {
    guard let first = windows.first?.frame else { return (.zero, []) }
    let union = windows.dropFirst().reduce(first) { $0.union($1.frame) }
    guard union.width > 0, union.height > 0, box.width > 0, box.height > 0 else { return (.zero, []) }
    let scale = min(box.width / union.width, box.height / union.height)
    let places = windows.map { window in
        (id: window.id, rect: CGRect(x: (window.frame.minX - union.minX) * scale, y: (window.frame.minY - union.minY) * scale,
                                     width: window.frame.width * scale, height: window.frame.height * scale))
    }
    return (CGSize(width: union.width * scale, height: union.height * scale), places)
}

/// Whether a window's picture is taken again: there is none, it is a few seconds old, or it was taken at
/// another size, as after the window was tiled again, which would show it stretched.
func thumbnailIsDue(captured: (at: Date, size: CGSize)?, size: CGSize, now: Date) -> Bool {
    guard let captured else { return true }
    return now.timeIntervalSince(captured.at) > 3 || captured.size != size
}

/// How many equally sized tiles fit side by side and how many rows fit in `area`, at least one of each.
func switcherGrid(area: CGSize, tile: CGSize, padding: CGFloat, spacing: CGFloat) -> (columns: Int, rows: Int) {
    func fit(_ length: CGFloat, _ size: CGFloat) -> Int { max(1, Int((length - 2 * padding + spacing) / (size + spacing))) }
    return (fit(area.width, tile.width), fit(area.height, tile.height))
}

/// Where a tile's app icons go: side by side, the row ending on the picture's bottom-right corner, which
/// each icon overlaps by a quarter, and never outside `within`. AppKit coordinates, y up.
func cornerIconFrames(count: Int, picture: CGRect, size: CGFloat, within: CGRect) -> [CGRect] {
    guard count > 0 else { return [] }
    let gap: CGFloat = 2
    let right = min(picture.maxX + size / 4, within.maxX)
    let left = max(right - CGFloat(count) * size - CGFloat(count - 1) * gap, within.minX)
    let bottom = min(max(picture.minY - size / 4, within.minY), within.maxY - size)
    return (0..<count).map { CGRect(x: left + CGFloat($0) * (size + gap), y: bottom, width: size, height: size) }
}

/// What the switcher's keys do. A session starts with a shortcut (Command-Tab for all windows, the
/// recorded one for the front app's windows) and ends when the user picks, cancels or lets go. Enter on
/// a group opens a second level with the group's windows one by one; escape goes back from there.
struct SwitcherKeys {
    enum Mode: Equatable { case all, sameApp }
    enum Direction: Equatable { case left, right, up, down }

    enum Input: Equatable {
        case trigger(Mode, backwards: Bool)
        case move(Direction)
        case pick
        case click(Int)
        case cancel
        case release
        /// Enter on the selected entry, which has this many windows.
        case expand(members: Int)
        /// Q: quit the selected entry's apps; the switcher stays open.
        case quit

        /// Whether a key held down may act again with every repeat: stepping may, everything that ends,
        /// opens or quits must not, or one held Q quits the app after the one chosen too.
        var repeatsWhenHeld: Bool {
            switch self {
            case .trigger, .move: return true
            case .pick, .click, .cancel, .release, .expand, .quit: return false
            }
        }
    }

    enum Outcome: Equatable {
        case started(Mode, selection: Int)
        case selected(Int)
        case picked(Int)
        /// One window of the opened group was picked.
        case pickedMember(Int)
        case expanded(selection: Int)
        /// Back from a group to the full list, on the group.
        case collapsed(selection: Int)
        /// The apps of this entry are to quit.
        case quit(Int)
        case cancelled
        case ignored
    }

    private(set) var mode: Mode?
    private(set) var selection = 0
    /// Where the opened group stands in the full list; nil in the full list.
    private var groupSelection: Int?
    var isActive: Bool { mode != nil }
    var inGroup: Bool { groupSelection != nil }

    /// `count` is the number of entries now shown, in the opened group its windows; `columns` how many
    /// fit in one row. `currentFirst` says the first entry is the window the user is in, so a press starts
    /// on the second; otherwise, for example after clicking the desktop, it starts on the first.
    mutating func handle(_ input: Input, count: Int, columns: Int = 1, currentFirst: Bool = true) -> Outcome {
        guard mode != nil else {
            guard case .trigger(let newMode, let backwards) = input, count > 0 else { return .ignored }
            mode = newMode
            groupSelection = nil
            selection = backwards ? count - 1 : min(currentFirst ? 1 : 0, count - 1)
            return .started(newMode, selection: selection)
        }
        guard count > 0 else { return end(.cancelled) }
        selection = min(selection, count - 1)
        switch input {
        case .expand(let members):
            guard groupSelection == nil, members >= 2 else { return .ignored }
            groupSelection = selection
            selection = 0  // the member used last
            return .expanded(selection: 0)
        case .quit:
            return .quit(selection)
        case .cancel where groupSelection != nil:
            selection = groupSelection!
            groupSelection = nil
            return .collapsed(selection: selection)
        case .trigger(_, let backwards):
            selection = (selection + (backwards ? count - 1 : 1)) % count
            return .selected(selection)
        case .move(let direction):
            let step = [Direction.left: -1, .right: 1, .up: -max(1, columns), .down: max(1, columns)][direction]!
            if (0..<count).contains(selection + step) { selection += step }
            return .selected(selection)
        case .click(let index):
            return (0..<count).contains(index) ? end(picked(index)) : .ignored
        case .pick, .release:
            return end(picked(selection))
        case .cancel:
            return end(.cancelled)
        }
    }

    /// Entries at these indices of `count` went away, for example because their app quit. The selection
    /// stays on its entry, or moves to the one after it when it went away itself.
    mutating func remove(_ removed: [Int], from count: Int) {
        let kept = (0..<count).filter { !removed.contains($0) }
        selection = max(0, min(kept.filter { $0 < selection }.count, kept.count - 1))
    }

    /// `added` entries were put in front of the full list, which now has `count`. The selection, or the
    /// opened group's place, stays on its entry.
    mutating func insertInFront(_ added: Int, count: Int) {
        if let group = groupSelection {
            groupSelection = min(group + added, count - 1)
        } else {
            selection = min(selection + added, count - 1)
        }
    }

    private func picked(_ index: Int) -> Outcome {
        groupSelection == nil ? .picked(index) : .pickedMember(index)
    }

    private mutating func end(_ outcome: Outcome) -> Outcome {
        mode = nil
        groupSelection = nil
        return outcome
    }
}

/// Apps that did not answer an Accessibility call in time. They are skipped for a while, so one hung
/// app costs one timeout rather than one for every look; the pause doubles while the app stays busy.
struct BusyApps<ID: Hashable> {
    private var until: [ID: Double] = [:]
    private var pause: [ID: Double] = [:]

    mutating func markBusy(_ app: ID, at now: Double) {
        let next = min((pause[app] ?? 1) * 2, 10)
        pause[app] = next
        until[app] = now + next
    }

    mutating func markResponsive(_ app: ID) {
        until[app] = nil
        pause[app] = nil
    }

    func isBusy(_ app: ID, at now: Double) -> Bool {
        (until[app] ?? 0) > now
    }

    /// Whether the switcher leaves the app out. An app with a window on screen is asked again after its
    /// first timeout, so one slow answer cannot hide a window the user can see; a second one means it hangs.
    func skips(_ app: ID, at now: Double, showingWindow: Bool) -> Bool {
        isBusy(app, at: now) && (!showingWindow || pause[app, default: 0] > 2)
    }
}

/// A shortcut that opens the switcher while its modifiers are held. Shift steps backwards, unless the
/// shortcut itself uses shift.
struct SwitcherShortcut: Equatable {
    static let commandTab = SwitcherShortcut(keyCode: kVK_Tab, modifierFlags: UInt(NSEvent.ModifierFlags.command.rawValue))!
    private static let modifierKeys: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    let keyCode: Int64
    /// Command, option, control and shift, in the raw values NSEvent and CGEvent share.
    let modifiers: CGEventFlags

    /// Nil without command, option or control: a shortcut nobody holds cannot keep the switcher open.
    init?(keyCode: Int, modifierFlags: UInt) {
        let modifiers = CGEventFlags(rawValue: UInt64(modifierFlags)).intersection(Self.modifierKeys)
        guard !modifiers.subtracting(.maskShift).isEmpty else { return nil }
        self.keyCode = Int64(keyCode)
        self.modifiers = modifiers
    }

    /// The shortcut a MASShortcutView recorded into the user defaults.
    init?(recorded: [String: Any]?) {
        guard let keyCode = recorded?["keyCode"] as? Int, let flags = recorded?["modifierFlags"] as? UInt else { return nil }
        self.init(keyCode: keyCode, modifierFlags: flags)
    }

    /// Nil when the key press is not this shortcut; otherwise whether it steps backwards.
    func trigger(_ code: Int64, _ flags: CGEventFlags) -> Bool? {
        let pressed = flags.intersection(Self.modifierKeys)
        guard code == keyCode, pressed.subtracting(.maskShift) == modifiers.subtracting(.maskShift),
              !modifiers.contains(.maskShift) || pressed.contains(.maskShift) else { return nil }
        return pressed.contains(.maskShift) && !modifiers.contains(.maskShift)
    }

    /// Whether the modifiers that keep a session open are all still down.
    func isHeld(_ flags: CGEventFlags) -> Bool {
        flags.contains(modifiers.subtracting(.maskShift))
    }
}

/// macOS's own keyboard shortcuts ("symbolic hot keys"), such as Command-Tab for its app switcher. macOS
/// handles them before Rectangle sees the keys, so the switcher turns off those it uses itself.
enum SymbolicHotKeys {
    /// The defaults of the ones a switcher is likely to use, for when the preferences do not list them:
    /// 1 and 2 are Command-Tab and Shift-Command-Tab, 27 is Command-` ("Move focus to next window").
    private static let builtIn: [Int32: (keyCode: Int, modifiers: UInt)] = [
        1: (kVK_Tab, 1_048_576), 2: (kVK_Tab, 1_179_648), 27: (kVK_ANSI_Grave, 1_048_576)
    ]

    /// The ids of macOS's shortcuts on the same keys as `shortcut`, or as its backwards variant with shift.
    /// `preferences` is the AppleSymbolicHotKeys dictionary of com.apple.symbolichotkeys.
    static func matching(_ shortcut: SwitcherShortcut, in preferences: [String: Any]?) -> [Int32] {
        var keys = builtIn
        for (key, value) in preferences ?? [:] {
            guard let id = Int32(key),
                  let parameters = ((value as? [String: Any])?["value"] as? [String: Any])?["parameters"] as? [Int],
                  parameters.count == 3 else { continue }
            keys[id] = (parameters[1], UInt(parameters[2]))
        }
        return keys.filter { _, key in
            guard let other = SwitcherShortcut(keyCode: key.keyCode, modifierFlags: key.modifiers) else { return false }
            return other.keyCode == shortcut.keyCode
                && other.modifiers.subtracting(.maskShift) == shortcut.modifiers.subtracting(.maskShift)
                && (other.modifiers.contains(.maskShift) || !shortcut.modifiers.contains(.maskShift))
        }.keys.sorted()
    }
}
