import Cocoa
import ScreenCaptureKit

enum WindowDividerCapturePermission {
    static let changed = Notification.Name("windowDividerCapturePermissionChanged")
    private static var checking = false
    private static var requesting = false
    private static var revision = 0
    private static var cachedAllowed = false
    private static var checkedAt: TimeInterval = -.infinity

    static var previewsSupported: Bool {
        if #available(macOS 14, *) { return true }
        return false
    }

    static var previewsAllowed: Bool {
        guard previewsSupported else { return false }
        if !checking, !requesting, ProcessInfo.processInfo.systemUptime - checkedAt > 1 {
            checking = true
            let previousRevision = revision
            DispatchQueue.global(qos: .utility).async {
                let allowed = CGPreflightScreenCaptureAccess()
                DispatchQueue.main.async {
                    checking = false
                    guard previousRevision == revision else { return }
                    setAllowed(allowed)
                }
            }
        }
        return cachedAllowed
    }

    private static func setAllowed(_ allowed: Bool) {
        let changedValue = cachedAllowed != allowed
        cachedAllowed = allowed
        checkedAt = ProcessInfo.processInfo.systemUptime
        if changedValue { NotificationCenter.default.post(name: changed, object: nil) }
    }

    static func guideIfNeeded(explanation: @escaping () -> NSAlert,
                              onDecline: @escaping () -> Void = {},
                              completion: @escaping () -> Void = {}) {
        guard #available(macOS 14, *), !requesting else { completion(); return }
        requesting = true
        revision += 1
        Task { @MainActor in
            defer { requesting = false; completion() }
            let outcome = await WindowDividerCapturePermissionFlow(
                isAllowed: { CGPreflightScreenCaptureAccess() },
                explain: {
                    NSApp.activate(ignoringOtherApps: true)
                    return explanation().runModal() == .alertFirstButtonReturn
                },
                request: {
                    do {
                        _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                        return true
                    } catch {
                        return false
                    }
                },
                openSettings: {
                    let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
                    if !NSWorkspace.shared.open(url) {
                        AlertUtil.oneButtonAlert(question: String(localized: "Enable Screen Recording for Rectangle"),
                            text: String(localized: "Enable Rectangle in System Settings → Privacy & Security → Screen & System Audio Recording."))
                    }
                }
            ).run()
            setAllowed(outcome == .allowed)
            if outcome == .declined { onDecline() }
        }
    }
}

@MainActor struct WindowDividerCapturePermissionFlow {
    enum Outcome { case allowed, declined, needsSettings }

    let isAllowed: () -> Bool
    let explain: () -> Bool
    let request: () async -> Bool
    let openSettings: () -> Void

    func run() async -> Outcome {
        if isAllowed() { return .allowed }
        guard explain() else { return .declined }
        if await request() || isAllowed() { return .allowed }
        openSettings()
        return .needsSettings
    }
}

final class WindowDividerSnapshot {
    private static let imageContext = CIContext(options: [.cacheIntermediates: false])

    static func coverageFrame(for frame: CGRect, screenFrame: CGRect) -> CGRect {
        // AppKit coordinates: reserve the native shadow below the pair.
        CGRect(x: frame.minX, y: frame.minY - 64, width: frame.width,
               height: frame.height + 64).intersection(screenFrame)
    }

    private var contentTask: Any?
    private var capturing = false

    static var enabled: Bool {
        shouldCapture(enhanced: Defaults.windowDividerEnhanced.enabled) { WindowDividerCapturePermission.previewsAllowed }
    }

    static func shouldCapture(enhanced: Bool, hasAccess: () -> Bool) -> Bool {
        enhanced && hasAccess()
    }

    static func captureExplanation() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Enable enhanced divider transitions?")
        alert.informativeText = String(localized: "A temporary screenshot covers the pair while its windows resize. This requires Screen Recording access. Rectangle does not save the image or record audio.")
        alert.addButton(withTitle: String(localized: "Enable Enhanced Transitions"))
        alert.addButton(withTitle: String(localized: "Use Standard Transitions"))
        return alert
    }

    func prepare() {
        guard #available(macOS 14, *), Self.enabled, !capturing, contentTask == nil else { return }
        contentTask = Task { try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
    }

    func clear() {
        if #available(macOS 14, *), let task = contentTask as? Task<SCShareableContent?, Never> { task.cancel() }
        contentTask = nil
    }

    @MainActor func capture(frame: CGRect, displayID: CGDirectDisplayID, scale: CGFloat) async -> CGImage? {
        guard #available(macOS 14, *), Self.enabled, !Task.isCancelled, !capturing else { return nil }
        if contentTask == nil { prepare() }
        capturing = true
        defer { capturing = false }
        do {
            guard let task = contentTask as? Task<SCShareableContent?, Never>, let content = await task.value,
                  !Task.isCancelled, Self.enabled,
                  let display = content.displays.first(where: { $0.displayID == displayID }),
                  display.frame.contains(frame) else { return nil }
            let applications = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            guard !applications.isEmpty else { return nil }
            let filter = SCContentFilter(display: display, excludingApplications: applications, exceptingWindows: [])
            let config = Self.configuration(frame: frame, displayFrame: display.frame, scale: scale)
            // Use captureSampleBuffer because captureImage can omit native window shadows on macOS 26.
            let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
            guard !Task.isCancelled, let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
            return await Task.detached(priority: .userInitiated) {
                let image = CIImage(cvPixelBuffer: buffer)
                return Self.imageContext.createCGImage(image, from: image.extent)
            }.value
        } catch { return nil }
    }

    @available(macOS 14, *) static func configuration(frame: CGRect, displayFrame: CGRect, scale: CGFloat) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.sourceRect = frame.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY)
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        return config
    }
}
