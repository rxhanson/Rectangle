import CoreGraphics
import Foundation

/// Only normal desktops on the window's own display are eligible. Never wrap,
/// move a full-screen app, or move a window pinned to multiple desktops.
enum DesktopDirection {
    case previous, next

    func destination(from current: UInt64, in spaces: [[String: Any]]) -> UInt64? {
        let desktops = spaces.compactMap { space -> UInt64? in
            guard space["type"] as? Int == 0 else { return nil }
            return space["ManagedSpaceID"] as? UInt64
        }
        guard let index = desktops.firstIndex(of: current) else { return nil }
        let target = self == .next ? index + 1 : index - 1
        return desktops.indices.contains(target) ? desktops[target] : nil
    }
}

/// SkyLight is private. Resolve symbols at runtime so a missing API cannot
/// prevent Rectangle's other actions from starting.
final class DesktopMover {
    private typealias Connection = Int32
    private typealias Displays = @convention(c) (Connection) -> Unmanaged<CFArray>?
    private typealias Membership = @convention(c) (Connection, Int32, CFArray) -> Unmanaged<CFArray>?

    static let shared = DesktopMover()
    private let connection: Connection
    private let displays: Displays
    private let membership: Membership

    private init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let main = dlsym(library, "SLSMainConnectionID"),
              let list = dlsym(library, "SLSCopyManagedDisplaySpaces"),
              let owners = dlsym(library, "SLSCopySpacesForWindows")
        else { return nil }
        connection = unsafeBitCast(main, to: (@convention(c) () -> Connection).self)()
        displays = unsafeBitCast(list, to: Displays.self)
        membership = unsafeBitCast(owners, to: Membership.self)
    }

    func desktop(of window: CGWindowID) -> UInt64? {
        guard let ids = membership(connection, 7, [window] as CFArray)?.takeRetainedValue() as? [UInt64],
              ids.count == 1 else { return nil }
        return ids.first
    }

    private var moving = false

    private var monitors: [[String: Any]] {
        displays(connection)?.takeRetainedValue() as? [[String: Any]] ?? []
    }

    func currentDesktop(on display: String) -> UInt64? {
        let monitor = monitors.first { $0["Display Identifier"] as? String == display }
        return (monitor?["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? UInt64
    }

    func move(_ window: CGWindowID, direction: DesktopDirection, focus: @escaping () -> Void) -> Bool {
        guard !moving, window != 0, let source = desktop(of: window),
              let monitor = monitors.first(where: {
                  ($0["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? UInt64 == source
              }),
              let display = monitor["Display Identifier"] as? String,
              let spaces = monitor["Spaces"] as? [[String: Any]],
              let target = direction.destination(from: source, in: spaces),
              RectangleCanSwitchDesktops(), RectangleSendWindowToDesktop(window, target)
        else { return false }

        moving = true
        // WindowServer applies both requests asynchronously. Don't change the
        // desktop until the window belongs to it, or raise it on the old one.
        var requestedSwitch = false
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        func follow() {
            let step = DesktopFollow.step(source: source, target: target,
                                          windowSpace: desktop(of: window),
                                          activeSpace: currentDesktop(on: display),
                                          requestedSwitch: requestedSwitch)
            switch step {
            case .stop:
                moving = false
                return
            case .focus:
                moving = false
                focus()
                return
            case .switchDesktop:
                guard RectangleSwitchDesktop(display, source, target) else {
                    moving = false
                    return
                }
                requestedSwitch = true
            case .wait:
                break
            }

            guard ProcessInfo.processInfo.systemUptime < deadline else {
                moving = false
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20), execute: follow)
        }
        follow()
        return true
    }
}

enum DesktopFollow {
    case wait, switchDesktop, focus, stop

    static func step(source: UInt64, target: UInt64, windowSpace: UInt64?,
                     activeSpace: UInt64?, requestedSwitch: Bool) -> DesktopFollow {
        guard let activeSpace, activeSpace == source || activeSpace == target else { return .stop }
        if let windowSpace, windowSpace != source && windowSpace != target { return .stop }
        guard windowSpace == target else { return .wait }
        if activeSpace == target { return .focus }
        return requestedSwitch ? .wait : .switchDesktop
    }
}
