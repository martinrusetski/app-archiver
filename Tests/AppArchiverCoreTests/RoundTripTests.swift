import Darwin
import Foundation
import Testing
@testable import AppArchiverCore

/// Serialized because restores without --root use the support folder from APPARCHIVER_SUPPORT_DIR.
@Suite(.serialized)
struct RoundTripTests {
    init() {
        let support = (NSTemporaryDirectory() as NSString).appendingPathComponent("apparchiver-tests-support")
        try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        setenv("APPARCHIVER_SUPPORT_DIR", realPath(support), 1)
    }

    func archive(_ fixture: Fixture, deleteOriginals: Bool, partSize: Int64 = 64 << 10) throws -> ArchiveResult {
        let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination),
                                     partSize: partSize, deleteOriginals: deleteOriginals)
        return try Archiver.archive(try fixture.plan(), options: options, journal: fixture.journal)
    }

    @Test func archiveDeleteAndRestoreInPlace() throws {
        let fixture = try Fixture()
        let before = Snapshot(roots: fixture.roots)

        let result = try archive(fixture, deleteOriginals: true)
        #expect(result.info.state == .verified)
        #expect(result.info.parts.count > 10, "a 64 KB part size should split the archive")
        #expect(result.verification.passed, "\(result.verification.summary)")
        #expect(result.deletedRoots == fixture.roots)
        #expect(!Paths.exists(fixture.itemRoot))
        #expect(!Paths.exists(fixture.saveFile))
        #expect(result.trashedPaths.count == 2)
        for (root, trashed) in zip(fixture.roots, result.trashedPaths) {
            #expect(trashed.hasPrefix(TestTrash.folder + "/Item (archived "), "\(trashed)")
            #expect(trashed.hasSuffix(root), "kept at its original path inside the folder")
            #expect(Paths.exists(trashed))
        }
        defer { for trashed in result.trashedPaths { try? Deleter.remove(trashed) } }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: "\(fixture.base)/orig")
            .filter { $0.hasPrefix(".apparchiver-deleting") }
        #expect(leftovers.isEmpty, "\(leftovers)")
        #expect(fixture.journal.pending().isEmpty)

        let report = try Restorer.restore(result.package, journal: fixture.journal)
        #expect(report.restored == fixture.roots)
        #expect(fixture.journal.pending().isEmpty)

        let after = Snapshot(roots: fixture.roots)
        let differences = before.differences(from: after)
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
        #expect(report.attributeDifferences.isEmpty, "\(report.attributeDifferences.map(\.description))")

        // Clones must come back sharing their blocks, not as two full copies.
        let privateBytes = privateSize(fixture.path("clone-dst.bin"))
        #expect(privateBytes != nil && privateBytes! < 1 << 20, "clone-dst.bin owns \(privateBytes ?? -1) bytes of its own")

        // The sparse file must come back sparse, not as 50 MB of zeros.
        var st = stat()
        lstat(fixture.path("sparse.bin"), &st)
        #expect(Int64(st.st_blocks) * 512 < 1 << 20)
    }

    @Test func restoreUnderAnotherFolder() throws {
        let fixture = try Fixture()
        let before = Snapshot(roots: fixture.roots)
        let result = try archive(fixture, deleteOriginals: false)
        #expect(Paths.exists(fixture.itemRoot))

        let prefix = "\(fixture.base)/trial"
        let report = try Restorer.restore(result.package, options: RestoreOptions(rootPrefix: prefix), journal: fixture.journal)
        #expect(report.restored.count == 2)
        let after = Snapshot(roots: fixture.roots.map { prefix + $0 }, prefix: prefix)
        let differences = before.differences(from: after)
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: prefix).filter { $0.hasPrefix(".apparchiver-staging") }
        #expect(leftovers.isEmpty)
    }

    @Test func damagedPartIsCaughtAndNothingIsRestored() throws {
        let fixture = try Fixture()
        let result = try archive(fixture, deleteOriginals: false)
        let part = result.package.dataURL.appendingPathComponent(result.info.parts[3].name)
        let handle = try FileHandle(forUpdating: part)
        try handle.seek(toOffset: 100)
        let byte = try handle.read(upToCount: 1)!
        try handle.seek(toOffset: 100)
        handle.write(Data([byte[0] ^ 0xFF]))
        try handle.close()

        let report = try Verifier.verify(result.package, info: result.info, writeManifest: false, compareWithDisk: false)
        #expect(!report.passed)
        #expect(report.badParts.contains(result.info.parts[3].name) || report.decodeError != nil)

        let prefix = "\(fixture.base)/trial"
        #expect(throws: ArchiverError.self) {
            try Restorer.restore(result.package, options: RestoreOptions(rootPrefix: prefix), journal: fixture.journal)
        }
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: prefix)) ?? []
        #expect(contents.isEmpty, "nothing should be placed or left in staging: \(contents)")
        #expect(fixture.journal.pending().isEmpty)
    }

    @Test func existingFilesBlockRestore() throws {
        let fixture = try Fixture()
        let result = try archive(fixture, deleteOriginals: false)
        let error = #expect(throws: ArchiverError.self) {
            try Restorer.restore(result.package, journal: fixture.journal)
        }
        #expect(error?.description.contains("already exist") == true)
    }

    @Test func skipExistingRestoresOnlyMissingPaths() throws {
        let fixture = try Fixture()
        let result = try archive(fixture, deleteOriginals: false)
        try FileManager.default.removeItem(atPath: fixture.saveFile)
        let report = try Restorer.restore(result.package, options: RestoreOptions(skipExisting: true), journal: fixture.journal)
        #expect(report.restored == [fixture.saveFile])
        #expect(report.skipped == [fixture.itemRoot])
        #expect(try String(contentsOfFile: fixture.saveFile, encoding: .utf8) == "save data")
    }

    @Test func changedFileShowsUpWhenComparingWithDisk() throws {
        let fixture = try Fixture()
        let result = try archive(fixture, deleteOriginals: false)
        try Data("changed".utf8).write(to: URL(fileURLWithPath: fixture.path("plain.txt")))
        try Data("new".utf8).write(to: URL(fileURLWithPath: fixture.path("new-file.txt")))
        let report = try Verifier.verify(result.package, info: result.info, writeManifest: false, compareWithDisk: true)
        #expect(!report.passed)
        let paths = report.diskDifferences.map(\.path)
        #expect(paths.contains(Paths.relativeToRoot(fixture.path("plain.txt"))))
        #expect(paths.contains(Paths.relativeToRoot(fixture.path("new-file.txt"))))
    }

    @Test func refusesUnverifiedArchive() throws {
        let fixture = try Fixture()
        let result = try archive(fixture, deleteOriginals: false)
        var info = result.info
        info.state = .unverified
        try result.package.writeInfo(info)
        #expect(throws: ArchiverError.self) {
            try Restorer.restore(result.package, options: RestoreOptions(rootPrefix: "\(fixture.base)/trial"), journal: fixture.journal)
        }
    }

    @Test func libraryRemembersArchivesOnDisconnectedDrives() throws {
        let fixture = try Fixture()
        let result = try archive(fixture, deleteOriginals: false)
        let library = Library(url: URL(fileURLWithPath: "\(fixture.base)/Library.json"))
        try library.addFolder(fixture.destination)

        var entries = library.entries()
        #expect(entries.map(\.path) == [result.package.url.path])
        #expect(entries[0].isAvailable)
        #expect(entries[0].isInstalled)

        // Moving the folder away looks like unplugging the drive.
        try FileManager.default.moveItem(atPath: fixture.destination, toPath: "\(fixture.base)/unplugged")
        entries = library.entries()
        #expect(entries.count == 1)
        #expect(!entries[0].isAvailable)
        #expect(entries[0].info.item.name == "Item")

        try FileManager.default.moveItem(atPath: "\(fixture.base)/unplugged", toPath: fixture.destination)
        // A folder that can't be listed, like one on a drive being ejected, keeps its archives.
        chmod(fixture.destination, 0)
        entries = library.entries()
        chmod(fixture.destination, 0o755)
        #expect(entries.map(\.path) == [result.package.url.path])

        #expect(!Library.isReachable("/Volumes/No Such Drive \(UUID().uuidString)/App Archives"))
        #expect(Library.isReachable("/Volumes/Macintosh HD/Users"), "the startup disk's link in /Volumes counts")

        try Deleter.remove(result.package.url.path)
        #expect(library.entries().isEmpty, "a reachable folder is rescanned, so deleted archives drop out")
    }

    /// The archive is written elsewhere on the drive and appears in the destination only once
    /// checked, so a sync service never sees it half written.
    @Test func theArchiveAppearsInTheDestinationOnlyWhenChecked() throws {
        let fixture = try Fixture()
        var seenWhileWorking: [String] = []
        var steps: [String] = []
        let destination = fixture.destination
        let events = Events(step: { steps.append($0) }, bytes: { _, _ in
            seenWhileWorking += (try? FileManager.default.contentsOfDirectory(atPath: destination)) ?? []
        })
        let result = try Archiver.archive(try fixture.plan(), options: ArchiveOptions(destination: URL(fileURLWithPath: destination), partSize: 64 << 10),
                                          journal: fixture.journal, events: events)
        #expect(!steps.isEmpty)
        #expect(seenWhileWorking.isEmpty, "\(seenWhileWorking)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination) == [result.package.url.lastPathComponent])
        #expect(result.package.url.deletingLastPathComponent().path == destination)
        #expect(try result.package.readInfo().state == .verified)
        #expect(fixture.journal.pending().isEmpty)

        // A second archive of the item gets a free name.
        let second = try Archiver.archive(try fixture.plan(), options: ArchiveOptions(destination: URL(fileURLWithPath: destination), partSize: 64 << 10),
                                          journal: fixture.journal)
        #expect(second.package.url.lastPathComponent != result.package.url.lastPathComponent)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination).count == 2)
    }

    @Test func recoveryRemovesAnArchiveLeftInItsScratchFolder() throws {
        let fixture = try Fixture()
        let scratch = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                  appropriateFor: URL(fileURLWithPath: fixture.destination), create: true).path
        #expect(scratch.contains("/TemporaryItems/"))
        let package = "\(scratch)/Item.apparchive"
        try FileManager.default.createDirectory(atPath: "\(package)/data", withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: URL(fileURLWithPath: "\(package)/data/part-0000"))
        try fixture.journal.save(JournalEntry(kind: .archive, state: .writing, itemName: "Item", archivePath: package, roots: fixture.roots))
        try Recovery.recover(fixture.journal.pending()[0], journal: fixture.journal)
        #expect(!Paths.exists(package))
        #expect(!Paths.exists(scratch))
        #expect(Paths.exists(fixture.itemRoot))
    }

    @Test func recoveryRemovesAnUnfinishedArchive() throws {
        let fixture = try Fixture()
        let package = "\(fixture.destination)/Item.apparchive"
        try FileManager.default.createDirectory(atPath: "\(package)/data", withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: URL(fileURLWithPath: "\(package)/data/part-0000"))
        let entry = JournalEntry(kind: .archive, state: .writing, itemName: "Item", archivePath: package, roots: fixture.roots)
        try fixture.journal.save(entry)

        #expect(fixture.journal.pending().count == 1)
        try Recovery.recover(fixture.journal.pending()[0], journal: fixture.journal)
        #expect(!Paths.exists(package))
        #expect(Paths.exists(fixture.itemRoot), "originals must stay")
        #expect(fixture.journal.pending().isEmpty)
    }

    @Test func recoveryFinishesAnInterruptedRestore() throws {
        let fixture = try Fixture()
        let result = try archive(fixture, deleteOriginals: false)
        let prefix = "\(fixture.base)/trial"
        // Unpack into staging by hand, as if the app quit right after unpacking.
        let staging = "\(prefix)/.apparchiver-staging-test"
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: true)
        try Restorer.extract(result.package, info: result.info, to: staging, events: .none)
        var entry = JournalEntry(kind: .restore, state: .placing, itemName: "Item",
                                 archivePath: result.package.url.path, roots: fixture.roots)
        entry.stagingPath = staging
        entry.rootPrefix = prefix
        entry.rootsToPlace = fixture.roots
        try fixture.journal.save(entry)

        try Recovery.recover(fixture.journal.pending()[0], journal: fixture.journal)
        #expect(Paths.exists(prefix + fixture.itemRoot))
        #expect(Paths.exists(prefix + fixture.saveFile))
        #expect(!Paths.exists(staging))
        #expect(fixture.journal.pending().isEmpty)
    }
}

struct ProfileTests {
    @Test func archivesFromBeforeTheWineRenameFindTheirProfile() throws {
        let json = #"{"name":"Game","profile":"sikarugir","kind":"appBundle","path":"/Applications/Game.app"}"#
        let item = try JSONDecoder().decode(ArchiveInfo.ItemInfo.self, from: Data(json.utf8))
        #expect(item.profile == "wine")
    }

    @Test func findsWrappersAndBottles() throws {
        let base = realPath(NSTemporaryDirectory()) + "/apparchiver-profiles-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let wrapper = "\(base)/Applications/Games/Fake Game.app"
        // Any app with a Wine prefix inside, whichever tool made it.
        try FileManager.default.createDirectory(atPath: "\(wrapper)/Contents/SharedSupport/prefix/dosdevices",
                                                withIntermediateDirectories: true)
        symlink("/", "\(wrapper)/Contents/SharedSupport/prefix/dosdevices/z:")
        let plist: NSDictionary = ["CFBundleIdentifier": "com.example.fake", "Symlink My Documents": "$HOME/Documents",
                                   "Symlink My Music": ""]
        plist.write(toFile: "\(wrapper)/Contents/Info.plist", atomically: true)
        let notAWrapper = "\(base)/Applications/Other.app/Contents"
        try FileManager.default.createDirectory(atPath: notAWrapper, withIntermediateDirectories: true)

        let bottles = "\(base)/home/Library/Application Support/CrossOver/Bottles"
        try FileManager.default.createDirectory(atPath: "\(bottles)/My Bottle/drive_c", withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: "\(bottles)/My Bottle/cxbottle.conf"))
        try FileManager.default.createDirectory(atPath: "\(bottles)/Not a bottle", withIntermediateDirectories: true)
        let launchers = "\(base)/home/Applications/CrossOver/My Bottle"
        try FileManager.default.createDirectory(atPath: launchers, withIntermediateDirectories: true)

        let engine = ProfileEngine(
            profiles: try ProfileEngine.bundledProfiles(), home: "\(base)/home",
            searchRootsOverride: ["wine": ["\(base)/Applications"], "crossover": [bottles], "native": ["\(base)/Applications"]]
        )
        let items = engine.scan()
        #expect(items.map(\.name) == ["Fake Game", "My Bottle"])
        #expect(items[0].bundleIdentifier == "com.example.fake")
        #expect(items[0].profile.id == "wine")

        let wrapperPlan = try Planner.plan(items[0], engine: engine)
        #expect(wrapperPlan.roots == [wrapper])
        #expect(wrapperPlan.warnings.count == 1, "\(wrapperPlan.warnings)")
        #expect(wrapperPlan.warnings[0].contains("My Documents -> \(base)/home/Documents"))
        #expect(!wrapperPlan.warnings[0].contains("My Music"))

        let bottlePlan = try Planner.plan(items[1], engine: engine)
        #expect(bottlePlan.roots == ["\(bottles)/My Bottle", launchers].sorted())
    }

    @Test func appsThatOpenABottleBelongToIt() throws {
        let base = realPath(NSTemporaryDirectory()) + "/apparchiver-launchers-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let bottles = "\(base)/home/Library/Application Support/CrossOver/Bottles"
        for bottle in ["Train", "Castle"] {
            try FileManager.default.createDirectory(atPath: "\(bottles)/\(bottle)/drive_c", withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: "\(bottles)/\(bottle)/cxbottle.conf"))
        }
        func app(_ name: String, plist: NSDictionary, script: String? = nil) throws -> String {
            let path = "\(base)/Applications/Games/\(name).app"
            try FileManager.default.createDirectory(atPath: "\(path)/Contents/MacOS", withIntermediateDirectories: true)
            plist.write(toFile: "\(path)/Contents/Info.plist", atomically: true)
            if let script { try Data(script.utf8).write(to: URL(fileURLWithPath: "\(path)/Contents/MacOS/run")) }
            return path
        }
        // CrossOver's own launcher names the bottle in its Info.plist.
        let helper = try app("Running Train", plist: ["CFBundleIdentifier": "com.codeweavers.CrossOverHelper.1",
                                                     "CXHelperAppBottleName": "Train"])
        // A launcher script names it in a variable.
        let script = try app("Castle Quest", plist: ["CFBundleIdentifier": "local.castle", "CFBundleExecutable": "run"],
                             script: "#!/bin/bash\nBOTTLE=Castle\nROOT=\"$HOME/Library/Application Support/CrossOver/Bottles/$BOTTLE\"\n")
        // Launchers of a bottle that doesn't exist, and ordinary apps, stay apps of their own.
        let orphan = try app("Old Game", plist: ["CFBundleIdentifier": "com.codeweavers.CrossOverHelper.2",
                                                 "CXHelperAppBottleName": "Gone"])
        let plain = try app("Plain", plist: ["CFBundleIdentifier": "com.example.plain", "CFBundleExecutable": "run"],
                            script: "#!/bin/sh\necho hi\n")

        let engine = ProfileEngine(
            profiles: try ProfileEngine.bundledProfiles(), home: "\(base)/home",
            searchRootsOverride: ["wine": [], "playcover": [], "crossover": [bottles], "native": ["\(base)/Applications"]]
        )
        let items = engine.scan()
        #expect(Set(items.map(\.path)) == ["\(bottles)/Train", "\(bottles)/Castle", orphan, plain])

        let train = try #require(items.first { $0.name == "Train" })
        #expect(try Planner.plan(train, engine: engine).roots == ["\(bottles)/Train", helper].sorted())
        let castle = try #require(items.first { $0.name == "Castle" })
        let plan = try Planner.plan(castle, engine: engine)
        #expect(plan.roots == ["\(bottles)/Castle", script].sorted())
        #expect(plan.rootsToDelete.contains(script), "the launcher is deleted with the bottle")
    }
}

struct UnitTests {
    @Test func aLockedFolderGoesToTheTrashUnlocked() throws {
        _ = TestTrash.folder
        let base = realPath(NSTemporaryDirectory()) + "/apparchiver-delete-\(UUID().uuidString)"
        let folderName = "Locked \(UUID().uuidString)"
        defer {
            try? Deleter.remove(base)
            try? Deleter.remove("\(TestTrash.folder)/\(folderName)")
        }
        let root = "\(base)/Locked.app"
        try FileManager.default.createDirectory(atPath: "\(root)/Contents", withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: "\(root)/Contents/file"))
        chflags("\(root)/Contents/file", UInt32(UF_IMMUTABLE))
        chflags(root, UInt32(UF_IMMUTABLE))
        try Deleter.moveAside([root], tag: "test")
        let trashed = try Deleter.trashAside(of: root, tag: "test", folderName: folderName)
        #expect(try FileManager.default.contentsOfDirectory(atPath: base).isEmpty)
        #expect(trashed == "\(TestTrash.folder)/\(folderName)\(root)", "kept at its original path inside the folder")
        // Emptying the Trash must not stop at the lock.
        try FileManager.default.removeItem(atPath: trashed)
    }

    @Test func provenanceAddedByMacOSIsReportedApart() {
        let differences = [
            Difference(path: "a", kind: .changed, details: ["xattr com.apple.provenance added"], isFatal: false),
            Difference(path: "b", kind: .changed, details: ["xattr com.apple.provenance changed", "mode 644 -> 600"], isFatal: false),
            Difference(path: "c", kind: .changed, details: ["xattr com.apple.provenance missing"], isFatal: false),
        ]
        let (kept, tagged) = Restorer.separatingProvenance(differences)
        #expect(tagged == 2)
        #expect(kept.map(\.path) == ["b", "c"])
        #expect(kept[0].details == ["mode 644 -> 600"])
    }

    @Test func parsesSizes() {
        #expect(Bytes.parse("64k") == 65_536)
        #expect(Bytes.parse("1g") == 1_073_741_824)
        #expect(Bytes.parse("512") == 512)
        #expect(Bytes.parse("abc") == nil)
        #expect(Bytes.parse("-1m") == nil)
    }

    @Test func parsesExtendedAttributeBlob() {
        var blob: [UInt8] = []
        for (name, value) in [("user.a", [UInt8]("x".utf8)), ("user.empty", [])] {
            let size = UInt32(4 + name.utf8.count + 1 + value.count)
            blob += withUnsafeBytes(of: size.littleEndian, Array.init) + Array(name.utf8) + [0] + value
        }
        let parsed = Records.parseXAT(blob)
        #expect(Set(parsed.keys) == ["user.a", "user.empty"])
    }

    @Test func removesNestedRoots() {
        #expect(ProfileEngine.removingNested(["/a/b", "/a", "/ab", "/a/b/c"]) == ["/a", "/ab"])
    }
}

/// Bytes a file doesn't share with clones (ATTR_CMNEXT_PRIVATESIZE).
func privateSize(_ path: String) -> Int64? {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
    var buffer = [UInt8](repeating: 0, count: 64)
    guard getattrlist(path, &request, &buffer, buffer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return nil }
    return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
}
