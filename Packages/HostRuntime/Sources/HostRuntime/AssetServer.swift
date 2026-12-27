// Where a guest from iOS 5 on asks for its MobileAsset catalogs (Software Update's, voices, dictionaries, fonts): the
// device's web proxy, in its helper, which passes them all on to Apple but Software Update's (LightTouchDevice
// WebProxyAdapters.assetCatalog), so nothing offers or downloads an update an emulated device can't install.
//
// It is mobileassetd's own preference, in the guest user's domain, the one place iOS 5 looks: preparation writes it
// (FirmwareKit's seedData), and the app writes it again at each start (WebProxySetup), for a device prepared before and
// one whose settings were reset. iOS 6 on also has a key per asset type, and iOS 5 asks for its catalogs past any proxy
// setting, so the server's name is all that turns every version.

public nonisolated enum AssetServer {
    /// The web proxy as the guest reaches it (guestfwd).
    public static let origin = "http://10.0.2.100:3128"
    public static let domain = "com.apple.MobileAsset"
    public static let key = "MobileAssetServerURL"
    /// Without a slash at its end: iOS 5 adds one of its own.
    public static let url = origin + "/assets"
    /// The first iOS that updates itself over the air.
    public static let firstMajor = 5
}
