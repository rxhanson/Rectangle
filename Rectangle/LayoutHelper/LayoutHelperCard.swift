import Cocoa

enum LayoutHelperAppearance {
    static let cornerRadius = FootprintStyle.cornerRadius
    static let controlInset: CGFloat = 26
    static let cardCornerRadius: CGFloat = 10
    static let outline = NSColor(calibratedWhite: 0.76, alpha: 1)
    static let selection = NSColor(calibratedWhite: 0.62, alpha: 1)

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
        layer?.shadowRadius = radius; layer?.shadowOffset = .zero
        updateShadowPath(); updateShadowOpacity()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() { super.layout(); updateShadowPath() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateShadowOpacity() }

    private func updateShadowPath() {
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: LayoutHelperAppearance.cornerRadius,
                                   cornerHeight: LayoutHelperAppearance.cornerRadius, transform: nil)
    }

    private func updateShadowOpacity() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.shadowOpacity = FootprintStyle.shadowOpacity(isDark: dark) / 2
    }
}

struct LayoutHelperPreviewLayout {
    static let titleHeight: CGFloat = 40
    static let fallbackCardSize = CGSize(width: 200, height: 150)
    struct Result { let frames: [CGRect]; let height: CGFloat }

    static func inset(for size: CGSize) -> CGFloat {
        min(min(size.width, size.height) / 8, min(size.width, size.height) < 320 ? 8 : 12)
    }

    static func sourceSize(for imageSize: CGSize?, fallback: CGSize) -> CGSize {
        guard let imageSize, imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0 else { return fallback }
        if fallback.width.isFinite, fallback.height.isFinite, fallback.width > 0, fallback.height > 0 {
            let fitted = max(imageSize.width / fallback.width, imageSize.height / fallback.height)
            if abs(imageSize.width - fallback.width * fitted) <= 1,
               abs(imageSize.height - fallback.height * fitted) <= 1 { return fallback }
        }
        let scale = max(fallback.width, fallback.height) / max(imageSize.width, imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    static func cardFrame(for imageSize: CGSize?, in slot: CGRect, isMinimized: Bool = false) -> CGRect {
        guard let imageSize, imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0, slot.width > 0, slot.height > titleHeight else { return slot }
        let scale = min(slot.width / imageSize.width, (slot.height - titleHeight) / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale + titleHeight)
        return CGRect(x: slot.midX - size.width / 2, y: slot.midY - size.height / 2, width: size.width, height: size.height)
    }

    static func arrange(sizes: [CGSize], in viewport: CGSize, compact: Bool = false, expandedCards: [Bool] = []) -> Result {
        let width = max(1, viewport.width), height = max(1, viewport.height), gap: CGFloat = 16
        let sources = sizes.map { $0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0 ? $0 : CGSize(width: 800, height: 500) }
        let floors = sources.indices.map { index -> CGSize in
            guard expandedCards.indices.contains(index), expandedCards[index] else { return .zero }
            let minimumWidth = min(fallbackCardSize.width, width)
            return CGSize(width: minimumWidth, height: compact ? fallbackCardSize.height - titleHeight : minimumWidth * sources[index].height / sources[index].width)
        }
        let bases = sources.enumerated().map { index, source -> CGSize in
            let floor = floors[index]
            if compact { return CGSize(width: max(floor.width, min(180, width)), height: max(floor.height, 100)) }
            let scale = min(max(0.36, 120 / max(source.width, source.height)), min(420, width) / source.width, 260 / source.height)
            return CGSize(width: max(floor.width, source.width * scale), height: max(floor.height, source.height * scale))
        }
        func pack(_ scale: CGFloat) -> Result {
            var rows: [[CGSize]] = [], row: [CGSize] = [], used: CGFloat = 0
            for (index, base) in bases.enumerated() {
                let cardWidth = max(floors[index].width, base.width * scale)
                let imageHeight = compact ? max(floors[index].height, base.height * scale) : cardWidth * base.height / base.width
                let size = CGSize(width: cardWidth, height: imageHeight + titleHeight)
                if !row.isEmpty && used + gap + size.width > width { rows.append(row); row = []; used = 0 }
                used += (row.isEmpty ? 0 : gap) + size.width; row.append(size)
            }
            if !row.isEmpty { rows.append(row) }
            let rowHeights = rows.map { $0.map(\.height).max() ?? 0 }
            let total = rowHeights.reduce(0, +) + CGFloat(max(0, rows.count - 1)) * gap
            var y = max(0, (height - total) / 2), frames: [CGRect] = []
            for (index, row) in rows.enumerated() {
                let rowWidth = row.map(\.width).reduce(0, +) + CGFloat(row.count - 1) * gap
                var x = (width - rowWidth) / 2
                for size in row {
                    frames.append(CGRect(x: x, y: y + (rowHeights[index] - size.height) / 2, width: size.width, height: size.height))
                    x += size.width + gap
                }
                y += rowHeights[index] + gap
            }
            return Result(frames: frames, height: max(height, total))
        }
        for scale in [CGFloat(1), 0.9, 0.8, 0.7] {
            let result = pack(scale)
            if result.height <= height { return result }
        }
        return pack(0.6)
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
        preview = image; imageIdentity = identity; previewBackground = nil
        if let identity {
            let bitmap = NSBitmapImageRep(cgImage: identity)
            for row in 0..<min(8, bitmap.pixelsHigh) {
                if let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: row), color.alphaComponent >= 0.99 {
                    previewBackground = color; break
                }
            }
        }
        if image == nil || !animated {
            layer?.removeAnimation(forKey: kCATransition)
        } else if layer?.animation(forKey: kCATransition) == nil {
            let fade = CATransition(); fade.type = .fade; fade.duration = 0.12
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(fade, forKey: kCATransition)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let card = superview else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(cgPath: LayoutHelperAppearance.cardPath(in: card.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY))).addClip()
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (previewBackground ?? NSColor(srgbRed: dark ? 0.12 : 1, green: dark ? 0.12 : 1, blue: dark ? 0.12 : 1, alpha: 1)).setFill()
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
            title = item.title; isEnabled = item.unavailableReason == nil
            updateAccessibilityStatus()
            artwork.icon = item.icon; artwork.isMinimized = item.isMinimized
            artwork.needsDisplay = true; foreground.needsDisplay = true; needsDisplay = true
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
            updatePreviewFrame(); needsDisplay = true
        }
    }

    override var allowsVibrancy: Bool { false }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isEnabled }

    init(item: LayoutHelperPanel.Item) {
        self.item = item
        super.init(frame: .zero)
        isBordered = false; focusRingType = .none; title = item.title; isEnabled = item.unavailableReason == nil
        updateAccessibilityStatus(); setAccessibilityRole(.button)
        wantsLayer = true; layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.07; layer?.shadowRadius = 12; layer?.shadowOffset = .zero
        artwork.wantsLayer = true; artwork.icon = item.icon; artwork.isMinimized = item.isMinimized
        artwork.setAccessibilityElement(false); addSubview(artwork)
        foreground.card = self; foreground.wantsLayer = true
        foreground.setAccessibilityElement(false); addSubview(foreground)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateAccessibilityStatus() {
        let status = item.unavailableReason ?? (item.isMinimized ? "minimized" : item.isCurrentWindow ? String(localized: "Current window") : nil)
        toolTip = ([item.title] + [status, previewUnavailable ? "Preview unavailable" : nil].compactMap { $0 }).joined(separator: " — ")
        setAccessibilityLabel(toolTip)
    }

    private func updatePreviewFrame() {
        frame = LayoutHelperPreviewLayout.cardFrame(for: artwork.preview?.size, in: layoutSlot, isMinimized: item.isMinimized)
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

    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(cgPath: LayoutHelperAppearance.cardPath(in: bounds)).addClip()
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        NSColor(srgbRed: dark ? 0.12 : 1, green: dark ? 0.12 : 1, blue: dark ? 0.12 : 1, alpha: 1).setFill()
        bounds.fill()
        let hasPreview = artwork.preview != nil
        if hasPreview {
            item.icon?.draw(in: NSRect(x: 16, y: 11, width: 18, height: 18), from: .zero,
                            operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        let titleX: CGFloat = hasPreview ? 44 : 16
        (item.title as NSString).draw(in: NSRect(x: titleX, y: 11, width: max(1, bounds.width - titleX - 16), height: 20),
                                      withAttributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        NSGraphicsContext.restoreGraphicsState()
        foreground.needsDisplay = true
    }

    func drawForeground() {
        let selected = state == .on || (isEnabled && (window as? LayoutHelperPanel)?.keyboardSelection == true && window?.firstResponder === self)
        let lineWidth: CGFloat = selected ? 2 : 1
        let outline = NSBezierPath(cgPath: LayoutHelperAppearance.cardPath(
            in: bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
            radius: LayoutHelperAppearance.cardCornerRadius - lineWidth / 2))
        let imageArea = NSRect(x: 0, y: LayoutHelperPreviewLayout.titleHeight,
                               width: bounds.width, height: max(1, bounds.height - LayoutHelperPreviewLayout.titleHeight))
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        if item.isMinimized {
            if artwork.preview != nil { NSColor.gray.withAlphaComponent(0.08).setFill(); imageArea.fill() }
            let status = "Minimized" as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white]
            let size = status.size(withAttributes: attrs)
            let badge = NSRect(x: imageArea.midX - (size.width + 20) / 2, y: imageArea.maxY - 36, width: size.width + 20, height: 24)
            NSColor(calibratedWhite: 0.16, alpha: 0.72).setFill(); NSBezierPath(roundedRect: badge, xRadius: 8, yRadius: 8).fill()
            status.draw(at: CGPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2), withAttributes: attrs)
        }
        if item.isCurrentWindow {
            let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
            let status = String(localized: "Current window") as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
            let badge = NSRect(x: 8, y: imageArea.minY + 6, width: min(status.size(withAttributes: attrs).width + 12, max(1, bounds.width - 16)), height: 20)
            NSColor.controlBackgroundColor.withAlphaComponent(0.94).setFill(); NSBezierPath(roundedRect: badge, xRadius: 6, yRadius: 6).fill()
            status.draw(in: badge.insetBy(dx: 6, dy: 3), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        (selected ? LayoutHelperAppearance.selection : LayoutHelperAppearance.outline).setStroke()
        outline.lineWidth = lineWidth; outline.stroke()
    }
}
