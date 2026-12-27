import Foundation
import Testing

@testable import FirmwareKit

struct HookProvenanceTests {
    @Test func originalAndAbsenceAreImmutable() throws {
        try Oracle.withTemp { dir in
            let target = "framework/Engine"
            let at = dir.appendingPathComponent(target)
            try SystemEdits.mkdirs(at.deletingLastPathComponent())
            try SystemEdits.put(Data("original".utf8), at, mode: 0o751)
            let backup = try GuestPackage.preserveHook(volume: MountedVolume(root: dir), target: target)
            #expect(backup == target + ".baked")
            try SystemEdits.put(Data("frontend".utf8), at, mode: 0o755)
            #expect(try GuestPackage.preserveHook(volume: MountedVolume(root: dir), target: target) == backup)
            #expect(try Data(contentsOf: dir.appendingPathComponent(backup)) == Data("original".utf8))
            #expect(try SystemEdits.permissions(dir.appendingPathComponent(backup)) == 0o751)

            let missing = "framework/Missing"
            let marker = try GuestPackage.preserveHook(volume: MountedVolume(root: dir), target: missing)
            #expect(marker == missing + ".baked-absent")
            try SystemEdits.put(Data("override".utf8), dir.appendingPathComponent(missing), mode: 0o755)
            #expect(try GuestPackage.preserveHook(volume: MountedVolume(root: dir), target: missing) == marker)
            #expect(try Data(contentsOf: dir.appendingPathComponent(marker)).isEmpty)
            #expect(
                FileManager.default.fileExists(atPath: dir.appendingPathComponent(missing + ".baked").path) == false
            )
            try SystemEdits.put(Data("conflict".utf8), dir.appendingPathComponent(missing + ".baked"), mode: 0o755)
            #expect(throws: (any Error).self) {
                try GuestPackage.preserveHook(volume: MountedVolume(root: dir), target: missing)
            }
            #expect(try Data(contentsOf: dir.appendingPathComponent(missing)) == Data("override".utf8))
        }
    }

}
