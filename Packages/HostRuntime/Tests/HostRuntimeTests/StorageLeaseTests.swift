import Foundation
import HostRuntime
import Testing

#if canImport(Darwin)
    import Darwin
    import os
#endif

struct StorageLeaseTests {
    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    #if os(macOS)
        @Test func sameInodeExcludesUntilOwnerRelease() throws {
            try fixture { root in
                let path = root.appendingPathComponent("explicit-external/work/lease")
                var inode: NSNumber?
                do {
                    let owner = try StorageLease(path)
                    inode = try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber
                    #expect(throws: StorageLease.Failure.inUse) { _ = try StorageLease(path) }
                    let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap(
                        Int32.init)
                    let matching = descriptors.filter { fd in
                        var attributes = stat()
                        return fstat(fd, &attributes) == 0 && attributes.st_ino == inode?.uint64Value
                    }
                    #expect(matching.count == 1)
                    #expect(matching.allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 })
                    let fd = open(path.path, O_RDWR | O_NOFOLLOW)
                    #expect(fd >= 0)
                    defer { close(fd) }
                    #expect(flock(fd, LOCK_EX | LOCK_NB) != 0)
                    withExtendedLifetime(owner) {}
                }
                let owner = try StorageLease(path)
                #expect(
                    try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber == inode
                )
                withExtendedLifetime(owner) {}
            }
        }
    #endif

    @Test func pendingIntentCheckedAfterExclusionAndResumeKeepsIntent() throws {
        try fixture { root in
            let path = root.appendingPathComponent("work/lease")
            let intent = path.deletingLastPathComponent().appendingPathComponent("edit.json")
            let bytes = Data("durable-intent".utf8)
            do {
                let owner = try StorageLease(path)
                try bytes.write(to: intent)
                // A competing owner cannot inspect/permit intent before exclusion.
                #expect(throws: StorageLease.Failure.inUse) { _ = try StorageLease(path) }
                withExtendedLifetime(owner) {}
            }
            #expect(throws: StorageLease.Failure.pendingEdit) { _ = try StorageLease(path) }
            do {
                let resumed = try StorageLease(path, allowPendingEdit: true)
                #expect(try Data(contentsOf: intent) == bytes)
                #expect(throws: StorageLease.Failure.inUse) { _ = try StorageLease(path, allowPendingEdit: true) }
                withExtendedLifetime(resumed) {}
            }
            try FileManager.default.removeItem(at: intent)
            let owner = try StorageLease(path)
            withExtendedLifetime(owner) {}
        }
    }

    #if os(macOS)
        /// A lease refused for a pending edit had already taken the lock; a child being spawned at that moment shares
        /// the descriptor until its exec, so closing alone could leave the lock held and refuse the next owner.
        @Test func pendingEditRefusalUnlocksWhileChildrenSpawn() throws {
            try fixture { root in
                let path = root.appendingPathComponent("work/lease")
                try FileManager.default.createDirectory(
                    at: path.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let intent = path.deletingLastPathComponent().appendingPathComponent("edit.json")
                let spawning = OSAllocatedUnfairLock(initialState: true)
                let spawners = (0..<4).map { _ in
                    Thread {
                        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
                        defer { free(argv[0]) }
                        while spawning.withLock({ $0 }) {
                            var pid: pid_t = 0
                            if posix_spawn(&pid, argv[0], nil, nil, &argv, environ) == 0 { waitpid(pid, nil, 0) }
                        }
                    }
                }
                for spawner in spawners { spawner.start() }
                defer { spawning.withLock { $0 = false } }
                var refused = 0
                for _ in 0..<2000 {
                    try Data().write(to: intent)
                    #expect(throws: StorageLease.Failure.pendingEdit) { _ = try StorageLease(path) }
                    try FileManager.default.removeItem(at: intent)
                    do { withExtendedLifetime(try StorageLease(path)) {} } catch { refused += 1 }
                }
                #expect(refused == 0)
            }
        }

        @Test func symlinkLeafCannotMutateOrLockTarget() throws {
            try fixture { root in
                let target = root.appendingPathComponent("target")
                let bytes = Data("unchanged".utf8)
                try bytes.write(to: target)
                let path = root.appendingPathComponent("lease")
                try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
                #expect(throws: StorageLease.Failure.openFailed(ELOOP)) { _ = try StorageLease(path) }
                #expect(try Data(contentsOf: target) == bytes)
                let independent = open(target.path, O_RDWR)
                #expect(independent >= 0)
                defer { close(independent) }
                #expect(flock(independent, LOCK_EX | LOCK_NB) == 0)
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path.path) == target.path)
            }
        }
    #endif

    @Test func explicitCloseRetainedAliasDoesNotUnlockSuccessor() throws {
        try fixture { root in
            let path = root.appendingPathComponent("work/lease")
            var previous: StorageLease? = try StorageLease(path)
            #if os(macOS)
                let inode = try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber
            #endif
            previous?.close()
            let successor = try StorageLease(path)
            previous?.close()
            previous = nil
            #expect(throws: StorageLease.Failure.inUse) { _ = try StorageLease(path) }
            #if os(macOS)
                #expect(
                    try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber == inode
                )
            #endif
            withExtendedLifetime(successor) {}
        }
    }

    #if os(macOS)
        @Test(
            .enabled(
                if: ProcessInfo.processInfo.environment["FK_ISOLATED_DESCRIPTOR_REUSE"] == "1",
                "Run alone with FK_ISOLATED_DESCRIPTOR_REUSE=1; descriptor-number allocation is process-wide"
            )
        )
        func closedOwnerCannotCloseReusedDescriptor() throws {
            try fixture { root in
                let path = root.appendingPathComponent("work/lease")
                var previous: StorageLease? = try StorageLease(path)
                let inode = try #require(
                    try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber
                )
                let old = try #require(
                    FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap(Int32.init).first { fd in
                        var values = stat()
                        return fstat(fd, &values) == 0 && values.st_ino == inode.uint64Value
                    }
                )
                previous?.close()
                let reused = open("/dev/null", O_RDONLY | O_CLOEXEC)
                defer { if reused >= 0 { Darwin.close(reused) } }
                #expect(reused == old, "run this descriptor-number reuse fixture in isolation")
                previous?.close()
                previous = nil
                #expect(fcntl(reused, F_GETFD) >= 0)
            }
        }
    #endif

    @Test func concurrentCloseEndsOneSharedScopeBeforeReacquisition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("work/lease")
        var previous: StorageLease? = try StorageLease(path)
        let owner = try #require(previous)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<64 { group.addTask { owner.close() } }
            await group.waitForAll()
        }
        let successor = try StorageLease(path)
        previous = nil
        owner.close()
        #expect(throws: StorageLease.Failure.inUse) { _ = try StorageLease(path) }
        withExtendedLifetime((owner, successor)) {}
    }
}
