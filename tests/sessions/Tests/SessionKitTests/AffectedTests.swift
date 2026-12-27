import Foundation
import Testing

@testable import SessionKit

/// `sessions affected`: which family rows a change boots. Unsure routes to every family, never to no boot.
struct AffectedTests {
    static let ppn: Set<String> = ["n94ap", "n42ap", "j1ap", "p101ap"]
    static let every = ppn.union(["m68ap", "n45ap", "n72ap", "k48ap", "n81ap", "n88ap", "n90ap"])

    @Test func placesEachKindOfPath() {
        #expect(Affected.boards(for: "README.md") == [])
        #expect(Affected.boards(for: "LightTouchMac/UI/DisplayView.swift") == nil)
        #expect(Affected.boards(for: "Packages/FirmwareKit/Tests/FirmwareKitTests/X.swift") == nil)
        // K48Board prepares the iPad, the 3GS and the A4 boards; KBoot boots the A5 and A6 boards too.
        for path in ["K48/K48Recipe.swift", "K48NAND/K48NAND.swift"] {
            #expect(
                Affected.boards(for: "Packages/FirmwareKit/Sources/FirmwareKit/" + path)
                    == ["k48ap", "n81ap", "n88ap", "n90ap"]
            )
        }
        #expect(
            Affected.boards(for: "Packages/FirmwareKit/Sources/FirmwareKit/KBoot/KBoot.swift")
                == Self.ppn.union(["k48ap", "n81ap", "n88ap", "n90ap"])
        )
        for path in ["N42/N42Recipe.swift", "A6/A6NAND.swift"] {
            #expect(Affected.boards(for: "Packages/FirmwareKit/Sources/FirmwareKit/" + path) == Self.ppn)
        }
        #expect(Affected.boards(for: "Packages/FirmwareKit/Sources/FirmwareKit/N45/N45.swift") == ["n45ap", "m68ap"])
        // Boot paths, the emulator's pin, the helper, guest code and anything unknown boot every family.
        for path in [
            "Packages/FirmwareKit/Sources/FirmwareKit/HFSPlus/Writer.swift", "build-support/sources.json",
            "LightTouchDevice/WebProxy.swift", "Packages/HostRuntime/Sources/HostRuntime/BootConfig.swift",
            "Packages/LightTouchCore/Sources/LightTouchCore/Device/GuestAgent.swift",
            "LightTouchMac/Resources/firmware-catalog.json", "tests/sessions/Sources/session-driver/single.swift",
            "somewhere/new.file"
        ] {
            #expect(Affected.boards(for: path) == Self.every, "\(path)")
        }
    }

    @Test func plansTheUnionWithAReasonPerBoard() {
        let plan = Affected.plan(paths: [
            "CONTRIBUTING.md", "LightTouchMac/UI/X.swift", "Packages/FirmwareKit/Sources/FirmwareKit/N72/N72.swift"
        ])
        let armv6: Set = ["n72ap", "n45ap", "m68ap"]  // 2.x and later on the first two boards are N72Board's bake
        #expect(plan.boards == armv6)
        #expect(Set(plan.reasons.keys) == armv6)
        #expect(Set(plan.reasons.values) == ["Packages/FirmwareKit/Sources/FirmwareKit/N72/N72.swift"])
        #expect(plan.unitOnly == ["LightTouchMac/UI/X.swift"])
        #expect(plan.nothing == ["CONTRIBUTING.md"])
    }
}
