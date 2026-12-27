// SiriPreferences: the two preference files that make a guest's Siri ask the device's helper (LightTouchDevice
// SiriServer, at 10.0.2.102:80 on the guest's network) and not Apple's server, for the boards that have Siri (the
// iPhone 4s and 5, the iPad 3 and 4). They are the client's own preferences: no binary, certificate or host name
// changes, and its authentication is off (qemu-ios contrib/it-siri/README.md says which iOS reads which key).
//
// Siri goes to Apple's server when none of them names another, so they are one table and always written together: the
// server never goes missing where Siri is on.

import Foundation

extension SystemEdits {
    static let assistant = "mobile/Library/Preferences/com.apple.assistant.plist"
    static let assistantSupport = "mobile/Library/Preferences/com.apple.assistant.support.plist"

    static func siriPreferences(language: String) -> [Seed] {
        [
            (
                assistant,
                [
                    "Authentication Disabled": true, "Session Language": language,
                    // iOS 6 on: taken only with "apple.com:" in it, here a user name, which nothing looks up
                    "Server Override": "http://apple.com:@10.0.2.102",
                    // iOS 5
                    "Active Account": "light-touch", "Accounts": ["light-touch": ["Hostname": "http://10.0.2.102"]]
                ]
            ),
            (assistantSupport, ["Assistant Enabled": true, "Dictation Enabled": true])
        ]
    }

    /// Siri's language for a device in `language` and `locale` ("de", "de_AT"): the first of what Siri spoke on iOS
    /// `major` (the Mac's recognizer knows them all) that fits, else US English.
    static func siriLanguage(_ language: String?, locale: String?, major: Int) -> String {
        var spoken = ["en-US", "en-GB", "en-AU", "fr-FR", "de-DE"]
        if major >= 6 {
            spoken += [
                "ja-JP", "en-CA", "fr-CA", "fr-CH", "de-CH", "it-IT", "it-CH", "es-ES", "es-MX", "es-US", "ko-KR",
                "zh-CN", "zh-HK", "zh-TW"
            ]
        }
        guard let language else { return "en-US" }
        let region = locale.flatMap { Locale(identifier: $0).region?.identifier }
        let preferred = region.map { "\(language)-\($0)" } ?? language
        return Bundle.preferredLocalizations(from: spoken, forPreferences: [preferred]).first ?? "en-US"
    }

    /// Writes `siriPreferences` into the /private/var skeleton `v`, merged into the plists already there, readable by
    /// the guest's user alone, as the guest writes them.
    static func seedSiri(_ v: any VolumeFiles, language: String) throws {
        for (path, keys) in siriPreferences(language: language) {
            try seedPlist(v, path) { $0.addEntries(from: keys) }
            try v.setMode(path, 0o600)
        }
    }
}
