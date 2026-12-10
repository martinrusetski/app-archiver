import Darwin
import Foundation
import Testing
@testable import AppArchiverCore

/// Stands in for a sync service. Removing an item's download keeps every file's size but zeroes
/// its data, like a dataless placeholder, so reading it without downloading it fails the hash
/// check. Evicting a package folder works like iCloud Drive, which keeps a package as one item;
/// evicting single files works like Dropbox or Google Drive.
final class FakeCloud: CloudFileProvider, @unchecked Sendable {
    private let stash: String
    private let lock = NSLock()
    private var evicted: Set<String> = []
    private(set) var downloads = 0

    init() throws {
        stash = (NSTemporaryDirectory() as NSString).appendingPathComponent("fake-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: stash, withIntermediateDirectories: true)
    }

    func isDataless(_ url: URL) -> Bool { lock.withLock { evicted.contains(url.path) } }

    func materialize(_ url: URL, isCancelled: () -> Bool) throws {
        try lock.withLock {
            guard evicted.contains(url.path) else { return }
            for file in files(in: url) {
                try FileManager.default.removeItem(at: file)
                try FileManager.default.copyItem(atPath: stashPath(file), toPath: file.path)
            }
            evicted.remove(url.path)
            downloads += 1
        }
    }

    func evict(_ url: URL) throws {
        try lock.withLock {
            guard !evicted.contains(url.path) else { return }
            for file in files(in: url) {
                let saved = stashPath(file)
                try? FileManager.default.removeItem(atPath: saved)
                try FileManager.default.copyItem(atPath: file.path, toPath: saved)
                let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! Int64
                truncate(file.path, 0)
                truncate(file.path, off_t(size))
            }
            evicted.insert(url.path)
        }
    }

    func resetCounts() { lock.withLock { downloads = 0 } }

    /// The file itself, or every file in a folder.
    private func files(in url: URL) -> [URL] {
        if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return [url] }
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])
        var files: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { files.append(url) }
        }
        return files
    }

    private func stashPath(_ url: URL) -> String {
        (stash as NSString).appendingPathComponent(url.path.replacingOccurrences(of: "/", with: "_"))
    }
}

@Suite(.serialized)
struct CloudTests {
    init() {
        let support = (NSTemporaryDirectory() as NSString).appendingPathComponent("apparchiver-tests-support")
        try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        setenv("APPARCHIVER_SUPPORT_DIR", realPath(support), 1)
    }

    enum Pruning { case wholePackage, singleFiles }

    /// Archives the fixture, then has the fake service remove its download the way iCloud Drive
    /// does (the whole package) or the way Dropbox and Google Drive do (single files).
    func archiveAndPrune(_ fixture: Fixture, deleteOriginals: Bool, _ pruning: Pruning) throws -> (FakeCloud, ArchiveResult) {
        let cloud = try FakeCloud()
        Cloud.provider = cloud
        let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination),
                                     partSize: 64 << 10, deleteOriginals: deleteOriginals)
        let result = try Archiver.archive(try fixture.plan(), options: options, journal: fixture.journal)
        let package = result.package
        switch pruning {
        case .wholePackage:
            try cloud.evict(package.url)
        case .singleFiles:
            try cloud.evict(package.infoURL)
            for part in result.info.parts { try cloud.evict(package.dataURL.appendingPathComponent(part.name)) }
        }
        cloud.resetCounts()
        return (cloud, result)
    }

    @Test(arguments: [Pruning.wholePackage, .singleFiles])
    func restoresAPrunedArchiveAndRemovesTheDownloadAgain(_ pruning: Pruning) throws {
        defer { Cloud.provider = SyncedFiles() }
        let fixture = try Fixture()
        let before = Snapshot(roots: fixture.roots)
        let (cloud, result) = try archiveAndPrune(fixture, deleteOriginals: true, pruning)
        defer { for trashed in result.trashedPaths { try? Deleter.remove(trashed) } }
        let package = result.package
        let pruned = package.datalessItems()
        #expect(!pruned.isEmpty)
        if pruning == .wholePackage {
            #expect(package.downloadSpaceNeeded(result.info) == result.info.totals.archiveBytes)
        } else {
            #expect(package.downloadSpaceNeeded(result.info) == result.info.parts.reduce(0) { $0 + $1.size }
                    + (try FileManager.default.attributesOfItem(atPath: package.infoURL.path)[.size] as! Int64))
        }

        let report = try Restorer.restore(package, journal: fixture.journal)
        #expect(report.restored == fixture.roots)
        let differences = before.differences(from: Snapshot(roots: fixture.roots))
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")

        #expect(cloud.downloads == pruned.count, "each pruned item is downloaded once")
        #expect(package.datalessItems() == pruned, "the downloads are removed again after the restore")
    }

    @Test(arguments: [Pruning.wholePackage, .singleFiles])
    func checkingAPrunedArchiveLeavesItPruned(_ pruning: Pruning) throws {
        defer { Cloud.provider = SyncedFiles() }
        let fixture = try Fixture()
        let (cloud, result) = try archiveAndPrune(fixture, deleteOriginals: false, pruning)
        let package = result.package
        let pruned = package.datalessItems()
        let report = try package.whileDownloaded {
            try Verifier.verify(package, info: try package.readInfo(), writeManifest: false, compareWithDisk: true)
        }
        #expect(report.passed, "\(report.summary)")
        #expect(cloud.downloads == pruned.count)
        #expect(package.datalessItems() == pruned)
    }

    @Test(arguments: [Pruning.wholePackage, .singleFiles])
    func libraryDoesntDownloadPrunedArchives(_ pruning: Pruning) throws {
        defer { Cloud.provider = SyncedFiles() }
        let fixture = try Fixture()
        let (cloud, result) = try archiveAndPrune(fixture, deleteOriginals: false, pruning)
        let library = Library(url: URL(fileURLWithPath: "\(fixture.base)/Library.json"))
        try library.addFolder(fixture.destination)
        // An archive the library has never read is listed once it's downloaded.
        #expect(library.entries().isEmpty)
        #expect(cloud.downloads == 0)

        for item in result.package.datalessItems() { try cloud.materialize(item) }
        // The test item isn't an app, so its archive has no icon. Give it one.
        try Data("icon".utf8).write(to: result.package.iconURL)
        #expect(library.entries().count == 1)
        #expect(FileManager.default.fileExists(atPath: Library.iconURL(for: result.info).path), "the library keeps a copy of the icon")
        try cloud.evict(pruning == .wholePackage ? result.package.url : result.package.infoURL)
        cloud.resetCounts()

        // Once read, it stays listed from what the library remembers, without downloading it.
        let entries = library.entries()
        #expect(entries.count == 1)
        #expect(entries.first?.info.id == result.info.id)
        #expect(entries.first?.isAvailable == true)
        #expect(cloud.downloads == 0)
    }

    @Test func readingAPartWithoutDownloadingItWouldBeCaught() throws {
        defer { Cloud.provider = SyncedFiles() }
        let fixture = try Fixture()
        let (_, result) = try archiveAndPrune(fixture, deleteOriginals: false, .singleFiles)
        // The real provider doesn't see the fake's placeholders, so the reader reads zeroed data.
        Cloud.provider = SyncedFiles()
        let report = try Verifier.verify(result.package, info: result.info, writeManifest: false, compareWithDisk: false)
        #expect(!report.passed)
        #expect(report.badParts.count == result.info.parts.count || report.decodeError != nil)
    }
}

struct CheckRecordTests {
    @Test func aRecordedCheckShowsOnTheArchiveAndNewerChecksReplaceIt() throws {
        let base = realPath(NSTemporaryDirectory()) + "/apparchiver-checks-\(UUID().uuidString)"
        let folder = base + "/archives"
        try FileManager.default.createDirectory(atPath: folder + "/App.apparchive", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let info = ArchiveInfo(
            formatVersion: 1, id: "A1", item: .init(name: "App", profile: "native", kind: "appBundle", path: "/Applications/App.app"),
            roots: ["/Applications/App.app"], createdAt: Date(), verifiedAt: Date(timeIntervalSince1970: 0), macOSVersion: "", userID: getuid(),
            userName: "", compression: "lzfse", partSize: 1, parts: [], totals: .init(entries: 0, files: 0, directories: 0, symlinks: 0,
            logicalBytes: 0, allocatedBytes: 0, archiveBytes: 0), state: .verified, warnings: [], postRestore: [])
        try ArchivePackage(url: URL(fileURLWithPath: folder + "/App.apparchive")).writeInfo(info)
        let library = Library(url: URL(fileURLWithPath: base + "/Library.json"))
        try library.addFolder(folder)

        #expect(library.entries().first?.lastIntact == Date(timeIntervalSince1970: 0), "made and verified, never checked since")
        try library.recordCheck(of: info, passed: false, at: Date(timeIntervalSince1970: 100))
        #expect(library.entries().first?.isDamaged == true)
        #expect(library.entries().first?.lastIntact == nil)
        try library.recordCheck(of: info, passed: true, at: Date(timeIntervalSince1970: 200))
        let entry = try #require(library.entries().first)
        #expect(!entry.isDamaged)
        #expect(entry.lastIntact == Date(timeIntervalSince1970: 200))
    }
}
