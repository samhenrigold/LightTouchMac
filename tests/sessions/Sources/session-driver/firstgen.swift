import Foundation
import HostServiceClient
import ImageIO
import SessionKit

@testable import LightTouchCore

// `sessions single --media FILE…` on iPhone OS 1.x, which has no guest agent: the files go in through the app's
// FirstGenLibrary (AFC while the device runs), the iTunesDB is read back over AFC, and Music (the iPhone's iPod) and
// Photos are opened from their Home icons, found by their labels, with what they show read off the screen.

/// What lockdown tells iTunes (`firstGenFacts`), Music opened once before the import (so the second opening says
/// whether a running Music takes a database written under it), each file imported (`mediaImport`), the database read
/// back (`firstGenLibrary`), and Music's and Photos' screens (`firstGenScreen`). `hash` "wrong" signs the database
/// for another device after the import (the negative check: 1.1.x must not list it), "none" leaves it unsigned;
/// LTM_FIRSTGEN_DB_VERSION writes it again at another mhbd version (the boot probe's). `titles`: boot 1's imports.
@MainActor func firstGenMedia(
    _ d: Device, iosVersion: String, guest: GuestServices? = nil, files: [String], generation: Int, hash: String?,
    titles: inout [String]
)
    async
{
    let version = ProcessInfo.processInfo.environment["LTM_FIRSTGEN_DB_VERSION"].flatMap { UInt32($0, radix: 16) }
    let library = FirstGenLibrary(services: d.services, guest: guest)
    if generation == 1 {
        var facts: [String: Any] = ["device": d.name]
        for (key, domain) in [
            ("UniqueDeviceID", nil), ("ProductVersion", nil), ("FairPlayID", "com.apple.mobile.iTunes"),
            ("DBVersion", "com.apple.mobile.iTunes"), ("FireWireGUID", nil)
        ] {
            do { facts[key] = try await d.services.lockdownValue(key, domain: domain) ?? "(not a string)" } catch {
                facts[key] = "error: \(error)"
            }
        }
        for folder in ["", "iTunes_Control", "iTunes_Control/iTunes", "DCIM"] {
            facts["afc:" + folder] = (try? await d.services.files(in: folder).map(\.name).sorted()) ?? ["(none)"]
        }
        emit("firstGenFacts", facts)
        await firstGenScreen(d, app: ["iPod", "Music"], stage: "before", titles: [])
        for file in files {
            var fields: [String: Any] = ["device": d.name, "file": file]
            do {
                let media = try await PreparedMedia.prepare(URL(fileURLWithPath: file), profile: d.profile)
                fields["destination"] = media.destination
                fields["title"] = media.title
                if media.destination != "Photos" { titles.append(media.title) }
                if case .song(let song) = media, song.artwork != nil { firstGenCovered.append(song.title) }
                try await library.add(media, profile: d.profile, iosVersion: iosVersion) { _ in }
                fields["ok"] = true
            } catch {
                fields["ok"] = false
                fields["error"] = "\(error)"
            }
            emit("mediaImport", fields)
        }
        if version != nil || hash != nil, let tracks = try? await library.tracks() {
            // the probe's variants: another database version, unsigned, or signed for another device
            var database = ITunesDB.make(tracks, version: version ?? ITunesDB.defaultVersion, databaseID: 7)
            if hash != "none" {
                let id = hash == "wrong" ? [1, 2, 3, 4, 5, 6, 7, 8] : try? await library.fireWireID()
                if let id { database = ITunesDB.signed(database, fireWireID: id) }
            }
            do { try await library.publish(database, signing: false) } catch {
                emit("firstGenVariant", ["device": d.name, "error": "\(error)"])
            }
        }
    }
    var read: [String: Any] = ["device": d.name, "generation": generation]
    var movies: Set<String> = []
    var artists: [String] = []
    do {
        let tracks = try await library.tracks()
        read["titles"] = tracks.map(\.title)
        movies = Set(tracks.filter { $0.mediaType == ITunesDB.Track.movie }.map(\.title))
        artists = tracks.filter { titles.contains($0.title) && $0.mediaType == ITunesDB.Track.audio }.compactMap(
            \.artist)
    } catch { read["error"] = "\(error)" }
    read["photos"] = (try? await d.services.files(in: FirstGenLibrary.photos).map(\.name).sorted()) ?? []
    read["libraryPhotos"] = (try? await library.libraryPhotos().count) ?? 0
    emit("firstGenLibrary", read)
    let songs = titles.filter { !movies.contains($0) }
    if !songs.isEmpty || movies.isEmpty {
        await firstGenScreen(
            d, app: ["iPod", "Music"], stage: "music\(generation)", titles: songs, artists: artists,
            nowPlaying: firstGenCovered.first)
    }
    // the iPod touch's Videos app, the iPhone's iPod's Videos tab
    let videos = titles.filter(movies.contains)
    if !videos.isEmpty {
        let app = d.profile == .m68 ? ["iPod"] : ["Videos"]
        await firstGenScreen(d, app: app, stage: "videos\(generation)", titles: videos, tabs: ["Videos", "Movies"])
    }
    if files.contains(where: { PreparedMedia.destination(forExtension: ($0 as NSString).pathExtension) == "Photos" }) {
        // On 1.0.x the Camera Roll can be listed first even when the import is in Photo Library.
        let albums =
            FirstGenLibrary.usesPhotoLibrary(profile: d.profile, iosVersion: iosVersion)
            ? ["Photo Library"] : ["Camera Roll"]
        await firstGenScreen(d, app: ["Photos"], stage: "photos\(generation)", titles: [], tabs: albums)
    }
}

/// The imported songs whose tags carry a cover, every boot's (Now Playing must show it).
@MainActor var firstGenCovered: [String] = []

/// One app opened from its Home icon (the first of `app`'s labels on the screen; the iPhone's dock label "iPod", which
/// the reader misses on the dock, at its dock slot; a tab named "Songs" tapped where the first screen doesn't show a
/// title, or another of `tabs`; Photos' first album opened), its screen read, then Home. Emits `firstGenScreen`.
@MainActor func firstGenScreen(
    _ d: Device,
    app: [String],
    stage: String,
    titles: [String],
    tabs: [String] = ["Songs", "Camera Roll", "Saved Photos"],
    artists: [String] = [],
    nowPlaying: String? = nil
) async {
    var event: [String: Any] = ["device": d.name, "app": app[0], "stage": stage]
    func labels(_ shot: String) -> [(text: String, x: Double, y: Double)] {
        TextReader.read(URL(fileURLWithPath: shot), languageCorrection: false).map {
            ($0.text.trimmingCharacters(in: .whitespaces), $0.x, $0.y)
        }
    }
    /// Slides the lock screen open where `shown` is it (the panel slept and locked between checks).
    func unlocked(_ shown: [(text: String, x: Double, y: Double)]) async -> Bool {
        guard shown.contains(where: { $0.text.contains("slide to unlock") }) else { return false }
        _ = await d.drag(0.18, 0.9, 0.92, 0.9)
        try? await Task.sleep(for: .seconds(3))
        return true
    }
    // SpringBoard's "Sync in Progress" stays up a few seconds past syncDidFinish
    var home: [(text: String, x: Double, y: Double)] = []
    for attempt in 0..<6 {
        if attempt > 0 { try? await Task.sleep(for: .seconds(5)) }
        home = await d.wakeForShot("fg-\(stage)-home").map(labels) ?? []
        if await unlocked(home) { continue }
        if !home.contains(where: { $0.text == "Sync in Progress" }) { break }
    }
    let dock = d.profile == .m68 && app.contains("iPod") ? (text: "iPod", x: 0.875, y: 0.985) : nil
    guard let icon = home.first(where: { app.contains($0.text) }) ?? dock else {
        event["error"] = "no \(app.joined(separator: "/")) icon on the Home screen"
        emit("firstGenScreen", event)
        return
    }
    // the label sits under its icon; a tap as the sync screen goes away can land on nothing, so again while Home is up
    for attempt in 0..<3 {
        await d.tap(icon.x, icon.y - 0.05)
        try? await Task.sleep(for: .seconds(12))
        let up = await d.wakeForShot("fg-\(stage)-launch\(attempt)").map(labels) ?? []
        if await unlocked(up) { continue }
        if !up.contains(where: { $0.text == "Settings" }) { break }
    }
    var seen: [String] = []
    var found: [(text: String, x: Double, y: Double)] = []
    for attempt in 0..<3 {
        guard let shot = d.screenshot("fg-\(stage)-\(app[0])-\(attempt)") else { break }
        found = labels(shot)
        seen += found.map(\.text)
        if attempt > 0, app == ["Photos"] {
            guard attempt == 1 else { break }
            event["firstCellColored"] = coloredFraction(URL(fileURLWithPath: shot), x: 0.13, y: 0.22)
            // the album's first photo, opened full size
            await d.tap(0.13, 0.22)
            try? await Task.sleep(for: .seconds(5))
            continue
        }
        if !titles.isEmpty, titles.allSatisfy({ title in seen.contains { $0.contains(title) } }) { break }
        guard
            let tab = found.first(where: { label in tabs.contains { label.text.hasPrefix($0) } })
        else { break }
        await d.tap(tab.x, tab.y)
        try? await Task.sleep(for: .seconds(5))
    }
    event["text"] = seen
    event["shows"] = titles.filter { title in seen.contains { $0.contains(title) } }
    // the tagged songs' artists, on the Artists tab
    if !artists.isEmpty, let tab = found.first(where: { $0.text == "Artists" }) {
        await d.tap(tab.x, tab.y)
        try? await Task.sleep(for: .seconds(5))
        let listed = d.screenshot("fg-\(stage)-artists").map(labels)?.map(\.text) ?? []
        event["artists"] = artists
        event["artistsShown"] = artists.filter { artist in listed.contains { $0.contains(artist) } }
    }
    // a song with a cover, played from the Songs tab: Now Playing's middle is its art
    // the tab bar's "Songs", not the list's title
    if let song = nowPlaying, let tab = found.filter({ $0.text == "Songs" }).max(by: { $0.y < $1.y }) {
        await d.tap(tab.x, tab.y)
        try? await Task.sleep(for: .seconds(5))
        let songs = d.screenshot("fg-\(stage)-songs")
        let rows = songs.map(labels) ?? []
        if let row = rows.first(where: { $0.text.contains(song) }) {
            await d.tap(row.x, row.y)
            // Now Playing slides in over seconds on a loaded host: read it once the screen has left the Songs list
            // and two shots a second apart match
            let list = songs.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
            var last: Data?
            var settled: String?
            for _ in 0..<20 where settled == nil {
                try? await Task.sleep(for: .seconds(1))
                guard let shot = d.screenshot("fg-\(stage)-nowplaying") else { continue }
                let frame = try? Data(contentsOf: URL(fileURLWithPath: shot))
                if frame != nil, frame != list, frame == last { settled = shot }
                last = frame
            }
            if let settled {
                event["nowPlayingColored"] = coloredFraction(URL(fileURLWithPath: settled), x: 0.5, y: 0.45) ?? 0
            } else {
                event["nowPlayingColored"] = 0.0
                event["nowPlayingError"] = "Now Playing didn't open and settle within 20 s of tapping \(song)"
            }
        } else {
            event["nowPlayingColored"] = 0.0
        }
    }
    emit("firstGenScreen", event)
    await d.home()
    try? await Task.sleep(for: .seconds(4))
}

/// The share of a square around (`x`, `y`) (fractions of the screen; the grid's first cell, about a quarter of the
/// width) that is colored rather than white, gray or black: a photo's thumbnail where a cell without one is blank.
func coloredFraction(_ shot: URL, x: Double, y: Double) -> Double? {
    guard let source = CGImageSourceCreateWithURL(shot as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { return nil }
    let side = image.width / 8
    let rect = CGRect(
        x: Int(x * Double(image.width)) - side / 2, y: Int(y * Double(image.height)) - side / 2, width: side,
        height: side)
    guard let crop = image.cropping(to: rect),
        let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
    guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    let colored = (0..<side * side).filter { i in
        let rgb = [data[i * 4], data[i * 4 + 1], data[i * 4 + 2]]
        return Int(rgb.max()!) - Int(rgb.min()!) > 60
    }.count
    return Double(colored) / Double(side * side)
}
