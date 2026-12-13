import CoreGraphics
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
        #expect(info["CFBundleIdentifier"] as? String == "com.martinrusetski.apparchiver.shortcut.com.example.TestAppMac",
                "its own ID, so nothing takes it for the app")
        #expect(info["CFBundleName"] as? String == "Test App")
        #expect(info["LSUIElement"] as? Bool == true)
        #expect(info["CFBundleIconFile"] as? String == "AppIcon.icns")
        let icns = try #require(FileManager.default.contents(atPath: "\(fixture.app)/Contents/Resources/AppIcon.icns"))
        #expect(icns.prefix(4) == Data("icns".utf8))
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

    /// Gray with less contrast and opaque, with a badge in the bottom right corner.
    @Test func theIconLooksArchived() throws {
        let colorful = try #require(Self.image(width: 512) { context in
            context.setFillColor(CGColor(srgbRed: 1, green: 0.2, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        })
        let icon = try #require(Shortcut.archivedLook(of: colorful))
        #expect(icon.width == 1024)
        let pixels = try #require(Self.pixels(icon))
        func pixel(_ x: Int, _ yFromTop: Int) -> [UInt8] {
            let offset = (yFromTop * icon.width + x) * 4
            return Array(pixels[offset..<offset + 4])
        }
        let middle = pixel(300, 300)
        #expect(middle[0] == middle[1] && middle[1] == middle[2], "gray: \(middle)")
        #expect(middle[3] == 255, "opaque, or macOS 26 frames it: \(middle)")
        let badge = Shortcut.badgeRect(side: 1024)
        let inBadge = pixel(Int(badge.midX) - Int(badge.width * 0.3), 1024 - Int(badge.midY))
        #expect(inBadge[3] == 255 && inBadge[0] < 120, "the badge is dark gray: \(inBadge)")
        #expect(badge.maxX <= 924 && badge.minY >= 100, "inside the rounded square")
    }

    static func image(width: Int, draw: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: width, height: width, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(context)
        return context.makeImage()
    }

    /// RGBA bytes, top row first.
    static func pixels(_ image: CGImage) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? bytes : nil
    }

    @Test func aShortcutCanBeMadeAgainInPlace() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let result = try Archiver.archive(try fixture.plan(), options: Self.options(fixture), journal: fixture.journal)
        #expect(throws: ArchiverError.self, "not without replacing") {
            try Shortcut.leave(for: result.info, archivePath: result.package.url.path, launcher: Self.launcher)
        }
        try FileManager.default.removeItem(atPath: "\(fixture.app)/Contents/Resources/AppIcon.icns")
        try Shortcut.leave(for: result.info, archivePath: result.package.url.path, launcher: Self.launcher, replacing: true)
        #expect(Shortcut.target(at: fixture.app)?.archiveID == result.info.id)
        #expect(FileManager.default.fileExists(atPath: "\(fixture.app)/Contents/Resources/AppIcon.icns"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.applications).filter { $0.hasPrefix(".apparchiver") }
        #expect(leftovers.isEmpty)
        // A real app is never replaced.
        #expect(throws: ArchiverError.self) {
            var other = result.info
            other.item.path = fixture.otherApp
            other.roots = [fixture.otherApp]
            try Shortcut.leave(for: other, archivePath: result.package.url.path, launcher: Self.launcher, replacing: true)
        }
        #expect(!Shortcut.isShortcut(fixture.otherApp))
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
