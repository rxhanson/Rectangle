/// StageUtil.swift

import Foundation

class StageUtil {
    private static let windowManagerDefaults = UserDefaults(suiteName: "com.apple.WindowManager")
    private static let dockDefaults = UserDefaults(suiteName: "com.apple.dock")
    private static var cachedSnapshot: StripSnapshot?

    private final class StripSnapshot {
        let windows = WindowUtil.getWindowList(forceRefresh: true)
        lazy var strips = StageUtil.stageStripElements()
        var visibility = [NSScreen: Bool]()
    }
    
    static var stageCapable: Bool {
        guard #available(macOS 13, *) else {
            return false
        }
        return true
    }
    
    static var stageEnabled: Bool {
        guard let value = windowManagerDefaults?.object(forKey: "GloballyEnabled") as? Bool else {
            return false
        }
        return value
    }

    static func observeEnabled(_ change: @escaping () -> Void) -> NSObject? {
        guard stageCapable, let windowManagerDefaults else { return nil }
        return EnabledObservation(defaults: windowManagerDefaults, change: change)
    }

    private final class EnabledObservation: NSObject {
        private let defaults: UserDefaults
        private let change: () -> Void

        init(defaults: UserDefaults, change: @escaping () -> Void) {
            self.defaults = defaults
            self.change = change
            super.init()
            defaults.addObserver(self, forKeyPath: "GloballyEnabled", options: [], context: nil)
        }

        deinit { defaults.removeObserver(self, forKeyPath: "GloballyEnabled") }

        override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                   change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
            guard keyPath == "GloballyEnabled" else {
                super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
                return
            }
            DispatchQueue.main.async { [weak self] in self?.change() }
        }
    }
    
    static var stageStripShow: Bool {
        guard let value = windowManagerDefaults?.object(forKey: "AutoHide") as? Bool else {
            return false
        }
        return !value
    }
    
    static var stageStripPosition: StageStripPosition {
        switch dockDefaults?.string(forKey: "orientation") {
        case "left":
            return .right
        case "right":
            return .left
        default: // bottom
            let isRTL = Locale.current.language.characterDirection == .rightToLeft
            return isRTL ? .right : .left
        }
    }
    
    static func adjustedFrame(_ frame: CGRect, size: CGFloat, position: StageStripPosition,
                              reserveWhenEmpty: Bool, isVisible: () -> Bool) -> CGRect {
        let width = size < 1 ? frame.width * size : size
        guard width > 0, width < frame.width, reserveWhenEmpty || isVisible() else { return frame }
        var adjusted = frame
        if position == .left {
            adjusted.origin.x += width
        }
        adjusted.size.width -= width
        return adjusted
    }

    static func isStageStripVisible(on screen: NSScreen, screenFrames: [CGRect], position: StageStripPosition) -> Bool {
        // A move can query several displays repeatedly. Share the window list
        // for this event, then refresh it for the next action or Space.
        let snapshot = (Thread.isMainThread ? cachedSnapshot : nil) ?? StripSnapshot()
        if Thread.isMainThread, cachedSnapshot == nil {
            cachedSnapshot = snapshot
            DispatchQueue.main.async { cachedSnapshot = nil }
        }
        if let visible = snapshot.visibility[screen] { return visible }
        let visible = hasRecentApps(on: screen.frame, screenFrames: screenFrames, position: position,
                                    windows: snapshot.windows) {
            getStageStripWindowGroups(screen, strips: snapshot.strips)
        }
        snapshot.visibility[screen] = visible
        return visible
    }

    static func hasRecentApps(on screen: CGRect, screenFrames: [CGRect], position: StageStripPosition,
                              windows: [WindowInfo], windowGroups: () -> [[CGWindowID]]) -> Bool {
        guard let primary = screenFrames.first else { return false }
        var count = 0
        for info in windows where info.processName == "WindowManager" && info.isOnScreen {
            let frame = info.frame.screenFlipped(primaryScreenMaxY: primary.maxY)
            let screens = screenFrames.filter { $0.minY <= frame.minY && frame.maxY <= $0.maxY }
            let infoScreen: CGRect?
            if position == .left {
                infoScreen = screens.min { abs(frame.minX - $0.minX) < abs(frame.minX - $1.minX) }
            } else {
                infoScreen = screens.min { abs($0.maxX - frame.maxX) < abs($1.maxX - frame.maxX) }
            }
            if infoScreen == screen {
                count += 1
                if count >= 2 { return true }
            }
        }
        // A lone WindowManager window can be the drag preview. When the window
        // count drops mid-resize, check the strip's actual app groups (#1115).
        return windowGroups().contains { !$0.isEmpty }
    }
    
    private static func stageStripElements() -> [AccessibilityElement] {
        guard let appElement = AccessibilityElement("com.apple.WindowManager") else { return [] }
        appElement.setMessagingTimeout(0.1)
        return appElement.getChildElements(.group) ?? []
    }

    private static func getStageStripWindowGroups(_ screen: NSScreen?, strips: [AccessibilityElement]) -> [[CGWindowID]] {
        guard let screen else { return [] }
        for strip in strips {
            let frame = strip.frame.screenFlipped
            guard !frame.isNull, screen.frame.contains(frame),
                  let buttons = strip.getChildElement(.list)?.getChildElements(.button) else { continue }
            let groups = buttons.compactMap { $0.windowIds }.filter { !$0.isEmpty }
            if !groups.isEmpty { return groups }
        }
        return []
    }
    
    static func getStageStripWindowGroup(_ windowId: CGWindowID, _ screen: NSScreen? = .main) -> [CGWindowID]? {
        return getStageStripWindowGroups(screen, strips: stageStripElements()).first { $0.contains(windowId) }
    }
}

enum StageStripPosition {
    case left
    case right
}
