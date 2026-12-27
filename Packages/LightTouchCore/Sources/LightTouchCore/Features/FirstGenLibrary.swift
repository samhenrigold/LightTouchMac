#if os(macOS)
    // Media import on iPhone OS 1.x, which has no guest agent to commit through: everything goes over AFC into the Media
    // folder while the device runs. A song or video is copied under iTunes_Control/Music and added to the iTunesDB
    // (ITunesDB, signed with hash58 for the device, which 1.1.x checks), a song's cover to the ArtworkDB.
    // Photos go to the iTunes Photo Library on the iPod touch and the original iPhone on 1.0.x. Later iPhone
    // releases use the Camera Roll's DCIM/100APPLE/IMG_NNNN.JPG and its IMG_NNNN.THM.

    #if canImport(CoreGraphics)
        import CoreGraphics
    #endif
    import Foundation
    import HostRuntime
    import HostServiceClient
    import HostServiceWire
    import ImageIO

    public struct FirstGenLibrary: Sendable {
        public init(services: DeviceServices, guest: GuestServices? = nil) {
            self.services = services
            self.guest = guest
        }
        public let services: DeviceServices
        public let guest: GuestServices?

        /// Whether `iosVersion` uses the binary iTunesDB / Photo Database over AFC (iPhone OS 1.x and 2.x, which predate
        /// 3.1's SQLite MusicLibrary import API) rather than the on-device `itmedia`/`itphoto` helpers.
        public static func usesBinaryDatabase(iosVersion: String) -> Bool {
            iosVersion.hasPrefix("1.") || iosVersion.hasPrefix("2.")
        }

        // The iPod touch has no Camera Roll. On 1.0.x the iPhone's full-size JPEG decode stalls, leaving
        // the 160-pixel preview on screen. The Photo Library already has the full-screen pixels (3008).
        static func usesPhotoLibrary(profile: Board, iosVersion: String) -> Bool {
            profile.facts.kind == .iPod || (profile == .m68 && ["1.0", "1.0.1", "1.0.2"].contains(iosVersion))
        }

        static let database = "iTunes_Control/iTunes/iTunesDB"
        static let photos = "DCIM/100APPLE"
        static let photoDatabase = "Photos/Photo Database"
        static let artworkDatabase = "iTunes_Control/Artwork/ArtworkDB"

        /// `willCommit`: the file is on the device, and the library write, which isn't cancelled, starts.
        public func add(
            _ media: PreparedMedia,
            profile: Board,
            iosVersion: String,
            progress: @escaping @Sendable (Double) -> Void,
            willCommit: () -> Void = {}
        ) async throws {
            switch media {
            case .song(let song):
                try await addTrack(
                    song.audio, id: song.id, metadata: song.metadata, movie: false, artwork: song.artwork, progress,
                    willCommit)
            case .video(let video):
                try await addTrack(
                    video.video, id: video.id, metadata: video.metadata, movie: true, progress, willCommit)
            case .photo(let photo):
                if Self.usesPhotoLibrary(profile: profile, iosVersion: iosVersion) {
                    try await addLibraryPhoto(photo.image, willCommit)
                } else {
                    try await addPhoto(photo.image, progress: progress)
                    willCommit()
                }
            }
        }

        /// The tracks the device's iTunesDB lists; none where it has no database yet.
        public func tracks() async throws -> [ITunesDB.Track] {
            guard let data = try await download(Self.database) else { return [] }
            return try ITunesDB.tracks(in: data)
        }

        private func addTrack(
            _ file: URL,
            id: String,
            metadata: URL,
            movie: Bool,
            artwork: URL? = nil,
            _ progress: @escaping @Sendable (Double) -> Void,
            _ willCommit: () -> Void
        ) async throws {
            let suffix = file.pathExtension.lowercased()
            // The content ID names the file, so a second import of the same song is the same file.
            let name = "LT" + id.replacingOccurrences(of: "-", with: "").prefix(12).uppercased() + "." + suffix
            let remote = "iTunes_Control/Music/F00/" + name
            // A database this can't read is never replaced: that would lose the songs it lists.
            var tracks = try await self.tracks()
            var covers = try await artworkImages()
            _ = try await services.stageFile(file, remote: remote, reuseIdentical: true, progress: progress)
            let location = ":" + remote.replacingOccurrences(of: "/", with: ":")
            tracks.removeAll { $0.location == location }
            var track = try Self.track(
                file,
                metadata: metadata,
                id: (tracks.map(\.id).max() ?? 99) + 1,
                location: location,
                movie: movie
            )
            // a replaced song's cover goes with it
            covers.removeAll { cover in !tracks.contains { $0.persistentID == cover.songID } }
            if let artwork {
                let id = (covers.map(\.id).max() ?? PhotoDatabase.firstArtworkID - 1) + 1
                let thumbnails = try await stageThumbnails(
                    of: artwork, in: PhotoDatabase.artworkFormats, folder: "iTunes_Control/Artwork", prefix: ":", id: id
                )
                covers.append(PhotoDatabase.Image(id: id, songID: track.persistentID, thumbnails: thumbnails))
                track.artwork = id
            }
            tracks.append(track)
            willCommit()
            if artwork != nil || !covers.isEmpty {
                try await sync(
                    PhotoDatabase.make(covers, formats: PhotoDatabase.artworkFormats, album: false),
                    to: Self.artworkDatabase)
            }
            try await publish(ITunesDB.make(tracks, databaseID: UInt64.random(in: 1...UInt64.max)))
        }

        /// The covers the device's ArtworkDB holds; none where it has none yet.
        public func artworkImages() async throws -> [PhotoDatabase.Image] {
            guard let data = try await download(Self.artworkDatabase) else { return [] }
            return try PhotoDatabase.images(in: data)
        }

        /// `image` in each of `formats`, each in its own .ithmb (F<format>_<id>.ithmb) in `folder`, which the database
        /// names with `prefix`: the thumbnail records.
        private func stageThumbnails(
            of image: URL, in formats: [PhotoDatabase.Format], folder: String, prefix: String, id: UInt32
        ) async throws -> [PhotoDatabase.Thumbnail] {
            guard let source = CGImageSourceCreateWithURL(image as CFURL, nil),
                let picture = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { throw DeviceToolsError.failed("This image couldn’t be read.") }
            var thumbnails: [PhotoDatabase.Thumbnail] = []
            for format in formats {
                let name = "F\(format.id)_\(id).ithmb"
                let (pixels, thumbnail) = try PhotoDatabase.pixels(
                    of: picture, in: format, file: prefix + name, offset: 0)
                let local = FileManager.default.temporaryDirectory.appendingPathComponent(
                    "ltm-ithmb-" + UUID().uuidString)
                try pixels.write(to: local)
                defer { try? FileManager.default.removeItem(at: local) }
                _ = try await services.stageFile(local, remote: folder + "/" + name, replace: true) { _ in }
                thumbnails.append(thumbnail)
            }
            return thumbnails
        }

        /// The database's track for a prepared file: its title, artist, album, genre and length from the metadata
        /// PreparedMedia staged beside it (MediaSong's tags, MediaVideo's title), the file's own name for a title it lacks.
        nonisolated static func track(_ file: URL, metadata: URL, id: UInt32, location: String, movie: Bool) throws
            -> ITunesDB.Track
        {
            let properties =
                try PropertyListSerialization.propertyList(from: Data(contentsOf: metadata), format: nil)
                as? [String: Any]
                ?? [:]
            let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let (type, kind): (String, String) =
                switch file.pathExtension.lowercased() {
                case "mp3": ("MP3 ", "MPEG audio file")
                case "wav": ("WAV ", "WAV audio file")
                case "m4v", "mp4", "mov": ("M4V ", "MPEG-4 video file")
                default: ("M4A ", "AAC audio file")
                }
            return ITunesDB.Track(
                id: id,
                persistentID: UInt64.random(in: 1...UInt64.max),
                title: properties["title"] as? String ?? file.deletingPathExtension().lastPathComponent,
                location: location,
                fileType: type,
                kind: kind,
                bytes: UInt32(clamping: bytes),
                milliseconds: UInt32(clamping: Int((properties["duration_ms"] as? Double) ?? 0)),
                mediaType: movie ? ITunesDB.Track.movie : ITunesDB.Track.audio,
                artist: properties["artist"] as? String,
                album: properties["album"] as? String,
                genre: properties["genre"] as? String
            )
        }

        /// Writes the database, signed for this device where lockdown names its FireWire ID (`signing`).
        func publish(_ database: Data, signing: Bool = true) async throws {
            try await ensureLegacyDatabaseVersion()
            var database = database
            if signing, let id = try await fireWireID() { database = ITunesDB.signed(database, fireWireID: id) }
            try await sync(database, to: Self.database)
        }

        private static let checkpointPath = "/System/Library/Lockdown/Checkpoint.xml"

        /// iPhone OS 2.x ships `DBVersion = 4` in Checkpoint.xml, which makes MusicLibrary's ReadDulcimerDB require
        /// FairPlay's hash72 / iTunesDB.p7b signature; lowering DBVersion to 2 tells ReadDulcimerDB to accept the
        /// binary iTunesDB we write (matching 1.x). Idempotent and persisted on `/`. 1.1.x says 3, takes the database
        /// as it is and has no agent to ask, so an absent agent counts only from 4 on.
        private func ensureLegacyDatabaseVersion() async throws {
            guard let agent = guest?.agent,
                let raw = try? await services.lockdownValue("DBVersion", domain: "com.apple.mobile.iTunes"),
                let version = Int(raw), version > 3 || (version == 3 && agent.isAlive),
                let data = try await agent.get(Self.checkpointPath, limit: 1 << 20),
                var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { return }
            if (plist["DBVersion"] as? Int) != 2 {
                plist["DBVersion"] = 2
                let updated = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try await agent.put(Self.checkpointPath, mode: 0o644, updated)
            }
            if let after = try? await services.lockdownValue("DBVersion", domain: "com.apple.mobile.iTunes"),
                let v = Int(after), v > 2
            {
                _ = try? await agent.spawn([GuestServices.launchctl, "stop", "com.apple.mobile.lockdown"])
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(250))
                    if let reloaded = try? await services.lockdownValue("DBVersion", domain: "com.apple.mobile.iTunes"),
                        Int(reloaded) == 2
                    {
                        break
                    }
                }
            }
        }

        /// `data` written to `remote` as iTunes syncs a library file (syncLibraryFile).
        private func sync(_ data: Data, to remote: String) async throws {
            let local = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ltm-library-" + UUID().uuidString)
            try data.write(to: local)
            defer { try? FileManager.default.removeItem(at: local) }
            try await services.syncLibraryFile(local, remote: remote)
        }

        /// The images the device's Photo Database lists; none where it has none yet.
        public func libraryPhotos() async throws -> [PhotoDatabase.Image] {
            guard let data = try await download(Self.photoDatabase) else { return [] }
            return try PhotoDatabase.images(in: data)
        }

        /// A photo added to iTunes' photo library: its thumbnails in each format, each in its own .ithmb under
        /// Photos/Thumbs, then the database with it added.
        private func addLibraryPhoto(_ image: URL, _ willCommit: () -> Void) async throws {
            // A database this can't read is never replaced: that would lose the photos it lists.
            var images = try await libraryPhotos()
            let id = (images.map(\.id).max() ?? PhotoDatabase.firstID - 1) + 1
            let thumbnails = try await stageThumbnails(
                of: image, in: PhotoDatabase.photoFormats, folder: "Photos/Thumbs", prefix: ":Thumbs:", id: id)
            images.append(PhotoDatabase.Image(id: id, thumbnails: thumbnails))
            willCommit()
            try await sync(PhotoDatabase.make(images), to: Self.photoDatabase)
        }

        /// The FairPlayID lockdown keeps for iTunes, whose first 8 bytes key hash58.
        func fireWireID() async throws -> [UInt8]? {
            try await services.lockdownValue("FairPlayID", domain: "com.apple.mobile.iTunes").flatMap(
                ITunesDB.fireWireID)
        }

        private func addPhoto(_ image: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
            let names = (try? await services.files(in: Self.photos).map(\.name)) ?? []
            let taken = names.compactMap { name -> Int? in
                guard name.uppercased().hasPrefix("IMG_") else { return nil }
                return Int(name.dropFirst(4).prefix(4))
            }
            let number = (taken.max() ?? 0) + 1
            guard number <= 9999 else { throw DeviceToolsError.failed("Saved Photos is full.") }
            let name = Self.photos + "/" + String(format: "IMG_%04d", number)
            // the thumbnail first: the Camera Roll reads the group as the JPG appears, and keeps a blank cell for one
            // without its THM
            let thumbnail = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ltm-thm-" + UUID().uuidString)
            try Self.cameraRollThumbnail(of: image).write(to: thumbnail)
            defer { try? FileManager.default.removeItem(at: thumbnail) }
            _ = try await services.stageFile(thumbnail, remote: name + ".THM") { _ in }
            _ = try await services.stageFile(image, remote: name + ".JPG", progress: progress)
        }

        /// The Camera Roll's grid cell for a photo, its DCF group's THM: PhotoLibrary writes and reads it as a JPEG of
        /// MLPhotoLibrary's format 1095, 75 by 75, cropped (the image's centered square).
        nonisolated static func cameraRollThumbnail(of image: URL) throws -> Data {
            let side = 75
            guard let source = CGImageSourceCreateWithURL(image as CFURL, nil),
                let full = CGImageSourceCreateImageAtIndex(source, 0, nil),
                let square = full.cropping(
                    to: CGRect(
                        x: (full.width - min(full.width, full.height)) / 2,
                        y: (full.height - min(full.width, full.height)) / 2,
                        width: min(full.width, full.height),
                        height: min(full.width, full.height)
                    )
                ),
                let context = CGContext(
                    data: nil,
                    width: side,
                    height: side,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                )
            else { throw DeviceToolsError.failed("This photo couldn’t be read.") }
            context.interpolationQuality = .high
            context.draw(square, in: CGRect(x: 0, y: 0, width: side, height: side))
            let data = NSMutableData()
            guard let thumbnail = context.makeImage(),
                let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
            else { throw DeviceToolsError.failed("The photo couldn’t be prepared.") }
            CGImageDestinationAddImage(
                destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw DeviceToolsError.failed("The photo couldn’t be prepared.")
            }
            return data as Data
        }

        /// `path`'s bytes over AFC, or nil where there is no such file.
        private func download(_ path: String) async throws -> Data? {
            let name = (path as NSString).lastPathComponent
            let listing: [DeviceFile]
            do {
                listing = try await services.files(in: (path as NSString).deletingLastPathComponent)
            } catch DeviceError
                .afc(.other(8))
            {
                return nil  // AFC_E_OBJECT_NOT_FOUND: no folder yet; any other failure is not "no database"
            }
            guard let file = listing.first(where: { $0.name == name }), file.isRegular else { return nil }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-afc-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let local = folder.appendingPathComponent("file")
            try await services.download(file, to: local) { _ in }
            return try Data(contentsOf: local)
        }
    }

#endif
