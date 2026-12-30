import CoreGraphics
import Foundation
import HostRuntime
import ImageIO
import SessionKit
import UniformTypeIdentifiers

/// `sessions camera BASE [--overlay DIR]`: a picture with a color in each corner takes the Mac's camera's place (the
/// machine's camera-file: no camera is opened), and the guest's Camera app takes a photo with each camera. The photos
/// come back with each color in its corner, turned as their orientation tag says: the device is held upright.
func cameraCheck(_ args: CameraCheck) -> Never {
    let base = Base(args.base, args.inputs)
    guard Board(rawValue: base.board)?.hasCamera == true else { die("\(base.board) has no camera") }
    let work = workDirectory(args.inputs, "camera")
    let tools = Tools.resolve(args.inputs, work: work)
    let r = Report()
    if let source = args.overlay {
        let overlay = work.appendingPathComponent("camera/overlay")
        try? FileManager.default.createDirectory(
            at: overlay.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        run("/bin/cp", ["-cR", source.path, overlay.path])  // a clone: the source stays as it was
    } else if base.bootsIntoSetup {
        die("a \(base.version) base is in Setup on its first boot: prepare it with --skip-setup or pass --overlay")
    }
    let picture = work.appendingPathComponent("corners.png")
    writeCorners(picture)
    let iPad = ["k93ap", "j1ap", "p101ap"].contains(base.board)
    let unlock =
        base.major >= 10
        ? "wake home 120" : iPad ? "wakeshown 0.36 0.935 0.8 0.935 120" : "wakeshown 0.18 0.9 0.92 0.9 120"
    // The other camera's button; the shutter, which the volume button is from iOS 5.
    let other =
        iPad
        ? (base.major < 7
            ? "tapshown 0.83 0.975" : base.major < 10 ? "tapshown 0.935 0.022" : "tapshown 0.947 0.393")
        : base.major < 7 ? "tapshown 0.88 0.04" : base.major < 10 ? "tapshown 0.93 0.04" : "tapshown 0.88 0.93"
    let shutter = base.major < 5 ? "tapshown 0.5 0.93" : "button 2"
    // A first launch asks about location, twice where it is off, iCloud, Siri and the computer.
    let again = ["tapshown 0.588 0.56", "wait 3"]
    let alerts =
        (["OK", "Cancel", "Cancel"] + (base.major < 7 ? ["Later", "Dismiss"] : ["Allow", "Trust"]))
        .flatMap { ["tapword \($0)", "wait 2"] }
        // An iPad's are too small to read: Dismiss (iOS 6); OK, then Don't Trust in its place (7).
        + (!iPad ? [] : base.major == 6 ? ["tapshown 0.5 0.552", "wait 2"] : base.major == 7 ? again + again : [])
    // iOS 4's Camera is Photos under another name: its icon, top right.
    let launch = base.major < 5 ? "tapshown 0.857 0.13" : "agentop launch com.apple.camera"
    let photos = "/var/mobile/Media/DCIM/100APPLE/IMG_000"
    let d = HelperDriver(
        "camera",
        tools: tools,
        work: work,
        scenario: homeScenario(
            base,
            tools: tools,
            work: work,
            name: "camera",
            inputs: args.inputs,
            cold: ["boot", "lit 0.03 300", "waitagent 240", unlock, "wait 4"],
            steps: [
                "camera \(picture.path)", launch, "wait 10"
            ] + alerts + [
                "shot back", shutter, "wait 20", other, "wait 15", "shot front", shutter, "wait 20", "shot after",
                "agentget back.jpg \(photos)1.JPG", "agentget front.jpg \(photos)2.JPG",
                "quit", "expectExit 60"
            ]
        )
    )
    r.check(d.finish(900) == 0, "camera: scenario completed")
    let sizes = ["back", "front"].map { name in
        CGImageSourceCreateWithURL(d.dir.appendingPathComponent("\(name).jpg") as CFURL, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }?[kCGImagePropertyPixelWidth]
            as? Int ?? 0
    }
    r.check(sizes[0] > sizes[1] && sizes[1] > 0, "camera: each camera took one (\(sizes) pixels wide)")
    for name in ["back", "front"] {
        let url = d.dir.appendingPathComponent("\(name).jpg")
        let seen = corners(url)
        r.check(
            seen == ["red", "green", "blue", "yellow"],
            "camera: the \(name) camera's photo shows the picture upright (\(seen.joined(separator: ", ")) in \(url.path))"
        )
    }
    finish(r, work: work)
}

/// 1280 x 720, as a Mac's camera: red, green, blue and yellow quarters, in reading order.
private func writeCorners(_ url: URL) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    for (i, c) in [(1.0, 0.0, 0.0), (0, 1, 0), (0, 0, 1), (1, 1, 0)].enumerated() {
        context.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        context.fill([CGRect(x: i % 2 * 640, y: i < 2 ? 360 : 0, width: 640, height: 360)])
    }
    let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(file, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(file) else { die("can't write \(url.path)") }
}

/// The color in the middle of each quarter of a photo, turned upright, in reading order.
private func corners(_ url: URL) -> [String] {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 64
    ]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { return ["no photo"] }
    var pixels = [UInt8](repeating: 0, count: 4 * 4)
    let context = CGContext(
        data: &pixels, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    context?.interpolationQuality = .medium
    context?.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
    return (0..<4).map { i in
        let on = (0..<3).map { pixels[i * 4 + $0] > 128 }
        switch on {
        case [true, false, false]: return "red"
        case [false, true, false]: return "green"
        case [false, false, true]: return "blue"
        case [true, true, false]: return "yellow"
        default: return "\(pixels[(i * 4)..<(i * 4 + 3)])"
        }
    }
}
