#if os(macOS)
    #if canImport(CoreGraphics)
        import CoreGraphics
    #endif
    import Foundation
    import HostServiceWire
    import ImageIO
    import UniformTypeIdentifiers

    /// A small, upright baseline JPEG for the guest's native Saved Photos API.
    public struct MediaPhoto: Sendable {
        public let id: String
        public let directory: URL
        public let image: URL
        public let title: String

        public nonisolated static let extensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif"]

        public nonisolated static func prepare(_ source: URL) async throws -> MediaPhoto {
            let worker = Task.detached {
                try Task.checkCancellation()
                guard extensions.contains(source.pathExtension.lowercased()) else {
                    throw DeviceToolsError.failed("Choose a JPEG, PNG or HEIC photo.")
                }
                let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize, size > 0 else {
                    throw DeviceToolsError.failed("This photo couldn’t be read.")
                }
                guard size <= 64 << 20 else {
                    throw DeviceToolsError.failed("This photo is too large. Choose one smaller than 64 MB.")
                }
                guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
                    let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
                    let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                    let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                    width > 0, height > 0
                else {
                    throw DeviceToolsError.failed("This photo couldn’t be read.")
                }
                guard width <= 100000, height <= 100000, width * height <= 100_000_000 else {
                    throw DeviceToolsError.failed("This photo is too large. Choose one below 100 megapixels.")
                }
                let temporaryID = UUID().uuidString.lowercased()
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ltm-photo-" + temporaryID, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                var complete = false
                defer { if !complete { try? FileManager.default.removeItem(at: directory) } }
                let output = directory.appendingPathComponent("image.jpg")
                try writeBaselineJPEG(imageSource, maxPixelSize: 2048, to: output)
                try Task.checkCancellation()
                let id = try MediaIdentity.identifier(for: output)
                let result = MediaPhoto(
                    id: id,
                    directory: directory,
                    image: output,
                    title: source.deletingPathExtension().lastPathComponent
                )
                complete = true
                return result
            }
            return try await withTaskCancellationHandler {
                let photo = try await worker.value
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: photo.directory)
                    throw CancellationError()
                }
                return photo
            } onCancel: {
                worker.cancel()
            }
        }

        /// Upright, opaque (flattened on white), baseline JPEG no larger than `maxPixelSize` on
        /// either side: what the legacy guests' Photos and Music artwork decoders accept.
        public nonisolated static func writeBaselineJPEG(
            _ imageSource: CGImageSource, maxPixelSize: Int, to output: URL
        )
            throws
        {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary),
                CGImageSourceGetStatusAtIndex(imageSource, 0) == .statusComplete,
                let context = CGContext(
                    data: nil,
                    width: thumbnail.width,
                    height: thumbnail.height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                )
            else {
                throw DeviceToolsError.failed("This photo couldn’t be read.")
            }
            try Task.checkCancellation()
            // JPEG has no alpha. Flatten transparent images against white.
            let bounds = CGRect(x: 0, y: 0, width: thumbnail.width, height: thumbnail.height)
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(bounds)
            context.draw(thumbnail, in: bounds)
            guard let image = context.makeImage() else {
                throw DeviceToolsError.failed("The photo couldn’t be prepared.")
            }
            guard
                let destination = CGImageDestinationCreateWithURL(
                    output as CFURL,
                    UTType.jpeg.identifier as CFString,
                    1,
                    nil
                )
            else {
                throw DeviceToolsError.failed("Couldn’t create the prepared photo.")
            }
            let encoding: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: 0.9,
                kCGImagePropertyOrientation: 1,
                kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: false]
            ]
            CGImageDestinationAddImage(destination, image, encoding as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw DeviceToolsError.failed("Couldn’t finish the prepared photo.")
            }
        }
    }

#endif
