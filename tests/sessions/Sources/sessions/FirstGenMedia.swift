import Foundation
import SessionKit

/// `single --media` on iPhone OS 1.x (session-driver firstgen.swift): every file imported over AFC; the iTunesDB read
/// back lists each song and video, DCIM or the Photo Database contains each photo at every boot, and Music shows
/// each title every time it opens after import. `wrongHash`: the database was signed for another device, and Music must show none.
func judgeFirstGenMedia(_ r: Report, _ d: String, events: Events, wrongHash: Bool) {
    let facts = events.find("firstGenFacts", ["device": d]).first
    if let facts {
        let keys = ["ProductVersion", "UniqueDeviceID", "FairPlayID", "DBVersion", "FireWireGUID"]
        print("   lockdown: " + keys.map { "\($0) \(facts.string($0) ?? "?")" }.joined(separator: ", "))
        print("   afc: \(facts["afc:"] ?? []) iTunes_Control \(facts["afc:iTunes_Control"] ?? [])")
    }
    let imports = events.find("mediaImport", ["device": d])
    for e in imports {
        r.check(
            e.bool("ok"),
            "\(d): \(e.string("destination") ?? "?") imports “\(e.string("title") ?? e.string("file") ?? "?")” over AFC"
                + (e.string("error").map { ": \($0)" } ?? "")
        )
    }
    let titles = imports.filter { $0.string("destination") != "Photos" }.compactMap { $0.string("title") }
    let photos = imports.filter { $0.string("destination") == "Photos" }.count
    let needsLibrary = ["1.0", "1.0.1", "1.0.2"].contains(facts?.string("ProductVersion") ?? "")
    let reads = events.find("firstGenLibrary", ["device": d])
    r.check(!reads.isEmpty, "\(d): the iTunesDB was read back")
    for e in reads {
        let listed = e["titles"] as? [String] ?? []
        if needsLibrary && photos > 0 {
            r.check((e.int("libraryPhotos") ?? 0) >= photos, "\(d): Photo Library contains the imports on 1.0.x")
        }
        let originals =
            (e["photos"] as? [String] ?? []).filter { $0.uppercased().hasSuffix(".JPG") }.count
            + (e.int("libraryPhotos") ?? 0)
        r.check(
            titles.allSatisfy(listed.contains) && originals >= photos && !e.has("error"),
            "\(d): boot \(e.int("generation") ?? 0): the iTunesDB lists \(listed), DCIM and the Photo Database \(originals) photos"
                + (e.string("error").map { ": \($0)" } ?? "")
        )
    }
    // Each boot's song and video screens (session-driver firstGenMedia: Music, and Videos or the iPod's Videos tab)
    let screens = events.find("firstGenScreen", ["device": d]).filter { $0.string("stage") != "before" }
    let boots = Dictionary(grouping: screens.filter { $0.string("stage")?.hasPrefix("photos") == false }) {
        String(($0.string("stage") ?? "").drop { $0.isLetter })
    }
    for (boot, shown) in boots.sorted(by: { $0.key < $1.key }) {
        let shows = shown.flatMap { $0["shows"] as? [String] ?? [] }
        let errors = shown.compactMap { $0.string("error") }
        r.check(
            errors.isEmpty && (wrongHash ? shows.isEmpty : Set(shows) == Set(titles)),
            "\(d): boot \(boot): Music and Videos show \(shows)"
                + (wrongHash ? " (signed for another device: none)" : " of \(titles)")
                + (errors.isEmpty ? "" : ": " + errors.joined(separator: "; "))
        )
    }
    r.check(!boots.isEmpty, "\(d): Music was opened after the import")
    for e in screens where e.has("artists") {
        let want = e["artists"] as? [String] ?? []
        let shown = e["artistsShown"] as? [String] ?? []
        r.check(
            wrongHash ? shown.isEmpty : Set(shown) == Set(want),
            "\(d): \(e.string("stage") ?? "?"): Artists shows \(shown) of the tagged songs' \(want)"
        )
    }
    // a song's cover, on Now Playing (the import's covers are colored; a song without one shows a gray note); with
    // the database signed for another device Music lists no song to play
    for e in screens where !wrongHash && e.has("nowPlayingColored") {
        let colored = e["nowPlayingColored"] as? Double ?? 0
        r.check(
            colored > 0.5,
            "\(d): \(e.string("stage") ?? "?"): Now Playing shows the song's cover (\(Int(colored * 100))% colored)"
                + (e.string("nowPlayingError").map { ": \($0)" } ?? "")
        )
    }
    // On 1.0.x a colored Camera Roll thumbnail can still lead to a blurry full-screen preview.
    for e in screens where photos > 0 && e.string("stage")?.hasPrefix("photos") == true {
        let text = e["text"] as? [String] ?? []
        r.check(
            text.contains { $0.hasPrefix("Photo Library") || (!needsLibrary && $0.hasPrefix("Camera Roll")) }
                && !text.contains("No Photos"),
            "\(d): \(e.string("stage") ?? "?"): Photos opens its Camera Roll or Photo Library (\(text.prefix(6).joined(separator: " | ")))"
        )
        // the grid's first cell shows the photo's thumbnail, its THM or 3011 (the import's photos are colored; a cell
        // without one is blank)
        let colored = e["firstCellColored"] as? Double ?? 0
        r.check(
            colored > 0.5,
            "\(d): \(e.string("stage") ?? "?"): the album's first cell shows a thumbnail (\(Int(colored * 100))% colored)"
        )
    }
}
