/// NativeHotKeys.swift

import Cocoa

// Private but long stable: turns one of macOS's own keyboard shortcuts on or off for the login session.
@_silgen_name("CGSSetSymbolicHotKeyEnabled")
private func CGSSetSymbolicHotKeyEnabled(_ hotKey: Int32, _ isEnabled: Bool) -> CGError
@_silgen_name("CGSIsSymbolicHotKeyEnabled")
private func CGSIsSymbolicHotKeyEnabled(_ hotKey: Int32) -> Bool

/// Turns off macOS's own shortcuts that the window switcher uses, such as Command-Tab, and gives them
/// back exactly as they were: another switcher may have had them off. What they were is kept in the
/// user defaults too, so a start after a crash or a forced quit gives them back. macOS resets them for
/// every login session, so a state saved in another session is dropped. Any thread.
enum NativeHotKeys {
    private static let savedKey = "windowSwitcherNativeHotKeys"
    private static let lock = NSLock()
    /// Each shortcut taken over, and whether it was on before; empty while none is.
    private static var before: [Int32: Bool] = {
        guard let saved = UserDefaults.standard.dictionary(forKey: savedKey) else { return [:] }
        guard saved["session"] as? String == sessionMarker(), let state = saved["state"] as? [String: Bool] else {
            UserDefaults.standard.removeObject(forKey: savedKey)
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: state.compactMap { key, value in Int32(key).map { ($0, value) } })
    }()

    /// Turns off exactly these shortcuts; any taken over before and not listed come back.
    static func takeOver(_ ids: Set<Int32>) {
        lock.withLock {
            for (id, enabled) in before where !ids.contains(id) {
                // A shortcut that was off stays as it is now: another switcher that had it off may have quit
                // since and turned it back on, and turning it off again would leave Command-Tab dead.
                if enabled { _ = CGSSetSymbolicHotKeyEnabled(id, true) }
                before[id] = nil
            }
            for id in ids where before[id] == nil {
                before[id] = CGSIsSymbolicHotKeyEnabled(id)
            }
            ids.forEach { _ = CGSSetSymbolicHotKeyEnabled($0, false) }
            if before.isEmpty {
                UserDefaults.standard.removeObject(forKey: savedKey)
            } else {
                let state = Dictionary(uniqueKeysWithValues: before.map { (String($0.key), $0.value) })
                UserDefaults.standard.set(["session": sessionMarker(), "state": state], forKey: savedKey)
            }
        }
    }

    static func giveBack() {
        takeOver([])
    }

    /// Quitting from Activity Monitor or with kill skips applicationWillTerminate; the shortcuts must still
    /// come back, or Command-Tab does nothing until Rectangle runs again. Handled off the main thread, which
    /// may be waiting on a hung app.
    static func giveBackOnQuitSignals() {
        guard quitSignals.isEmpty else { return }
        quitSignals = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
            source.setEventHandler {
                giveBack()
                exit(0)
            }
            source.resume()
            return source
        }
    }
    private static var quitSignals: [DispatchSourceSignal] = []
    private static let signalQueue = DispatchQueue(label: "WindowSwitcher.signals")

    /// The login session: shortcut states saved in another one no longer apply.
    private static func sessionMarker() -> String {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &boot, &size, nil, 0)
        let session = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionUniqueSessionUUID"]
        return "\(boot.tv_sec) \(session.map { String(describing: $0) } ?? "")"
    }
}
