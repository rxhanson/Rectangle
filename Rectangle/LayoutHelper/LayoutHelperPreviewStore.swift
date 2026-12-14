import AppKit
import ScreenCaptureKit

enum LayoutHelperCapturePermission {
    static let changed = Notification.Name("layoutHelperCapturePermissionChanged")
    private static var checking = false, requesting = false
    private static var revision = 0
    private static var checkedAt: TimeInterval = -.infinity

    static var previewsSupported: Bool {
        if #available(macOS 14, *) { return true }
        return false
    }

    /// The last known Screen Recording state. Call `refresh()` to update it; `changed` is posted when it flips.
    private(set) static var previewsAllowed = false

    /// Re-checks Screen Recording access in the background, at most once a second.
    /// A permission request in progress takes precedence over the result.
    static func refresh() {
        guard previewsSupported, !checking, !requesting,
              ProcessInfo.processInfo.systemUptime - checkedAt > 1 else { return }
        checking = true
        let previous = revision
        DispatchQueue.global(qos: .utility).async {
            let allowed = CGPreflightScreenCaptureAccess()
            DispatchQueue.main.async {
                checking = false
                guard previous == revision else { return }
                setAllowed(allowed)
            }
        }
    }

    private static func setAllowed(_ allowed: Bool) {
        let didChange = previewsAllowed != allowed
        previewsAllowed = allowed
        checkedAt = ProcessInfo.processInfo.systemUptime
        if didChange { NotificationCenter.default.post(name: changed, object: nil) }
    }

    static func requestHelperPreviews(completion: @escaping () -> Void = {}) {
        guard #available(macOS 14, *), !requesting else {
            completion()
            return
        }
        requesting = true
        revision += 1
        Task { @MainActor in
            defer {
                requesting = false
                completion()
            }
            if CGPreflightScreenCaptureAccess() {
                setAllowed(true)
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = String(localized: "Enable window thumbnails?")
            alert.informativeText = String(localized: "Screen Recording access lets Layout Helper show window thumbnails. Otherwise, it uses icons and titles. No images are saved or audio captured.")
            alert.addButton(withTitle: String(localized: "Enable Previews"))
            alert.addButton(withTitle: String(localized: "Use Icons and Titles"))
            guard alert.runModal() == .alertFirstButtonReturn else {
                setAllowed(false)
                return
            }
            let granted = (try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)) != nil
                || CGPreflightScreenCaptureAccess()
            setAllowed(granted)
            if !granted {
                let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
                if !NSWorkspace.shared.open(url) {
                    AlertUtil.oneButtonAlert(question: String(localized: "Enable Screen Recording for Rectangle"),
                                             text: String(localized: "Enable Rectangle in System Settings → Privacy & Security → Screen & System Audio Recording."))
                }
            }
        }
    }
}

struct LayoutHelperPreviewKey: Hashable {
    let id: CGWindowID, pid: pid_t, width: Int, height: Int
    var captureWidth: Int = 420, captureHeight: Int = 260, captureScale: CGFloat = 1

    func on(_ screen: NSScreen) -> Self {
        let region = CGSize(width: screen.visibleFrame.width, height: screen.visibleFrame.height / 2)
        let inset = LayoutHelperPreviewLayout.inset(for: region)
        let scale: CGFloat = screen.backingScaleFactor >= 2 ? 2 : 1
        var key = self
        key.captureWidth = Int(max(1, min(420, floor(region.width - inset * 2 - 40))) * scale)
        key.captureHeight = Int(260 * scale)
        key.captureScale = scale
        return key
    }
}

enum LayoutHelperPreviewValidation {
    static func isValid(_ image: CGImage) -> Bool {
        guard image.width > 1, image.height > 1 else { return false }
        if hasNonZeroAlpha(image, width: 16, height: 16, quality: .low) { return true }
        guard image.width <= 2048, image.height <= 2048 else { return false }
        return hasNonZeroAlpha(image, width: image.width, height: image.height, quality: .none)
    }

    private static func hasNonZeroAlpha(_ image: CGImage, width: Int, height: Int,
                                        quality: CGInterpolationQuality) -> Bool {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = quality
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 0 }
        }
    }
}

/// Main-thread queue with bounded in-flight captures; generations discard stale results.
final class LayoutHelperCaptureQueue<Key: Hashable, Value> {
    private let load: (Key) async -> Value?
    var completed: (Key, Value) -> Void = { _, _ in }
    var failed: (Key) -> Void = { _ in }
    private let maxConcurrent: Int
    private var waiting: [Key] = [], running = Set<Key>(), runningGeneration: [Key: Int] = [:]
    private var generation = 0, tasks: [Key: Task<Void, Never>] = [:]
    private(set) var activeCount = 0

    init(maxConcurrent: Int = 2, load: @escaping (Key) async -> Value?) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.load = load
    }

    func replace(with keys: [Key]) {
        var seen = Set<Key>()
        waiting = keys.filter { runningGeneration[$0] != generation && seen.insert($0).inserted }
        pump()
    }

    func stop() {
        waiting.removeAll()
        generation += 1
        tasks.values.forEach { $0.cancel() }
    }

    private func pump() {
        while activeCount < maxConcurrent, let index = waiting.firstIndex(where: { !running.contains($0) }) {
            let key = waiting.remove(at: index)
            running.insert(key)
            activeCount += 1
            let epoch = generation
            runningGeneration[key] = epoch
            tasks[key] = Task { @MainActor [weak self] in
                guard let self else { return }
                let value = Task.isCancelled ? nil : await self.load(key)
                self.tasks[key] = nil
                self.running.remove(key)
                self.runningGeneration[key] = nil
                self.activeCount -= 1
                if !Task.isCancelled, self.generation == epoch {
                    if let value { self.completed(key, value) } else { self.failed(key) }
                }
                self.pump()
            }
        }
    }
}

final class LayoutHelperImageCache<Key: Hashable> {
    /// How long a captured thumbnail stays usable.
    static var maximumAge: TimeInterval { 120 }

    private struct Entry {
        let image: CGImage
        let captured: TimeInterval
        let cost: Int
        var access: UInt64
    }
    private var entries: [Key: Entry] = [:]
    private var access: UInt64 = 0
    private(set) var byteCount = 0
    let byteLimit: Int

    init(byteLimit: Int = 32 * 1024 * 1024) { self.byteLimit = byteLimit }

    func image(for key: Key, now: TimeInterval, maximumAge: TimeInterval = LayoutHelperImageCache.maximumAge) -> CGImage? {
        guard var entry = entries[key] else { return nil }
        guard now - entry.captured <= maximumAge else {
            remove(key)
            return nil
        }
        access += 1
        entry.access = access
        entries[key] = entry
        return entry.image
    }

    func image(matching predicate: (Key) -> Bool, now: TimeInterval) -> CGImage? {
        guard let key = entries.filter({ predicate($0.key) && now - $0.value.captured <= Self.maximumAge })
            .max(by: { $0.value.captured < $1.value.captured })?.key else { return nil }
        return image(for: key, now: now)
    }

    func isFresh(_ key: Key, now: TimeInterval) -> Bool { entries[key].map { now - $0.captured < 2 } ?? false }

    func insert(_ image: CGImage, for key: Key, now: TimeInterval) {
        guard LayoutHelperPreviewValidation.isValid(image) else { return }
        let cost = image.bytesPerRow * image.height
        guard cost <= byteLimit else { return }
        remove(key)
        while byteCount + cost > byteLimit, let oldest = entries.min(by: { $0.value.access < $1.value.access })?.key {
            remove(oldest)
        }
        access += 1
        entries[key] = Entry(image: image, captured: now, cost: cost, access: access)
        byteCount += cost
    }

    func remove(_ key: Key) { if let old = entries.removeValue(forKey: key) { byteCount -= old.cost } }

    func prune(now: TimeInterval, keeping: (Key) -> Bool = { _ in true }) {
        for key in Array(entries.keys) where !keeping(key) || now - entries[key]!.captured > Self.maximumAge { remove(key) }
    }

    func removeAll() {
        entries.removeAll()
        byteCount = 0
    }
}

final class LayoutHelperPreviewStore {
    private typealias Cache = LayoutHelperImageCache<LayoutHelperPreviewKey>
    private let cache = Cache()
    private var wanted = Set<LayoutHelperPreviewKey>()
    private var deliver: ((LayoutHelperPreviewKey, NSImage) -> Void)?
    private var failureDelivery: ((LayoutHelperPreviewKey) -> Void)?
    private var expiry: DispatchWorkItem?, pressure: DispatchSourceMemoryPressure?
    private var contentTask: Any?, contentDate: TimeInterval = 0
    private var failures: [LayoutHelperPreviewKey: TimeInterval] = [:]
    private var suspensionReasons = Set<String>()
    private var waitsForFootprint = true
    private var canCapture: Bool { suspensionReasons.isEmpty && Defaults.layoutHelper.userEnabled && LayoutHelperCapturePermission.previewsAllowed }

    private lazy var queue: LayoutHelperCaptureQueue<LayoutHelperPreviewKey, CGImage> = {
        let queue = LayoutHelperCaptureQueue<LayoutHelperPreviewKey, CGImage>(maxConcurrent: 4) { [weak self] key in
            guard #available(macOS 14, *), let self, self.canCapture else { return nil }
            return await self.capture(key)
        }
        queue.completed = { [weak self] key, image in
            guard let self, self.canCapture else { return }
            self.failures[key] = nil
            self.cache.insert(image, for: key, now: Date.timeIntervalSinceReferenceDate)
            if self.wanted.contains(key) {
                self.deliver?(key, NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
            }
            self.scheduleExpiry()
        }
        queue.failed = { [weak self] key in
            guard let self, self.wanted.contains(key) else { return }
            self.failures[key] = Date.timeIntervalSinceReferenceDate
            if let image = self.cached(key) { self.deliver?(key, image) } else { self.failureDelivery?(key) }
        }
        return queue
    }()

    init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in self?.clear() }
        source.resume()
        pressure = source
    }

    deinit {
        pressure?.cancel()
        expiry?.cancel()
    }

    func cached(_ key: LayoutHelperPreviewKey) -> NSImage? {
        let now = Date.timeIntervalSinceReferenceDate
        guard let image = cache.image(for: key, now: now) ?? cache.image(matching: {
            $0.id == key.id && $0.pid == key.pid
        }, now: now) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    func request(_ keys: [LayoutHelperPreviewKey], waitForFootprint: Bool = true,
                 onFailure: ((LayoutHelperPreviewKey) -> Void)? = nil,
                 deliver: ((LayoutHelperPreviewKey, NSImage) -> Void)? = nil) {
        guard #available(macOS 14, *), canCapture else {
            clear()
            return
        }
        let now = Date.timeIntervalSinceReferenceDate
        waitsForFootprint = waitForFootprint
        wanted = Set(keys)
        self.deliver = deliver
        failureDelivery = onFailure
        cache.prune(now: now)
        failures = failures.filter { now - $0.value < 5 }
        for key in keys where failures[key] != nil && !cache.isFresh(key, now: now) { onFailure?(key) }
        queue.replace(with: keys.filter { !cache.isFresh($0, now: now) && failures[$0] == nil })
    }

    func stop() {
        wanted.removeAll()
        deliver = nil
        failureDelivery = nil
        queue.stop()
        scheduleExpiry()
    }

    func clear() {
        wanted.removeAll()
        deliver = nil
        failureDelivery = nil
        queue.stop()
        cache.removeAll()
        failures.removeAll()
        contentTask = nil
        expiry?.cancel()
    }

    func suspend(_ reason: String) {
        suspensionReasons.insert(reason)
        clear()
    }
    func resume(_ reason: String) { suspensionReasons.remove(reason) }
    func removeClosedWindows(live: Set<CGWindowID>) { cache.prune(now: Date.timeIntervalSinceReferenceDate) { live.contains($0.id) } }

    private func scheduleExpiry() {
        expiry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.clear() }
        expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Cache.maximumAge, execute: work)
    }

    @MainActor private func waitForFootprint() async {
        while !Task.isCancelled, NSApp.windows.contains(where: { ($0 as? FootprintWindow)?.isAnimating == true }) {
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
    }

    @MainActor @available(macOS 14.0, *)
    private func capture(_ key: LayoutHelperPreviewKey) async -> CGImage? {
        if waitsForFootprint { await waitForFootprint() }
        guard !Task.isCancelled, canCapture else { return nil }
        let now = Date.timeIntervalSinceReferenceDate
        if contentTask == nil || now - contentDate > 2 {
            contentDate = now
            contentTask = Task { try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) }
        }
        guard let task = contentTask as? Task<SCShareableContent?, Never>,
              let content = await task.value,
              let window = content.windows.first(where: { $0.windowID == key.id && $0.owningApplication?.processID == key.pid }),
              !Task.isCancelled, canCapture else { return nil }
        if waitsForFootprint { await waitForFootprint() }
        guard !Task.isCancelled, canCapture, LayoutHelperGeometry.valid(window.frame.size, minimum: 1) else { return nil }
        do {
            let config = Self.screenshotConfiguration(for: window.frame.size,
                limit: CGSize(width: key.captureWidth, height: key.captureHeight), sourceScale: key.captureScale)
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
            guard !Task.isCancelled else { return nil }
            let valid = await Task.detached(priority: .userInitiated) { LayoutHelperPreviewValidation.isValid(image) }.value
            return !Task.isCancelled && valid ? image : nil
        } catch {
            // The queue's `failed` handler records the failure.
            return nil
        }
    }

    static func pixelSize(for size: CGSize, limit: CGSize, sourceScale: CGFloat) -> CGSize {
        let scale = min(sourceScale, limit.width / max(1, size.width), limit.height / max(1, size.height))
        return CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))
    }

    @available(macOS 14.0, *)
    static func screenshotConfiguration(for size: CGSize, limit: CGSize = CGSize(width: 420, height: 260),
                                        sourceScale: CGFloat = 1) -> SCStreamConfiguration {
        let pixels = pixelSize(for: size, limit: limit, sourceScale: sourceScale)
        let config = SCStreamConfiguration()
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        return config
    }
}
