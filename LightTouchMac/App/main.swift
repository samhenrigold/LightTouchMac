import Cocoa
import LightTouchCore

// Top-level, so it is retained for the process lifetime (NSApplication.delegate
// is a weak reference). Program entry is the main thread; assumeIsolated lets
// the delegate's MainActor-isolated conformance be assigned without a hop.
// A helper that dies as the app writes to it (its sandbox grants, on a pipe) is an error there, not the app's end.
signal(SIGPIPE, SIG_IGN)
logEvent("Light Touch started")
let delegate = MainActor.assumeIsolated {
    RestorationDefaults.configure()
    return AppDelegate()
}
MainActor.assumeIsolated {
    LightTouchApplication.shared.delegate = delegate
}
_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
