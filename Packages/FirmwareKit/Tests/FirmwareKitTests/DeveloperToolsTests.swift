import Foundation
import Testing

@testable import FirmwareKit
@testable import FirmwareSchema

struct DeveloperToolsTests {
    @Test(arguments: ["9B206", "7B500"])
    func rejectsUnsupportedOrSeedOnlyOffer(build: String) throws {
        try Oracle.withTemp { root in
            let offer = root.appendingPathComponent("offer")
            try FileManager.default.createDirectory(at: offer, withIntermediateDirectories: true)
            let original = Data("ltpkg 1\nbuild \(build)\nserial 0 seed\n".utf8)
            try original.write(to: offer.appendingPathComponent("offer"))
            #expect(throws: (any Error).self) {
                try DeveloperTools.augment(
                    offer: offer,
                    payload: root.appendingPathComponent("absent"),
                    state: root.appendingPathComponent("state"),
                    instance: UUID(),
                    serial: 100
                )
            }
            #expect(try Data(contentsOf: offer.appendingPathComponent("offer")) == original)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("state").path))
        }
    }

    @Test func refusesUntrustedBundleBeforePublishingKeysOrOffer() throws {
        try Oracle.withTemp { root in
            let offer = root.appendingPathComponent("offer")
            let payload = root.appendingPathComponent("payload")
            for url in [offer, payload] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let original = Data("ltpkg 1\nbuild 7B500\nserial 9 seed\n".utf8)
            try original.write(to: offer.appendingPathComponent("offer"))
            // A manifest supplied alongside altered binaries is not a trusted hash source.
            let untrusted = DeveloperTools.BundleManifest(
                source: DeveloperTools.source,
                files: Dictionary(
                    uniqueKeysWithValues: DeveloperTools.targets.map { ($0, String(repeating: "0", count: 64)) }
                )
            )
            try JSONEncoder().encode(untrusted).write(to: payload.appendingPathComponent("developer-tools.json"))
            #expect(throws: (any Error).self) {
                try DeveloperTools.augment(
                    offer: offer,
                    payload: payload,
                    state: root.appendingPathComponent("state"),
                    instance: UUID(),
                    serial: 100
                )
            }
            #expect(try Data(contentsOf: offer.appendingPathComponent("offer")) == original)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("state").path))
        }
    }
}
