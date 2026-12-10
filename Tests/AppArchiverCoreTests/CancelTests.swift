import Foundation
import Testing
@testable import AppArchiverCore

/// Stopping an archive, restore or check part way leaves things as they were.
@Suite(.serialized)
struct CancelTests {
    init() {
        let support = (NSTemporaryDirectory() as NSString).appendingPathComponent("apparchiver-tests-support")
        try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        setenv("APPARCHIVER_SUPPORT_DIR", realPath(support), 1)
    }

    /// Says stop once `after` bytes went by, and records whether it was told it can't stop anymore.
    final class Stopper: @unchecked Sendable {
        let after: Int64
        var done: Int64 = 0
        var lockedIn = false
        init(after: Int64) { self.after = after }
        var events: Events {
            Events(bytes: { done, _ in self.done = done }, isCancelled: { self.done >= self.after },
                   cancellable: { if !$0 { self.lockedIn = true } })
        }
    }

    func options(_ fixture: Fixture, delete: Bool) -> ArchiveOptions {
        ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), partSize: 64 << 10, deleteOriginals: delete)
    }

    @Test func cancellingWhileWritingRemovesTheArchiveAndKeepsTheOriginals() throws {
        let fixture = try Fixture()
        let before = Snapshot(roots: fixture.roots)
        let stopper = Stopper(after: 256 << 10)
        #expect(throws: OperationCancelled.self) {
            try Archiver.archive(try fixture.plan(), options: options(fixture, delete: true), journal: fixture.journal,
                                 events: stopper.events)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination).isEmpty)
        #expect(fixture.journal.pending().isEmpty)
        #expect(!stopper.lockedIn)
        #expect(before.differences(from: Snapshot(roots: fixture.roots)).isEmpty)
    }

    @Test func cancellingWhileVerifyingRemovesTheArchive() throws {
        let fixture = try Fixture()
        // Writing compresses, so the bytes written stay below the bytes read back while verifying.
        let plan = try fixture.plan()
        let written = try Archiver.archive(plan, options: options(fixture, delete: false), journal: fixture.journal)
        let size = written.info.totals.archiveBytes
        try Deleter.remove(written.package.url.path)

        let stopper = Stopper(after: size + 1)
        var reads: Int64 = 0
        var events = stopper.events
        // Stop halfway through reading the archive back.
        events.bytes = { done, total in
            if total != nil { reads = done } else { stopper.done = 0 }
        }
        events.isCancelled = { reads > size / 2 }
        #expect(throws: OperationCancelled.self) {
            try Archiver.archive(plan, options: options(fixture, delete: true), journal: fixture.journal, events: events)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination).isEmpty)
        #expect(fixture.journal.pending().isEmpty)
        #expect(Paths.exists(fixture.itemRoot))
    }

    @Test func cancellingWhileUnpackingPutsNothingInPlace() throws {
        let fixture = try Fixture()
        let result = try Archiver.archive(try fixture.plan(), options: options(fixture, delete: false), journal: fixture.journal)
        let prefix = "\(fixture.base)/trial"
        let stopper = Stopper(after: 128 << 10)
        #expect(throws: OperationCancelled.self) {
            try Restorer.restore(result.package, options: RestoreOptions(rootPrefix: prefix), journal: fixture.journal,
                                 events: stopper.events)
        }
        #expect(!stopper.lockedIn)
        #expect(fixture.journal.pending().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: prefix).isEmpty, "no staging folder or roots left")
    }

    @Test func cancellingACheckThrows() throws {
        let fixture = try Fixture()
        let result = try Archiver.archive(try fixture.plan(), options: options(fixture, delete: false), journal: fixture.journal)
        let stopper = Stopper(after: 128 << 10)
        #expect(throws: OperationCancelled.self) {
            try Verifier.verify(result.package, info: result.info, writeManifest: false, compareWithDisk: false,
                                events: stopper.events)
        }
    }

    @Test func anArchiveThatIsntStoppedIsLockedInBeforeDeleting() throws {
        let fixture = try Fixture()
        let stopper = Stopper(after: .max)
        let result = try Archiver.archive(try fixture.plan(), options: options(fixture, delete: true), journal: fixture.journal,
                                          events: stopper.events)
        defer { for trashed in result.trashedPaths { try? Deleter.remove(trashed) } }
        #expect(stopper.lockedIn)
        #expect(result.deletedRoots == fixture.roots)
    }
}
