/// AppControlAccess.swift

import Cocoa

/// On macOS 27.3 and later, people can let Rectangle control only the apps they
/// choose in System & App Protection Override, instead of every app.
/// AXIsProcessTrusted() is true as soon as one app is allowed.
enum AppControlAccess {

    static var limitedToChosenApps: Bool {
        guard let key = Constants.targetBundleIdentifierKey,
              let allApps = Constants.allApplications
        else { return false }
        return !isTrusted(toControl: allApps, key: key)
    }

    static func mayControl(bundleIdentifier: String) -> Bool {
        guard let key = Constants.targetBundleIdentifierKey else { return AXIsProcessTrusted() }
        return isTrusted(toControl: bundleIdentifier as CFString, key: key)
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
