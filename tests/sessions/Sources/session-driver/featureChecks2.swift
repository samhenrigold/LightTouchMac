// What `features` uses and how it judges each, continued: apps, media and files, captures, switches, and last the
// machine itself (pause, restart, stop, jailbreak, Siri, erase).
import AVFoundation
import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import ImageIO
import SessionKit

@testable import LightTouchCore

extension FeatureRun {
    static let marker = "ltm-features.bin"
    /// 2.x's iPhone's, by the role SpringBoard opens it in.
    static let iPodApp = "com.apple.mobileipod-MediaPlayer"
    static let markerBytes = Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 11) })

    // MARK: Apps, media, files

    /// A job of the app's queue to its end.
    func finish(_ job: InstallJob, _ seconds: Double) async throws {
        guard await until(seconds, { job.isFinished }) else {
            throw Verdict.broken("still “\(job.status)” after \(Int(seconds)) s")
        }
        guard !job.failed else { throw Verdict.broken(job.status) }
    }
    func installed(_ id: String) async throws -> InstalledApp? {
        try await emulator.services.installedApps().first { $0.id == id }
    }

    func content() async {
        await goHome()
        let managed = entry.managesApps
        await feature("install an app", 200) { [self] in
            guard managed else { throw Verdict.notOffered("iPhone OS 1 has no installation service") }
            try await usb()
            guard let id = await AppMetadataCache.bundleID(of: URL(fileURLWithPath: c.ipa)) else {
                throw Verdict.unjudged("no test app at \(c.ipa)")
            }
            try await finish(AppInstaller.start(URL(fileURLWithPath: c.ipa), with: emulator, presenting: nil), 180)
            guard let app = try await installed(id) else { throw Verdict.broken("installd doesn't list \(id)") }
            installedID = id
            return "installd lists \(app.name) \(app.version)"
        }
        await feature("open the app") { [self] in
            guard managed else { throw Verdict.notOffered("iPhone OS 1 has no installation service") }
            guard let installedID else { throw Verdict.unjudged("it wasn't installed") }
            guard agent != nil else {
                throw Verdict.notOffered("no guest agent to open it: the app says to use its icon")
            }
            try await open(installedID, icon: installedID)
            try? await Task.sleep(for: .seconds(5))
            guard await front()?.bundleID == installedID else { throw Verdict.broken("it quit within 5 seconds") }
            shot("app")
            return "in front 5 seconds after it opened"
        }
        await goHome()
        await feature("upgrade the app", 200) { [self] in
            guard managed else { throw Verdict.notOffered("iPhone OS 1 has no installation service") }
            guard let installedID, let old = try await installed(installedID) else {
                throw Verdict.unjudged("it wasn't installed")
            }
            var container = try emulator.services
            container.app = installedID
            let local = d.dir.appendingPathComponent("kept.txt")
            try Data("kept".utf8).write(to: local)
            if try await !container.files(in: "").contains(where: { $0.name == "Documents" }) {
                try await container.makeFolder("Documents")
            }
            try await container.uploadFile(local, into: "Documents") { _ in }
            try await finish(
                AppInstaller.start(URL(fileURLWithPath: c.upgradeIPA), with: emulator, presenting: nil), 180)
            guard let new = try await installed(installedID), new.version != old.version else {
                throw Verdict.broken("still version \(old.version)")
            }
            guard try await container.files(in: "Documents").contains(where: { $0.name == "kept.txt" }) else {
                throw Verdict.broken("version \(new.version), and the app's own file is gone")
            }
            return "version \(old.version) to \(new.version), its file kept"
        }
        await feature("Files", 90) { [self] in
            try await usb()
            let services = try emulator.services
            let (local, back) = (d.dir.appendingPathComponent(Self.marker), d.dir.appendingPathComponent("back.bin"))
            try Self.markerBytes.write(to: local)
            try await services.uploadFile(local, into: "") { _ in }
            guard let file = try await services.files(in: "").first(where: { $0.name == Self.marker }) else {
                throw Verdict.broken("a file copied over isn't listed")
            }
            try? FileManager.default.removeItem(at: back)
            try await services.download(file, to: back) { _ in }
            guard try Data(contentsOf: back) == Self.markerBytes else { throw Verdict.broken("it came back different") }
            try await services.makeFolder("ltm-folder")
            try await services.rename("ltm-folder", to: "ltm-renamed")
            try await services.delete("ltm-renamed")
            guard try await !services.files(in: "").contains(where: { $0.name.hasPrefix("ltm-re") }) else {
                throw Verdict.broken("a deleted folder is still there")
            }
            return "copied over and back the same, a folder made, renamed and deleted"
        }
        await media()
    }

    var photoFile: URL { d.dir.appendingPathComponent("photo.png") }
    func media() async {
        await settle()
        shot("photo")
        await feature("import a photo", 120) { [self] in
            try await imported(photoFile, "Photos")
        }
        await feature("import a song", 120) { [self] in
            try await imported(try await onAlbum(URL(fileURLWithPath: c.song)), "Music")
        }
    }
    static let album = "Features Album"
    /// `song` as most files are: with an artist and an album, and no album artist.
    func onAlbum(_ song: URL) async throws -> URL {
        let copy = d.dir.appendingPathComponent(song.lastPathComponent)
        let asset = AVURLAsset(url: song)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw Verdict.unjudged("can't tag \(song.lastPathComponent)")
        }
        export.metadata = [
            (AVMetadataIdentifier.iTunesMetadataAlbum, Self.album), (.iTunesMetadataArtist, "Features Artist")
        ].map { identifier, text in
            let item = AVMutableMetadataItem()
            (item.identifier, item.value, item.extendedLanguageTag) = (identifier, text as NSString, "und")
            return item
        }
        try await export.export(to: copy, as: .m4a)
        return copy
    }
    /// What was imported, in the guest's own apps: `when` it is, for the first two versions, whose libraries the Mac writes
    /// itself, so that each start is judged by itself.
    func playMedia(_ when: String = "") async {
        await playSong(when, URL(fileURLWithPath: c.song))
        await coverFlow(when)
        await playVideo(when)
        if FirstGenLibrary.usesBinaryDatabase(iosVersion: version) { await showPhoto(when) }
    }
    /// The first of `ids` the guest has, where one app's name changed with the version.
    func openFirst(_ ids: [String], icon: String) async throws {
        for (n, id) in ids.enumerated() {
            do { return try await open(id, icon: icon) } catch { if n == ids.count - 1 { throw error } }
        }
    }
    /// The imported song in Music itself, after a Force Stop and a start with nothing beyond the helper to reach: online,
    /// 8.4 on opens Music on its offers of Apple Music.
    func playSong(_ when: String, _ song: URL) async {
        await feature("play the song" + when, 150) { [self] in
            guard MediaSupport.supports("Music", on: emulator.mediaFirmware) else {
                throw Verdict.notOffered("no song to play")
            }
            let title = song.deletingPathExtension().lastPathComponent
            // An iPhone's keeps its older name longer than an iPad's.
            try await openFirst(
                FirstGenLibrary.usesBinaryDatabase(iosVersion: version)
                    ? [board.isPhone ? Self.iPodApp : "com.apple.mobileipod-AudioPlayer"]
                    : ["com.apple.Music", "com.apple.mobileipod"],
                icon: board.isPhone ? "iPod" : "Music")
            // What stands between Music's first opening and its list of songs.
            let doors = [
                "Go to My Music", "Go to Your Music", "No Thanks", "Not Now", "Dismiss", "Continue", "OK",
                "Unknown Album", Self.album, "Songs", "My Music", "Library"
            ]
            var seen: [String] = []
            var silent = 0
            var opened = ""
            for step in 1...40 {
                shot("music-\(step)")
                let lines = image().map { TextReader.read($0) } ?? []
                seen = lines.map(\.text)
                if let song = lines.first(where: { $0.text.hasPrefix(title) }) {
                    // Stereo S16 at 44.1 kHz after a 44-byte header.
                    let start = max(44, (try? Data(contentsOf: wav))?.count ?? 0)
                    await tap(song.x, song.y)
                    try? await Task.sleep(for: .seconds(6))
                    shot("music-playing")
                    let heard = (try? Data(contentsOf: wav))?.dropFirst(start - (start - 44) % 4) ?? Data()
                    let left = heard.withUnsafeBytes { raw in
                        (0..<raw.count / 4).map {
                            Float(raw.loadUnaligned(fromByteOffset: $0 * 4, as: Int16.self)) / 32768
                        }
                    }
                    // 9.x's first tap opens the song's album.
                    guard let pitch = try? dominantPitch(left, rate: 44100) else {
                        silent += 1
                        guard silent < 8 else { throw Verdict.broken("Music lists it, and tapping it made no sound") }
                        continue
                    }
                    guard abs(pitch - 1000) < 30 else {
                        try? heard.write(to: d.dir.appendingPathComponent("broken-song.raw"))
                        throw Verdict.broken(String(format: "a 1000 Hz song played as %.0f Hz", pitch))
                    }
                    let quiet = quietShare(left, rate: 44100)
                    guard quiet < 0.05 else {
                        try? heard.write(to: d.dir.appendingPathComponent("broken-song.raw"))
                        throw Verdict.broken(String(format: "the song plays with gaps: %.0f%% is silent", quiet * 100))
                    }
                    return String(format: "Music lists it and plays its 1000 Hz (%.0f Hz)", pitch)
                }
                // Its "Not Now", too small on an iPad to be read.
                if let join = lines.first(where: { $0.text.uppercased() == "JOIN APPLE MUSIC" }),
                    !lines.contains(where: { $0.y > join.y && $0.y < join.y + 0.1 })
                {
                    await tap(join.x, join.y + 0.053)
                    await settle()
                    continue
                }
                let door = doors.lazy.filter { $0 != opened }.compactMap { name in  // twice starts its page over
                    lines.last { $0.text.uppercased() == name.uppercased() }
                }.first
                guard let door else {
                    // 10.x's tabs, too small on an iPad to be read: Library is the first.
                    if isAtLeast("10.0"), !seen.contains("Library") { await tap(pad ? 0.08 : 0.1, 0.968) }
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                opened = doors.first { $0.uppercased() == door.text.uppercased() } ?? ""
                await tap(door.x, door.y)
                await settle()
            }
            throw Verdict.broken("Music never listed it: \(seen.prefix(12).joined(separator: " | "))")
        }
    }
    /// Music on its side, before 7.0 on a phone or an iPod touch: the albums' covers, the imported song's under its name.
    func coverFlow(_ when: String) async {
        await feature("Cover Flow" + when, 60) { [self] in
            guard !pad, !isAtLeast("7.0"), MediaSupport.supports("Music", on: emulator.mediaFirmware) else {
                throw Verdict.notOffered("no Cover Flow")
            }
            let inFront = await front()?.bundleID
            guard agent == nil || inFront?.contains("mobileipod") == true else {
                throw Verdict.unjudged("Music isn't in front")
            }
            // As the panel scans it, so that Music staying upright is no change.
            @MainActor func panel() -> Picture? {
                (emulator.link?.frontSurface()?.surface).flatMap { FrameTools.image($0) }.flatMap(Picture.init)
            }
            guard let upright = panel() else { throw Verdict.broken("no picture") }
            emulator.rotate(clockwise: true)
            let turned = await until(20) { (panel()?.changed(from: upright) ?? 0) > 0.3 }
            await settle()
            let seen = shot("cover-flow").flatMap { _ in image() }.map { TextReader.read($0).map(\.text) } ?? []
            emulator.rotate(clockwise: false)
            await settle()
            guard turned else { throw Verdict.broken("Music stayed upright") }
            guard seen.contains(where: { $0.contains(Self.album) }) else {
                throw Verdict.broken("no “\(Self.album)” under the covers: \(seen.prefix(8).joined(separator: " | "))")
            }
            return "the album's cover, on its side"
        }
    }
    /// The imported video in Videos, where the device has that app for it; on a first or second version's iPhone, in the
    /// iPod's Videos.
    func playVideo(_ when: String) async {
        await feature("play the video" + when, 420) { [self] in
            let first = FirstGenLibrary.usesBinaryDatabase(iosVersion: version)
            guard MediaSupport.supports("Videos", on: emulator.mediaFirmware), first || isAtLeast("5.0"), let movie
            else {
                throw Verdict.unjudged("no video imported, or none in an app of its own")
            }
            let title = movie.deletingPathExtension().lastPathComponent
            // 10.2 put TV in the place of Videos: a library behind its own first pages.
            let tv = isAtLeast("10.2")
            var doors = tv ? ["Continue", "Not Now", "OK", "Home Videos", "Movies", "Library"] : []
            if !first {
                try await open(tv ? "com.apple.tv" : "com.apple.videos", icon: tv ? "TV" : "Videos")
            } else if board.isPhone {
                try await open(Self.iPodApp, icon: "iPod")
                @MainActor func videos() -> TextReader.Line? {
                    image().flatMap { TextReader.read($0).last { $0.text == "Videos" && $0.y > 0.9 } }
                }
                // Its launch picture has the bar without its names, and Now Playing has no bar: back.
                var tab: TextReader.Line?
                if !(await until(10) {
                    tab = videos()
                    return tab != nil
                }) {
                    await tap(0.08, 0.09)
                    await settle()
                    tab = videos()
                }
                guard let tab else { throw Verdict.broken("no Videos in the iPod's bar") }
                await tap(tab.x, tab.y)
                await settle()
            } else {
                await goHome()  // Music is the same app in another role, and it is not left for this one
                try await open("com.apple.mobileipod-VideoPlayer", icon: "Videos")
            }
            var item: TextReader.Line?
            for step in 1...(tv ? 90 : 10) {
                shot("videos-\(step)")
                let lines = image().map { TextReader.read($0) } ?? []
                item = lines.last { $0.text.contains(title) }
                if item != nil { break }
                // Once each: a second tap starts its page over.
                if let door = doors.lazy.compactMap({ name in lines.last { $0.text == name } }).first {
                    doors.removeAll { $0 == door.text }
                    await tap(door.x, door.y)
                }
                try? await Task.sleep(for: .seconds(2))
            }
            guard let item else { throw Verdict.broken("\(tv ? "TV" : "Videos") never listed it") }
            var page = try look()
            await tap(item.x, item.y)
            if first {
                // It is Settings, filmed upright, and they turn it on its side: its rows, read on the turned screen, from
                // looks taken all through it, since a read can take longer than the movie.
                var looks: [CGImage] = []
                _ = await until(16) {
                    if let turned = image().flatMap({ PanelCapture.rotated($0, clockwiseQuarterTurns: 3) }) {
                        looks.append(turned)
                    }
                    try? await Task.sleep(for: .milliseconds(800))
                    return false
                }
                let read = looks.first { look in
                    TextReader.read(look).contains { $0.text.contains(#/General|Brightness|Carrier|Usage|Sounds/#) }
                }
                for (n, look) in (read.map { [$0] } ?? looks).enumerated() {
                    FrameTools.writePNG(look, to: d.dir.appendingPathComponent("video-playing\(when)-\(n).png"))
                }
                guard read != nil else { throw Verdict.broken("Videos lists it, and what plays isn't the movie") }
                return "Videos lists it and plays it"
            }
            // An iPhone's plays at the tap before 7.0, and may be over by the time the screen is still again.
            if pad || isAtLeast("7.0") {
                await settle()
                // TV opens the video's page, slowly: it is there when its running time is.
                if tv {
                    _ = await until(90) {
                        self.image().map { TextReader.read($0).contains { $0.text.hasSuffix("min") } } ?? false
                    }
                    await settle()
                } else if isAtLeast("7.0") {
                    _ = await until(20) {
                        self.image().map { TextReader.read($0).contains { $0.text == "Run Time" } } ?? false
                    }
                }
                shot("video-item")
                page = try look()
            }
            // In Videos it plays, or opens its page and that has a Play: an iPad's at the top right, an iPhone's, from 7.0,
            // 53 points below the title.
            let play = pad ? (x: 0.844, y: 0.116) : (x: 0.755, y: 0.204)
            if tv {
                await tap(play.x, play.y)
            } else if pad {
                await tap(0.963, 0.087)
            } else if isAtLeast("7.0"), let picture = image(),
                let name = TextReader.read(picture).first(where: { $0.text.contains(title) })
            {
                await tap(0.5, name.y + 53 * Double(picture.width) / 320 / Double(picture.height))
            }
            // It is Settings, filmed in the light: a page of it, then the item's again.
            guard await until(15, { (try? self.look().changed(from: page)) ?? 0 > 0.4 }) else {
                throw Verdict.broken("\(tv ? "TV" : "Videos") lists it, and Play showed nothing")
            }
            // TV's player is black until it has loaded, then the film's own picture has Settings, its icon or its page. It is
            // over in a few seconds: played again when its page is back.
            if tv {
                let shown = await until(60) {
                    let lines = self.image().map { TextReader.read($0) } ?? []
                    if lines.contains(where: { $0.text == "Settings" }), await self.front()?.bundleID == "com.apple.tv"
                    {
                        return true
                    }
                    if lines.contains(where: { $0.text.hasSuffix("min") }) { await self.tap(play.x, play.y) }
                    return false
                }
                guard shown else {
                    shot("video-playing")
                    throw Verdict.broken("TV lists it, and its player stayed black")
                }
            }
            shot("video-playing" + when)
            return "\(tv ? "TV" : "Videos") lists it and plays it"
        }
    }
    /// The imported photo, full size, in Photos' album.
    func showPhoto(_ when: String) async {
        await feature("show the photo" + when, 90) { [self] in
            guard let file = CGImageSourceCreateWithURL(photoFile as CFURL, nil),
                let photo = CGImageSourceCreateImageAtIndex(file, 0, nil).flatMap(Picture.init)
            else { throw Verdict.unjudged("no photo imported") }
            try await open("com.apple.mobileslideshow-Photos", icon: "Photos")
            // An iPhone lists its Camera Roll first, also where the photo is in the other.
            let albums =
                FirstGenLibrary.usesPhotoLibrary(profile: board, iosVersion: version)
                ? ["Photo Library"] : ["Camera Roll", "Saved Photos"]
            var album: TextReader.Line?
            _ = await until(20) {
                album = self.image().flatMap { image in
                    TextReader.read(image).first { line in albums.contains { line.text.hasPrefix($0) } }
                }
                return album != nil
            }
            guard let album else { throw Verdict.broken("Photos lists no album") }
            let list = try look()
            await tap(album.x, album.y)
            guard await until(15, { (try? self.look().changed(from: list)) ?? 0 > 0.02 }) else {
                throw Verdict.broken("its album didn't open")
            }
            await settle()
            shot("photo-album" + when)
            await tap(0.13, 0.22)
            await settle()
            // Its 160-pixel preview stands in at first, and reads as nothing: the photo is a Home screen, with labels.
            let sharp = await until(20) {
                self.image().map { TextReader.read($0).contains { $0.text.contains("Calculator") } } ?? false
            }
            shot("photo-shown" + when)
            guard sharp else { throw Verdict.broken("only its blurred preview shows, 20 seconds on") }
            // Between its bars.
            let off = try look().changed(from: photo, rows: 0.25...0.75, tolerance: 40)
            guard off < 0.1 else {
                throw Verdict.broken(String(format: "%.0f%% of what it shows isn't the photo", off * 100))
            }
            return "Photos shows it full size"
        }
        await d.home()  // the photo is a picture of the Home screen, which goHome takes for it
        await settle()
    }
    /// One file through Import Media's queue, then the guest's own library read back.
    func imported(_ file: URL, _ library: String) async throws -> String {
        if let why = MediaSupport.refusal(library, on: emulator.mediaFirmware) { throw Verdict.notOffered(why) }
        try await usb()
        @MainActor func count(_ title: String) async throws -> Int {
            if FirstGenLibrary.usesBinaryDatabase(iosVersion: version) {
                let device = FirstGenLibrary(services: try emulator.services, guest: emulator.guest)
                guard library == "Photos" else {
                    return try await device.tracks().filter { $0.title == title }.count
                }
                // An iPhone's go to its Camera Roll, from 1.1.
                let roll = try? await emulator.services.files(in: "DCIM/100APPLE")
                return try await device.libraryPhotos().count
                    + (roll ?? []).filter { $0.name.uppercased().hasSuffix(".JPG") }.count
            }
            let agent = emulator.guestAgent
            let fields = await mediaCounts(d, agent: agent, generation: 1, stage: library, titles: [title])
            return library == "Photos"
                ? fields["originals"] as? Int ?? 0 : (fields["found"] as? [String: Int])?[title] ?? 0
        }
        let before = try await count(file.deletingPathExtension().lastPathComponent)
        let job = AppInstaller.startMedia(file, with: emulator, presenting: nil)
        try await finish(job, 110)
        // A copy of the database taken while the guest writes it reads as nothing: again.
        let want = library == "Photos" ? before : 0
        guard await until(20, { ((try? await count(job.name)) ?? 0) > want }) else {
            throw Verdict.broken("“\(job.status)”, and the device's library doesn't have “\(job.name)”")
        }
        if FirstGenLibrary.usesBinaryDatabase(iosVersion: version) {
            try? await Task.sleep(for: .seconds(2))  // it can come up after the sync has ended, and then stays
            guard
                await until(
                    15, { self.image().map { TextReader.read($0).contains { $0.text.contains("Sync in") } } == false })
            else { throw Verdict.broken("“Sync in Progress” stays on the screen") }
        }
        return "“\(job.name)” is in the device's \(library)"
    }

    // MARK: Captures

    func capture() async {
        await feature("screenshot") { [self] in
            // An app that closes can leave the screen black for a moment.
            _ = await until(10) { self.image().flatMap(Picture.init)?.brightness ?? 0 > 0.02 }
            guard let image = image(), let picture = Picture(image) else { throw Verdict.broken("no picture") }
            let size = board.uprightScreenPixels
            guard image.width == Int(size.width), image.height == Int(size.height) else {
                throw Verdict.broken(
                    "\(image.width) x \(image.height), the screen is \(Int(size.width)) x \(Int(size.height))")
            }
            guard picture.brightness > 0.02 else { throw Verdict.broken("a dark picture") }
            return "\(image.width) x \(image.height), upright"
        }
        await feature("screen recording", 150) { [self] in
            let url = d.dir.appendingPathComponent("recording.mov")
            try? FileManager.default.removeItem(at: url)
            let recording = ScreenRecordingSession(folder: d.dir.appendingPathComponent("takes"))
            let size = board.uprightScreenPixels
            recording.start(
                frame: { self.image() }, audio: { try await self.emulator.startAudioCapture() }, screenSize: size,
                destination: { url })
            try? await Task.sleep(for: .seconds(2))
            try await open(Self.settingsApp, icon: "Settings")
            // Long enough for playVideo's looks at the first two versions' movie, which starts by itself.
            try? await Task.sleep(for: .seconds(FirstGenLibrary.usesBinaryDatabase(iosVersion: version) ? 6 : 1))
            recording.stop()
            guard await until(30, { !recording.isActive }), case .saved = recording.phase else {
                throw Verdict.broken("not saved: \(recording.failure.map { "\($0)" } ?? "\(recording.phase)")")
            }
            let asset = AVURLAsset(url: url)
            let seconds = try await asset.load(.duration).seconds
            let video = try await asset.loadTracks(withMediaType: .video)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            guard video.count == 1, audio.count == 1, seconds > 2 else {
                throw Verdict.broken("\(seconds) s with \(video.count) video and \(audio.count) audio tracks")
            }
            let frames = AVAssetImageGenerator(asset: asset)
            (frames.requestedTimeToleranceBefore, frames.requestedTimeToleranceAfter) = (.zero, .zero)
            func picture(at time: Double) async throws -> Picture? {
                do {
                    return Picture(try await frames.image(at: CMTime(seconds: time, preferredTimescale: 600)).image)
                } catch {
                    let parts = try await video[0].load(.segments).map { part in
                        let range = part.timeMapping.target
                        return String(
                            format: "%@ %.2f to %.2f", part.isEmpty ? "none" : "video", range.start.seconds,
                            range.end.seconds)
                    }
                    throw Verdict.broken(
                        String(
                            format: "no picture at %.2f of %.2f s (%@): ", time, seconds, parts.joined(separator: ", "))
                            + "\((error as NSError).code); the movie is kept")
                }
            }
            guard let a = try await picture(at: 1), let b = try await picture(at: seconds - 0.3),
                b.changed(from: a) > 0.2
            else {
                throw Verdict.broken("Settings opened while it recorded, and the movie shows no change")
            }
            movie = url
            return String(format: "%.1f s with sound, showing Settings open", seconds)
        }
        await goHome()
        await feature("import a video", 180) { [self] in
            guard let movie else { throw Verdict.unjudged("no recording to import") }
            return try await imported(movie, "Videos")
        }
        let first = FirstGenLibrary.usesBinaryDatabase(iosVersion: version)
        if first { await playMedia(" after import") }
        await feature("Home and Lock screenshot", 220) { [self] in
            guard isAtLeast("2.0") else { throw Verdict.notOffered("iPhone OS 1 takes none") }
            try await usb()
            let services = try emulator.services
            @MainActor func pictures() async -> Int {
                var count = 0
                for album in (try? await services.files(in: "DCIM")) ?? [] where album.name.hasSuffix("APPLE") {
                    count +=
                        ((try? await services.files(in: "DCIM/\(album.name)")) ?? []).filter {
                            $0.name.hasSuffix(".PNG")
                        }.count
                }
                return count
            }
            let before = await pictures()
            emulator.pressHome(down: true)
            try? await Task.sleep(for: .milliseconds(250))
            emulator.pressLock()
            try? await Task.sleep(for: .milliseconds(300))
            emulator.pressHome(down: false)
            // iOS 8 saves an iPad's in the background, later the busier it has been.
            guard await until(180, { await pictures() > before }) else {
                throw Verdict.broken("no picture in Saved Photos")
            }
            return "a picture in the device's Saved Photos"
        }
        await recover()
    }

    // MARK: Switches

    func settings() async {
        await feature("accessibility switches", 150) { [self] in
            if let why = emulator.accessibilityUnavailable { throw Verdict.notOffered(why) }
            guard agent != nil else { throw Verdict.unjudged("no guest agent to read them back") }
            let normal = try look()
            @MainActor func on() async -> Set<AccessibilityFeature> {
                emulator.readAccessibility()
                try? await Task.sleep(for: .milliseconds(500))
                return emulator.accessibilityOn ?? []
            }
            /// Each as the menu sets it, one after the other; those the guest doesn't show.
            @MainActor func set(_ value: Bool) async throws -> [String] {
                var refused: [String] = []
                for feature in AccessibilityFeature.allCases {
                    try await emulator.services.setAccessibility(feature, on: value)
                    if !(await until(15) { await on().contains(feature) == value }) { refused.append("\(feature)") }
                }
                return refused
            }
            let missing = try await set(true)
            await settle(4)
            let inverted = try look().changed(from: normal)
            shot("accessibility")
            let left = try await set(false)
            guard missing.isEmpty else { throw Verdict.broken("set on, still off: \(missing)") }
            guard inverted > 0.5 else { throw Verdict.broken("all on, and the colors aren't inverted") }
            guard left.isEmpty else { throw Verdict.broken("set off, still on: \(left)") }
            return "all five on and off again, the colors inverted meanwhile"
        }
        await recover()
        await feature("tweaks and status bar", 180) { [self] in
            let bar = emulator.tweaks.isAvailable(.cleanStatusBar)
            let signal = emulator.tweaks.isAvailable(.signalNumbers)
            guard bar || signal else {
                throw Verdict.notOffered(emulator.tweaks.note(.signalNumbers) ?? "none for this version")
            }
            guard agent != nil else { throw Verdict.unjudged("no guest agent to read them back") }
            var style = StatusBarStyle()
            (style.carrier, style.battery) = ("Cupertino", 50)
            emulator.tweaks.change {
                $0.statusBar = style
                $0.on = Set((bar ? [.cleanStatusBar] : []) + (signal ? [.signalNumbers] : []))
            }
            /// Whether the guest holds what was asked: SpringBoard's keys, and from 4.2 its status bar server.
            @MainActor func held() async -> (signal: Bool, bar: Bool) {
                let keys = await guestPlist("com.apple.springboard")
                var holds = keys["SBFakeCarrier"] as? String == "Cupertino"
                if let layout = StatusBarOverride.layout(version: version), !StatusBarStyle.takesKeys(version: version)
                {
                    holds =
                        (try? await emulator.guestAgent.perform("statusbarget", "override \(layout.cleared.count)"))
                        == layout.data(style)
                }
                return (keys["SBShowRSSI"] as? Bool == true, holds)
            }
            let took = await until(90) {
                let now = await held()
                return now.signal == signal && now.bar == bar
            }
            let now = await held()
            await unlock()
            await settle()
            shot("tweaks")
            let failure = emulator.tweaks.failure
            emulator.tweaks.change { $0.on = [] }
            let gone = await until(85) {
                let now = await held()
                return !now.signal && !now.bar
            }
            guard took else {
                throw Verdict.broken(
                    "signal numbers \(now.signal), status bar \(now.bar)" + (failure.map { ": \($0)" } ?? ""))
            }
            guard gone else { throw Verdict.broken("turned off, and the guest still holds them") }
            return [signal ? "signal as numbers" : nil, bar ? "the marketing status bar" : nil].compactMap { $0 }
                .joined(separator: " and ")
                + " held by SpringBoard, and gone once off"
        }
        await recover()
        await feature("Simulated Location", 120) { [self] in
            guard emulator.tweaks.isAvailable(.location) else {
                throw Verdict.notOffered(emulator.tweaks.note(.location) ?? "none for this version")
            }
            func reads(_ latitude: String) async throws -> Bool {
                let said = try await spawn(probe: c.location, ["6"])
                return said.contains(latitude)
            }
            emulator.tweaks.change {
                $0.location = GPSLocation(latitude: 48.8584, longitude: 2.2945)
                $0.on = [.location]
            }
            let there = try await until(40) { try await reads("<+48.8584") }
            emulator.tweaks.change { $0.on = [] }
            guard there else {
                throw Verdict.broken("CoreLocation is elsewhere" + (emulator.tweaks.failure.map { ": \($0)" } ?? ""))
            }
            guard try await until(40, { try await !reads("<+48.8584") }) else {
                throw Verdict.broken("turned off, and CoreLocation is still there")
            }
            return "CoreLocation reads 48.8584, and no more once off"
        }
        await feature("Prototype Settings", 420) { [self] in
            guard emulator.tweaks.isAvailable(.prototypeSettings) else {
                throw Verdict.notOffered(emulator.tweaks.note(.prototypeSettings) ?? "none for this version")
            }
            @MainActor func open(_ tries: Int) async -> Bool {
                for _ in 0..<tries {
                    await unlock()
                    emulator.pressVolumeUp()
                    // The next press closes them: not before this one has had time to open them.
                    try? await Task.sleep(for: .seconds(3))
                    let opened = await until(3) {
                        self.image().map { TextReader.read($0).contains { $0.text.contains("Test Recipe") } } ?? false
                    }
                    if opened { return true }
                }
                return false
            }
            emulator.tweaks.change { $0.on = [.prototypeSettings] }
            let opened = await open(24)  // SpringBoard restarts first
            shot("prototype-settings")
            let saved = await guestFile(TweakSettings.prototypeSettingsFile) != nil
            emulator.tweaks.change { $0.on = [] }
            let gone = await until(120) { emulator.tweaks.settings.written.isEmpty }
            guard opened else {
                throw Verdict.broken("Volume Up didn't open them" + (emulator.tweaks.failure.map { ": \($0)" } ?? ""))
            }
            guard gone, await guestFile(TweakSettings.prototypeSettingsFile) == nil else {
                throw Verdict.broken("turned off, and the guest still has them")
            }
            guard await !open(3) else { throw Verdict.broken("turned off, and Volume Up still opens them") }
            return "Volume Up opened them, and no more once off" + (saved ? "; what they had saved is gone" : "")
        }
        await recover()
    }

    // MARK: The machine

    /// What must outlive a restart: the file and the app.
    func stateKept() async throws -> String {
        try await usb()
        guard let file = try await emulator.services.files(in: "").first(where: { $0.name == Self.marker }) else {
            throw Verdict.broken("the file copied over before is gone")
        }
        let back = d.dir.appendingPathComponent("back.bin")
        try? FileManager.default.removeItem(at: back)
        try await emulator.services.download(file, to: back) { _ in }
        guard try Data(contentsOf: back) == Self.markerBytes else { throw Verdict.broken("the file is there, changed") }
        guard let installedID else { return "the file is as it was" }
        guard try await installed(installedID) != nil else {
            throw Verdict.broken("the file is there, the app is gone")
        }
        return "the file and the app are as they were"
    }

    func machine() async {
        await feature("Pause and Resume", 90) { [self] in
            emulator.pause()
            guard emulator.isPaused else { throw Verdict.broken("not paused: \(emulator.state)") }
            try? await Task.sleep(for: .seconds(1))
            let serial = emulator.status?.frameSerial
            try? await Task.sleep(for: .seconds(6))
            guard emulator.status?.frameSerial == serial else { throw Verdict.broken("paused, and it still draws") }
            emulator.resume()
            guard await until(30, { (try? await self.emulator.services.lockdownValue("ProductType")) != nil }) else {
                throw Verdict.broken("USB didn't come back")
            }
            _ = await until(20) { agent != nil || !runsAgent }  // it says whether the device locked itself meanwhile
            try await openPage()
            let count = page.reports.count
            guard await page.wait(30, after: count, { _ in true }) != nil else {
                throw Verdict.broken("USB came back, the network didn't")
            }
            var behind = Double.infinity
            // 1.x's is set by the app, some seconds after USB comes back.
            _ = await until(15) {
                if let clock = self.page.last["t"].flatMap(Double.init),
                    let at = self.page.last["at"].flatMap(Double.init)
                {
                    behind = at - clock / 1000
                }
                return abs(behind) < 5
            }
            // 1.0's lockdownd takes no time: its clock stays behind until it restarts.
            guard abs(behind) < 5 || emulator.lock?.pinsClock == true || !isAtLeast("1.1") else {
                throw Verdict.broken(String(format: "the clock is %.0f s behind", behind))
            }
            return String(format: "USB and network came back, the clock %.1f s off", behind)
        }
        await proxy()
        let trustsAfterRestart = emulator.webProxyStatus == .needsRestart
        await recover()
        await boot("Restart") { self.emulator.reset() }
        await unlock()
        if trustsAfterRestart { await proxy(restarted: true) }
        await feature("state kept by Restart", 90) { [self] in try await stateKept() }
        // The libraries of the first two versions are the Mac's to write: read at each start, and one more song in after
        // the last clean shutdown, half a minute before the power is cut.
        let first = FirstGenLibrary.usesBinaryDatabase(iosVersion: version)
        let second = d.dir.appendingPathComponent("Late Song.wav")
        if first {
            await playMedia(" after Restart")
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: c.tone), to: second)
            await feature("import a song before Force Stop", 120) { [self] in
                let result = try await imported(second, "Music")
                try? await Task.sleep(for: .seconds(40))
                return result
            }
        }

        // Force Stop, the offline jailbreak, and a Start: a fresh helper, its networks reaching nothing but the helper
        // (Siri is only ever asked so) and its Debug Port on.
        await feature("Force Stop") { [self] in
            guard await emulator.powerOff().value else { throw Verdict.broken("the helper outlived it") }
            guard emulator.isPoweredOff || emulator.isDead else { throw Verdict.broken("\(emulator.state) afterwards") }
            return "stopped"
        }
        if !emulator.debugPortEnabled { emulator.toggleDebugPort() }
        restricted = true
        // The first iPhone's and iPod's flash takes an edit only after a clean shutdown.
        let afterShutDown = board.soc == .s5l8900
        if !afterShutDown { await feature("Jailbreak", 420) { [self] in try await jailbreak() } }
        await boot("Start after Force Stop") { self.start() }
        await unlock()
        await feature("state kept by Force Stop and Start", 90) { [self] in try await stateKept() }
        await feature("debug port") { [self] in
            guard let socket = emulator.debugSocket else { throw Verdict.broken("no socket this boot") }
            let answer = try debugger(socket)
            guard
                await until(
                    10,
                    {
                        let a = self.emulator.status?.frameSerial
                        try? await Task.sleep(for: .seconds(1))
                        return self.emulator.status?.frameSerial != a || self.emulator.isRunning
                    })
            else { throw Verdict.broken("the device stayed stopped after the debugger left") }
            return "QEMU's stub answered \(answer.prefix(12))"
        }
        if !afterShutDown { await jailbroken() }
        await siri()
        if first { await playSong(" added before Force Stop", second) }
        await playMedia()
        await feature("uninstall an app", 90) { [self] in
            guard let installedID, let app = try await installed(installedID) else {
                throw entry.managesApps
                    ? Verdict.unjudged("none was installed")
                    : Verdict.notOffered("iPhone OS 1 has no installation service")
            }
            var done = false
            AppInstaller.remove([app], with: emulator, presenting: nil, willRemove: { _ in }, didRemove: { _ in }) {
                done = true
            }
            guard await until(60, { done }), try await installed(installedID) == nil else {
                throw Verdict.broken("installd still lists it")
            }
            self.installedID = nil
            return "gone from installd's list"
        }
        await feature("Shut Down", 120) { [self] in
            let start = Date()
            let outcome = await emulator.shutDown().value
            guard outcome == .poweredOff else { throw Verdict.broken("\(outcome): the guest didn't power itself off") }
            return "the guest powered itself off in \(Int(Date().timeIntervalSince(start))) s"
        }
        restricted = false
        if afterShutDown {
            await feature("Jailbreak", 420) { [self] in try await jailbreak() }
            await boot("Start after Shut Down") { self.start() }
            await jailbroken()
        }
        await boot("Erase All Content and Settings") { self.emulator.requestFactoryReset() }
        await feature("erased", 300) { [self] in
            await unlock()
            let files: [DeviceFile]
            do { files = try await emulator.services.filesOnceReady(in: "") } catch {
                throw Verdict.broken("Files never answered: \(error)")
            }
            guard !files.contains(where: { $0.name == Self.marker }) else {
                throw Verdict.broken("the file copied over before is still there")
            }
            let first = await front()
            guard agent == nil || ["com.apple.springboard", Setup5.bundleID].contains(first?.bundleID) else {
                throw Verdict.broken("\(first?.bundleID ?? "nothing") in front")
            }
            return "back at \(first?.name ?? "its first screen"), the old content gone"
        }
    }

    /// Start on a stopped device: the controller it still has powers on, as the menu's does; a jailbreak let it go.
    func start() {
        if host.session(for: entry) != nil { emulator.powerOn() } else { host.start(entry) }
    }

    func jailbreak() async throws -> String {
        guard let instance = host.instance(for: entry) else { throw Verdict.broken("the device's record is gone") }
        var failure: Error?
        let edits = DeviceFilesystemEdits(
            cache: URL(fileURLWithPath: c.cache).appendingPathComponent("Decrypted"),
            ipsw: { [ipsw = c.ipsw] _ in ipsw.map { URL(fileURLWithPath: $0) } }, open: { _ in },
            presentError: { failure = $0 })
        guard edits.canPerform(.jailbreak, instance: instance) else {
            throw Verdict.notOffered("it was prepared jailbroken")
        }
        guard !board.isPPN || c.ipsw != nil else {
            throw Verdict.unjudged("an A5 or A6 is jailbroken from its IPSW (--ipsw)")
        }
        edits.perform(.jailbreak, entry: entry, instance: instance, library: host.library) {
            await self.host.releaseStopped(for: self.entry)
        }
        _ = await until(400) { edits.activity[instance.id] == nil }
        guard edits.activity[instance.id] == nil else {
            throw Verdict.broken("still “\(edits.activity[instance.id] ?? "")”")
        }
        if let failure { throw Verdict.broken("\(failure)") }
        host.library.reload()
        guard let now = host.instance(for: entry), (try? DeviceLock.read(base: now.paths.base))??.jailbroken == true
        else {
            throw Verdict.broken("done, and its record doesn't say so")
        }
        isJailbroken = true
        return "the stopped device's record says so; it starts with it next"
    }

    /// Asks the Debug Port's stub why the machine stopped, and lets it go on.
    func debugger(_ path: String) throws -> String {
        guard let s = BridgeSocket.connect(path) else { throw Verdict.broken("nothing listens on its socket") }
        defer { close(s) }
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        _ = write(s, "$?#3f", 5)
        var text = ""
        var chunk = [UInt8](repeating: 0, count: 64)
        while text.range(of: "#[0-9a-f]{2}", options: .regularExpression) == nil {
            let n = read(s, &chunk, chunk.count)
            guard n > 0 else { break }
            text += String(decoding: chunk.prefix(n), as: UTF8.self)
        }
        _ = write(s, "+$D#44", 6)
        _ = read(s, &chunk, chunk.count)
        guard text.contains("$T") || text.contains("$S") else { throw Verdict.broken("the stub said “\(text)”") }
        return String(text.drop { $0 != "$" })
    }

    func jailbroken() async {
        await feature("jailbroken") { [self] in
            guard isJailbroken else { throw Verdict.unjudged("it wasn't jailbroken in this run") }
            try await usb()
            var root = try emulator.services
            root.wholeFileSystem = true
            let top = try await root.files(in: "").map(\.name)
            guard top.contains("Applications") else {
                throw Verdict.broken("Files doesn't show the whole disk: \(top)")
            }
            let apps = try await root.files(in: "Applications").map(\.name)
            guard let app = ["Cydia.app", "Installer.app"].first(where: apps.contains) else {
                throw Verdict.broken("neither Cydia nor Installer is on it")
            }
            return "\(app) is there, and Files shows the whole disk"
        }
    }

    func siri() async {
        await goHome()
        await feature("Siri", 400) { [self] in
            guard board.hasSiri else { throw Verdict.notOffered("no Siri on this device") }
            guard !(board == .j1 && !isAtLeast("6.0")) else {
                throw Verdict.unjudged("the iPad 3's 5.1 has dictation alone, though the app's menu offers Siri")
            }
            // Time for Wi-Fi: a guest still set to the proxy, which is offline here, can't say when it has joined.
            try? await joinWiFi()
            // The first hold after a boot may only open it.
            for attempt in 0..<5 {
                await unlock()  // asleep by now, it would only wake
                let before = try look()
                emulator.openSiri()
                // On an iPad to 6.x it is a small panel at the foot of the screen.
                guard await until(12, { (try? self.look().changed(from: before, rows: 0.8...1)) ?? 0 > 0.1 })
                else { continue }
                if attempt == 0 {
                    try? await Task.sleep(for: .seconds(6))
                    await d.home()
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                // A slow device shows Siri before it listens, and one that heard nothing offers its tricks: later each time.
                try? await Task.sleep(for: .seconds(attempt))
                guard monitor.setMachine("mic-file", c.question).contains("return") else {
                    throw Verdict.unjudged("no monitor")
                }
                // The answer is the time, on the screen.
                let answered = await until(50) {
                    self.image().map {
                        TextReader.read($0).contains { $0.text.contains(#/It.s \d{1,2}:\d\d [AP]M/#) }
                    } ?? false
                }
                shot("siri-\(attempt)")
                if answered { return "asked the time, and the answer is on the screen" }
                await d.home()
                try? await Task.sleep(for: .seconds(2))
            }
            throw Verdict.broken("asked the time four times, no answer on the screen")
        }
        await recover()
    }
}
