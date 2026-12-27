import Foundation
import Testing

@testable import FirmwareKit

struct GLIDispatchCheckTests {
    static let names = Fixtures.qemu.appendingPathComponent("include/hw/arm/guest-services")

    @Test func fieldsAndSanityLine() throws {
        #expect(
            GLIDispatch.fields(in: Data("xx{__GLIFunctionDispatchRec=\"foo\"^?\"\"\"bar\"^?}".utf8)) == ["foo", "bar"]
        )
        #expect(GLIDispatch.fields(in: Data("no encode".utf8)) == nil)
        let dir = try Fixtures.tempDir("gles-names")
        defer { TemporaryTrees.remove(dir) }
        try Data("GLES_FN(glFoo,  foo,  0, 1, 0)\n".utf8).write(
            to: dir.appendingPathComponent(SystemEdits.Helpers.glesNames)
        )
        let cache = Data("{__GLIFunctionDispatchRec=\"foo\"^?\"bar\"^?}".utf8)
        #expect(
            SystemEdits.glesSanity(cache, helpers: dir) == "GLI dispatch: 2 slots, 1 unknown to the name table (bar)"
        )
    }

}
