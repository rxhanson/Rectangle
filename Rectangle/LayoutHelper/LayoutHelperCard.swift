import Cocoa

enum LayoutHelperAppearance {
    static let cornerRadius = FootprintStyle.cornerRadius
    static let controlInset: CGFloat = 26
    static let cardCornerRadius: CGFloat = 10
    static let outline = NSColor(calibratedWhite: 0.76, alpha: 1)
    static let selection = NSColor(calibratedWhite: 0.62, alpha: 1)

    static func cardBackground(for appearance: NSAppearance) -> NSColor {
        let level: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.12 : 1
        return NSColor(srgbRed: level, green: level, blue: level, alpha: 1)
    }

    static func solidBackground(for appearance: NSAppearance) -> NSColor {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1)
            : NSColor(srgbRed: 0.95, green: 0.95, blue: 0.96, alpha: 1)
    }

    static func solidBorder(for appearance: NSAppearance) -> NSColor {
        FootprintStyle.borderColor(isDark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }

    static func cardPath(in rect: CGRect, radius: CGFloat = cardCornerRadius) -> CGPath {
        let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
        guard clamped > 0 else { return CGPath(rect: rect, transform: nil) }
        return CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil)
    }
}

final class LayoutHelperShadow: NSView {
    override var isFlipped: Bool { true }

    init(frame: CGRect, radius: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowRadius = radius
        layer?.shadowOffset = .zero
        updateShadowPath()
        updateShadowOpacity()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        updateShadowPath()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadowOpacity()
    }

    private func updateShadowPath() {
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: LayoutHelperAppearance.cornerRadius,
                                   cornerHeight: LayoutHelperAppearance.cornerRadius, transform: nil)
    }

    private func updateShadowOpacity() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.shadowOpacity = FootprintStyle.shadowOpacity(isDark: dark) / 2
    }
}

/// Separate backing layer for preview thumbnails below the card's chrome and badges.
final class LayoutHelperPreviewContent: NSView {
    private(set) var preview: NSImage?
    var icon: NSImage?
    var isMinimized = false
    private var imageIdentity: CGImage?, previewBackground: NSColor?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setPreview(_ image: NSImage?, animated: Bool) {
        let identity = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if preview === image || (identity != nil && identity === imageIdentity) { return }
        preview = image
        imageIdentity = identity
        previewBackground = nil
        if let identity {
            let bitmap = NSBitmapImageRep(cgImage: identity)
            for row in 0..<min(8, bitmap.pixelsHigh) {
                if let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: row), color.alphaComponent >= 0.99 {
                    previewBackground = color
                    break
                }
            }
        }
        if image == nil || !animated {
            layer?.removeAnimation(forKey: kCATransition)
        } else if layer?.animation(forKey: kCATransition) == nil {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.12
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(fade, forKey: kCATransition)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let card = superview else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(cgPath: LayoutHelperAppearance.cardPath(in: card.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY))).addClip()
        (previewBackground ?? LayoutHelperAppearance.cardBackground(for: effectiveAppearance)).setFill()
        bounds.fill()
        if let image = preview ?? icon, image.size.width > 0, image.size.height > 0 {
            let cap: CGFloat = preview == nil ? 64 / max(image.size.width, image.size.height) : .greatestFiniteMagnitude
            let scale = min(bounds.width / image.size.width, bounds.height / image.size.height, cap)
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            let yOffset: CGFloat = preview == nil && isMinimized ? 20 : 0
            image.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2 - yOffset,
                                  width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class LayoutHelperCardForeground: NSView {
    weak var card: LayoutHelperCard?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { card?.drawForeground() }
}

final class LayoutHelperCard: NSButton {
    private let artwork = LayoutHelperPreviewContent()
    private let foreground = LayoutHelperCardForeground()
    var item: LayoutHelperPanel.Item {
        didSet {
            title = item.title
            updateAccessibilityStatus()
            artwork.icon = item.icon
            artwork.isMinimized = item.isMinimized
            artwork.needsDisplay = true
            foreground.needsDisplay = true
            needsDisplay = true
        }
    }
    var previewUnavailable = false { didSet { updateAccessibilityStatus() } }
    var layoutSlot = CGRect.zero { didSet { updatePreviewFrame() } }
    var preview: NSImage? {
        get { artwork.preview }
        set {
            if newValue != nil { previewUnavailable = false }
            artwork.setPreview(newValue, animated: !isHidden && window?.isVisible == true
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            updatePreviewFrame()
            needsDisplay = true
        }
    }

    override var allowsVibrancy: Bool { false }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(item: LayoutHelperPanel.Item) {
        self.item = item
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        title = item.title
        updateAccessibilityStatus()
        setAccessibilityRole(.button)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.07
        layer?.shadowRadius = 12
        layer?.shadowOffset = .zero
        artwork.wantsLayer = true
        artwork.icon = item.icon
        artwork.isMinimized = item.isMinimized
        artwork.setAccessibilityElement(false)
        addSubview(artwork)
        foreground.card = self
        foreground.wantsLayer = true
        foreground.setAccessibilityElement(false)
        addSubview(foreground)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateAccessibilityStatus() {
        let status = item.isMinimized ? String(localized: "Minimized") : item.isCurrentWindow ? String(localized: "Current window") : nil
        toolTip = ([item.title] + [status, previewUnavailable ? String(localized: "Thumbnail unavailable") : nil].compactMap { $0 }).joined(separator: " — ")
        setAccessibilityLabel(toolTip)
    }

    private func updatePreviewFrame() {
        frame = LayoutHelperPreviewLayout.cardFrame(for: artwork.preview?.size, in: layoutSlot)
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = LayoutHelperAppearance.cardPath(in: bounds.insetBy(dx: -1.5, dy: -1.5),
                                                            radius: LayoutHelperAppearance.cardCornerRadius + 1.5)
        artwork.frame = NSRect(x: 0, y: LayoutHelperPreviewLayout.titleHeight,
                               width: bounds.width, height: max(1, bounds.height - LayoutHelperPreviewLayout.titleHeight))
        foreground.frame = bounds
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        let accepted = super.becomeFirstResponder()
        if accepted { scrollToVisible(bounds) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(cgPath: LayoutHelperAppearance.cardPath(in: bounds)).addClip()
        LayoutHelperAppearance.cardBackground(for: effectiveAppearance).setFill()
        bounds.fill()
        let hasPreview = artwork.preview != nil
        if hasPreview {
            item.icon?.draw(in: NSRect(x: 16, y: 11, width: 18, height: 18), from: .zero,
                            operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let titleX: CGFloat = hasPreview ? 44 : 16
        (item.title as NSString).draw(in: NSRect(x: titleX, y: 11, width: max(1, bounds.width - titleX - 16), height: 20),
                                      withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        NSGraphicsContext.restoreGraphicsState()
        foreground.needsDisplay = true
    }

    func drawForeground() {
        let selected = state == .on || ((window as? LayoutHelperPanel)?.keyboardSelection == true && window?.firstResponder === self)
        let lineWidth: CGFloat = selected ? 2 : 1
        let outline = NSBezierPath(cgPath: LayoutHelperAppearance.cardPath(
            in: bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
            radius: LayoutHelperAppearance.cardCornerRadius - lineWidth / 2))
        let imageArea = NSRect(x: 0, y: LayoutHelperPreviewLayout.titleHeight,
                               width: bounds.width, height: max(1, bounds.height - LayoutHelperPreviewLayout.titleHeight))
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        if item.isMinimized {
            if artwork.preview != nil {
                NSColor.gray.withAlphaComponent(0.08).setFill()
                imageArea.fill()
            }
            let status = String(localized: "Minimized") as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white]
            let size = status.size(withAttributes: attrs)
            let badge = NSRect(x: imageArea.midX - (size.width + 20) / 2, y: imageArea.maxY - 36, width: size.width + 20, height: 24)
            NSColor(calibratedWhite: 0.16, alpha: 0.72).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 8, yRadius: 8).fill()
            status.draw(at: CGPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2), withAttributes: attrs)
        }
        if item.isCurrentWindow {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let status = String(localized: "Current window") as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
            let badge = NSRect(x: 8, y: imageArea.minY + 6, width: min(status.size(withAttributes: attrs).width + 12, max(1, bounds.width - 16)), height: 20)
            NSColor.controlBackgroundColor.withAlphaComponent(0.94).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 6, yRadius: 6).fill()
            status.draw(in: badge.insetBy(dx: 6, dy: 3), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        (selected ? LayoutHelperAppearance.selection : LayoutHelperAppearance.outline).setStroke()
        outline.lineWidth = lineWidth
        outline.stroke()
    }
}
