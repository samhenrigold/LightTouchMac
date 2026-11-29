// The AppKit views one running device keeps while it runs, attached to its shared `DeviceSession`.

import Cocoa
import LightTouchCore

/// The views one device keeps while it runs, so switching back to it is
/// instant. A hidden DisplayView stops its own display link.
@MainActor final class DeviceWorkspace {
    let deviceVC: DeviceViewController
    let inspectorVC: AppsInspectorViewController
    private(set) lazy var canvasCapture = CanvasCapture(view: deviceVC.screen, profile: deviceVC.emulator.profile)

    init(emulator: EmulatorController) {
        deviceVC = DeviceViewController(emulator: emulator)
        inspectorVC = AppsInspectorViewController(emulator: emulator)
    }
}

extension DeviceSession {
    var workspace: DeviceWorkspace {
        if let existing = platformWorkspace as? DeviceWorkspace { return existing }
        let created = DeviceWorkspace(emulator: emulator)
        platformWorkspace = created
        return created
    }
}
