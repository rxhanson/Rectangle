import Cocoa

final class WindowDividerOverlay: NSPanel {
    let guide = WindowDividerGuide(frame: .zero)
    var snapshotScreenFrame: CGRect?
    private let fade = PreviewOpacityAnimation()
    static let fadeDuration: TimeInterval = 0.08
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.transient, .moveToActiveSpace]
        guide.wantsLayer = true
        contentView = guide
    }

    func show(in frame: CGRect, divider: CGFloat, gap: CGFloat, axis: WindowDividerSplitAxis = .horizontal,
              below handle: WindowDividerPanel) {
        fade.cancel()
        guide.backdrop.isHidden = false
        guide.decoration.isHidden = false
        if let layer = guide.layer { fade.set(layer, to: 1, duration: 0) }
        // Reserve the shadow margin before capture so freezing does not resize the panel.
        let coverage = snapshotScreenFrame.map {
            WindowDividerSnapshot.coverageFrame(for: frame, screenFrame: $0)
        } ?? frame
        setFrame(coverage, display: false)
        guide.previewBounds = frame.offsetBy(dx: -coverage.minX, dy: -coverage.minY)
        guide.gap = gap
        guide.axis = axis
        guide.dividerX = axis == .horizontal ? divider - frame.minX : frame.maxY - CGPoint(x: 0, y: divider).screenFlipped.y
        if !isVisible { orderFront(nil) }
        if handle.isVisible { handle.order(.above, relativeTo: windowNumber) }
    }

    func freeze(_ image: CGImage) {
        guide.setFrozenImage(image)
    }

    func fadeOut(completion: @escaping () -> Void) {
        fade.cancel()
        guard let layer = guide.layer else { dismiss(); completion(); return }
        fade.set(layer, to: 0, duration: WindowAnimator.enabled ? Self.fadeDuration : 0,
                 timing: CAMediaTimingFunction(name: .linear)) { [weak self] in
            self?.dismiss()
            completion()
        }
    }

    func dismiss() {
        fade.cancel()
        if let layer = guide.layer { fade.set(layer, to: 0, duration: 0) }
        orderOut(nil)
        guide.retire()
    }
}

final class WindowDividerGuide: NSView {
    let backdrop: WindowDividerBackdrop
    let decoration = WindowDividerDecoration(frame: .zero)
    private(set) var frozenImage: NSImage?
    var previewBounds: CGRect? { didSet { needsLayout = true } }
    var axis: WindowDividerSplitAxis = .horizontal { didSet { needsLayout = true } }
    var gap: CGFloat = 0 { didSet { needsLayout = true } }
    var dividerX: CGFloat = 0 { didSet { needsLayout = true } }

    init(frame: NSRect, notifications: NotificationCenter = .default) {
        backdrop = WindowDividerBackdrop(notifications: notifications)
        super.init(frame: frame)
        addSubview(backdrop)
        addSubview(decoration)
        backdrop.material.onStyleChange = { [weak self] in self?.updatePresentation() }
        backdrop.material.onAppearanceChange = { [weak self] in self?.updatePresentation() }
        updatePresentation()
    }

    private func updatePresentation() {
        appearance = Defaults.effectiveOverlayAppearance
        backdrop.updatePresentation()
        decoration.needsDisplay = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setFrozenImage(_ image: CGImage?) {
        frozenImage = image.map { NSImage(cgImage: $0, size: bounds.size) }
        backdrop.setCapture(frozenImage)
        backdrop.isHidden = false
        decoration.isHidden = false
        needsDisplay = true
    }

    func retire() {
        frozenImage = nil
        backdrop.setCapture(nil)
        backdrop.isHidden = true
        decoration.isHidden = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let preview = previewBounds ?? bounds
        backdrop.fit(to: preview, coverage: bounds)
        decoration.frame = preview
        decoration.axis = axis
        decoration.dividerX = dividerX
        let bounds = axis.rect(CGRect(origin: .zero, size: preview.size))
        let leftEdge = max(0, min(bounds.width, dividerX - gap / 2))
        let rightEdge = max(leftEdge, min(bounds.width, dividerX + gap / 2))
        let regions = [CGRect(x: 0, y: 0, width: leftEdge, height: bounds.height),
                       CGRect(x: rightEdge, y: 0, width: bounds.width - rightEdge, height: bounds.height)]
        decoration.outlines = regions.map { region in
            let inset = WindowDividerBackdrop.inset(for: region.size)
            let physical = axis.rect(region.insetBy(dx: inset, dy: inset))
            return axis == .horizontal ? physical : CGRect(x: physical.minX, y: preview.height - physical.maxY,
                                                           width: physical.width, height: physical.height)
        }
        decoration.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if let frozenImage {
            frozenImage.draw(in: bounds, from: .zero, operation: .copy, fraction: 1)
        } else {
            NSColor.clear.setFill()
            bounds.fill(using: .copy)
        }
    }
}

final class WindowDividerDecoration: NSView {
    var axis: WindowDividerSplitAxis = .horizontal
    var dividerX: CGFloat = 0
    var outlines: [CGRect] = []

    private func line(thickness: CGFloat) -> CGRect {
        axis == .horizontal
            ? CGRect(x: dividerX - thickness / 2, y: 0, width: thickness, height: bounds.height)
            : CGRect(x: 0, y: bounds.height - dividerX - thickness / 2, width: bounds.width, height: thickness)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        NSColor(calibratedWhite: 0.76, alpha: 1).setStroke()
        for frame in outlines {
            let radius = min(min(12, FootprintStyle.cornerRadius), min(frame.width, frame.height) / 2)
            let outline = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
            outline.lineWidth = 1
            outline.stroke()
        }
        NSColor.black.withAlphaComponent(0.35).setFill()
        line(thickness: 4).fill()
        NSColor.white.withAlphaComponent(0.9).setFill()
        line(thickness: 1.5).fill()
    }
}
