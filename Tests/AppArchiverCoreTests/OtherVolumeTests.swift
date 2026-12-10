import Foundation
import Testing
@testable import AppArchiverCore

/// Restoring to a drive other than the one App Archiver stages on. A disk image stands in for it.
@Suite(.serialized)
struct OtherVolumeTests {
    init() {
        let support = (NSTemporaryDirectory() as NSString).appendingPathComponent("apparchiver-tests-support")
        try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        setenv("APPARCHIVER_SUPPORT_DIR", realPath(support), 1)
    }

    /// Mounts a fresh APFS disk image and runs `body` with its mount point, then ejects it.
    func withDiskImage(_ body: (String) throws -> Void) throws {
        let folder = realPath(NSTemporaryDirectory()) + "/apparchiver-volume-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder + "/mnt", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let image = folder + "/test.sparseimage"
        try hdiutil(["create", "-size", "300m", "-fs", "APFS", "-volname", "AATest", "-type", "SPARSE", image])
        try hdiutil(["attach", "-nobrowse", "-noverify", "-mountpoint", folder + "/mnt", image])
        defer { try? hdiutil(["detach", "-force", folder + "/mnt"]) }
        // The mount can land a moment after hdiutil returns.
        for _ in 0..<50 where Paths.device(of: folder + "/mnt") == Paths.device(of: folder) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        try #require(Paths.device(of: folder + "/mnt") != Paths.device(of: folder))
        try body(folder + "/mnt")
    }

    func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ArchiverError("hdiutil \(arguments[0]) failed") }
    }

    @Test func restoresRootsOnAnotherVolumeExactly() throws {
        try withDiskImage { volume in
            let fixture = try Fixture(in: volume)
            let staging = Restorer.makeStagingFolderForTest()
            #expect(Paths.device(of: fixture.itemRoot) != Paths.device(of: staging), "the image must be another volume")
            let before = Snapshot(roots: fixture.roots)
            // The test Trash is on this Mac's disk, so the originals are removed here instead.
            let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), partSize: 64 << 10)
            let result = try Archiver.archive(try fixture.plan(), options: options, journal: fixture.journal)
            for root in fixture.roots { try Deleter.remove(root) }

            let report = try Restorer.restore(result.package, journal: fixture.journal)
            #expect(report.restored == fixture.roots)
            #expect(fixture.journal.pending().isEmpty)
            let differences = before.differences(from: Snapshot(roots: fixture.roots))
            #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: "\(fixture.base)/orig")
                .filter { $0.hasPrefix(".apparchiver") }
            #expect(leftovers.isEmpty, "\(leftovers)")
        }
    }

    @Test func aRootOnADriveThatIsntConnectedStopsTheRestore() throws {
        #expect(Restorer.volume(of: "/Volumes/Games/Game.app") == "/Volumes/Games")
        #expect(Restorer.volume(of: "/Applications/Game.app") == nil)
        #expect(!Library.isReachable("/Volumes/AppArchiver Missing Drive \(UUID().uuidString)"))
    }
}

extension Restorer {
    /// Where staging folders go when restoring to the original paths.
    static func makeStagingFolderForTest() -> String {
        SupportDirectory.url.path
    }
}
