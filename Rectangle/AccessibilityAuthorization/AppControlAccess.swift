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

    /// The frontmost app when access is limited to chosen apps and it isn't one of them.
    static func frontmostAppNotAllowed() -> NSRunningApplication? {
        guard limitedToChosenApps,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundleIdentifier = app.bundleIdentifier,
              !mayControl(bundleIdentifier: bundleIdentifier)
        else { return nil }
        return app
    }

    /// Returns false, and says why, when the frontmost app isn't one Rectangle may control.
    static func allowsFrontmostApp() -> Bool {
        guard let app = frontmostAppNotAllowed(), let bundleIdentifier = app.bundleIdentifier else { return true }
        Logger.log("Not allowed to control \(bundleIdentifier)")
        // Shown once per app while Rectangle runs, so a declined alert isn't
        // repeated on every shortcut.
        if alertedBundleIdentifiers.insert(bundleIdentifier).inserted {
            showNotAllowedAlert(for: app)
        } else {
            NSSound.beep()
        }
        return false
    }

    private static var alertedBundleIdentifiers = Set<String>()

    static func showNotAllowedAlert(for app: NSRunningApplication) {
        let appName = app.localizedName ?? app.bundleIdentifier ?? ""
        let alert = NSAlert()
        alert.messageText = String(localized: "Rectangle isn't allowed to control \(appName)")
        alert.informativeText = String(localized: "In the System & App Protection Override setting, allow Rectangle to control \(appName)")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Open System Settings"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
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
