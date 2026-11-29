@_exported import LegacyStore

/// Connects `LegacyStore.CatalogClient` to `LightTouchCore`'s logging, scratch directory, and IPA cache.
@MainActor public enum LegacyStoreHost {
    public static func configure() {
        CatalogClient.log = { logEvent($0) }
        CatalogClient.defaultScratchDirectory = { Bundled.workDirectory }
        CatalogClient.lookupCachedIPA = { IPALibrary.stored(md5: $0) }
        CatalogClient.cloneCachedIPA = { try IPALibrary.clone($0, to: $1) }
    }
}
