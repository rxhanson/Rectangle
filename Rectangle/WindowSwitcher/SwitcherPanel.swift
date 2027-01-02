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
    /// The line under the rows with the selected entry's title.
    static let titleHeight: CGFloat = 26

    var onClick: ((Int) -> Void)?
    private var tiles: [SwitcherTileView] = []
    private let titleLabel = NSTextField(labelWithString: "")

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
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.textColor = .labelColor
        titleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        background.addSubview(titleLabel)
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
                          height: CGFloat(rows) * tile.height + CGFloat(max(0, rows - 1)) * Self.spacing + 2 * Self.padding + Self.titleHeight)
        guard let content = contentView else { return }
        for (index, view) in tiles.enumerated() {
            let row = index / perRow, column = index % perRow
            // AppKit's y grows upwards; the first row goes at the top.
            view.setFrameOrigin(NSPoint(x: Self.padding + CGFloat(column) * (tile.width + Self.spacing),
                                        y: size.height - Self.padding - CGFloat(row + 1) * tile.height - CGFloat(row) * Self.spacing))
            content.addSubview(view)
        }
        titleLabel.frame = NSRect(x: Self.padding, y: Self.padding, width: size.width - 2 * Self.padding, height: Self.titleHeight - 6)
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height),
                 display: false)
    }

    /// The title under the rows: the selected entry's.
    var selectedTitle: String { titleLabel.stringValue }

    func select(_ index: Int) {
        for (i, tile) in tiles.enumerated() { tile.selected = i == index }
        titleLabel.stringValue = tiles.indices.contains(index) ? tiles[index].title : ""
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

/// One tile: the window's picture, or a group's windows in place, with its apps' icons large on the
/// picture's bottom-right corner. The panel shows the selected tile's title.
final class SwitcherTileView: NSView {
    static let padding: CGFloat = 8
    static let iconSize: CGFloat = 64
    /// Room below the picture for the part of the icons that hangs over its edge.
    private static let overhang = iconSize / 4
    static let height = SwitcherPanel.thumbnailBox.height + overhang + 2 * padding

    var onClick: (() -> Void)?
    var selected = false { didSet { layer?.backgroundColor = selected ? NSColor.white.withAlphaComponent(0.2).cgColor : nil } }
    private let entry: SwitcherPanelEntry
    private let pictureArea = CALayer()
    private var memberLayers: [CGWindowID: CALayer] = [:]
    var title: String { entry.title }

    init(entry: SwitcherPanelEntry) {
        self.entry = entry
        let fitted = fitLayout(entry.windows.map { ($0.number, $0.frame) }, into: SwitcherPanel.thumbnailBox)
        let width = SwitcherPanel.thumbnailBox.width + 2 * Self.padding
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        wantsLayer = true
        layer?.cornerRadius = 10
        alphaValue = entry.quitting ? 0.35 : 1

        let box = SwitcherPanel.thumbnailBox
        // In a view of its own, so the icons, added later, are drawn above the pictures.
        let pictures = NSView(frame: NSRect(x: Self.padding, y: Self.padding + Self.overhang, width: width - 2 * Self.padding, height: box.height))
        pictures.wantsLayer = true
        pictures.layer?.addSublayer(pictureArea)
        addSubview(pictures)
        pictureArea.frame = pictures.bounds
        pictureArea.isGeometryFlipped = true  // places come in top-left coordinates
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

        // Where the picture really is: a window narrower or wider than the box leaves part of it empty.
        let picture = fitted.size == .zero ? pictures.frame
            : CGRect(x: pictures.frame.minX + origin.x, y: pictures.frame.minY + origin.y, width: fitted.size.width, height: fitted.size.height)
        let icons = Array(entry.icons.prefix(4))
        // A group's icons share the tile's width.
        let size = min(Self.iconSize, (bounds.width - 2 * Self.padding) / CGFloat(max(1, icons.count)) - 2)
        for (image, frame) in zip(icons, cornerIconFrames(count: icons.count, picture: picture, size: size, within: bounds)) {
            let icon = NSImageView(frame: frame)
            icon.image = image
            icon.imageScaling = .scaleProportionallyUpOrDown
            addSubview(icon)
        }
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
