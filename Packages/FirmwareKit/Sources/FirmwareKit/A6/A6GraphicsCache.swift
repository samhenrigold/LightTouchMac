import Foundation

/// From iOS 10 dyld wants a development cache as well as the existing override marker before it takes the installed
/// OpenGLES support framework (iOS 9's is made one with its launchd metadata, LaunchdCache.updatingCached).
public enum A6GraphicsCache {
    public static func prepare(_ original: Data) throws -> Data {
        guard original.count >= 112, original.starts(with: Data("dyld_v1".utf8)),
            original[original.startIndex + 104] <= 1,
            original[(original.startIndex + 105)..<(original.startIndex + 112)].allSatisfy({ $0 == 0 })
        else {
            throw FirmwareError(.unsupported, "graphics: unrecognized shared cache")
        }
        if original[original.startIndex + 104] == 0 { return original }
        var result = original
        result.replaceSubrange((result.startIndex + 104)..<(result.startIndex + 112), with: Data(count: 8))
        // Retain every framework instruction and refresh only existing signed
        // page hashes. A6GuestAssets admits the resulting exact cache identity.
        return try DyldSharedCache(data: result).rehashingCodeSignature()
    }
}
