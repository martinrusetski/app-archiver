import Foundation
import Testing
@testable import AppArchiverCore

@Suite(.serialized)
struct ShortcutTests {
    /// Any signed program does for the launcher: the tests don't run it.
    static let launcher = URL(fileURLWithPath: "/usr/bin/true")

    static func options(_ fixture: NativeFixture, delete: Bool = true, shortcut: Bool = true) -> ArchiveOptions {
        ArchiveOptions(destination: URL(fileURLWithPath: fixture.destination), deleteOriginals: delete,
                       leaveShortcut: shortcut, shortcutLauncher: launcher)
    }

    static func info(_ app: String) -> [String: Any] {
        NSDictionary(contentsOfFile: "\(app)/Contents/Info.plist") as? [String: Any] ?? [:]
    }

    @Test func archivingLeavesAShortcutThatTheRestoreReplaces() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        // The app's own icon file, which the shortcut copies.
        try NativeFixture.write("\(fixture.app)/Contents/Info.plist", plist: [
            "CFBundleIdentifier": "com.example.TestAppMac", "CFBundleName": "Test App", "CFBundleExecutable": "TestApp",
            "CFBundleIconFile": "TestIcon",
        ])
        let icon = Data(repeating: 42, count: 1234)
        try NativeFixture.write("\(fixture.app)/Contents/Resources/TestIcon.icns", icon)
        let plan = try fixture.plan()
        #expect(Shortcut.canLeave(for: plan))
        let before = Snapshot(roots: plan.rootsToDelete)

        let result = try Archiver.archive(plan, options: Self.options(fixture), journal: fixture.journal)
        #expect(result.shortcutProblem == nil, "\(result.shortcutProblem ?? "")")
        #expect(result.shortcutPath == fixture.app)
        let target = try #require(Shortcut.target(at: fixture.app))
        #expect(target.archiveID == result.info.id)
        #expect(target.archivePath == result.package.url.path)
        #expect(target.bundleIdentifier == "com.example.TestAppMac")

        let info = Self.info(fixture.app)
        #expect(info["CFBundleIdentifier"] as? String == "app.apparchiver.shortcut.com.example.TestAppMac",
                "its own ID, so nothing takes it for the app")
        #expect(info["CFBundleName"] as? String == "Test App")
        #expect(info["LSUIElement"] as? Bool == true)
        #expect(info["CFBundleIconFile"] as? String == "TestIcon.icns")
        #expect(FileManager.default.contents(atPath: "\(fixture.app)/Contents/Resources/TestIcon.icns") == icon)
        #expect(FileManager.default.isExecutableFile(atPath: "\(fixture.app)/Contents/MacOS/\(Shortcut.executableName)"))
        #expect(!FileManager.default.fileExists(atPath: "\(fixture.app)/Contents/MacOS/TestApp"))
        #expect(Self.signatureIsValid(fixture.app))

        // The list doesn't show the shortcut as an installed app.
        #expect(!fixture.engine.scan().contains { $0.path == fixture.app })

        // The restore puts the app where the shortcut was.
        let report = try Restorer.restore(result.package, journal: fixture.journal)
        #expect(report.restored.contains(fixture.app))
        #expect(!Shortcut.isShortcut(fixture.app))
        let differences = before.differences(from: Snapshot(roots: plan.rootsToDelete))
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.applications).filter { $0.hasPrefix(".apparchiver") }
        #expect(leftovers.isEmpty)
    }

    @Test func appsWithoutIconFilesGetOneFromTheArchive() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let result = try Archiver.archive(try fixture.plan(), options: Self.options(fixture), journal: fixture.journal)
        #expect(result.shortcutPath == fixture.app)
        #expect(Self.info(fixture.app)["CFBundleIconFile"] as? String == "AppIcon.icns")
        let icns = try #require(FileManager.default.contents(atPath: "\(fixture.app)/Contents/Resources/AppIcon.icns"))
        #expect(icns.prefix(4) == Data("icns".utf8))
    }

    @Test func noShortcutWhenTheOriginalsStay() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let result = try Archiver.archive(try fixture.plan(), options: Self.options(fixture, delete: false), journal: fixture.journal)
        #expect(result.shortcutPath == nil)
        #expect(result.shortcutProblem == nil)
        #expect(!Shortcut.isShortcut(fixture.app))
    }

    @Test func aShortcutCanBeLeftForAnArchiveLaterAndRemoved() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let result = try Archiver.archive(try fixture.plan(), options: Self.options(fixture, shortcut: false), journal: fixture.journal)
        #expect(result.shortcutPath == nil)
        #expect(!Paths.exists(fixture.app))

        try Shortcut.leave(for: result.info, archivePath: result.package.url.path, launcher: Self.launcher)
        #expect(Shortcut.target(at: fixture.app)?.archiveID == result.info.id)
        #expect(throws: ArchiverError.self, "something is there now") {
            try Shortcut.leave(for: result.info, archivePath: result.package.url.path, launcher: Self.launcher)
        }

        try Shortcut.remove(at: fixture.app)
        #expect(!Paths.exists(fixture.app))
        // Never removes a real app.
        #expect(throws: ArchiverError.self) { try Shortcut.remove(at: fixture.otherApp) }
        #expect(Paths.exists(fixture.otherApp))
    }

    @Test func aShortcutMakesTheFolderTheAppWasInButNotOneTheArchivePutsBack() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let result = try Archiver.archive(try fixture.plan(), options: Self.options(fixture, shortcut: false), journal: fixture.journal)
        var info = result.info
        let nested = "\(fixture.applications)/Gone/Test App.app"
        info.item.path = nested
        info.roots = info.roots.map { $0 == fixture.app ? nested : $0 }
        try Shortcut.leave(for: info, archivePath: result.package.url.path, launcher: Self.launcher)
        #expect(Shortcut.isShortcut(nested))

        var folder = result.info
        folder.item.path = "\(fixture.applications)/Kept/Test App.app"
        folder.roots = folder.roots.map { $0 == fixture.app ? "\(fixture.applications)/Kept" : $0 }
        #expect(throws: ArchiverError.self) {
            try Shortcut.leave(for: folder, archivePath: result.package.url.path, launcher: Self.launcher)
        }
        #expect(!Paths.exists("\(fixture.applications)/Kept"))
    }

    @Test func identifierPartsKeepOnlyAllowedCharacters() {
        #expect(Shortcut.identifierPart("com.example.App") == "com.example.App")
        #expect(Shortcut.identifierPart("Fear & Hunger 2: Termina") == "Fear---Hunger-2--Termina")
        #expect(Shortcut.identifierPart("Ünïcode") == "-n-code")
    }

    static func signatureIsValid(_ path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--strict", path]
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
