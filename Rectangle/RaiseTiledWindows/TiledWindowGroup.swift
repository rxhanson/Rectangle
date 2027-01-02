import Cocoa

/// Windows Rectangle tiled next to each other: which belong together, and which need bringing forward.
enum TiledWindowGroup {
    /// The windows still where Rectangle tiled them, in the order given: at the normal window level and at
    /// the frame Rectangle last gave them.
    static func tiled(_ windows: [WindowInfo], recorded: [CGWindowID: RectangleAction]) -> [WindowInfo] {
        windows.filter { info in
            info.level == 0 && recorded[info.id].map { sameTile($0.rect, info.frame) } ?? false
        }
    }

    /// The tiles whose centre is on `display`, given in the window server's coordinates.
    static func on(display: CGRect, _ tiles: [WindowInfo]) -> [(id: CGWindowID, frame: CGRect)] {
        tiles.filter { display.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }.map { ($0.id, $0.frame) }
    }

    /// The groups after Rectangle tiled `window` at `frame`. `tiles` are the other tiled windows on that
    /// display, front to back. The window leaves its old group, then pairs with the windows next to it,
    /// taking the frontmost one it may pair with on each spot:
    /// - a window in a group: the tiled window joins that group, unless it landed on a spot a member of
    ///   the group holds. Then it is building another layout on the same tiles and leaves that group alone.
    /// - a window in no group: the two pair up.
    static func join(_ window: CGWindowID, at frame: CGRect, tiles: [(id: CGWindowID, frame: CGRect)],
                     groups: [Set<CGWindowID>], tolerance: CGFloat) -> [Set<CGWindowID>] {
        var groups = groups.map { $0.subtracting([window]) }.filter { $0.count > 1 }
        var joined: Set<CGWindowID> = [window]
        var decided = [CGRect]()  // spots whose window is already chosen
        for tile in tiles where tile.id != window && adjacent(frame, tile.frame, tolerance: tolerance) {
            guard !decided.contains(where: { sameSpot($0, tile.frame) }) else { continue }
            if !joined.contains(tile.id), let index = groups.firstIndex(where: { $0.contains(tile.id) }) {
                let holdsMySpot = tiles.contains { groups[index].contains($0.id) && sameSpot($0.frame, frame) }
                if holdsMySpot { continue }
                joined.formUnion(groups.remove(at: index))
            } else {
                joined.insert(tile.id)
            }
            decided.append(tile.frame)
        }
        return joined.count > 1 ? groups + [joined] : groups
    }

    /// The members of `window`'s group among `tiles`, the tiled windows on screen, in their order.
    static func partners(of window: CGWindowID, groups: [Set<CGWindowID>], tiles: [CGWindowID]) -> [CGWindowID] {
        guard let group = groups.first(where: { $0.contains(window) }) else { return [] }
        return tiles.filter { $0 != window && group.contains($0) }
    }

    /// Two tiles cover the same place; tiles next to each other, or overlapping by rounding, do not.
    static func sameSpot(_ a: CGRect, _ b: CGRect) -> Bool {
        a.insetBy(dx: 2, dy: 2).intersects(b)
    }

    /// Of `partners`, those that a visible window outside the group lies over; the others need no raise.
    /// `windows` are the windows on screen, front to back, the focused one first.
    /// `appSwitch`: the user switched to the focused window's app, which brings its windows in front of
    /// every other app's. A partner under one of those stays put, so it does not bury them again.
    static func covered(_ partners: [CGWindowID], focused: CGWindowID, windows: [WindowInfo], appSwitch: Bool = false) -> [CGWindowID] {
        let group = Set(partners + [focused])
        let visible = windows.filter { $0.level == 0 && $0.alpha > 0 }
        let app = visible.first { $0.id == focused }?.pid
        // Partners already raised in front of the app's windows do not end the app's run.
        let broughtForward = appSwitch ? Set(visible.filter { !group.contains($0.id) || $0.pid == app }
            .prefix { $0.pid == app }.map(\.id)) : []
        return partners.filter { id in
            guard let index = visible.firstIndex(where: { $0.id == id }) else { return false }
            // A neighbour that only touches the edge, or overlaps it by rounding, does not cover it.
            let above = visible[..<index].filter { !group.contains($0.id) && sameSpot(visible[index].frame, $0.frame) }
            return !above.isEmpty && !above.contains { broughtForward.contains($0.id) }
        }
    }

    /// Two frames touch along an edge, with at most `tolerance` between them, and overlap along it:
    /// touching only at a corner does not count.
    static func adjacent(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        let sideBySide = (abs(a.maxX - b.minX) <= tolerance || abs(b.maxX - a.minX) <= tolerance)
            && min(a.maxY, b.maxY) - max(a.minY, b.minY) > tolerance
        let stacked = (abs(a.maxY - b.minY) <= tolerance || abs(b.maxY - a.minY) <= tolerance)
            && min(a.maxX, b.maxX) - max(a.minX, b.minX) > tolerance
        return sideBySide || stacked
    }

    /// Two frames are the same tile, allowing for the rounding in frames the window server reports.
    static func sameTile(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }
}

/// The window an app had focused, so that when the app quits, the partner of that window can take over.
/// Apps that close their windows one by one while quitting move the focus each time; those moves don't count.
struct LastFocus {
    /// How soon after a window closed a quit still counts as closing the app's windows.
    private static let closing: TimeInterval = 2
    private var window: CGWindowID
    private var closed: CGWindowID?
    private var at: Date

    init(_ window: CGWindowID, at: Date) {
        self.window = window
        self.at = at
    }

    /// The app focused `next`; `onScreen` holds the windows on screen at that moment.
    mutating func focus(_ next: CGWindowID, onScreen: Set<CGWindowID>, at now: Date) {
        guard next != window else { return }
        if onScreen.contains(window) {
            closed = nil
        } else if closed == nil || now.timeIntervalSince(at) >= Self.closing {
            closed = window
        }
        window = next
        at = now
    }

    func atQuit(_ now: Date) -> CGWindowID {
        if let closed, now.timeIntervalSince(at) < Self.closing { return closed }
        return window
    }
}
