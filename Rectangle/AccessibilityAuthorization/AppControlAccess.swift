/// AppControlAccess.swift

import Cocoa

/// On macOS 27.3 and later, people can let Rectangle control only the apps they
/// choose in System & App Protection Override, instead of every app (#1974).
/// AXIsProcessTrusted() is true as soon as one app is allowed, but requests to
/// any other app fail with kAXErrorAPIDisabled.
enum AppControlAccess {

    /// The bundle identifier of the frontmost app when Rectangle may control
    /// only the apps the user chose and this app isn't one of them.
    /// Nil when Rectangle may control it, and when Rectangle may control no
    /// app at all, which the authorization window handles.
    static func frontmostAppNotAllowed() -> String? {
        guard let targetKey = Constants.targetBundleIdentifierKey,
              let allApps = Constants.allApplications,
              AXIsProcessTrusted(),
              !isTrusted(toControl: allApps, key: targetKey),
              let bundleIdentifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              bundleIdentifier != Bundle.main.bundleIdentifier,
              !isTrusted(toControl: bundleIdentifier as CFString, key: targetKey)
        else { return nil }
        return bundleIdentifier
    }

    private static var requestedBundleIdentifiers = Set<String>()

    /// Asks macOS to let Rectangle control the app. macOS shows the prompt.
    /// Asks once per app while Rectangle runs, so declining isn't met with
    /// the same prompt on every shortcut. Returns whether it asked.
    static func requestAccess(to bundleIdentifier: String) -> Bool {
        guard let targetKey = Constants.targetBundleIdentifierKey,
              requestedBundleIdentifiers.insert(bundleIdentifier).inserted
        else { return false }
        let options: [CFString: CFTypeRef] = [
            targetKey: bundleIdentifier as CFString,
            kAXTrustedCheckOptionPrompt.takeUnretainedValue(): kCFBooleanTrue
        ]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        return true
    }

    private static func isTrusted(toControl target: CFString, key: CFString) -> Bool {
        let options: [CFString: CFTypeRef] = [key: target]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// These constants are new in macOS 27.3. Looking them up at run time lets
    /// Rectangle build with older SDKs, and they are nil on older versions of macOS.
    private enum Constants {
        static let targetBundleIdentifierKey = symbol("kAXTrustedCheckOptionTargetBundleIdentifier")
        static let allApplications = symbol("kAXTrustedCheckTargetAllApplications")

        private static func symbol(_ name: String) -> CFString? {
            let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
            guard let address = dlsym(defaultHandle, name) else { return nil }
            return address.assumingMemoryBound(to: CFString.self).pointee
        }
    }
}
