/// SwitcherThumbnails.swift

import Cocoa
import ScreenCaptureKit

/// The last picture of each window. The switcher shows these at once and refreshes the ones it shows,
/// so a press never waits for a capture.
enum SwitcherThumbnails {
    /// Main thread only.
    private(set) static var images: [CGWindowID: CGImage] = [:]

    /// Pictures need Screen Recording; without it the switcher shows app icons.
    static var allowed: Bool { CGPreflightScreenCaptureAccess() }

    /// Asks for Screen Recording once; macOS shows its own prompt or points to System Settings.
    static func requestAccess() {
        if !allowed { CGRequestScreenCaptureAccess() }
    }

    /// Captures the given windows in the background and calls `done` on the main thread for each new
    /// picture. Windows that cannot be captured, such as minimized ones, keep their last picture. Main thread.
    ///
    /// Captures are throttled: macOS's capture service stalls, for every app, when flooded with one-shot
    /// captures. Windows pictured in the last few seconds at their current size are skipped, at most two captures run at once, the
    /// list of capturable windows is fetched at most once a second, and what is still waiting when the
    /// panel closes is dropped.
    static func refresh(_ windows: [(number: CGWindowID, frame: CGRect)], maxPoints: CGSize, done: @escaping (CGWindowID) -> Void) {
        let now = Date()
        let due = windows.filter { thumbnailIsDue(captured: captured[$0.number], size: $0.frame.size, now: now) }
        guard allowed, !due.isEmpty else { return }
        // The panel may show on any display; the sharpest one decides, so pictures are never blurry.
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        let round = lock.withLock { generation }
        queue.async {
            guard let content = shareableContent() else { return }
            let byNumber = Dictionary(content.windows.map { ($0.windowID, $0) }) { first, _ in first }
            for window in due {
                guard lock.withLock({ generation }) == round else { return }  // the panel closed meanwhile
                guard let shareable = byNumber[window.number], window.frame.width > 0, window.frame.height > 0 else { continue }
                let fit = min(1, maxPoints.width / window.frame.width, maxPoints.height / window.frame.height)
                let config = SCStreamConfiguration()
                config.width = max(1, Int(window.frame.width * fit * scale))
                config.height = max(1, Int(window.frame.height * fit * scale))
                config.showsCursor = false
                // A capture that never finishes, as when the capture service stalls, must not hold the
                // queue for good: after two seconds this round ends, and its slot comes back if it ever does.
                guard inFlight.wait(timeout: .now() + 2) == .success else { return }
                guard lock.withLock({ generation }) == round else {  // the panel closed while waiting for a slot
                    inFlight.signal()
                    return
                }
                SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: shareable),
                                                 configuration: config) { image, _ in
                    inFlight.signal()
                    guard let image else { return }
                    DispatchQueue.main.async {
                        images[window.number] = image
                        captured[window.number] = (Date(), window.frame.size)
                        done(window.number)
                    }
                }
            }
        }
    }

    /// Drops captures still waiting, for example when the panel closes. Main thread.
    static func cancelPending() {
        lock.withLock { generation += 1 }
    }

    /// Drops pictures of windows that are gone. Main thread only.
    static func keep(only present: Set<CGWindowID>) {
        images = images.filter { present.contains($0.key) }
        captured = captured.filter { present.contains($0.key) }
    }

    /// Main thread only.
    /// When each picture was taken, and the window's size then.
    private static var captured: [CGWindowID: (at: Date, size: CGSize)] = [:]
    private static let queue = DispatchQueue(label: "WindowSwitcher.thumbnails", qos: .userInitiated)
    private static let inFlight = DispatchSemaphore(value: 2)
    private static let lock = NSLock()
    private static var generation = 0
    /// Only touched on `queue`.
    private static var content: (list: SCShareableContent, at: Date)?

    /// On `queue`: the capturable windows, fetched again only when the last list is a second old.
    private static func shareableContent() -> SCShareableContent? {
        if let content, Date().timeIntervalSince(content.at) < 1 { return content.list }
        let fetched = DispatchSemaphore(value: 0)
        var list: SCShareableContent?
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { result, _ in
            list = result
            fetched.signal()
        }
        guard fetched.wait(timeout: .now() + 2) == .success else { return nil }  // the capture service stalls
        content = list.map { ($0, Date()) }
        return list
    }
}
