/// SwitcherPanel.swift

import Cocoa

/// One entry as the panel draws it. A group lists all its members; each is drawn where it sits on screen.
struct SwitcherPanelEntry {
    let title: String
    /// Each app's icon once, in member order.
    let icons: [NSImage]
    /// Last used first. `pictured` is false for windows without a live picture, such as minimized ones;
    /// those show their app's `icon` instead.
    let windows: [(number: CGWindowID, frame: CGRect, pictured: Bool, icon: NSImage?)]
    /// Its apps were asked to quit and have not yet: drawn faded until they go or turn out to stay.
    var quitting = false
    /// Inside an opened group: the window this tile stands for; the group's other windows are drawn faded.
    var shown: CGWindowID?
}

/// The switcher's floating panel. It never takes focus, so the app the user is in stays active until
/// a window is picked.
final class SwitcherPanel: NSPanel {
    static let thumbnailBox = CGSize(width: 220, height: 124)
    /// Every tile has the same size, so each full row holds the same number and the up and down arrows
    /// move by a whole row.
    static let tileSize = CGSize(width: thumbnailBox.width + 2 * SwitcherTileView.padding, height: SwitcherTileView.height)
    static let padding: CGFloat = 8
    static let spacing: CGFloat = 6

    var onClick: ((Int) -> Void)?
    private var tiles: [SwitcherTileView] = []

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        isFloatingPanel = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // The white selection and text are made for a dark panel; in light mode they would vanish.
        appearance = NSAppearance(named: .darkAqua)
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        contentView = background
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Builds the tiles in rows of `columns`, left-aligned so a tile sits below the one above it, and
    /// centres the panel on the given display, without showing it. The caller caps the entries to what fits.
    func arrange(_ entries: [SwitcherPanelEntry], columns: Int, on display: CGDirectDisplayID) {
        tiles.forEach { $0.removeFromSuperview() }
        tiles = entries.enumerated().map { index, entry in
            let tile = SwitcherTileView(entry: entry)
            tile.onClick = { [weak self] in self?.onClick?(index) }
            return tile
        }
        let tile = Self.tileSize
        let perRow = max(1, min(columns, tiles.count))
        let rows = (tiles.count + perRow - 1) / perRow
        let size = CGSize(width: CGFloat(perRow) * tile.width + CGFloat(perRow - 1) * Self.spacing + 2 * Self.padding,
                          height: CGFloat(rows) * tile.height + CGFloat(max(0, rows - 1)) * Self.spacing + 2 * Self.padding)
        guard let content = contentView else { return }
        for (index, view) in tiles.enumerated() {
            let row = index / perRow, column = index % perRow
            // AppKit's y grows upwards; the first row goes at the top.
            view.setFrameOrigin(NSPoint(x: Self.padding + CGFloat(column) * (tile.width + Self.spacing),
                                        y: size.height - Self.padding - CGFloat(row + 1) * tile.height - CGFloat(row) * Self.spacing))
            content.addSubview(view)
        }
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height),
                 display: false)
    }

    func select(_ index: Int) {
        for (i, tile) in tiles.enumerated() { tile.selected = i == index }
    }

    /// Redraws the tiles that show this window, after a new picture arrived.
    func refresh(_ number: CGWindowID) {
        tiles.filter { $0.shows(number) }.forEach { $0.updatePictures() }
    }

    func present() {
        orderFrontRegardless()
    }

    func dismiss() {
        SwitcherThumbnails.cancelPending()
        orderOut(nil)
        tiles.forEach { $0.removeFromSuperview() }
        tiles = []
    }
}

/// One tile: the picture area with the window, or a group's windows in place, and the icon and title below.
final class SwitcherTileView: NSView {
    static let padding: CGFloat = 8
    static let height = SwitcherPanel.thumbnailBox.height + 20 + 3 * padding

    var onClick: (() -> Void)?
    var selected = false { didSet { layer?.backgroundColor = selected ? NSColor.white.withAlphaComponent(0.2).cgColor : nil } }
    private let entry: SwitcherPanelEntry
    private let pictureArea = CALayer()
    private var memberLayers: [CGWindowID: CALayer] = [:]

    init(entry: SwitcherPanelEntry) {
        self.entry = entry
        let fitted = fitLayout(entry.windows.map { ($0.number, $0.frame) }, into: SwitcherPanel.thumbnailBox)
        let width = SwitcherPanel.thumbnailBox.width + 2 * Self.padding
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        wantsLayer = true
        layer?.cornerRadius = 10
        alphaValue = entry.quitting ? 0.35 : 1

        let box = SwitcherPanel.thumbnailBox
        pictureArea.frame = CGRect(x: Self.padding, y: Self.padding + 20 + Self.padding, width: width - 2 * Self.padding, height: box.height)
        pictureArea.isGeometryFlipped = true  // places come in top-left coordinates
        layer?.addSublayer(pictureArea)
        let origin = CGPoint(x: (pictureArea.bounds.width - fitted.size.width) / 2, y: (box.height - fitted.size.height) / 2)
        // Last used on top: draw the members back to front.
        for place in fitted.places.reversed() {
            let member = CALayer()
            member.frame = place.rect.offsetBy(dx: origin.x, dy: origin.y)
            member.cornerRadius = 4
            member.masksToBounds = true
            // No fade when the screenshot replaces the icon: the fading icon would already be stretched to the window.
            member.actions = ["contents": NSNull()]
            member.opacity = entry.shown.map { $0 == place.id ? 1 : 0.3 } ?? 1
            pictureArea.addSublayer(member)
            memberLayers[place.id] = member
        }
        updatePictures()

        // A group shows each of its apps' icons side by side, up to four, then the title.
        var x = Self.padding
        for image in entry.icons.prefix(4) {
            let icon = NSImageView(frame: NSRect(x: x, y: Self.padding + 2, width: 16, height: 16))
            icon.image = image
            addSubview(icon)
            x += 18
        }
        let title = NSTextField(labelWithString: entry.title)
        title.frame = NSRect(x: x + 4, y: Self.padding, width: width - Self.padding - x - 4, height: 20)
        title.lineBreakMode = .byTruncatingTail
        title.textColor = .labelColor
        title.font = .systemFont(ofSize: 12)
        addSubview(title)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func shows(_ number: CGWindowID) -> Bool { memberLayers[number] != nil }

    func updatePictures() {
        for window in entry.windows {
            guard let layer = memberLayers[window.number] else { continue }
            if window.pictured, let image = SwitcherThumbnails.images[window.number] {
                layer.contents = image
                layer.contentsGravity = .resize
                layer.backgroundColor = nil
            } else {
                layer.contents = window.icon
                layer.contentsGravity = .resizeAspect
                layer.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            }
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}
