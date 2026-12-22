import Carbon.HIToolbox
import Cocoa

final class LayoutHelperDocument: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { window?.contentView === self }
}

final class LayoutHelperSolidBackdrop: NSView {
    override var isFlipped: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = LayoutHelperAppearance.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func updateColors() {
        layer?.backgroundColor = LayoutHelperAppearance.solidBackground(for: effectiveAppearance).cgColor
        layer?.borderColor = LayoutHelperAppearance.solidBorder(for: effectiveAppearance).cgColor
    }
}

/// Full-region input surface with an inset blur backdrop (or solid fallback) so dismissal clicks never fall through.
class LayoutHelperSurface: NSPanel {
    var onDismiss: (() -> Void)?
    let notifications: NotificationCenter
    let reduceTransparency: () -> Bool
    private var appearanceObservers: [NSObjectProtocol] = []
    private var accessibilityObserver: NSObjectProtocol?
    private weak var backgroundShadow: LayoutHelperShadow?
    private weak var backgroundBlur: BlurSurfaceView?
    private weak var backgroundSolid: LayoutHelperSolidBackdrop?
    private weak var backgroundForeground: NSView?

    var usesBlur: Bool { Defaults.footprintBlur.enabled && !reduceTransparency() }

    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }

    init(notifications: NotificationCenter = .default,
         reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }) {
        self.notifications = notifications
        self.reduceTransparency = reduceTransparency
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
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateAppearance()
        }
    }

    deinit {
        appearanceObservers.forEach { notifications.removeObserver($0) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
    }

    func updateAppearance() {
        let blurEnabled = usesBlur
        let requested = blurEnabled ? Defaults.blurAppearance.value.appearance : nil
        if appearance?.name != requested?.name { appearance = requested }
        if let blur = backgroundBlur, let solid = backgroundSolid, let foreground = backgroundForeground {
            blur.isHidden = !blurEnabled
            solid.isHidden = blurEnabled
            let host: NSView = blurEnabled ? blur.content : solid
            if foreground.superview !== host {
                let responder = firstResponder as? NSView
                let keepResponder = responder?.isDescendant(of: foreground) == true ? responder : nil
                foreground.removeFromSuperview()
                foreground.frame = host.bounds
                host.addSubview(foreground)
                if let keepResponder { makeFirstResponder(keepResponder) }
            }
            solid.updateColors()
        }
        backgroundShadow?.isHidden = blurEnabled && backgroundBlur?.usesLiquidGlass == true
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
            let solid = LayoutHelperSolidBackdrop(frame: blurFrame)
            solid.autoresizingMask = [.width, .height]
            let blur = BlurSurfaceView(frame: blurFrame, material: .fullScreenUI,
                                       cornerRadius: LayoutHelperAppearance.cornerRadius,
                                       notifications: notifications, presentation: Self.blurPresentation)
            blur.autoresizingMask = [.width, .height]
            blur.onStyleChange = { [weak self] in
                self?.updateAppearance()
            }
            backgroundShadow = shadow
            backgroundSolid = solid
            backgroundBlur = blur
            backgroundForeground = foreground
            root.addSubview(shadow)
            root.addSubview(solid)
            root.addSubview(blur)
        } else {
            backgroundShadow = nil
            backgroundSolid = nil
            backgroundBlur = nil
            backgroundForeground = nil
            foreground.frame = blurFrame
            root.addSubview(foreground)
        }
        contentView = root
        updateAppearance()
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
