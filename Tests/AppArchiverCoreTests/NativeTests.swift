import Darwin
import Foundation
import Testing
@testable import AppArchiverCore

/// A fake home folder, system Library and Applications folder with two apps from one developer.
struct NativeFixture {
    let base: String
    let home: String
    let applications: String
    let app: String
    let otherApp: String
    let destination: String
    let journal: Journal
    let engine: ProfileEngine
    let team = "TEAM123456"

    var library: String { "\(home)/Library" }

    init() throws {
        _ = TestTrash.folder
        base = realPath(NSTemporaryDirectory()) + "/apparchiver-native-\(UUID().uuidString)"
        home = "\(base)/home"
        applications = "\(base)/Applications"
        app = "\(applications)/Test App.app"
        otherApp = "\(applications)/Other App.app"
        destination = "\(base)/dest"
        journal = Journal(folder: URL(fileURLWithPath: "\(base)/journal"))
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)

        try Self.makeApp(app, id: "com.example.TestAppMac", name: "Test App", executable: "TestApp")
        try Self.makeApp(otherApp, id: "com.example.other", name: "Other App", executable: "Other")

        let lib = "\(home)/Library"
        try Self.write("\(lib)/Preferences/com.example.TestAppMac.plist", plist: ["volume": 7])
        try Self.write("\(lib)/Preferences/ByHost/com.example.TestAppMac.0000-1111.plist", plist: ["window": "big"])
        try Self.write("\(lib)/Preferences/com.example.other.plist", plist: ["other": true])
        try Self.write("\(lib)/Application Support/Test App/save.dat", Data(repeating: 1, count: 5000))
        try Self.write("\(lib)/Application Support/TestAppMac/old.dat", Data(repeating: 2, count: 100))
        try Self.write("\(lib)/Application Support/Unrelated/file", Data([3]))
        try Self.write("\(lib)/Containers/com.example.TestAppMac/Data/state", Data(repeating: 4, count: 300))
        try Self.write("\(lib)/Group Containers/\(team).shared/shared.db", Data(repeating: 5, count: 400))
        try Self.write("\(lib)/Group Containers/\(team).com.example.notinstalled/x", Data([5]))
        try Self.write("\(lib)/Saved Application State/com.example.TestAppMac.savedState/windows.plist", Data([6]))
        try Self.write("\(lib)/Caches/com.example.TestAppMac/cache.bin", Data(repeating: 7, count: 9000))
        try Self.write("\(lib)/LaunchAgents/com.example.updater.plist",
                       plist: ["Label": "com.example.updater", "ProgramArguments": ["\(app)/Contents/MacOS/TestApp", "--update"]])
        try Self.write("\(base)/SystemLibrary/Application Support/Test App/plugin.bin", Data([8]))

        // Leave out post-restore steps that would touch the real system.
        var profiles = try ProfileEngine.bundledProfiles()
        for index in profiles.indices { profiles[index].postRestore = [] }
        engine = ProfileEngine(profiles: profiles, home: home, systemLibrary: "\(base)/SystemLibrary",
                               searchRootsOverride: ["sikarugir": [applications], "crossover": [], "native": [applications]],
                               receiptsFolder: "\(base)/receipts", receiptsRoot: base)
    }

    static func makeApp(_ path: String, id: String, name: String, executable: String) throws {
        try write("\(path)/Contents/MacOS/\(executable)", Data(repeating: 9, count: 2000))
        try write("\(path)/Contents/Info.plist",
                  plist: ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleExecutable": executable])
    }

    static func write(_ path: String, _ data: Data) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
    }

    static func write(_ path: String, plist: [String: Any]) throws {
        try write(path, try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0))
    }

    /// Items with a team ID, which unsigned test apps don't have.
    func items() -> [Item] {
        engine.scan().map { item in
            var item = item
            item.teamIdentifier = team
            return item
        }
    }

    func testApp() -> Item { items().first { $0.name == "Test App" }! }

    func plan(selection: Set<String>? = nil) throws -> Plan {
        let items = items()
        let context = DiscoveryContext(engine: engine, items: items)
        return try Planner.plan(items.first { $0.name == "Test App" }!, engine: engine, selection: selection, context: context)
    }

    func cleanUp() {
        _ = try? FileManager.default.removeItem(atPath: base)
    }
}

@Suite(.serialized)
struct NativeTests {
    init() {
        let support = (NSTemporaryDirectory() as NSString).appendingPathComponent("apparchiver-tests-support")
        try? FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
        setenv("APPARCHIVER_SUPPORT_DIR", realPath(support), 1)
    }

    @Test func findsTheAppsFilesInTheLibraryFolders() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        #expect(fixture.items().map(\.name) == ["Other App", "Test App"])
        let plan = try fixture.plan()
        let lib = fixture.library
        let byPath = Dictionary(uniqueKeysWithValues: plan.candidates.map { ($0.path, $0) })

        let ticked = [
            fixture.app,
            "\(lib)/Preferences/com.example.TestAppMac.plist",
            "\(lib)/Preferences/ByHost/com.example.TestAppMac.0000-1111.plist",
            "\(lib)/Application Support/Test App",
            "\(lib)/Containers/com.example.TestAppMac",
            "\(lib)/Group Containers/\(fixture.team).shared",
            "\(lib)/Saved Application State/com.example.TestAppMac.savedState",
            "\(lib)/LaunchAgents/com.example.updater.plist",
            "\(fixture.base)/SystemLibrary/Application Support/Test App",
        ].sorted()
        #expect(plan.roots == ticked)

        #expect(byPath["\(lib)/Caches/com.example.TestAppMac"]?.category == .caches)
        #expect(byPath["\(lib)/Caches/com.example.TestAppMac"]?.includedByDefault == false)
        #expect(byPath["\(lib)/Application Support/TestAppMac"]?.isConfident == false, "a name guess starts unticked")
        #expect(byPath["\(fixture.base)/SystemLibrary/Application Support/Test App"]?.category == .system)
        #expect(byPath["\(lib)/Application Support/Unrelated"] == nil)
        #expect(byPath["\(lib)/Group Containers/\(fixture.team).com.example.notinstalled"]?.isConfident == false,
                "another app's group from the same developer is only a guess")
        #expect(plan.warnings.contains { $0.contains("sandbox container") })
        #expect(byPath["\(lib)/Preferences/com.example.other.plist"] == nil)

        #expect(plan.sharedWith == ["\(lib)/Group Containers/\(fixture.team).shared": ["Other App"]])
        #expect(!plan.rootsToDelete.contains("\(lib)/Group Containers/\(fixture.team).shared"))
        #expect(plan.needsAdmin.isEmpty, "\(plan.needsAdmin)")
        #expect(plan.cannotDelete.isEmpty, "\(plan.cannotDelete)")
        #expect(plan.sizes["\(lib)/Caches/com.example.TestAppMac"]! >= 9000, "unticked candidates get a size too")

        // Ticking a cache adds it. The app itself can't be unticked.
        let custom = try fixture.plan(selection: ["\(lib)/Caches/com.example.TestAppMac"])
        #expect(custom.roots == [fixture.app, "\(lib)/Caches/com.example.TestAppMac"])
    }

    /// Files in a folder named after the developer, as org.macnativegames.botw keeps them in "MacNativeGames/BotW".
    @Test func findsTheAppsFolderInsideTheDevelopersFolder() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let lib = fixture.library
        try NativeFixture.write("\(lib)/Application Support/Example/Test-App-Mac/save.dat", Data([1]))
        try NativeFixture.write("\(lib)/Application Support/Example/Other/save.dat", Data([2]))
        try NativeFixture.write("\(lib)/Application Support/Example/install-id.txt", Data([3]))
        try NativeFixture.write("\(lib)/Caches/Example/Test_App/cache.bin", Data([4]))
        try NativeFixture.write("\(lib)/Application Support/Example/TestAppMacOS/x", Data([6]))
        try NativeFixture.write("\(lib)/Application Support/Elsewhere/TestAppMac/save.dat", Data([5]))
        let plan = try fixture.plan()
        let byPath = Dictionary(uniqueKeysWithValues: plan.candidates.map { ($0.path, $0) })

        #expect(byPath["\(lib)/Application Support/Example/Test-App-Mac"]?.isConfident == true, "the end of the bundle ID")
        #expect(plan.roots.contains("\(lib)/Application Support/Example/Test-App-Mac"))
        #expect(byPath["\(lib)/Caches/Example/Test_App"]?.isConfident == true, "the app's name, spelled another way")
        #expect(byPath["\(lib)/Caches/Example/Test_App"]?.includedByDefault == false, "caches still start unticked")
        #expect(byPath["\(lib)/Application Support/Example/TestAppMacOS"] == nil, "only whole names match")
        #expect(byPath["\(lib)/Application Support/Example/Other"] == nil, "another app's folder")
        #expect(byPath["\(lib)/Application Support/Example"] == nil, "the developer's folder stays")
        #expect(byPath["\(lib)/Application Support/Elsewhere/TestAppMac"] == nil, "only in the developer's folder")
    }

    @Test func archiveKeepsSharedPathsAndRestoresEverything() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let plan = try fixture.plan()
        let shared = "\(fixture.library)/Group Containers/\(fixture.team).shared"
        let before = Snapshot(roots: plan.roots)

        let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), deleteOriginals: true)
        let result = try Archiver.archive(plan, options: options, journal: fixture.journal)
        #expect(result.deletedRoots == plan.rootsToDelete)
        #expect(result.info.sharedRoots == [shared])
        for root in plan.rootsToDelete { #expect(!Paths.exists(root), "\(root)") }
        #expect(Paths.exists(shared), "another installed app uses it")
        #expect(Paths.exists("\(fixture.library)/Preferences/com.example.other.plist"))
        #expect(Paths.exists("\(fixture.library)/Caches/com.example.TestAppMac"), "unticked paths stay")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: "\(fixture.library)/Preferences")
            .filter { $0.hasPrefix(".apparchiver") }
        #expect(leftovers.isEmpty)

        // The shared path exists, but that doesn't block the restore.
        let report = try Restorer.restore(result.package, journal: fixture.journal)
        #expect(report.restored == plan.rootsToDelete)
        #expect(report.skipped == [shared])
        #expect(report.notes.contains { $0.contains("shared") })
        let differences = before.differences(from: Snapshot(roots: plan.roots))
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
    }

    @Test func refusesToStartWhenAnOriginalCantBeDeleted() throws {
        let fixture = try NativeFixture()
        defer {
            chmod(fixture.applications, 0o755)
            fixture.cleanUp()
        }
        chmod(fixture.applications, 0o555)
        Privileges.helper = nil
        let plan = try fixture.plan()
        #expect(plan.needsAdmin[fixture.app] != nil)
        #expect(plan.deleteBlockers(helperInstalled: false)[fixture.app] != nil)
        #expect(plan.deleteBlockers(helperInstalled: true).isEmpty, "the helper can delete it")
        let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), deleteOriginals: true)
        #expect(throws: ArchiverError.self) { try Archiver.archive(plan, options: options, journal: fixture.journal) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination).isEmpty, "nothing was written")

        // Without deleting, archiving works.
        let keep = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), deleteOriginals: false)
        #expect(try Archiver.archive(plan, options: keep, journal: fixture.journal).info.state == .verified)
    }

    /// Identical files in two roots once came back with each other's data, because Apple Archive
    /// numbered same-data clusters per root.
    @Test func identicalFilesInSeveralRootsKeepTheirOwnData() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let lib = fixture.library
        let x = Data((0..<5000).map { UInt8($0 % 251) })
        let y = Data((0..<3000).map { UInt8($0 % 13) })
        try NativeFixture.write("\(fixture.app)/Contents/Resources/one.bin", x)
        try NativeFixture.write("\(fixture.app)/Contents/Resources/two.bin", x)
        try NativeFixture.write("\(lib)/Application Support/Test App/three.bin", y)
        try NativeFixture.write("\(lib)/Application Support/Test App/four.bin", y)
        // Only the first of two identical files has an attribute. The clone of it mustn't get it too.
        // Two pairs with the attribute on opposite files, so one pair has it on the file the other is cloned from.
        let z = Data((0..<4000).map { UInt8($0 % 7) })
        try NativeFixture.write("\(lib)/Application Support/Test App/five.bin", z)
        try NativeFixture.write("\(lib)/Application Support/Test App/six.bin", z)
        setxattr("\(lib)/Application Support/Test App/four.bin", "com.example.tag", "x", 1, 0, 0)
        setxattr("\(lib)/Application Support/Test App/five.bin", "com.example.tag", "x", 1, 0, 0)
        let plan = try fixture.plan()
        let before = Snapshot(roots: plan.roots)

        let options = ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), deleteOriginals: false)
        let result = try Archiver.archive(plan, options: options, journal: fixture.journal)
        #expect(result.verification.passed, "\(result.verification.summary)")
        let prefix = "\(fixture.base)/trial"
        _ = try Restorer.restore(result.package, options: RestoreOptions(rootPrefix: prefix), journal: fixture.journal)
        let after = Snapshot(roots: plan.roots.map { prefix + $0 }, prefix: prefix)
        let differences = before.differences(from: after)
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
        #expect(try Data(contentsOf: URL(fileURLWithPath: "\(prefix)\(lib)/Application Support/Test App/four.bin")) == y)
    }

    @Test func movingAsideIsAllOrNothing() throws {
        let fixture = try NativeFixture()
        let locked = "\(fixture.base)/locked"
        defer {
            chmod(locked, 0o755)
            fixture.cleanUp()
        }
        try NativeFixture.write("\(locked)/file", Data([1]))
        chmod(locked, 0o555)
        let first = "\(fixture.library)/Preferences/com.example.TestAppMac.plist"
        #expect(throws: ArchiverError.self) {
            try Deleter.moveAside([first, "\(locked)/file"], tag: "test1234")
        }
        #expect(Paths.exists(first), "the first root moved back")
        #expect(!Paths.exists(Deleter.asidePath(for: first, tag: "test1234")))
    }
}

extension NativeTests {
    /// Installers like Adobe's put the app in a folder with files it needs next to it. The folder
    /// is the app's root; a folder holding several apps is not.
    @Test func appsInstalledInAFolderKeepTheFolder() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let folder = "\(fixture.base)/Applications/Vendor Tool 2026"
        let app = "\(folder)/Vendor Tool 2026.app"
        try NativeFixture.makeApp(app, id: "com.example.vendortool", name: "Vendor Tool 2026", executable: "VendorTool")
        try NativeFixture.write("\(folder)/Presets/default.preset", Data([1]))
        try NativeFixture.write("\(fixture.library)/Preferences/Vendor Tool/Version 1/prefs.txt", Data([2]))
        let suite = "\(fixture.base)/Applications/Vendor Suite"
        try NativeFixture.makeApp("\(suite)/Vendor Paint.app", id: "com.example.vendorpaint", name: "Vendor Paint", executable: "VendorPaint")
        try NativeFixture.makeApp("\(suite)/Vendor Draw.app", id: "com.example.vendordraw", name: "Vendor Draw", executable: "VendorDraw")
        try NativeFixture.write("\(suite)/Shared/x", Data([3]))

        let engine = fixture.engine
        let items = try engine.scan()
        let tool = try #require(items.first { $0.name == "Vendor Tool 2026" })
        let plan = try Planner.plan(tool, engine: engine)
        #expect(plan.requiredRoots.contains(folder))
        #expect(plan.roots.contains(folder) && !plan.roots.contains(app))
        let prefs = plan.candidates.first { $0.path == "\(fixture.library)/Preferences/Vendor Tool" }
        #expect(prefs?.isConfident == false, "a folder named without the year may hold other versions' settings")

        let paint = try #require(items.first { $0.name == "Vendor Paint" })
        let paintPlan = try Planner.plan(paint, engine: engine)
        #expect(paintPlan.roots.contains("\(suite)/Vendor Paint.app"))
        #expect(!paintPlan.roots.contains(suite))

        #expect(Discovery.withoutVersion("Adobe Photoshop 2026") == "Adobe Photoshop")
        #expect(Discovery.withoutVersion("Portal 2") == "Portal 2")
        #expect(Discovery.withoutVersion("2048") == "2048")
    }
}
