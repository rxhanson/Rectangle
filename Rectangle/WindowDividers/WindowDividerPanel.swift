import Cocoa

final class WindowDividerPanel: NSPanel {
    private(set) var axis: WindowDividerSplitAxis = .horizontal
    var onBegin: ((CGFloat) -> Bool)?
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    var onReset: (() -> Void)?
    private let handle = WindowDividerHandle(frame: CGRect(x: 0, y: 0, width: 18, height: 76))
    private let fade = PreviewOpacityAnimation()
    private var fadeCompletion: (() -> Void)?
    private(set) var isHiding = false
    var acceptsPointer: Bool { isVisible && !isHiding }
    func containsPointerEvent(_ event: NSEvent) -> Bool {
        let point = event.cgEvent?.location.screenFlipped ?? NSEvent.mouseLocation
        return acceptsPointer && (event.window === self || frame.contains(point))
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: handle.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.transient, .moveToActiveSpace]
        title = String(localized: "Resize split")
        handle.wantsLayer = true
        contentView = handle
        acceptsMouseMovedEvents = true
    }

    func show(at center: CGPoint, axis: WindowDividerSplitAxis = .horizontal) {
        self.axis = axis
        handle.refreshStyle()
        let size = axis.size(CGSize(width: 18, height: 76))
        setFrame(CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                       width: size.width, height: size.height), display: true)
        invalidateCursorRects(for: handle)
        if acceptsPointer { handle.updateHoverCursor(); return }
        if !isVisible { handle.layer?.opacity = 0; orderFront(nil) }
        isHiding = false; ignoresMouseEvents = false
        startFade(to: 1)
        handle.updateHoverCursor()
    }

    func holdVisible() {
        cancelFade()
        isHiding = false; ignoresMouseEvents = false
        if let layer = handle.layer { fade.set(layer, to: 1, duration: 0) }
        handle.updateHoverCursor()
    }

    func hide(animated: Bool = true, completion: (() -> Void)? = nil) {
        handle.releaseHoverCursor()
        if !isVisible { cancelFade(); completion?(); return }
        if isHiding && animated {
            if let completion { fadeCompletion = completion }
            return
        }
        isHiding = true; ignoresMouseEvents = true
        startFade(to: 0, animated: animated, completion: completion)
    }

    private func startFade(to target: CGFloat, animated: Bool = true, completion: (() -> Void)? = nil) {
        cancelFade()
        fadeCompletion = completion
        guard let layer = handle.layer else { completion?(); return }
        fade.set(layer, to: target, duration: animated && WindowAnimator.enabled ? 0.12 : 0,
                 timing: PreviewLayerTransition.smoothstep) { [weak self] in
            guard let self else { return }
            let completion = self.fadeCompletion
            self.fadeCompletion = nil
            if self.isHiding { self.orderOut(nil) }
            completion?()
        }
    }

    private func cancelFade() {
        fade.cancel()
        fadeCompletion = nil
    }
}

final class WindowDividerHandle: NSView {
    private let material = BlurSurfaceView(material: .popover, cornerRadius: 6, solidColor: .controlBackgroundColor)
    private let grip = GripView(frame: .zero)
    private var dragging = false
    private var hoverTracking: NSTrackingArea?
    private var ownsCursor = false
    private var panel: WindowDividerPanel? { window as? WindowDividerPanel }
    private var resizeCursor: NSCursor { panel?.axis == .vertical ? .resizeUpDown : .resizeLeftRight }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(material)
        material.content.addSubview(grip)
        grip.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            grip.leadingAnchor.constraint(equalTo: material.content.leadingAnchor),
            grip.trailingAnchor.constraint(equalTo: material.content.trailingAnchor),
            grip.topAnchor.constraint(equalTo: material.content.topAnchor),
            grip.bottomAnchor.constraint(equalTo: material.content.bottomAnchor)
        ])
        material.onStyleChange = { [weak self] in self?.updateStyle() }
        material.onAppearanceChange = { [weak self] in self?.updateStyle() }
        updateStyle()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "Resize split"))
        setAccessibilityHelp(String(localized: "Drag to resize both windows. Double-click to return to equal sizes."))
        toolTip = String(localized: "Drag to resize both windows. Double-click for equal sizes.")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshStyle() {
        material.refresh()
        updateStyle()
    }

    private func updateStyle() {
        appearance = Defaults.effectiveOverlayAppearance
        grip.drawsBorder = material.effectiveMaterial == .noBlur
        grip.needsDisplay = true
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        material.frame = bounds.insetBy(dx: 3, dy: 3)
        grip.vertical = panel?.axis == .vertical
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: resizeCursor) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        // .cursorUpdate does not support .activeAlways on inactive panels; drive cursor via mouse tracking.
        let area = NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    func updateHoverCursor() {
        guard let panel, panel.acceptsPointer,
              dragging || bounds.contains(convert(panel.mouseLocationOutsideOfEventStream, from: nil)) else {
            releaseHoverCursor(); return
        }
        if !ownsCursor { resizeCursor.push(); ownsCursor = true }
        else { resizeCursor.set() }
    }

    func releaseHoverCursor() {
        if ownsCursor { NSCursor.pop(); ownsCursor = false }
    }

    override func mouseEntered(with event: NSEvent) { updateHoverCursor() }
    override func mouseMoved(with event: NSEvent) { updateHoverCursor() }
    override func mouseExited(with event: NSEvent) { if !dragging { releaseHoverCursor() } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { panel?.onReset?(); return }
        guard let panel else { return }
        let downX = dividerCoordinate(for: event, in: panel)
        dragging = panel.onBegin?(downX) == true
        updateHoverCursor()
    }

    private func dividerCoordinate(for event: NSEvent, in panel: WindowDividerPanel) -> CGFloat {
        let location = event.cgEvent?.location ?? panel.convertPoint(toScreen: event.locationInWindow).screenFlipped
        return panel.axis.coordinate(location)
    }

    override func mouseDragged(with event: NSEvent) {
        if dragging, let panel { panel.onDrag?(dividerCoordinate(for: event, in: panel)) }
    }

    override func mouseUp(with event: NSEvent) {
        if dragging, let panel {
            dragging = false
            panel.onDrag?(dividerCoordinate(for: event, in: panel))
            panel.onEnd?()
        }
        updateHoverCursor()
    }

    override func accessibilityPerformPress() -> Bool { panel?.onReset?(); return true }

    private static func drawGrip(in bounds: CGRect, vertical: Bool) {
        NSColor.secondaryLabelColor.setFill()
        let grip = vertical
            ? CGRect(x: bounds.midX - 14, y: bounds.midY - 1, width: 28, height: 2)
            : CGRect(x: bounds.midX - 1, y: bounds.midY - 14, width: 2, height: 28)
        NSBezierPath(roundedRect: grip, xRadius: 1, yRadius: 1).fill()
    }

    private final class GripView: NSView {
        var vertical = false { didSet { if oldValue != vertical { needsDisplay = true } } }
        var drawsBorder = false
        override func draw(_ dirtyRect: NSRect) {
            if drawsBorder {
                NSColor.separatorColor.setStroke()
                let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.5, yRadius: 5.5)
                edge.lineWidth = 1
                edge.stroke()
            }
            WindowDividerHandle.drawGrip(in: bounds, vertical: vertical)
        }
    }
}
