// What `features` uses and how it judges each (features.swift runs them).
import AVFoundation
import DeviceRuntime
import FirmwareSchema
import Foundation
import HostRuntime
import HostServiceClient
import HostServiceWire
import SessionKit

@testable import LightTouchCore

extension FeatureRun {
    static let settingsApp = "com.apple.Preferences", safariApp = "com.apple.mobilesafari"

    // MARK: Screen and buttons

    func firstScreen() async {
        await feature("Setup or Home", 600) { [self] in
            await unlock()
            if emulator.expectsSetup {
                guard await until(60, { await self.front()?.bundleID == Setup5.bundleID }) else {
                    throw Verdict.broken("Setup expected, \(await front()?.bundleID ?? "nothing") is in front")
                }
                guard let agent else { throw Verdict.unjudged("Setup without a guest agent") }
                let (ok, detail) =
                    board == .k48
                    ? await Setup5.walk(d) : await SetupPhone.walk(d, agent: agent, generation: emulator.bootGeneration)
                guard ok else { throw Verdict.broken(detail) }
                return detail
            }
            await settle()
            if agent == nil {
                // No agent to name the screen: the Home screen has its Settings icon.
                // Under load a read can come back empty.
                guard
                    await until(
                        120,
                        {
                            guard let image = image(),
                                TextReader.read(image).contains(where: { $0.text.contains("Settings") })
                            else { return false }
                            homePicture = Picture(image)
                            return true
                        })
                else { throw Verdict.broken("no Settings icon on the screen after the slide to unlock") }
                return "the Home screen, by its Settings icon (no guest agent)"
            }
            guard await goHome() else {
                throw Verdict.broken("\(await front().map { "\($0.bundleID) / \($0.name)" } ?? "no answer") in front")
            }
            await settle()
            homePicture = try look()
            return "the Home screen, unlocked"
        }
    }

    func buttons() async {
        await feature("Home") { [self] in
            try await open(Self.settingsApp, icon: "Settings")
            emulator.pressHome()
            guard await until(8, { await self.isHome() }) else { throw Verdict.broken("Settings is still in front") }
            return "Settings left the front"
        }
        await feature("Lock and Wake") { [self] in
            emulator.pressLock()
            guard await until(10, { self.emulator.isSleeping }) else {
                let dark = try look().brightness < 0.02
                throw Verdict.broken(
                    dark ? "the screen went dark, and the app still takes it for awake" : "Lock left the display on")
            }
            guard await until(5, { ((try? self.look().brightness) ?? 1) < 0.02 }) else {
                throw Verdict.broken("it sleeps with its last picture still lit")
            }
            emulator.pressHome()
            guard await until(8, { !self.emulator.isSleeping }) else { throw Verdict.broken("Home didn't wake it") }
            // Once it wakes, and a busy SpringBoard answers the agent again (16 s): what it last said can be older.
            if let agent, (try? await agent.isLocked()) == false,
                !(await until(20) { (try? await agent.isLocked()) == true })
            {
                throw Verdict.broken("it woke unlocked")
            }
            await unlock()
            guard await until(10, { await self.isHome() }) else { throw Verdict.broken("it didn't unlock to Home") }
            return "slept, woke and unlocked"
        }
        await feature("double-press Home", 90) { [self] in
            guard isAtLeast("4.0") else { throw Verdict.notOffered("the app switcher arrived with 4.0") }
            var seen: [String] = []
            for gap: Int64 in [180, 300, 100] {
                try await open(Self.settingsApp, icon: "Settings")
                let before = try look()
                // On the guest's clock: a slow one would take two presses a while apart for one and another.
                await d.gesture(
                    [
                        .button(0, down: true, at: 0), .button(0, down: false, at: 100),
                        .button(0, down: true, at: 100 + gap), .button(0, down: false, at: 200 + gap)
                    ], "double-press")
                // An iPad 3 takes 5 s to draw it on 9.x. Less of the screen changes as Settings finishes opening.
                _ = await until(10) { (try? self.look().changed(from: before)) ?? 0 > 0.25 }
                await settle()
                let now = try look()
                shot("switcher-\(gap)")
                let (moved, home) = (now.changed(from: before), homePicture.map { now.changed(from: $0) } ?? 1)
                let switcher = moved > 0.25 && home > 0.15
                // The agent calls the switcher the Home screen; left up, it can take the taps meant for the next app.
                if switcher {
                    await d.home()
                    await settle()
                }
                await goHome()
                if switcher {
                    return String(format: "the app switcher (%.0f%% of the screen changed)", moved * 100)
                }
                seen.append(moved > 0.25 ? "Home" : "nothing")
            }
            throw Verdict.broken(
                "no switcher from two presses 180, 300 and 100 ms apart: \(seen.joined(separator: ", "))")
        }
        await feature("Volume Up and Down") { [self] in
            guard board != .n45 else {
                throw Verdict.notOffered("this iPod has no volume buttons, though the app's menu has them")
            }
            await settle()
            let before = try look()
            let middle = 0.25...0.75
            @MainActor func overlay(_ press: () -> Void) async throws -> Picture {
                press()
                guard await until(4, { (try? self.look().changed(from: before, rows: middle)) ?? 0 > 0.03 }) else {
                    throw Verdict.broken("no volume overlay")
                }
                try? await Task.sleep(for: .milliseconds(400))
                return try look()
            }
            let up = try await overlay { emulator.pressVolumeUp() }
            shot("volume-up")
            for _ in 0..<3 {
                emulator.pressVolumeDown()
                try? await Task.sleep(for: .milliseconds(300))
            }
            let down = try await overlay {}
            shot("volume-down")
            _ = await until(6) { (try? self.look().changed(from: before, rows: middle)) ?? 1 < 0.01 }
            for _ in 0..<3 {
                emulator.pressVolumeUp()
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard down.changed(from: up, rows: middle, tolerance: 12) > 0 else {
                throw Verdict.broken("the overlay reads the same after Volume Down three times")
            }
            return "the overlay came up and its level moved"
        }
    }

    // MARK: Safari's page: touch, turns, keys

    /// Waits for the board's own Wi-Fi, by the guest's fetch from wifi0: a phone goes over 3G until it joins, and an
    /// iPod's Safari asks for a network.
    func joinWiFi() async throws {
        guard let agent, let client = try? Data(contentsOf: URL(fileURLWithPath: c.httpget)) else { return }
        var said = ""
        let joined = await until(60) {
            do {
                let tool = try await agent.httpget(client)
                said = String(decoding: try await agent.spawn([tool, "http://\(GuestPage.address)/"]), as: UTF8.self)
            } catch { said = "\(error)" }
            return said.contains("HTTP 200")
        }
        guard joined else { throw Verdict.broken("a minute on, the guest can't fetch from wifi0: \(said.suffix(160))") }
    }
    /// The test page in Safari, typed into its address field.
    func openPage() async throws {
        if let pageFailure { throw Verdict.unjudged("the test page never opened: \(pageFailure)") }
        if page.reports.isEmpty {
            do { try await joinWiFi() } catch {
                pageFailure = "the guest can't fetch it"
                throw error
            }
        }
        try await open(Self.safariApp, icon: "Safari")
        let count = page.reports.count
        if await page.wait(4, after: count, { _ in true }) != nil {
            if page.last["y"] != "0" {
                page.run("window.scrollTo(0,0)")
                _ = await page.wait(3, after: count) { $0["y"] == "0" }
                await settle()
            }
            return
        }
        // A phone's first Safari, to 6.x, opens on its Bookmarks: Done.
        if !pad, !isAtLeast("7.0") {
            await settle()
            await tap(0.91, 42 / height)
            await settle()
        }
        let field = pad ? (isAtLeast("5.0") ? 0.047 : 0.056) : (isAtLeast("7.0") ? 40 : 60) / height
        // The Mac's keys; where they don't work, which has a check of its own, the screen's keyboard.
        for onScreen in [false, true] where !onScreen || pad || !isAtLeast("7.0") {
            if onScreen, board.canToggleHardwareKeyboard { emulator.toggleHardwareKeyboard() }
            defer { if !emulator.hardwareKeyboardConnected { emulator.toggleHardwareKeyboard() } }
            // iOS 6's "Can Siri Help You?", which comes when it likes and would take the keys.
            if let picture = image(),
                let dismiss = TextReader.read(picture, languageCorrection: false).first(where: { $0.text == "Dismiss" })
            {
                await tap(dismiss.x, dismiss.y)
                await settle()
            }
            // The field's own rows: the Favorites below it are still drawing their icons.
            try? await press(0.35, field, shows: (field - 0.03)...(field + 0.03), "Safari's address field")
            try? await Task.sleep(for: .seconds(1.5))
            if onScreen { await touchType() } else { await type(GuestPage.address + "\n") }
            // A key the guest drops is the keyboard check's to report: Return again.
            if !onScreen, await page.wait(6, after: count, { _ in true }) == nil { await type("\n") }
            if await page.wait(20, after: count, { _ in true }) != nil {
                await settle()
                return
            }
            shot("address-\(onScreen ? "on-screen" : "keys")")
        }
        shot("no-page")
        pageFailure = "typed its address and Safari never asked for it"
        throw Verdict.broken("Safari never opened the test page: " + pageFailure!)
    }
    /// The page's address and Go on the screen's own keyboard, upright: a phone's to 6.x, or an iPad's.
    func touchType() async {
        // .?123, the digits' row and pitch, the period, Go
        let (plane, digits, pitch, period, go) =
            pad
            ? ((0.06, 0.964), (0.046, 0.775), 0.0903, (0.84, 0.903), (0.92, 0.839))
            : (
                (0.12, 1 - 26 / height), (0.05, 1 - 187 / height), 0.1, (0.33, 1 - 26 / height),
                (0.88, 1 - 26 / height)
            )
        await tap(plane.0, plane.1)
        try? await Task.sleep(for: .seconds(1))
        shot("digits")
        for character in GuestPage.address {
            if character == "." {
                await tap(period.0, period.1)
            } else if let digit = character.wholeNumberValue {
                await tap(digits.0 + pitch * Double((digit + 9) % 10), digits.1)
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        shot("typed")
        await tap(go.0, go.1)
    }
    /// Text as the Mac's keys (EmulatorController.sendKey, the app's key path).
    func type(_ text: String, slowly: Double = 1) async {
        for character in text {
            guard let (code, shift) = character == "\n" ? (36, false) : GuestKeyboard.key(for: character) else {
                continue
            }
            if shift { emulator.sendKey(macKeyCode: 56, down: true) }
            emulator.sendKey(macKeyCode: code, down: true)
            try? await Task.sleep(for: .milliseconds(60 * slowly))
            emulator.sendKey(macKeyCode: code, down: false)
            if shift { emulator.sendKey(macKeyCode: 56, down: false) }
            try? await Task.sleep(for: .milliseconds(90 * slowly))
        }
    }
    /// Where the page says a tap at (`u`, `v`) on the window's picture landed: how far across it (0...1), and where its
    /// top stands by that, in its own points of a screen `height` of them high.
    func landed(_ u: Double, _ v: Double) async throws -> (x: Double, top: Double, height: Double) {
        let count = page.reports.count
        var report: GuestPage.Report?
        for _ in 0..<3 where report == nil {  // a page still settling can miss one
            await click(u, v)
            report = await page.wait(5, after: count) { $0["k"] == "touch" }
        }
        guard let report, let x = report["x"].flatMap(Double.init), let y = report["cy"].flatMap(Double.init),
            let width = report["w"].flatMap(Double.init), width > 0, let picture = image()
        else { throw Verdict.broken(String(format: "no touch reached the page from a tap at %.2f, %.2f", u, v)) }
        let height = width * Double(picture.height) / Double(picture.width)
        return (x / width, v * height - y, height)
    }
    /// The page's text field, focused.
    func focusField() async throws {
        let count = page.reports.count
        page.run("i.blur()")
        let blurred = await page.wait(2.5, after: count) { $0["k"] == "blur" } != nil
        // 1.0's keeps the focus an earlier tap gave it; a later one's blur may only be slow to come.
        if !blurred, !isAtLeast("2.0"),
            page.reports.last(where: { ["focus", "blur"].contains($0["k"]) })?["k"] == "focus"
        {
            return
        }
        await settle(4)
        // Safari's bars come and go: where the page's top stands now, by a tap on it.
        // 1.x tells a page of no tap.
        var v = 0.24
        if isAtLeast("2.0") {
            let (_, top, height) = try await landed(0.9, 0.6)
            v = (top + 28) / height
        }
        // Not a focus from before the tap: Safari gives it back to the field as it comes to the front.
        let tapped = page.reports.count
        var focused = false
        for _ in 0..<2 where !focused {
            await tap(0.4, v)
            focused = await page.wait(5, after: tapped, { $0["k"] == "focus" }) != nil
        }
        guard focused else {
            throw Verdict.broken("a tap on the page's field didn't focus it")
        }
        // A key pressed while the page still moves up to the field is lost, as a person's would be.
        try? await Task.sleep(for: .seconds(1))
        await settle(5)
    }

    func safari() async {
        await feature("Safari and Wi-Fi", 120) { [self] in
            try await openPage()
            return "Safari opened the driver's page over Wi-Fi"
        }
        await feature("touch") { [self] in
            guard isAtLeast("2.0") else {
                throw Verdict.unjudged("Safari tells a page of no touch before 2.0; scroll and keyboard use it")
            }
            try await openPage()
            let top = pad ? 0.2 : 0.35
            let bottom = pad ? 0.97 : 0.84
            var tops: [Double] = []
            for (u, v) in [(0.03, top), (0.97, top), (0.5, 0.6), (0.03, bottom), (0.97, bottom)] {
                let (x, top, _) = try await landed(u, v)
                guard abs(x - u) < 0.02 else {
                    throw Verdict.broken(String(format: "a tap at %.2f, %.2f landed %.2f across", u, v, x))
                }
                tops.append(top)
            }
            guard tops.max()! - tops.min()! < 8 else {
                throw Verdict.broken("taps land unevenly down the screen: \(tops)")
            }
            return "four corners and the center land where they were aimed"
        }
        await feature("scroll") { [self] in
            try await openPage()
            let count = page.reports.count
            // The trackpad's scroll as DisplayView sends it (ScrollDrag), over the picture as shown.
            let start = touchPoint(shown: 0.5, 0.6, turns: turns)
            let next = touchPoint(shown: 0.5, 0.58, turns: turns)
            let step = CGVector(dx: next.0 - start.0, dy: next.1 - start.1)
            var down: GuestPage.Report?
            let before = try look()
            for _ in 0..<3 where down == nil {
                var drag = ScrollDrag()
                for i in 0...16 {
                    let phase: ScrollDrag.Phase = i == 0 ? .began : i == 16 ? .ended : .changed
                    for touch in drag.scroll(phase: phase, delta: step, start: CGPoint(x: start.0, y: start.1)) {
                        let phase = [.begin: 0, .update: 1, .end: 2][touch.phase] ?? 2
                        emulator.link?.send(.touch(slot: 0, phase: phase, x: touch.point.x, y: touch.point.y))
                    }
                    try? await Task.sleep(for: .milliseconds(30))
                }
                down = await page.wait(6, after: count) { Double($0["y"] ?? "") ?? 0 > 60 }
                if down == nil, !isAtLeast("1.1") {
                    // 1.0's tells a page of no scroll either: its field leaves the screen, and comes back.
                    await settle()
                    let moved = try look().changed(from: before, rows: 0.15...0.5)
                    guard moved > 0.1 else { continue }
                    await tap(0.5, 0.012)
                    await settle()
                    guard try look().changed(from: before, rows: 0.15...0.5) < moved / 2 else {
                        throw Verdict.broken("scrolled, but a tap on the status bar didn't return to the top")
                    }
                    return "the page moved, and back to the top from the status bar"
                }
            }
            guard let down else { throw Verdict.broken("the page didn't scroll, dragged three times") }
            await settle()
            let again = page.reports.count
            await tap(0.5, 0.012)
            if isAtLeast("7.0") {  // the first only brings Safari's own bars back
                try? await Task.sleep(for: .seconds(1))
                await tap(0.5, 0.012)
            }
            guard await page.wait(8, after: again, { Double($0["y"] ?? "") ?? 99 < 5 }) != nil else {
                throw Verdict.broken("scrolled, but a tap on the status bar didn't return to the top")
            }
            return "scrolled to \(down["y"] ?? "") and back to the top from the status bar"
        }
        await feature("pinch") { [self] in
            guard isAtLeast("2.0") else { throw Verdict.unjudged("Safari tells a page of no pinch before 2.0") }
            try await openPage()
            @MainActor func fingers(_ phase: Int, _ apart: Double) {
                let a = touchPoint(shown: 0.5 - apart, 0.6, turns: turns)
                let b = touchPoint(shown: 0.5 + apart, 0.6, turns: turns)
                emulator.link?.send(.touch(slot: 0, phase: phase, x: a.0, y: a.1))
                emulator.link?.send(.touch2(phase: phase, x: b.0, y: b.1))
            }
            // A slow guest takes the first of the moves for the pinch's start, so the best of three.
            var scale = 0.0
            for _ in 0..<3 where scale < 1.5 {
                let count = page.reports.count
                fingers(0, 0.1)
                for i in 1...12 {
                    try? await Task.sleep(for: .milliseconds(40))
                    fingers(1, 0.1 + 0.02 * Double(i))
                }
                fingers(2, 0.34)
                let pinch = await page.wait(6, after: count) { $0["k"] == "pinch" }
                scale = max(scale, pinch?["s"].flatMap(Double.init) ?? 0)
            }
            guard scale > 1.5 else {
                throw Verdict.broken(
                    scale == 0
                        ? "the page saw no pinch"
                        : String(format: "fingers moved 3.4 times apart read as %.1f at best", scale))
            }
            return String(format: "two fingers spread read as a scale of %.1f", scale)
        }
        await rotation()
        await keyboard()
        await clipboards()
    }

    func rotation() async {
        /// The page's word for the way the interface stands with the shell at `degrees` clockwise.
        @MainActor func orientation(_ degrees: Int) -> String { [90: "-90", 180: "180", 270: "90"][degrees] ?? "0" }
        await feature("rotation", 120) { [self] in
            try await openPage()
            if !isAtLeast("1.1") {  // 1.0's Safari doesn't tell a page which way it stands
                let before = try look()
                emulator.rotate(clockwise: true)
                await settle()
                shot("turned-90")
                let turned = try look().changed(from: before)
                emulator.rotate(clockwise: false)
                await settle()
                let back = try look().changed(from: before)
                guard turned > 0.25, back < turned / 2 else {
                    throw Verdict.broken(
                        String(format: "turned right, %.0f%% of it changed, and back, %.0f%%", turned * 100, back * 100)
                    )
                }
                return String(format: "Safari turned right (%.0f%% of the screen changed) and back", turned * 100)
            }
            var seen: [String] = []
            // Right through all four, then left and back.
            for clockwise in [true, true, true, true, false, true] {
                emulator.rotate(clockwise: clockwise)
                let degrees = emulator.rotationDegrees
                // A phone's Safari doesn't stand upside down.
                if degrees == 180, !pad {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                let count = page.reports.count
                guard await page.wait(12, after: max(0, count - 1), { $0["o"] == orientation(degrees) }) != nil else {
                    shot("turned-\(degrees)")
                    throw Verdict.broken(
                        "turned \(clockwise ? "right" : "left") to \(degrees)°, Safari stands at \(page.last["o"] ?? "?"), "
                            + "not \(orientation(degrees)) (after \(seen.joined(separator: ", ")))")
                }
                await settle()
                shot("turned-\(degrees)")
                guard isAtLeast("2.0") else {
                    seen.append("\(degrees)°")
                    continue
                }
                // The picture as shown is that way up too: a tap on it lands across the page where it was aimed.
                let (x, _, _) = try await landed(0.8, 0.85)
                guard abs(x - 0.8) < 0.03 else {
                    throw Verdict.broken(String(format: "at %d° a tap 0.80 across lands %.2f across", degrees, x))
                }
                seen.append("\(degrees)°")
            }
            return "Safari turned with it\(isAtLeast("2.0") ? ", taps landing" : ""): " + seen.joined(separator: ", ")
        }
        while emulator.rotationDegrees != 0 {
            emulator.rotate(clockwise: emulator.rotationDegrees != 270 ? false : true)
        }
        await feature("tilt") { [self] in
            guard isAtLeast("1.1") else { throw Verdict.unjudged("1.0's Safari tells a page nothing of it") }
            try await openPage()
            for degrees in [90, 0] {
                emulator.setTilt(angle: ChassisTilt.layerAngle(degrees))
                let count = page.reports.count
                guard await page.wait(12, after: max(0, count - 1), { $0["o"] == orientation(degrees) }) != nil else {
                    emulator.setTilt(angle: 0)
                    throw Verdict.broken("tilted to \(degrees)°, Safari stands at \(page.last["o"] ?? "?")")
                }
            }
            return "tilted on its side, Safari turned, and back"
        }
    }

    func keyboard() async {
        let words = "light touch 4.2, A_b [7:5]? c'd/#1%"
        await feature("keyboard", 120) { [self] in
            try await openPage()
            try await focusField()
            await type(words)
            let capitals = isAtLeast("2.0")  // 1.x capitalizes after "?", whatever the page says
            func held(_ seconds: Double) async -> Bool {
                await page.wait(seconds, after: 0) {
                    capitals ? $0["v"] == words : $0["v"]?.lowercased() == words.lowercased()
                } != nil
            }
            if await !held(20) {
                let fast = page.last["v"] ?? ""
                page.run("i.value=''")
                try? await Task.sleep(for: .seconds(2))
                await type(words, slowly: 5)
                throw Verdict.broken(
                    "typed “\(words)” at 7 keys a second, the field holds “\(fast)”; at 1.3 a second, "
                        + (await held(20) ? "all of it" : "“\(page.last["v"] ?? "")”"))
            }
            return "the page's field holds “\(words)”"
        }
        await feature("Connect Hardware Keyboard") { [self] in
            guard board.canToggleHardwareKeyboard else { throw Verdict.notOffered("no USB keyboard on this board") }
            try await openPage()
            await settle()
            let before = try look()  // while the Mac's keyboard keeps the screen's away
            emulator.toggleHardwareKeyboard()
            defer { if !emulator.hardwareKeyboardConnected { emulator.toggleHardwareKeyboard() } }
            @MainActor func isUp() -> Bool {
                ((try? look().changed(from: before, rows: 0.7...0.95)) ?? 0) > 0.6
            }
            // A field that still has the focus gets it at once.
            if !(await until(6) { isUp() }) {
                try await focusField()
                guard await until(20, { isUp() }) else {
                    throw Verdict.broken("off, no on-screen keyboard in a text field")
                }
            }
            await settle()
            shot("on-screen-keyboard")
            emulator.toggleHardwareKeyboard()
            var typed = false
            // The guest takes a moment to find it again.
            for _ in 0..<6 where !typed {
                try? await Task.sleep(for: .seconds(2))
                let count = page.reports.count
                await type("k")
                typed = await page.wait(2, after: count, { $0["v"]?.contains("k") == true }) != nil
            }
            guard typed else {
                throw Verdict.broken("off showed the on-screen keyboard; on again, a key doesn't type")
            }
            return "off, the on-screen keyboard came up; on again, a key types"
        }
        await feature("shake") { [self] in
            guard isAtLeast("3.0") else { throw Verdict.unjudged("nothing on 2.x or earlier answers a shake") }
            // Before a page is told of a shake (4.2), Notes: its field offers to undo, Safari's don't.
            if isAtLeast("4.2") {
                try await openPage()
                try await focusField()
            } else {
                try await open("com.apple.mobilenotes", icon: "Notes")
                if pad {
                    await tap(0.5, 0.4)  // it opens on a new note, which waits for a tap
                } else {
                    // A new note: its date at the top. Notes misses the tap while it opens.
                    try await press(0.92, 0.088, shows: 0.12...0.18, "Notes' New Note")
                }
                await settle()
            }
            let empty = try look()
            // Something to undo, typed on the screen's own keyboard where there is one.
            if board.canToggleHardwareKeyboard {
                await type("ab")
            } else {
                for key in [0.25, 0.35] { await tap(key, 0.73) }
            }
            await settle()
            let before = try look()
            guard before.changed(from: empty, rows: 0.06...0.5) > 0 else {
                throw Verdict.unjudged("nothing typed, so nothing to undo")
            }
            let count = page.reports.count
            // A page is told of it from 4.2; Shake to Undo's alert dims the screen from 3.0. Again, as a person would.
            var shaken = false
            for _ in 0..<3 where !shaken {
                emulator.shake()
                shaken = await until(4) {
                    self.page.reports.dropFirst(count).contains { $0["k"] == "shake" }
                        || (try? self.look().changed(from: before)) ?? 0 > 0.2
                }
            }
            await settle()
            shot("shake")
            guard shaken else { throw Verdict.broken("three shakes in a text field, and no Undo alert") }
            let alert = try look().changed(from: before) > 0.2
            return alert ? "Shake to Undo's alert came up" : "Safari felt the shake"
        }
        await goHome()
    }

    func clipboards() async {
        await feature("clipboard to the Mac", 150) { [self] in
            guard ClipboardSync.supported(iosVersion: version) else {
                throw Verdict.notOffered("3.0 brought the pasteboard")
            }
            guard agent != nil else { throw Verdict.notOffered("no guest agent to carry it") }
            let text = "Copied on the device: ü 🍎 \(Int.random(in: 1000...9999))"
            // The agent's clipboard starts 40 s after it does, and tells of no copy made before.
            for _ in 0..<6 where !copies.contains(text) {
                _ = try await spawn(probe: c.pbtool, ["set", "…"])
                try? await Task.sleep(for: .seconds(1))
                _ = try await spawn(probe: c.pbtool, ["set", text])
                _ = await until(10) { self.copies.contains(text) }
            }
            // Whether the device's own pasteboard has it, as the agent looks for it.
            @MainActor func kept(_ text: String) async -> String {
                (try? await spawn(probe: c.pbtool, ["get"]).contains(text)) == true ? "has it" : "has no such text"
            }
            guard copies.contains(text) else {
                throw Verdict.broken(
                    "a copy on the device never reached the app: set by a tool of ours, the device's pasteboard "
                        + (await kept(text)))
            }
            guard isAtLeast("9.0") else {
                // Something else copied on the Mac in between (e.g. an image) leaves `shared` on the text; copying the
                // same text again on the device still has to reach the Mac.
                _ = clipboard.macChanged(changeCount: 1) { nil }
                try? await Task.sleep(for: .seconds(1.1))
                let before = copies.count
                _ = try await spawn(probe: c.pbtool, ["set", text])
                guard await until(10, { self.copies.count > before }) else {
                    throw Verdict.broken("a copy on the device reached the app; the same text copied again didn't")
                }
                return "a copy on the device reached the app, and the same text again"
            }
            // An app's own copy: 9.x's pasteboard answers no tool, which goes by its file as the agent does, and 10.x's
            // Safari names its text's type otherwise than our tool.
            try await openPage()
            let copied = "Copied in Safari: é \(Int.random(in: 1000...9999))"
            guard isAtLeast("10.0") else {
                try await focusField()
                page.run("i.value='\(copied)'")
                try? await Task.sleep(for: .seconds(2))
                for key in ["a", "c"] {
                    monitor.pressCommand(key)
                    try? await Task.sleep(for: .seconds(1))
                }
                guard await until(15, { self.copies.contains(copied) }) else {
                    throw Verdict.broken(
                        "a tool's copy reached the app; Safari's didn't, and the device's pasteboard "
                            + (await kept(copied)))
                }
                return "copies by a tool and in Safari reached the app"
            }
            page.run(
                "document.ontouchend=function(){i.value='\(copied)';i.focus();i.setSelectionRange(0,99);"
                    + "r('copy','&c='+document.execCommand('copy'));document.ontouchend=null}")
            try? await Task.sleep(for: .seconds(2))
            let count = page.reports.count
            await tap(0.5, 0.6)
            let said = await page.wait(5, after: count) { $0["k"] == "copy" }?["c"] ?? "nothing"
            guard await until(15, { self.copies.contains(copied) }) else {
                throw Verdict.broken(
                    "a tool's copy reached the app; Safari's (which said \(said)) didn't, and the device's pasteboard "
                        + (await kept(copied)))
            }
            return "copies by a tool and in Safari reached the app"
        }
        await feature("clipboard and Paste Text to the device") { [self] in
            guard ClipboardSync.supported(iosVersion: version) else {
                throw Verdict.notOffered("3.0 brought the pasteboard")
            }
            guard agent != nil else { throw Verdict.notOffered("no guest agent to carry it") }
            let text = "From the Mac: é ✓ 漢字 \(Int.random(in: 1000...9999))"
            emulator.pasteToGuest(text)
            var held = ""
            for _ in 0..<15 where !held.contains(text) {
                try? await Task.sleep(for: .seconds(1))
                held = try await spawn(probe: c.pbtool, ["get"])
            }
            guard held.contains(text) else {
                throw Verdict.broken("the device's pasteboard holds “\(held.prefix(80))”")
            }
            guard !copies.contains(text) else { throw Verdict.broken("the device told the Mac's own text back to it") }
            if isAtLeast("9.0"), !isAtLeast("10.0") {  // the tool reads the file it goes by; an app must have it too
                try await openPage()
                try await focusField()
                page.run("i.value=''")
                try? await Task.sleep(for: .seconds(2))
                let count = page.reports.count
                monitor.pressCommand("v")
                guard await page.wait(10, after: count, { $0["v"] == text }) != nil else {
                    throw Verdict.broken("pasted in Safari, the field holds “\(page.last["v"] ?? "")”")
                }
            }
            return "the device's pasteboard holds the Mac's text"
        }
    }

    // MARK: Sound, microphone, phone

    func sound() async {
        await feature("sound out", 120) { [self] in
            await goHome()
            let file = await d.systemFile(
                ["System/Library/Audio/UISounds/lock.caf", "System/Library/CoreServices/SpringBoard.app/lock.aiff"],
                agent: agent)
            guard let file else { throw Verdict.unjudged("the guest's own lock sound can't be read") }
            let heard = await d.lockSound(references: [file], wav: wav.path, label: "lock-sound")
            await unlock()
            // An iPad 4 plays it far quieter than the rest, and it is still the lock sound.
            guard heard.loud > 0 || heard.support >= 2 else { throw Verdict.broken("locking made no sound") }
            guard heard.support >= 2 else {
                throw Verdict.unjudged(
                    String(format: "heard, but not matched to %@ (%.2f)", heard.reference, heard.match))
            }
            guard abs(heard.scale - 1) < 0.02 else {
                throw Verdict.broken(String(format: "the lock sound played at %.2f times its speed", heard.scale))
            }
            return String(format: "the lock sound at %.2f times its speed", heard.scale)
        }
        await feature("microphone", 150) { [self] in
            guard board.microphone != .none else { throw Verdict.notOffered("this device records from nothing") }
            guard !pad else {
                throw Verdict.unjudged("no app on an iPad records sound by itself (Siri does, where it has it)")
            }
            guard isAtLeast("3.0") else { throw Verdict.unjudged("Voice Memos arrived with 3.0") }
            // The machine hears the file and nothing else from here on: the Mac's microphone is never opened.
            guard monitor.setMachine("mic-file", c.tone).contains("return") else {
                throw Verdict.unjudged("no monitor")
            }
            if board.microphone == .headset, !emulator.microphoneEnabled { emulator.toggleMicrophone() }
            let known = Set(((try? await d.services.files(in: "Recordings")) ?? []).map(\.name))
            try await open("com.apple.VoiceMemos", icon: "Voice Memos")
            let seven = isAtLeast("7.0")
            // From 7.0 the recorder keeps its height over a taller screen's list, before it the bar its foot.
            let button = seven ? (0.5, 391 / height) : (0.13, 1 - 43 / height)
            // From 7.0 its first launch takes a while to draw the recorder, which would pass for the tap's doing.
            if seven {
                _ = await until(20) {
                    self.image().map { TextReader.read($0).contains { $0.text.contains("00:00") } } ?? false
                }
            }
            // The clock over the microphone, or above the button from 7.0, starts.
            // The first start can take seconds, and a second tap would stop it.
            try await press(
                button.0, button.1, shows: seven ? 264 / height...312 / height : 29 / height...58 / height, within: 15,
                "Voice Memos' Record")
            _ = monitor.setMachine("mic-file", c.tone)
            try? await Task.sleep(for: .seconds(6))
            shot("recording")
            await tap(seven ? 0.5 : 0.875, button.1)
            if seven {
                try? await Task.sleep(for: .seconds(1))
                await tap(0.75, button.1)  // Done, then the sheet that names it
                var save: TextReader.Line?
                _ = await until(15) {
                    save = self.image().flatMap {
                        TextReader.read($0).last {
                            $0.text.contains("Save") && !$0.text.contains("Memo") || $0.text == "OK"
                        }
                    }
                    return save != nil
                }
                await settle()  // it takes no tap while it comes up
                shot("memo-name")
                if let save { await tap(save.x, save.y) }
            }
            var memo: DeviceFile?
            _ = await until(15) {
                memo = ((try? await self.d.services.files(in: "Recordings")) ?? []).first {
                    !known.contains($0.name) && $0.name.hasSuffix(".m4a") && $0.size > 1000
                }
                return memo != nil
            }
            guard let kept = memo else { throw Verdict.broken("Voice Memos kept no recording after its Stop") }
            // It is listed while the guest still writes it.
            try? await Task.sleep(for: .seconds(2))
            guard let memo = try await d.services.files(in: "Recordings").first(where: { $0.name == kept.name }) else {
                throw Verdict.broken("Voice Memos' recording is gone two seconds after its Stop")
            }
            let local = d.dir.appendingPathComponent("memo.m4a")
            try? FileManager.default.removeItem(at: local)
            try await d.services.download(memo, to: local) { _ in }
            let pitch = try dominantPitch(local)
            guard abs(pitch - 1000) < 30 else {
                throw Verdict.broken(String(format: "a 1000 Hz tone was recorded as %.0f Hz", pitch))
            }
            return String(format: "Voice Memos recorded the 1000 Hz tone (%.0f Hz)", pitch)
        }
        await goHome()
        await feature("compass", 150) { [self] in
            guard emulator.hasCompass else { throw Verdict.notOffered("no magnetometer the emulator models") }
            var read: [Int: Double] = [:]
            var uncalibrated = true
            for degrees in [90, 180] {
                emulator.setCompassHeading(degrees)
                guard await until(3, { self.emulator.compassHeading == degrees }) else {
                    throw Verdict.broken("the machine refused \(degrees)°")
                }
                // locationd lets the probe in only from /usr/, which is read only from 7.0: there Safari says.
                let said = try await isAtLeast("7.0") ? safariHeading() : spawn(probe: c.heading)
                guard let match = said.matches(of: #/magnetic ([-0-9.]+)/#).last, let heading = Double(match.1) else {
                    throw Verdict.broken("CoreLocation gives no heading: \(said.suffix(120))")
                }
                read[degrees] = (heading * 10).rounded() / 10
                uncalibrated = uncalibrated && !said.contains(#/accuracy [0-9]/#)
            }
            let what = "for 90° and 180° CoreLocation reads \(read[90] ?? -1)° and \(read[180] ?? -1)°"
            // The shake before it leaves 5.x up to 7° off, inside the 10° to 30° CoreLocation itself claims.
            let right = read.allSatisfy { abs(Double($0) - $1) < 10 }
            // 4.0 gives one heading, without the tilt, until it has been turned about enough to calibrate.
            if !right, uncalibrated, version.hasPrefix("4.0") {
                throw Verdict.unjudged("\(what), uncalibrated: 4.0 learns its compass by being turned")
            }
            guard right else { throw Verdict.broken(what) }
            return what
        }
    }

    /// CoreLocation's heading as Safari hands it to a page, in the probe's words.
    private func safariHeading() async throws -> String {
        try await openPage()
        let count = page.reports.count
        page.run(
            "var c={};window.addEventListener('deviceorientation',function(e){c=e});setTimeout(function(){"
                + "r('compass','&c='+c.webkitCompassHeading+'&a='+c.webkitCompassAccuracy)},8000)")
        let report = await page.wait(20, after: count) { $0["k"] == "compass" }
        return "magnetic \(report?["c"] ?? "none") accuracy \(report?["a"] ?? "none")"
    }

    /// The pitch of the loudest second of a recording, by its zero crossings.
    func dominantPitch(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0,
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw Verdict.broken("the recording is empty") }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { throw Verdict.broken("the recording can't be read") }
        return try dominantPitch(
            Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))),
            rate: Int(file.processingFormat.sampleRate))
    }
    func dominantPitch(_ samples: [Float], rate second: Int) throws -> Double {
        let loudest = stride(from: 0, to: max(1, samples.count - second), by: second / 4).max {
            energy(samples, $0, second) < energy(samples, $1, second)
        }
        let part = Array(samples[(loudest ?? 0)..<min(samples.count, (loudest ?? 0) + second)])
        guard (part.map(abs).max() ?? 0) > 0.01 else { throw Verdict.broken("the recording is silent") }
        let crossings = zip(part, part.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        return Double(crossings) * Double(second) / Double(part.count)
    }
    /// How much of a tone still playing is missing since it started: the 10 ms parts with no sound in them.
    func quietShare(_ samples: [Float], rate: Int) -> Double {
        let part = rate / 100
        let quiet = stride(from: 0, to: samples.count - part, by: part).map {
            energy(samples, $0, part) < 0.0001 * Float(part)
        }
        guard let first = quiet.firstIndex(of: false) else { return 1 }
        return Double(quiet[first...].filter { $0 }.count) / Double(quiet.count - first)
    }
    private func energy(_ x: [Float], _ start: Int, _ count: Int) -> Float {
        x[start..<min(x.count, start + count)].reduce(0) { $0 + $1 * $1 }
    }

    func modem() async -> ModemStatus? {
        // the status as of the previous poll
        for _ in 0..<2 {
            let status = await withCheckedContinuation { done in emulator.modemStatus { done.resume(returning: $0) } }
            try? await Task.sleep(for: .milliseconds(200))
            if status == nil { return nil }
        }
        return await withCheckedContinuation { done in emulator.modemStatus { done.resume(returning: $0) } }
    }

    func phone() async {
        await feature("carrier and signal", 180) { [self] in
            guard emulator.hasCellular else { throw Verdict.notOffered("no modem") }
            var settings = emulator.carrierSettings
            (settings.carrier, settings.bars) = ("Testnet", 2)
            guard emulator.setCarrierSettings(settings) else { throw Verdict.broken("the settings were refused") }
            guard
                await until(
                    150,
                    {
                        let m = await self.modem()
                        return m?.carrier == "Testnet" && m?.registered == true
                    })
            else { throw Verdict.broken("the modem never registered: \(await modem().map { "\($0)" } ?? "no status")") }
            // The guest's own status bar, read from the picture's top.
            guard await until(45, { self.statusBar().contains("Testnet") }) else {
                throw Verdict.broken("the status bar reads “\(statusBar())”, not Testnet")
            }
            // Its switches, which a phone that asks the modem for nothing has to be told of.
            settings.registered = false
            emulator.setCarrierSettings(settings)
            let lost = await until(45) { await self.unlocked { !self.statusBar().contains("Testnet") } }
            settings.registered = true
            emulator.setCarrierSettings(settings)
            guard lost else { throw Verdict.broken("Registered is off, and the status bar reads “\(statusBar())”") }
            guard await until(60, { await self.unlocked { self.statusBar().contains("Testnet") } }) else {
                throw Verdict.broken("Registered is on again, and the status bar reads “\(statusBar())”")
            }
            return "registered, the status bar shows Testnet, and not while Registered is off"
        }
        await feature("incoming text", 90) { [self] in
            guard emulator.hasCellular else { throw Verdict.notOffered("no modem") }
            guard agent != nil else { throw Verdict.unjudged("no guest agent to read the message store") }
            let text = "hello from features \(Int.random(in: 1000...9999))"
            emulator.modem("incoming-sms", "+15555550100|\(text)")
            let stores = ["", "-wal"].map { "/var/mobile/Library/SMS/sms.db" + $0 }
            guard
                await until(
                    75,
                    {
                        for store in stores where await self.guestFile(store)?.range(of: Data(text.utf8)) != nil {
                            return true
                        }
                        return false
                    })
            else { throw Verdict.broken("the message store never got it") }
            return "the text is in the device's messages"
        }
        await recover()
        await feature("incoming call", 90) { [self] in
            guard emulator.hasCellular else { throw Verdict.notOffered("no modem") }
            // iOS 8 stops the motor when a banner goes, the ring's too: the text's, 6 s, is let go first.
            try? await Task.sleep(for: .seconds(8))
            let before = try look()
            emulator.modem("incoming-call", "15555550100")
            guard await until(20, { (try? self.look().changed(from: before)) ?? 0 > 0.4 }) else {
                emulator.modem("remote-hangup", "1")
                throw Verdict.broken("no call screen: the modem says \(await modem()?.callState ?? "nothing")")
            }
            let state = await modem()?.callState ?? ""
            shot("call")
            let start = Date()
            let sounding = await until(10) { emulator.status?.vibrating == true }
            emulator.modem("remote-hangup", "1")
            guard await until(20, { await self.modem()?.callState == "idle" }) else {
                throw Verdict.broken("it didn't hang up")
            }
            guard sounding else {
                throw Verdict.broken("the call screen came up (\(state)), and the phone never vibrated")
            }
            return "rang (\(state)), vibrated after \(Int(Date().timeIntervalSince(start))) s, hung up"
        }
    }
    /// `condition` with the screen on: asleep, its status bar reads as nothing.
    private func unlocked(_ condition: () -> Bool) async -> Bool {
        if await isLockedOrAsleep() { await unlock() }
        return condition()
    }
    func statusBar() -> String {
        guard let image = image(),
            let strip = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: image.height * 5 / 100))
        else { return "" }
        return TextReader.read(strip, languageCorrection: false).map(\.text).joined(separator: " ")
    }

    // MARK: Network

    func network() async {
        /// Whether the page could load the picture at `url`.
        @MainActor func loads(_ name: String, _ url: String, _ seconds: Double = 30) async throws -> Bool {
            try await openPage()
            let count = page.reports.count
            page.run("net('\(name)','\(url)?\(Int.random(in: 1000...999999))')")
            let report = await page.wait(seconds, after: count) { $0["k"] == "net" && $0["n"] == name }
            return report?["ok"] == "1"
        }
        await feature("internet", 90) {
            guard try await loads("internet", "http://www.google.com/images/logo.png", 60) else {
                throw Verdict.broken("Safari can't load http://www.google.com/images/logo.png")
            }
            return "Safari loaded a picture from the internet"
        }
        await feature("Attach to Local Network", 90) { [self] in
            guard let address = PageServer.lanAddress,
                let lan = PageServer(address: address, page: { _ in ("image/svg+xml", "") })
            else { throw Verdict.unjudged("this Mac has no local network now") }
            defer { lan.stop() }
            let url = "http://\(address):\(lan.port)/lan.gif"
            _ = try await loads("lan-off", url, 10)
            guard lan.hits.isEmpty else { throw Verdict.broken("off, the guest reached this Mac's network address") }
            // The option's own toggle asks macOS for Local Network access; this is what it then sends.
            emulator.link?.send(.netLocalNetwork(true))
            defer { emulator.link?.send(.netLocalNetwork(false)) }
            try? await Task.sleep(for: .seconds(1))
            _ = try await loads("lan-on", url, 20)
            guard !lan.hits.isEmpty else { throw Verdict.broken("on, the guest still can't reach it") }
            return "refused while off, reached once on"
        }
    }

    /// Last of what the page is for: an A5's or A6's guest keeps going through the proxy once it has been on.
    func proxy(restarted: Bool = false) async {
        await feature(restarted ? "proxy after Restart" : "proxy", 150) { [self] in
            guard emulator.webProxyAvailable else { throw Verdict.broken("the app says its proxy is unavailable") }
            try await openPage()
            // Set going from the page, which is out of reach once the proxy is on (run()).
            page.run("setTimeout(function(){location='https://www.google.com/'},20000)")
            try? await Task.sleep(for: .seconds(2))
            try emulator.configureWebProxy(WebProxyConfiguration(mode: .direct))
            guard await until(60, { ![.waiting, .applying].contains(self.emulator.webProxyStatus) }) else {
                throw Verdict.broken("the app is still setting it up: \(emulator.webProxyStatus)")
            }
            // 1.x takes the certificate at its next start, and machine() looks again then. With no agent a person taps
            // Install in the profile the app opens.
            if emulator.webProxyStatus == .needsRestart && !restarted
                || emulator.webProxyStatus == .needsTap && agent == nil
            {
                return "the app says “\(emulator.webProxyStatus.message(for: emulator.profile) ?? "")”"
            }
            guard emulator.webProxyStatus == .ready else {
                throw Verdict.broken("the app says \(emulator.webProxyStatus)")
            }
            // The proxy names a request inside https only once the guest has trusted its certificate.
            let log = emulator.instance.paths.logs.appendingPathComponent("native.log")
            func lines(_ start: String) -> Bool {
                ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("web-proxy: " + start)
            }
            guard await until(60, { lines("GET https://www.google.com") }) else {
                throw Verdict.broken(
                    lines("CONNECT www.google.com")
                        ? "ready, and Safari's https reaches it but gets no further: the guest doesn't take its certificate"
                        : "ready, and Safari's https never reached it")
            }
            await settle()
            shot("https")
            return "https://www.google.com came through the proxy, its certificate trusted"
        }
    }
}
