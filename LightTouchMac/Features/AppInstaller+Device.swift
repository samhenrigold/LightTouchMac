// AppKit alert helpers for the install queue (LightTouchCore's AppInstaller), wired into EmulatorHostServices at launch.

import Cocoa
import LightTouchCore

extension AppInstaller {
    /// A failed removal's (or a refused command's) alert.
    static func presentError(_ error: Error, _ window: NSWindow?) {
        let alert = NSAlert(error: error)
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    static func warnMayNotLaunch(_ appName: String, iosVersion: String, _ window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(appName)” installed, but may not launch"
        alert.informativeText =
            "It needs a newer version of iOS than \(iosVersion). "
            + "Look for a version built for iOS \(iosVersion.split(separator: ".").first ?? "3") or earlier."
        if let window { alert.beginSheetModal(for: window) { _ in } } else { alert.runModal() }
    }
}
