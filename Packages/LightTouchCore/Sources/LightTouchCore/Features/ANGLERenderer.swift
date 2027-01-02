// Settings ▸ General ▸ Graphics renderer: a device started with ANGLE draws its GL through ANGLE on Metal instead of
// legacy OpenGL (PreparedDeviceBoot's angle, the machine's gl-renderer=angle). Default on Apple Silicon; Intel Macs
// stay on OpenGL until verified. If a device helper crashes during startup on ANGLE, CrashGuard skips ANGLE and falls
// back to Legacy OpenGL until the user switches back.

import Foundation

public nonisolated enum ANGLERenderer {
    /// UserDefaults key for the graphics renderer choice (unset uses `defaultValue`).
    public static let key = "ANGLERenderer"

    /// Default renderer for this architecture: ANGLE on Apple Silicon, Legacy OpenGL on Intel.
    public static var defaultValue: Bool {
        #if arch(arm64)
            true
        #else
            false
        #endif
    }

    /// Persistent ANGLE Metal shader cache under the app's Caches directory (granted read-write to LightTouchDevice).
    public static var cacheDirectory: URL {
        IPSWStore.cachesDirectory.appendingPathComponent("angle-shader-cache", isDirectory: true)
    }

    /// The saved user preference, before any CrashGuard fallback.
    public static func preference(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultValue
    }

    /// Whether the next device start uses ANGLE (false when skipped by CrashGuard after a startup crash).
    @MainActor public static var isOn: Bool { isOn() }

    @MainActor public static func isOn(in defaults: UserDefaults = .standard) -> Bool {
        preference(in: defaults) && !CrashGuard.skips(.angleRenderer)
    }
}
