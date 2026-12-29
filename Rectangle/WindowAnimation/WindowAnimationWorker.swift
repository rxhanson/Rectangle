import Cocoa
import Darwin

/// Worker-thread AX I/O target used by `WindowAnimationEngine`.
protocol WindowAnimationTarget: AnyObject {
    var isWriteCancelled: Bool { get }
    var lastResizeCost: TimeInterval { get }
    var observedMinimumSize: CGSize? { get set }
    func resetResizeCost()
    func readIsFullScreen() -> Bool
    func readFrame() -> CGRect
    func readMinimumSizeHint() -> CGSize?
    func beginAdjustment() -> () -> Void
    func writePosition(_ position: CGPoint) -> AXError
    func writeSize(_ size: CGSize) -> AXError
}

/// Owns AX handles independently of main-thread caches. Cancellation and process identity
/// are checked before every write, without holding a lock across an unresponsive AX call.
final class WindowAnimationWorkerTarget: WindowAnimationTarget {
    let axElement: AXUIElement
    let process: pid_t
    let windowId: CGWindowID
    let launch: TimeInterval
    let bundle: String?
    let enhancedUI: EnhancedUI
    let assistiveTechnology: Bool
    var request: WindowAnimationRequest
    var readCount = 0
    var writeCount = 0
    var observedMinimumSize: CGSize?
    private(set) var lastResizeCost: TimeInterval = 0

    init(_ element: AXUIElement, pid: pid_t, id: CGWindowID, launch: TimeInterval,
         bundle: String?, enhancedUI: EnhancedUI, assistiveTechnology: Bool, request: WindowAnimationRequest) {
        axElement = element
        process = pid
        windowId = id
        self.launch = launch
        self.bundle = bundle
        self.enhancedUI = enhancedUI
        self.assistiveTechnology = assistiveTechnology
        self.request = request
        AXUIElementSetMessagingTimeout(element, 0.05)
    }

    private var mayWrite: Bool {
        request.isCurrent && WindowProcessIdentity.launchTime(for: process) == launch
    }
    var isWriteCancelled: Bool { !mayWrite }

    func resetResizeCost() {
        lastResizeCost = 0
    }

    func readIsFullScreen() -> Bool {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(axElement, "AXFullScreen" as CFString, &value) == .success,
           let fullScreen = value as? Bool {
            return fullScreen
        }
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axElement, kAXFullScreenButtonAttribute as CFString, &button) == .success,
              let button, CFGetTypeID(button) == AXUIElementGetTypeID() else { return false }
        let buttonElement = button as! AXUIElement
        AXUIElementSetMessagingTimeout(buttonElement, 0.05)
        var subrole: CFTypeRef?
        guard AXUIElementCopyAttributeValue(buttonElement, kAXSubroleAttribute as CFString, &subrole) == .success else { return false }
        return (subrole as? String) == kAXZoomButtonSubrole
    }

    private func measured<T>(_ operation: String, _ body: () -> T) -> T {
        let start = ProcessInfo.processInfo.systemUptime
        let value = body()
        let cost = ProcessInfo.processInfo.systemUptime - start
        if operation == "size-write" {
            lastResizeCost = lastResizeCost == 0 ? cost : lastResizeCost * 0.7 + cost * 0.3
        }
        DiagnosticTrace.event("animation-operation", fields: [
            "windowID": windowId,
            "operation": operation,
            "milliseconds": cost * 1000
        ])
        return value
    }

    func readFrame() -> CGRect {
        readCount += 1
        return measured("frame-read") {
            var values: CFArray?
            let keys = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
            if AXUIElementCopyMultipleAttributeValues(axElement, keys, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
               let values = values as? [AnyObject], values.count == 2,
               CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID() {
                var position = CGPoint.zero
                var size = CGSize.zero
                if AXValueGetValue(values[0] as! AXValue, .cgPoint, &position),
                   AXValueGetValue(values[1] as! AXValue, .cgSize, &size) {
                    return CGRect(origin: position, size: size)
                }
            }
            return AccessibilityElement(axElement).frame
        }
    }

    func writePosition(_ position: CGPoint) -> AXError {
        guard mayWrite else { return .cannotComplete }
        writeCount += 1
        return measured("position-write") {
            var position = position
            guard let value = AXValueCreate(.cgPoint, &position) else { return .failure }
            return AXUIElementSetAttributeValue(axElement, kAXPositionAttribute as CFString, value)
        }
    }

    func writeSize(_ size: CGSize) -> AXError {
        guard mayWrite else { return .cannotComplete }
        writeCount += 1
        return measured("size-write") {
            var size = size
            guard let value = AXValueCreate(.cgSize, &size) else { return .failure }
            return AXUIElementSetAttributeValue(axElement, kAXSizeAttribute as CFString, value)
        }
    }

    func beginAdjustment() -> () -> Void {
        let app = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(app, 0.05)
        let knownBundle = bundle ?? NSRunningApplication(processIdentifier: process)?.bundleIdentifier
        return measured("enhanced-ui-begin") {
            enhancedUI.beginWindowAdjustment(
                bundleIdentifier: knownBundle,
                builtInAssistiveTechnologyEnabled: assistiveTechnology,
                readEnhancedUI: { app.getValue(.enhancedUserInterface) as? Bool },
                writeEnhancedUI: { app.setValue(.enhancedUserInterface, $0) }
            )
        }
    }

    func readMinimumSizeHint() -> CGSize? {
        let reader = AccessibilityReadBatch(budget: 0.01)
        defer { AXUIElementSetMessagingTimeout(axElement, 0.05) }
        guard request.isCurrent else { return nil }
        if let size: CGSize = reader.wrapped(axElement, NSAccessibility.Attribute.minSize.rawValue, type: .cgSize) {
            return size
        }
        guard request.isCurrent else { return nil }
        return reader.wrapped(axElement, NSAccessibility.Attribute.minimumSize.rawValue, type: .cgSize)
    }
}

enum WindowAccessibilityLookup {
    enum Result {
        case found(AXUIElement)
        case unavailable
        case timedOut
        case cancelled
    }

    static func resolveResult(pid: pid_t, id: CGWindowID, launch: TimeInterval,
                              preferred: AXUIElement?, isCurrent: () -> Bool) -> Result {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        func valid() -> Bool { isCurrent() && WindowProcessIdentity.launchTime(for: pid) == launch }
        while valid(), ProcessInfo.processInfo.systemUptime < deadline {
            let reader = AccessibilityReadBatch(budget: deadline - ProcessInfo.processInfo.systemUptime)
            // Activation can stall AXWindows even while the selected window responds.
            if let preferred {
                var owner: pid_t = 0
                if AXUIElementGetPid(preferred, &owner) == .success, owner == pid,
                   reader.windowID(preferred) == id, valid() { return .found(preferred) }
            }
            if reader.available,
               let windows = reader.value(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement],
               let window = windows.first(where: { reader.windowID($0) == id }),
               reader.available, valid() { return .found(window) }
            guard valid() else { return .cancelled }
            guard reader.timedOut else { return reader.available ? .unavailable : .timedOut }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 { Thread.sleep(forTimeInterval: min(0.02, remaining)) }
        }
        return valid() ? .timedOut : .cancelled
    }
}

/// Identifies a process across PID reuse by its start timestamp.
enum WindowProcessIdentity {
    static func launchTime(for pid: pid_t) -> TimeInterval? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
            return TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        }
        return NSRunningApplication(processIdentifier: pid)?.launchDate?.timeIntervalSinceReferenceDate
    }
}
