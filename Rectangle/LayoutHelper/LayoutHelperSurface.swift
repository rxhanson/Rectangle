import Carbon.HIToolbox
import Cocoa

final class LayoutHelperDocument: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { window?.contentView === self }
}

/// Full-region input surface with an inset blur backdrop so dismissal clicks never fall through.
class LayoutHelperSurface: NSPanel {
    var onDismiss: (() -> Void)?
    let notifications: NotificationCenter
    private var appearanceObservers: [NSObjectProtocol] = []
    private weak var backgroundShadow: LayoutHelperShadow?
    private weak var backgroundBlur: BlurSurfaceView?

    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }

    init(notifications: NotificationCenter = .default) {
        self.notifications = notifications
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.transient, .moveToActiveSpace]
        title = String(localized: "Layout Helper")
        setAccessibilityLabel(title)
        updateAppearance()
        for name in [Notification.Name.blurStyleChanged, .blurAppearanceChanged, .configImported, UserDefaults.didChangeNotification] {
            appearanceObservers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.updateAppearance()
            })
        }
    }

    deinit { appearanceObservers.forEach { notifications.removeObserver($0) } }

    private func updateAppearance() {
        let requested = Defaults.blurAppearance.value.appearance
        if appearance?.name != requested?.name { appearance = requested }
        backgroundShadow?.isHidden = backgroundBlur?.usesLiquidGlass == true
    }

    static func blurPresentation() -> BlurSurfaceView.Presentation {
        BlurSurfaceView.Presentation(
            usesLiquidGlass: Defaults.footprintBlur.enabled && Defaults.blurMaterial.value == .liquidGlass,
            appearance: Defaults.blurAppearance.value.appearance
        )
    }

    @discardableResult func prepare(in frame: CGRect, drawsBackground: Bool = true) -> NSView {
        setFrame(frame, display: false)
        let root = LayoutHelperDocument(frame: CGRect(origin: .zero, size: frame.size))
        let inset = LayoutHelperPreviewLayout.inset(for: frame.size)
        let blurFrame = root.bounds.insetBy(dx: inset, dy: inset)
        let foreground = LayoutHelperDocument(frame: CGRect(origin: .zero, size: blurFrame.size))
        foreground.autoresizingMask = [.width, .height]
        if drawsBackground {
            let shadow = LayoutHelperShadow(frame: blurFrame, radius: min(12, inset))
            shadow.autoresizingMask = [.width, .height]
            let blur = BlurSurfaceView(frame: blurFrame, material: .fullScreenUI,
                                       cornerRadius: LayoutHelperAppearance.cornerRadius,
                                       notifications: notifications, presentation: Self.blurPresentation)
            blur.autoresizingMask = [.width, .height]
            shadow.isHidden = blur.usesLiquidGlass
            blur.onStyleChange = { [weak shadow, weak blur] in
                shadow?.isHidden = blur?.usesLiquidGlass == true
            }
            backgroundShadow = shadow
            backgroundBlur = blur
            foreground.frame = blur.content.bounds
            blur.content.addSubview(foreground)
            root.addSubview(shadow)
            root.addSubview(blur)
        } else {
            backgroundShadow = nil
            backgroundBlur = nil
            foreground.frame = blurFrame
            root.addSubview(foreground)
        }
        contentView = root
        return foreground
    }

    func isBackground(at point: NSPoint) -> Bool {
        var hit = contentView?.hitTest(point)
        while let view = hit {
            if view is NSControl { return false }
            hit = view.superview
        }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, Int(event.keyCode) == kVK_Escape {
            onDismiss?()
            return
        }
        if (event.type == .leftMouseDown || event.type == .rightMouseDown), isBackground(at: event.locationInWindow) {
            onDismiss?()
            return
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { onDismiss?() }
}
