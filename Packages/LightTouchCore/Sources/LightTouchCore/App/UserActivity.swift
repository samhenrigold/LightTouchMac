import Foundation

/// A user-initiated ProcessInfo activity, held while `held` is true: a download, preparation, install,
/// recording or file transfer keeps the Mac from idle sleep (and the app out of App Nap) until it ends.
public struct UserActivity {
    public let reason: String
    #if os(macOS)
        private var token: NSObjectProtocol?
    #else
        private var active = false
    #endif

    public init(_ reason: String) { self.reason = reason }

    public var held: Bool {
        get {
            #if os(macOS)
                token != nil
            #else
                active
            #endif
        }
        set {
            guard newValue != held else { return }
            #if os(macOS)
                if newValue {
                    token = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: reason)
                } else if let token {
                    ProcessInfo.processInfo.endActivity(token)
                    self.token = nil
                }
            #else
                active = newValue
            #endif
        }
    }
}
