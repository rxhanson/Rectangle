import Cocoa

final class LayoutHelperDocument: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { window?.contentView === self }
}

final class LayoutHelperCloseButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        let cross = NSBezierPath()
        cross.move(to: CGPoint(x: c.x - 4.5, y: c.y - 4.5)); cross.line(to: CGPoint(x: c.x + 4.5, y: c.y + 4.5))
        cross.move(to: CGPoint(x: c.x - 4.5, y: c.y + 4.5)); cross.line(to: CGPoint(x: c.x + 4.5, y: c.y - 4.5))
        cross.lineWidth = 2; cross.lineCapStyle = .round
        (isHighlighted ? NSColor.secondaryLabelColor : NSColor.labelColor).setStroke()
        cross.stroke()
    }
}

final class LayoutHelperPermissionButton: NSButton {
    init(target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        title = "Enable previews…"
        self.target = target; self.action = action
        isBordered = false; bezelStyle = .rounded
        font = .systemFont(ofSize: 12, weight: .medium)
        contentTintColor = .labelColor; focusRingType = .exterior
        setAccessibilityIdentifier("layoutHelperEnablePreviews")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                 xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        (isHighlighted ? NSColor.selectedControlColor : NSColor.controlBackgroundColor).withAlphaComponent(0.92).setFill()
        shape.fill()
        NSColor.separatorColor.setStroke(); shape.lineWidth = 1; shape.stroke()
        super.draw(dirtyRect)
    }
}

/// Full-region input surface with an inset blur backdrop so dismissal clicks never fall through.
class LayoutHelperSurface: NSPanel {
    var onDismiss: (() -> Void)?
    let notifications: NotificationCenter
    private var frameTransition: Timer?
    private var appearanceObservers: [NSObjectProtocol] = []
    private weak var backgroundShadow: LayoutHelperShadow?
    private weak var backgroundBlur: BlurSurfaceView?
    private(set) var destinationFrame: CGRect?

    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }

    init(notifications: NotificationCenter = .default) {
        self.notifications = notifications
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false; isOpaque = false; backgroundColor = .clear; hasShadow = false
        animationBehavior = .none; level = .floating; hidesOnDeactivate = false
        collectionBehavior = [.transient, .moveToActiveSpace]
        title = "Layout Helper"; setAccessibilityLabel("Layout Helper")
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

    func stopFrameTransition() {
        frameTransition?.invalidate(); frameTransition = nil; destinationFrame = nil
    }

    func transitionFrame(to target: CGRect, duration: TimeInterval) {
        stopFrameTransition()
        let start = frame
        guard duration > 0, start != target else { setFrame(target, display: true); return }
        destinationFrame = target
        let began = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let t = min(1, (ProcessInfo.processInfo.systemUptime - began) / duration)
            let p = CGFloat(1 - pow(1 - t, 3))
            self.setFrame(CGRect(x: start.minX + (target.minX - start.minX) * p,
                                 y: start.minY + (target.minY - start.minY) * p,
                                 width: start.width + (target.width - start.width) * p,
                                 height: start.height + (target.height - start.height) * p), display: true)
            if t == 1 { self.stopFrameTransition() }
        }
        frameTransition = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    static func blurPresentation() -> BlurSurfaceView.Presentation {
        BlurSurfaceView.Presentation(
            usesLiquidGlass: Defaults.footprintBlur.enabled && Defaults.blurMaterial.value == .liquidGlass,
            appearance: Defaults.blurAppearance.value.appearance
        )
    }

    @discardableResult func prepare(in frame: CGRect, drawsBackground: Bool = true) -> NSView {
        stopFrameTransition()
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
            root.addSubview(shadow); root.addSubview(blur)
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
        if event.type == .keyDown, event.keyCode == 53 { onDismiss?(); return }
        if (event.type == .leftMouseDown || event.type == .rightMouseDown), isBackground(at: event.locationInWindow) {
            onDismiss?(); return
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { onDismiss?() }
}

final class LayoutHelperPanel: LayoutHelperSurface {
    struct Item {
        let id: CGWindowID, title: String, icon: NSImage?, unavailableReason: String?
        var sourceSize: CGSize = CGSize(width: 800, height: 500)
        var isCurrentWindow = false, previewKey: LayoutHelperPreviewKey? = nil, isMinimized = false
    }

    var onSelect: ((CGWindowID) -> Void)?
    var onPermission: (() -> Void)?
    var onVisiblePreviewsChanged: (() -> Void)?
    private(set) var keyboardSelection = false
    private var scrollObserver: NSObjectProtocol?
    private var updatingPreviewLayout = false
    private var visibleIDs: [CGWindowID] = []
    private var cards: [LayoutHelperCard] = []
    private var reusableCards: [LayoutHelperCard] = []
    private var candidateIDs: [CGWindowID] = []
    private var footerControls: [NSView] = []
    private var scrollView: NSScrollView?
    private var showingPermission = false, waitsForPreviews = false
    private var shownMessage: String?
    private var backdrops: [LayoutHelperSurface] = []
    private var reflowUntil: TimeInterval = 0
    private var regionEntranceOffset: CGPoint?

    var hasActiveSession: Bool { !backdrops.isEmpty }
    var isTransitioning: Bool { ProcessInfo.processInfo.systemUptime < reflowUntil }
    override var canBecomeKey: Bool { true }

    var visiblePreviewIDs: [CGWindowID] {
        cards.filter { $0.superview?.visibleRect.intersects($0.frame) == true }.map { $0.item.id }
    }

    var previewRequestIDs: [CGWindowID] {
        let visible = Set(visiblePreviewIDs)
        let missing = cards.filter { $0.preview == nil }
        return missing.filter { visible.contains($0.item.id) }.map { $0.item.id }
            + missing.filter { !visible.contains($0.item.id) }.map { $0.item.id }
            + cards.filter { $0.preview != nil && visible.contains($0.item.id) }.map { $0.item.id }
    }

    var missingVisiblePreviewIDs: [CGWindowID] {
        cards.filter { $0.isHidden && $0.preview == nil && $0.superview?.visibleRect.intersects($0.frame) == true }
            .map { $0.item.id }
    }

    func owns(_ window: NSWindow?) -> Bool { window === self || backdrops.contains { $0 === window } }

    func containsPointerEvent(_ event: NSEvent) -> Bool {
        let point = event.cgEvent?.location.screenFlipped ?? NSEvent.mouseLocation
        return isVisible && (owns(event.window) || frame.contains(point) || backdrops.contains { $0.frame.contains(point) })
    }

    func show(in frame: CGRect, items: [Item], offerPermission: Bool, message: String? = nil,
              remainingRegions: [CGRect] = [], keyboardTriggered: Bool = false,
              images: [CGWindowID: NSImage] = [:], waitForPreviews: Bool = false, continuing: Bool = false) {
        regionEntranceOffset = hasActiveSession
            ? (self.frame != frame ? Self.regionSlideOffset(from: self.frame, to: frame) : (!isVisible ? .zero : regionEntranceOffset))
            : nil
        reconcileBackdrops(for: [frame] + remainingRegions, continuing: continuing)
        var images = offerPermission ? [:] : images
        for card in cards where !offerPermission && images[card.item.id] == nil {
            if let item = items.first(where: { $0.id == card.item.id }),
               item.previewKey == card.item.previewKey, item.sourceSize == card.item.sourceSize,
               let image = card.preview { images[item.id] = image }
        }
        if isVisible, self.frame == frame, showingPermission == offerPermission, shownMessage == message,
           candidateIDs == items.map(\.id) {
            let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            var geometryChanged = false
            for card in cards {
                guard let item = itemsByID[card.item.id] else { continue }
                geometryChanged = geometryChanged || card.item.sourceSize != item.sourceSize || card.item.isMinimized != item.isMinimized
                if offerPermission || (images[item.id] == nil && (card.item.previewKey != item.previewKey || card.item.sourceSize != item.sourceSize)) {
                    card.preview = nil
                }
                card.state = .off; card.item = item
            }
            applyImages(images, rearranging: geometryChanged)
            updateKeyViews()
            if keyboardSelection, let focused = firstResponder as? LayoutHelperCard, !focused.isEnabled {
                makeFirstResponder(cards.first(where: { $0.isEnabled && !$0.isHidden }))
            }
            return
        }
        let reusing = isVisible && showingPermission == offerPermission && shownMessage == message
            && (self.frame == frame || continuing)
        let regionChanged = continuing && self.frame != frame
        let oldCards = reusing ? cards : []
        let visibleExistingIDs = Set(oldCards.filter { !$0.isHidden }.map { $0.item.id })
        let focusedID = (firstResponder as? LayoutHelperCard)?.item.id
        let scrollPosition = scrollView?.contentView.bounds.origin ?? .zero
        let scrollAnchor = oldCards.first { !$0.isHidden && $0.frame.maxY > scrollPosition.y }
        let anchorOffset = scrollAnchor.map { $0.frame.minY - scrollPosition.y }

        if reusing, !regionChanged, let scroll = scrollView, let document = scroll.documentView {
            let settledFrames = Dictionary(uniqueKeysWithValues: oldCards.compactMap { card -> (CGWindowID, CGRect)? in
                guard let parent = card.superview, !card.isHidden,
                      card.layer?.animation(forKey: "layoutHelperEntrance") == nil else { return nil }
                let currentFrame = card.layer?.presentation()?.frame ?? card.frame
                return (card.item.id, convertToScreen(parent.convert(currentFrame, to: nil)))
            })
            waitsForPreviews = waitForPreviews && !offerPermission
            let displayItems = orderedItems(from: items, images: images, waitForPreviews: waitsForPreviews, preservingVisible: true)
            let existingByID = Dictionary(uniqueKeysWithValues: oldCards.map { ($0.item.id, $0) })
            let nextIDs = Set(displayItems.map(\.id))
            for card in oldCards where !nextIDs.contains(card.item.id) { card.removeFromSuperview() }
            candidateIDs = items.map(\.id)
            cards = displayItems.map { item in
                let reused = existingByID[item.id]
                let card = reused ?? LayoutHelperCard(item: item)
                let preserved = !offerPermission
                    && reused?.item.previewKey == item.previewKey
                    && reused?.item.sourceSize == item.sourceSize
                    ? reused?.preview : nil
                card.item = item; card.state = .off; card.preview = images[item.id] ?? preserved
                card.isHidden = waitsForPreviews && card.preview == nil && !card.previewUnavailable
                card.target = self; card.action = #selector(selectCard(_:))
                if card.superview !== document { document.addSubview(card) }
                return card
            }
            updatingPreviewLayout = true
            layoutCards(in: scroll, document: document, preserveScroll: false, initialImages: images)
            var origin = scrollPosition
            if let anchor = scrollAnchor, let offset = anchorOffset,
               let card = cards.first(where: { $0.item.id == anchor.item.id }) { origin.y = card.frame.minY - offset }
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(CGRect(origin: origin, size: scroll.contentView.bounds.size)).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
            document.layoutSubtreeIfNeeded()
            updatingPreviewLayout = false
            updateKeyViews()
            let fallback: NSView? = footerControls.last ?? contentView
            initialFirstResponder = keyboardSelection ? cards.first(where: { $0.isEnabled && !$0.isHidden }) ?? fallback : contentView
            makeFirstResponder(keyboardSelection
                ? cards.first(where: { $0.item.id == focusedID && $0.isEnabled && !$0.isHidden }) ?? initialFirstResponder
                : contentView)
            visibleIDs = visiblePreviewIDs
            animatePresentation(excluding: visibleExistingIDs, preserveExisting: true)
            animateInPlaceSettle(from: settledFrames, existingIDs: visibleExistingIDs)
            return
        }

        let oldFrames = Dictionary(uniqueKeysWithValues: oldCards.compactMap { card -> (CGWindowID, CGRect)? in
            guard let parent = card.superview, !card.isHidden else { return nil }
            let currentFrame = card.layer?.animation(forKey: "layoutHelperEntrance") != nil
                ? card.frame : (card.layer?.presentation()?.frame ?? card.frame)
            return (card.item.id, convertToScreen(parent.convert(currentFrame, to: nil)))
        })
        reusableCards = oldCards
        configure(in: frame, items: items, offerPermission: offerPermission, message: message,
                  keyboardTriggered: keyboardTriggered, images: images, waitForPreviews: waitForPreviews,
                  separateBackground: true)
        makeFirstResponder(keyboardSelection
            ? cards.first(where: { $0.item.id == focusedID && $0.isEnabled && !$0.isHidden }) ?? initialFirstResponder
            : contentView)
        if reusing, let scroll = scrollView {
            var origin = scrollPosition
            if let anchor = scrollAnchor, let offset = anchorOffset,
               let card = cards.first(where: { $0.item.id == anchor.item.id }) { origin.y = card.frame.minY - offset }
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(CGRect(origin: origin, size: scroll.contentView.bounds.size)).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        contentView?.layoutSubtreeIfNeeded(); displayIfNeeded()
        animatePresentation(excluding: visibleExistingIDs, preserveExisting: false)
        if reusing { animateReflow(from: oldFrames, regionChanged: regionChanged) }
        if !isVisible { makeKeyAndOrderFront(nil) }
    }

    private func orderedItems(from items: [Item], images: [CGWindowID: NSImage], waitForPreviews: Bool,
                              preservingVisible: Bool) -> [Item] {
        guard waitForPreviews else { return items }
        if preservingVisible {
            let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            let existingVisible = cards.filter { !$0.isHidden }.compactMap { itemsByID[$0.item.id] }
            let existingVisibleIDs = Set(existingVisible.map(\.id))
            let remaining = items.filter { !existingVisibleIDs.contains($0.id) }
            return existingVisible + remaining.filter { images[$0.id] != nil } + remaining.filter { images[$0.id] == nil }
        }
        return items.filter { images[$0.id] != nil } + items.filter { images[$0.id] == nil }
    }

    private func animateInPlaceSettle(from settledFrames: [CGWindowID: CGRect], existingIDs: Set<CGWindowID>) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for card in cards where existingIDs.contains(card.item.id) && !card.isHidden {
            guard card.layer?.animation(forKey: "layoutHelperEntrance") == nil,
                  let previous = settledFrames[card.item.id], let parent = card.superview,
                  let layer = card.layer else { continue }
            let current = convertToScreen(parent.convert(card.frame, to: nil))
            guard current.width > 0, current.height > 0 else { continue }
            if abs(previous.minX - current.minX) <= 1, abs(previous.minY - current.minY) <= 1,
               abs(previous.width - current.width) <= 1, abs(previous.height - current.height) <= 1 {
                continue
            }
            let scaleX = previous.width / current.width, scaleY = previous.height / current.height
            var transform = CATransform3DMakeScale(scaleX, scaleY, 1)
            transform.m41 = previous.minX - current.minX + current.width * layer.anchorPoint.x * (scaleX - 1)
            transform.m42 = current.maxY - previous.maxY + current.height * layer.anchorPoint.y * (scaleY - 1)
            layer.removeAnimation(forKey: "layoutHelperSettle")
            let animation = CABasicAnimation(keyPath: "transform")
            animation.fromValue = NSValue(caTransform3D: transform)
            animation.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            animation.duration = 0.18
            animation.timingFunction = PreviewLayerTransition.deceleration
            layer.add(animation, forKey: "layoutHelperSettle")
        }
    }

    private func animateReflow(from oldFrames: [CGWindowID: CGRect], regionChanged: Bool) {
        let duration: TimeInterval = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
        reflowUntil = ProcessInfo.processInfo.systemUptime + duration
        guard duration > 0 else { return }
        let viewport = scrollView.map { convertToScreen($0.convert($0.bounds, to: nil)) }
        for card in cards {
            guard let previous = oldFrames[card.item.id], let parent = card.superview,
                  let layer = card.layer, !card.isHidden else { continue }
            let current = convertToScreen(parent.convert(card.frame, to: nil))
            guard current.width > 0, current.height > 0 else { continue }
            let relocates = regionChanged && viewport?.contains(previous) != true
            if !relocates,
               abs(previous.minX - current.minX) <= 1, abs(previous.minY - current.minY) <= 1,
               abs(previous.width - current.width) <= 1, abs(previous.height - current.height) <= 1 {
                continue
            }
            let scaleX = previous.width / current.width, scaleY = previous.height / current.height
            var transform = CATransform3DMakeScale(scaleX, scaleY, 1)
            transform.m41 = previous.minX - current.minX + current.width * layer.anchorPoint.x * (scaleX - 1)
            transform.m42 = current.maxY - previous.maxY + current.height * layer.anchorPoint.y * (scaleY - 1)
            layer.removeAnimation(forKey: "layoutHelperReflow")
            let animation = CABasicAnimation(keyPath: relocates ? "opacity" : "transform")
            animation.fromValue = relocates ? 0 : NSValue(caTransform3D: transform)
            animation.toValue = relocates ? 1 : NSValue(caTransform3D: CATransform3DIdentity)
            animation.duration = duration
            animation.timingFunction = PreviewLayerTransition.deceleration
            layer.add(animation, forKey: "layoutHelperReflow")
        }
    }

    static func regionSlideOffset(from previous: CGRect, to next: CGRect) -> CGPoint {
        let dx = previous.midX - next.midX, dy = next.midY - previous.midY
        let distance = hypot(dx, dy)
        return distance > 0 ? CGPoint(x: dx / distance * 8, y: dy / distance * 8) : .zero
    }

    private func reconcileBackdrops(for regions: [CGRect], continuing: Bool = false) {
        let duration: TimeInterval = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
        if continuing, backdrops.count == regions.count, zip(backdrops, regions).allSatisfy({ $0.frame.intersects($1) }) {
            zip(backdrops, regions).forEach { $0.transitionFrame(to: $1, duration: duration) }
            return
        }
        for backdrop in backdrops where !regions.contains(backdrop.destinationFrame ?? backdrop.frame) {
            backdrop.stopFrameTransition(); backdrop.orderOut(nil)
        }
        backdrops = regions.map { region in
            let backdrop = backdrops.first(where: { ($0.destinationFrame ?? $0.frame) == region }) ?? {
                let surface = LayoutHelperSurface(notifications: notifications)
                surface.onDismiss = { [weak self] in self?.onDismiss?() }
                surface.prepare(in: region)
                return surface
            }()
            if !backdrop.isVisible {
                if isVisible { backdrop.order(.below, relativeTo: windowNumber) } else { backdrop.orderFront(nil) }
            }
            return backdrop
        }
    }

    func beginPlacement() {
        finishPresentation(); orderOut(nil)
        backdrops.first(where: { $0.frame == frame })?.orderOut(nil)
    }

    func configure(in frame: CGRect, items: [Item], offerPermission: Bool, message: String? = nil,
                   keyboardTriggered: Bool = false, images: [CGWindowID: NSImage] = [:],
                   waitForPreviews: Bool = false, separateBackground: Bool = false) {
        finishPresentation()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        keyboardSelection = keyboardTriggered; showingPermission = offerPermission
        let images = offerPermission ? [:] : images
        waitsForPreviews = waitForPreviews && !offerPermission; shownMessage = message
        let surface = prepare(in: frame, drawsBackground: !separateBackground)
        let width = surface.bounds.width, height = surface.bounds.height

        let close = LayoutHelperCloseButton(title: "×", target: self, action: #selector(dismissPicker))
        close.isBordered = false; close.wantsLayer = true
        close.font = .systemFont(ofSize: 22, weight: .regular)
        close.setAccessibilityLabel("Dismiss Layout Helper"); close.toolTip = "Dismiss (Escape)"
        let showClose = Defaults.layoutHelperCloseButton.enabled
        let closeSurface = BlurSurfaceView(
            frame: NSRect(x: width - LayoutHelperAppearance.controlInset - 15,
                          y: LayoutHelperAppearance.controlInset - 15, width: 30, height: 30),
            material: .popover, cornerRadius: 15, notifications: notifications, presentation: Self.blurPresentation
        )
        let closeContainer = LayoutHelperDocument(frame: closeSurface.content.bounds)
        closeContainer.autoresizingMask = [.width, .height]
        close.frame = closeContainer.bounds; close.autoresizingMask = [.width, .height]
        closeContainer.addSubview(close); closeSurface.content.addSubview(closeContainer)

        let footerHeight: CGFloat = offerPermission ? 48 : 0
        var footerControls: [NSView] = []
        if offerPermission {
            let permission = LayoutHelperPermissionButton(target: self, action: #selector(requestPermission))
            let buttonWidth = min(156, max(1, width - 40))
            permission.frame = NSRect(x: (width - buttonWidth) / 2, y: max(0, height - 40), width: buttonWidth, height: 28)
            permission.toolTip = "Window previews need Screen Recording access. Icons and titles still work."
            surface.addSubview(permission); footerControls.append(permission)
        }

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: max(1, height - footerHeight)))
        scrollView = scroll; scroll.automaticallyAdjustsContentInsets = false; scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true
        scroll.scrollerInsets = NSEdgeInsets(top: LayoutHelperAppearance.controlInset, left: 0,
                                             bottom: LayoutHelperAppearance.controlInset, right: 4)
        let document = LayoutHelperDocument(); scroll.documentView = document
        surface.addSubview(scroll)
        if showClose { surface.addSubview(closeSurface, positioned: .above, relativeTo: scroll) }
        let horizontal: CGFloat = min(24, width / 8)
        if let message {
            let label = NSTextField(wrappingLabelWithString: message)
            label.font = .systemFont(ofSize: 12)
            label.frame = NSRect(x: horizontal, y: 44, width: max(1, width - horizontal * 2), height: 36)
            document.addSubview(label)
        }

        candidateIDs = items.map(\.id)
        let displayItems = orderedItems(from: items, images: images, waitForPreviews: waitsForPreviews, preservingVisible: false)
        cards = displayItems.map { item in
            let reused = reusableCards.first { $0.item.id == item.id }
            let card = reused ?? LayoutHelperCard(item: item)
            let preserved = !offerPermission
                && reused?.item.previewKey == item.previewKey
                && reused?.item.sourceSize == item.sourceSize
                ? reused?.preview : nil
            card.item = item; card.state = .off; card.preview = images[item.id] ?? preserved
            card.isHidden = waitsForPreviews && card.preview == nil
            card.target = self; card.action = #selector(selectCard(_:))
            document.addSubview(card)
            return card
        }
        reusableCards.removeAll()
        layoutCards(in: scroll, document: document, preserveScroll: false, initialImages: images)

        self.footerControls = footerControls + (showClose ? [close] : [])
        updateKeyViews()
        let fallback: NSView? = showClose ? close : contentView
        initialFirstResponder = keyboardSelection ? cards.first(where: { $0.isEnabled && !$0.isHidden }) ?? fallback : contentView
        scroll.contentView.postsBoundsChangedNotifications = true
        visibleIDs = visiblePreviewIDs
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView, queue: .main) { [weak self] _ in
                guard let self else { return }
                if !self.updatingPreviewLayout { self.finishPresentation() }
                let ids = self.visiblePreviewIDs
                if ids != self.visibleIDs { self.visibleIDs = ids; self.onVisiblePreviewsChanged?() }
            }
    }

    private func layoutCards(in scroll: NSScrollView, document: NSView, preserveScroll: Bool,
                             initialImages: [CGWindowID: NSImage]? = nil) {
        let wasUpdating = updatingPreviewLayout
        updatingPreviewLayout = true
        defer { updatingPreviewLayout = wasUpdating }
        let top: CGFloat = shownMessage == nil ? 44 : 84, bottom: CGFloat = 24
        let horizontal: CGFloat = min(24, scroll.frame.width / 8)
        let sizes = cards.map { card -> CGSize in
            let imageSize = (initialImages?[card.item.id] ?? card.preview)?.size
            if initialImages != nil && card.item.isMinimized {
                let sourceAspect = card.item.sourceSize.width / max(1, card.item.sourceSize.height)
                let imageAspect = (imageSize?.width ?? card.item.sourceSize.width) / max(1, imageSize?.height ?? card.item.sourceSize.height)
                if abs(imageAspect - sourceAspect) > max(sourceAspect, imageAspect) * 0.005 {
                    return LayoutHelperPreviewLayout.sourceSize(for: nil, fallback: card.item.sourceSize)
                }
            }
            return LayoutHelperPreviewLayout.sourceSize(for: imageSize, fallback: card.item.sourceSize)
        }
        let arrangement = LayoutHelperPreviewLayout.arrange(
            sizes: sizes, in: CGSize(width: max(1, scroll.contentSize.width - horizontal * 2),
                                     height: max(1, scroll.contentSize.height - top - bottom)),
            compact: showingPermission,
            expandedCards: cards.map { $0.item.isMinimized || $0.previewUnavailable || (!waitsForPreviews && $0.preview == nil) }
        )
        let origin = scroll.contentView.bounds.origin
        document.setFrameSize(NSSize(width: scroll.contentSize.width, height: top + arrangement.height + bottom))
        for (card, frame) in zip(cards, arrangement.frames) { card.layoutSlot = frame.offsetBy(dx: horizontal, dy: top) }
        if preserveScroll {
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(CGRect(origin: origin, size: scroll.contentView.bounds.size)).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
            let ids = visiblePreviewIDs
            if ids != visibleIDs { visibleIDs = ids; onVisiblePreviewsChanged?() }
        }
    }

    private func updateKeyViews() {
        let controls: [NSView] = cards.filter { $0.isEnabled && !$0.isHidden } + footerControls
        for (index, control) in controls.enumerated() { control.nextKeyView = controls[(index + 1) % controls.count] }
    }

    func updateImage(_ image: NSImage, for id: CGWindowID) { applyImages([id: image]) }
    func updateImages(_ images: [CGWindowID: NSImage]) { applyImages(images) }

    private func applyImages(_ images: [CGWindowID: NSImage], rearranging: Bool = false) {
        guard !showingPermission else { return }
        var geometryChanged = rearranging, updated: [LayoutHelperCard] = []
        for card in cards {
            guard let image = images[card.item.id] else { continue }
            if card.preview !== image {
                let previous = LayoutHelperPreviewLayout.sourceSize(for: card.preview?.size, fallback: card.item.sourceSize)
                let next = LayoutHelperPreviewLayout.sourceSize(for: image.size, fallback: card.item.sourceSize)
                geometryChanged = geometryChanged || previous != next
                card.preview = image
            }
            updated.append(card)
        }
        if geometryChanged, let scroll = scrollView, let document = scroll.documentView {
            layoutCards(in: scroll, document: document, preserveScroll: true)
        }
        reveal(updated)
    }

    func previewFailed(for id: CGWindowID) {
        guard let card = cards.first(where: { $0.item.id == id }) else { return }
        if card.preview == nil { card.previewUnavailable = true }
        reveal([card])
    }

    private func reveal(_ updated: [LayoutHelperCard]) {
        let entering = updated.filter { $0.isHidden }
        guard !entering.isEmpty else { return }
        entering.forEach { $0.isHidden = false }
        let ids = Set(entering.map { $0.item.id })
        animatePresentation(excluding: Set(cards.filter { !ids.contains($0.item.id) }.map { $0.item.id }), preserveExisting: true)
        updateKeyViews()
        if keyboardSelection, !(firstResponder is LayoutHelperCard), firstResponder === initialFirstResponder,
           let visible = cards.first(where: { !$0.isHidden && $0.isEnabled && $0.superview?.visibleRect.intersects($0.frame) == true }) {
            let origin = scrollView?.contentView.bounds.origin
            makeFirstResponder(visible)
            if let origin, let scroll = scrollView {
                scroll.contentView.scroll(to: origin); scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        visibleIDs = visiblePreviewIDs
    }

    func showSelection(inProgress id: CGWindowID) {
        if let card = cards.first(where: { $0.item.id == id }) { card.state = .on; card.needsDisplay = true }
    }

    func animatePresentation(excluding existingIDs: Set<CGWindowID> = [],
                             reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                             preserveExisting: Bool = false) {
        if !preserveExisting { finishPresentation() }
        let entering = cards.filter {
            !$0.isHidden && !existingIDs.contains($0.item.id) && $0.superview?.visibleRect.intersects($0.frame) == true
        }
        let stagger = min(0.025, 0.1 / Double(max(1, entering.count - 1))), start = CACurrentMediaTime()
        let largest = entering.map { sqrt($0.frame.width * $0.frame.height) }.max() ?? 1
        for (index, card) in entering.enumerated() {
            guard let layer = card.layer else { continue }
            let slideOffset = regionEntranceOffset
            let weight = min(1, sqrt(card.frame.width * card.frame.height) / max(1, largest))
            let duration: TimeInterval = slideOffset != nil ? 0.12 : (reduceMotion ? 0.08 : 0.24 + Double(weight) * 0.055)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.toValue = 1
            fade.duration = slideOffset != nil || reduceMotion ? duration : 0.1
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            var animations: [CAAnimation] = [fade]
            if !reduceMotion && !(slideOffset != nil && preserveExisting) {
                var transform = CATransform3DIdentity
                if let slideOffset {
                    transform = CATransform3DMakeTranslation(slideOffset.x, slideOffset.y, 0)
                } else {
                    let scale: CGFloat = 0.96
                    let anchor = CGPoint(x: layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x,
                                         y: layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y)
                    transform = CATransform3DMakeScale(scale, scale, 1)
                    transform.m41 = (anchor.x - layer.bounds.midX) * (scale - 1)
                    transform.m42 = (anchor.y - layer.bounds.midY) * (scale - 1) - (12 + weight * 8)
                }
                let move = CABasicAnimation(keyPath: "transform")
                move.fromValue = NSValue(caTransform3D: transform)
                move.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                move.duration = duration; move.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.25, 1)
                animations.append(move)
            }
            let group = CAAnimationGroup()
            group.animations = animations; group.duration = duration; group.fillMode = .backwards
            group.beginTime = layer.convertTime(start + (slideOffset != nil || reduceMotion ? 0 : Double(index) * stagger), from: nil)
            layer.add(group, forKey: "layoutHelperEntrance")
        }
    }

    private func finishPresentation() {
        for card in cards {
            card.layer?.removeAnimation(forKey: "layoutHelperEntrance")
            card.layer?.removeAnimation(forKey: "layoutHelperReflow")
            card.layer?.removeAnimation(forKey: "layoutHelperSettle")
        }
    }

    func dismiss() {
        reflowUntil = 0; reusableCards.removeAll()
        backdrops.forEach { $0.stopFrameTransition(); $0.orderOut(nil) }; backdrops.removeAll()
        finishPresentation()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }; scrollObserver = nil
        orderOut(nil); regionEntranceOffset = nil; cards.removeAll(); footerControls.removeAll(); contentView = nil
    }

    override func sendEvent(_ event: NSEvent) {
        if isTransitioning, [.leftMouseDown, .leftMouseUp, .rightMouseDown].contains(event.type)
            || (event.type == .keyDown && [36, 76, 49].contains(event.keyCode)) { return }
        if [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel].contains(event.type) { finishPresentation() }
        if event.type == .leftMouseDown { setKeyboardSelection(false) }
        if event.type == .keyDown, [48, 123, 124, 125, 126, 36, 76, 49].contains(event.keyCode) {
            let entering = !keyboardSelection
            setKeyboardSelection(true)
            if entering, let first = cards.first(where: { $0.isEnabled && !$0.isHidden }) {
                makeFirstResponder(first); first.scrollToVisible(first.bounds)
                if [48, 123, 124, 125, 126].contains(event.keyCode) { return }
            }
            if [123, 124, 125, 126].contains(event.keyCode) { moveSelection(keyCode: event.keyCode); return }
            if [36, 76, 49].contains(event.keyCode), let card = firstResponder as? LayoutHelperCard {
                card.performClick(nil); return
            }
        }
        super.sendEvent(event)
    }

    private func setKeyboardSelection(_ enabled: Bool) {
        keyboardSelection = enabled
        if !enabled { makeFirstResponder(contentView) }
        cards.forEach { $0.needsDisplay = true }
    }

    private func moveSelection(keyCode: UInt16) {
        let eligible = cards.filter { $0.isEnabled && !$0.isHidden }
        guard !eligible.isEmpty else { return }
        let current = firstResponder as? LayoutHelperCard
        var destination: LayoutHelperCard?
        if let current, let index = eligible.firstIndex(of: current) {
            if keyCode == 123 || keyCode == 124 {
                destination = eligible[(index + (keyCode == 123 ? -1 : 1) + eligible.count) % eligible.count]
            } else {
                let down = keyCode == 125
                destination = eligible.filter { down ? $0.frame.midY > current.frame.midY + 1 : $0.frame.midY < current.frame.midY - 1 }
                    .min { abs($0.frame.midY - current.frame.midY) * 2 + abs($0.frame.midX - current.frame.midX)
                         < abs($1.frame.midY - current.frame.midY) * 2 + abs($1.frame.midX - current.frame.midX) }
            }
        }
        if let destination = destination ?? current ?? eligible.first {
            makeFirstResponder(destination); destination.scrollToVisible(destination.bounds)
        }
    }

    @objc private func dismissPicker() { onDismiss?() }
    @objc private func requestPermission() { onPermission?() }
    @objc private func selectCard(_ sender: LayoutHelperCard) { onSelect?(sender.item.id) }
}
