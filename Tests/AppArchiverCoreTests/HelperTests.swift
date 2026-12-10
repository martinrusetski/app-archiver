import Darwin
import Foundation
import Testing
@testable import AppArchiverCore

/// Stands in for the helper: the same checks and code, run as the test user, and a log of calls.
final class RecordingOperations: FileOperations, @unchecked Sendable {
    let inner = GuardedFileOperations(callerUID: getuid())
    private let lock = NSLock()
    private var log: [String] = []

    var calls: [String] { lock.withLock { log } }
    func record(_ call: String) { lock.withLock { log.append(call) } }
    func reset() { lock.withLock { log = [] } }

    func writeArchive(_ request: WriteRequest, to output: FileHandle) throws {
        record("writeArchive \(request.keys == Keys.archive ? "data" : "scan")")
        try inner.writeArchive(request, to: output)
    }

    func extract(from input: FileHandle, to staging: String, relativeRoots: [String]) throws {
        record("extract")
        try inner.extract(from: input, to: staging, relativeRoots: relativeRoots)
    }

    func removeExtraAttributes(_ expected: [EntryRecord], staging: String) throws {
        record("removeExtraAttributes")
        try inner.removeExtraAttributes(expected, staging: staging)
    }

    func place(_ source: String, at target: String, mtime: String?) throws {
        record("place \(target)")
        try inner.place(source, at: target, mtime: mtime)
    }

    func moveAside(_ root: String, tag: String) throws -> UInt32 {
        record("moveAside \(root)")
        return try inner.moveAside(root, tag: tag)
    }

    func moveBack(_ root: String, tag: String, lockedFlags: UInt32) throws {
        record("moveBack \(root)")
        try inner.moveBack(root, tag: tag, lockedFlags: lockedFlags)
    }

    func trashAside(_ root: String, tag: String, folderName: String) throws -> String {
        record("trashAside \(root)")
        return try inner.trashAside(root, tag: tag, folderName: folderName)
    }

    func remove(_ path: String) throws {
        record("remove \(path)")
        try inner.remove(path)
    }

    func launchctl(_ arguments: [String]) -> Int32 {
        record("launchctl \(arguments.joined(separator: " "))")
        return inner.launchctl(arguments)
    }
}

extension NativeTests {
    /// Paths that need admin rights go through the helper, everything else stays in the app,
    /// and the archive restores exactly either way.
    @Test func adminRootsGoThroughTheHelper() throws {
        let fixture = try NativeFixture()
        let helper = RecordingOperations()
        Privileges.helper = helper
        defer {
            Privileges.helper = nil
            fixture.cleanUp()
        }
        let lib = fixture.library
        let preferences = "\(lib)/Preferences/com.example.TestAppMac.plist"
        var plan = try fixture.plan()
        plan.needsAdmin[fixture.app] = "Test"
        plan.needsAdmin[preferences] = "Test"
        plan.readNeedsAdmin = true
        let before = Snapshot(roots: plan.roots)

        let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), deleteOriginals: true)
        let result = try Archiver.archive(plan, options: options, journal: fixture.journal)
        #expect(result.verification.passed, "\(result.verification.summary)")
        #expect(result.info.adminRoots == plan.adminRoots)
        #expect(result.info.readNeedsAdmin == true)
        let archived = helper.calls
        #expect(archived.contains("writeArchive data"), "the helper read the files")
        #expect(archived.contains("writeArchive scan"), "the helper compared them with the archive")
        #expect(archived.contains("moveAside \(fixture.app)"))
        #expect(archived.contains("moveAside \(preferences)"))
        #expect(archived.contains { $0.hasPrefix("trashAside ") && $0.contains("Test App.app") })
        #expect(!archived.contains("moveAside \(lib)/Application Support/Test App"), "the app deletes its own paths")
        for root in plan.rootsToDelete { #expect(!Paths.exists(root), "\(root)") }

        helper.reset()
        let report = try Restorer.restore(result.package, journal: fixture.journal)
        #expect(report.restored.count == plan.rootsToDelete.count)
        let restored = helper.calls
        #expect(restored.contains("extract"))
        #expect(restored.contains("writeArchive scan"), "the helper checked the staging folder")
        #expect(restored.contains("removeExtraAttributes"))
        #expect(restored.contains("place \(fixture.app)"))
        #expect(restored.contains("place \(preferences)"))
        #expect(!restored.contains("place \(lib)/Application Support/Test App"))
        #expect(restored.contains { $0.hasPrefix("remove ") && $0.contains(Restorer.stagingPrefix) })
        let differences = before.differences(from: Snapshot(roots: plan.roots))
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
    }

    @Test func withoutTheHelperAdminWorkStopsBeforeStarting() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        Privileges.helper = nil
        var plan = try fixture.plan()
        plan.readNeedsAdmin = true
        plan.needsAdmin[fixture.app] = "Test"
        let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination))
        #expect(throws: ArchiverError.self) { try Archiver.archive(plan, options: options, journal: fixture.journal) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination).isEmpty)
    }

    @Test func theHelperOnlyTouchesWhatItShould() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        for path in ["/", "/Applications", "/Applications/Utilities", "/Library", "/Library/Application Support",
                     "/Library/Apple/System", "/System/Library/Fonts", "/Users/someone", "/Users/someone/Library",
                     "/Users/someone/Library/Preferences", "/usr/local/bin", "/usr/bin/true", "/var/db/receipts/x",
                     "/private/etc/hosts", "/bin/ls", "/Volumes/Drive"] {
            #expect(HelperPolicy.isProtected(path), "\(path)")
        }
        for path in ["/Applications/Foo.app", "/Library/Application Support/Foo", "/Library/LaunchDaemons/com.x.plist",
                     "/Users/someone/Library/Preferences/com.x.plist", "/usr/local/bin/tool", "/Volumes/Drive/Games",
                     fixture.app] {
            #expect(!HelperPolicy.isProtected(path), "\(path)")
        }

        let operations = GuardedFileOperations(callerUID: getuid())
        #expect(throws: ArchiverError.self, "only staging folders can be deleted") { try operations.remove(fixture.app) }
        #expect(throws: ArchiverError.self, "only paths moved aside go to the Trash") {
            _ = try operations.trashAside(fixture.app, tag: "abc", folderName: "Test")
        }
        #expect(throws: ArchiverError.self) { _ = try operations.trashAside(fixture.app, tag: "abc", folderName: "../x") }
        #expect(throws: ArchiverError.self) { _ = try operations.trashAside("/Library", tag: "abc", folderName: "Test") }
        #expect(throws: ArchiverError.self) { try operations.remove("/Library") }
        #expect(throws: ArchiverError.self) { _ = try operations.moveAside("/Applications", tag: "abc") }
        #expect(throws: ArchiverError.self) { _ = try operations.moveAside(fixture.app, tag: "../x") }
        #expect(throws: ArchiverError.self, "unpacking needs a staging folder") {
            try operations.extract(from: FileHandle.nullDevice, to: fixture.base, relativeRoots: ["a"])
        }
        #expect(throws: ArchiverError.self, "files come from a staging folder") {
            try operations.place(fixture.app, at: "\(fixture.base)/elsewhere", mtime: nil)
        }
        #expect(throws: ArchiverError.self) {
            try operations.writeArchive(WriteRequest(relativeRoots: ["../etc"], base: "/", keys: Keys.archive, deduplicate: true),
                                        to: FileHandle.nullDevice)
        }
        #expect(operations.launchctl(["bootout", "gui/501/com.example"]) == -1)
        #expect(operations.launchctl(["bootout", "system/com.example; rm"]) == -1)
        #expect(operations.launchctl(["bootstrap", "system", "/tmp/x.plist"]) == -1)
        #expect(operations.launchctl(["kickstart", "system/com.example"]) == -1)
        #expect(Paths.exists(fixture.app))
    }

    /// Installer receipts list what a package put outside the app. Folders other products also
    /// use are looked into, not taken whole.
    @Test func receiptsFindWhatAPackageInstalled() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let base = fixture.base
        let app = "\(base)/Applications/Pkg App.app"
        try NativeFixture.makeApp(app, id: "com.example.pkgapp", name: "Pkg App", executable: "PkgApp")
        let support = "\(base)/Library/Application Support"
        let installed = [
            "Library/Application Support/PkgVendor/data.bin",
            "Library/Application Support/Shared/mine.txt",
            "Library/LaunchDaemons/com.example.pkgapp.helper.plist",
        ]
        for path in installed { try NativeFixture.write("\(base)/\(path)", Data([1])) }
        try NativeFixture.write("\(support)/Shared/other.txt", Data([2]))
        try NativeFixture.write("\(support)/Shared/OtherVendor/x", Data([3]))
        try NativeFixture.write("\(support)/FamilyThing/x", Data([4]))

        // Receipts made the way the installer makes them: a bill of materials of the installed tree.
        let receipts = "\(base)/receipts"
        try FileManager.default.createDirectory(atPath: receipts, withIntermediateDirectories: true)
        func receipt(_ id: String, _ paths: [String]) throws {
            let stage = "\(base)/stage-\(id)"
            for path in paths {
                let source = "\(base)/\(path)"
                try FileManager.default.createDirectory(atPath: (("\(stage)/\(path)") as NSString).deletingLastPathComponent,
                                                        withIntermediateDirectories: true)
                try FileManager.default.copyItem(atPath: source, toPath: "\(stage)/\(path)")
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/mkbom")
            process.arguments = [stage, "\(receipts)/\(id).bom"]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            try NativeFixture.write("\(receipts)/\(id).plist", plist: ["InstallPrefixPath": "", "PackageIdentifier": id])
            try FileManager.default.removeItem(atPath: stage)
        }
        try receipt("com.example.pkgapp.main.app.pkg", ["Applications/Pkg App.app"] + installed)
        try receipt("com.example.pkgapp.support.pkg", ["Library/Application Support/FamilyThing"])

        let engine = fixture.engine
        let item = try #require(engine.scan().first { $0.name == "Pkg App" })
        let plan = try Planner.plan(item, engine: engine)
        let byPath = Dictionary(uniqueKeysWithValues: plan.candidates.map { ($0.path, $0) })
        #expect(byPath["\(support)/PkgVendor"]?.isConfident == true)
        #expect(byPath["\(support)/PkgVendor"]?.category == .system)
        #expect(byPath["\(base)/Library/LaunchDaemons/com.example.pkgapp.helper.plist"]?.isConfident == true)
        #expect(byPath["\(support)/Shared"] == nil, "other products use it")
        #expect(byPath["\(support)/Shared/mine.txt"] == nil, "single files in shared folders are usually shared too")
        #expect(byPath["\(support)/FamilyThing"]?.isConfident == false, "another package of the product is a guess")
        #expect(plan.roots.contains("\(support)/PkgVendor"))
        #expect(!plan.roots.contains("\(support)/FamilyThing"))
    }
}

@Suite struct ProtectedDataTests {
    @Test func protectedPlacesAreRecognised() {
        let home = "/Users/someone"
        #expect(ProtectedData.contains("\(home)/Library/Containers/com.example.app", home: home))
        #expect(ProtectedData.contains("\(home)/Library/Group Containers/ABC.group", home: home))
        #expect(ProtectedData.contains("\(home)/Documents/Saves", home: home))
        // A path that holds a protected place, such as the whole Library, counts too.
        #expect(ProtectedData.contains("\(home)/Library", home: home))
        #expect(!ProtectedData.contains("\(home)/Library/Application Support/Example", home: home))
        #expect(!ProtectedData.contains("/Library/Application Support/Example", home: home))
        #expect(!ProtectedData.contains("\(home)/Library/ContainersOld", home: home))
    }
}

@Suite struct MissingParentTests {
    @Test func placingARootCreatesItsMissingFoldersWithTheOwnerAboveThem() throws {
        let base = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath + "/apparchiver-parents-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: base) }
        try FileManager.default.createDirectory(atPath: "\(base)/kept", withIntermediateDirectories: true)
        try Data("save".utf8).write(to: URL(fileURLWithPath: "\(base)/source"))
        let target = "\(base)/kept/Gone/Deeper/Save"

        #expect(LocalFileOperations.missingFolders(above: target) == ["\(base)/kept/Gone", "\(base)/kept/Gone/Deeper"])
        // The helper's operations, which match the new folders' owner to the folder above them.
        try LocalFileOperations(callerUID: getuid()).place("\(base)/source", at: target, mtime: nil)

        #expect(FileManager.default.fileExists(atPath: target))
        var above = stat(), created = stat()
        #expect(lstat("\(base)/kept", &above) == 0)
        for folder in ["\(base)/kept/Gone", "\(base)/kept/Gone/Deeper"] {
            #expect(lstat(folder, &created) == 0)
            #expect(created.st_uid == above.st_uid && created.st_gid == above.st_gid)
        }
    }
}
