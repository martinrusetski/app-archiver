import AppKit
import CoreImage
import CoreServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A small app App Archiver leaves where an archived app was. It has the app's name and its icon,
/// in gray with an archive badge, so the Dock, Launchpad and Spotlight still show the app and
/// it's clear the app isn't here. Opening it opens App Archiver at the
/// app's archive, to restore it.
///
/// It has its own bundle identifier, so the App Store, updaters and other apps don't take it for
/// the real app.
public enum Shortcut {
    /// The Info.plist key that marks a shortcut. Its value holds `Key`s.
    public static let marker = "AppArchiverShortcut"
    public enum Key {
        public static let archiveID = "ArchiveID"
        public static let archivePath = "ArchivePath"
        public static let bundleIdentifier = "OriginalBundleIdentifier"
    }
    public static let executableName = "AppArchiverShortcut"
    static let identifierPrefix = "com.martinrusetski.apparchiver.shortcut."

    /// What a shortcut found on disk points at.
    public struct Target: Sendable, Equatable {
        public var archiveID: String
        public var archivePath: String?
        public var bundleIdentifier: String?
    }

    /// The program shortcuts run, next to the program that's running.
    public static var defaultLauncher: URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let launcher = executable.deletingLastPathComponent().appendingPathComponent(executableName)
        return FileManager.default.isExecutableFile(atPath: launcher.path) ? launcher : nil
    }

    /// Whether an item of this kind can have a shortcut: a Mac app. Not Steam games, which Steam
    /// would take for installed, nor iOS apps, which PlayCover runs.
    public static func suits(profile: String, kind: Profile.Kind, path: String) -> Bool {
        kind == .appBundle && !["steam", "playcover"].contains(profile) && path.hasSuffix(".app")
    }

    /// Whether archiving the plan can leave a shortcut: a Mac app whose bundle goes to the Trash.
    public static func canLeave(for plan: Plan) -> Bool {
        let item = plan.item
        return suits(profile: item.profile.id, kind: item.profile.kind, path: item.path)
            && FileManager.default.fileExists(atPath: (item.path as NSString).appendingPathComponent("Contents/Info.plist"))
            && plan.rootsToDelete.contains(item.path)
    }

    /// The shortcut's target, or nil when `path` isn't a shortcut.
    public static func target(at path: String) -> Target? {
        let plist = (path as NSString).appendingPathComponent("Contents/Info.plist")
        guard path.hasSuffix(".app"), let info = NSDictionary(contentsOfFile: plist),
              let values = info[marker] as? [String: Any], let id = values[Key.archiveID] as? String else { return nil }
        return Target(archiveID: id, archivePath: values[Key.archivePath] as? String,
                      bundleIdentifier: values[Key.bundleIdentifier] as? String)
    }

    public static func isShortcut(_ path: String) -> Bool {
        target(at: path) != nil
    }

    /// Builds a shortcut for the app at `appPath` in a temporary folder on the same volume.
    /// `install` puts it in place. Its icon is made from `picture`, the one the archive keeps,
    /// or failing that the app's own icon, if it's still at `appPath`.
    static func build(appPath: String, name: String, bundleIdentifier: String?, archiveID: String, archivePath: String,
                      picture: URL?, launcher: URL) throws -> URL {
        let appURL = URL(fileURLWithPath: appPath)
        // On the same volume as the app's folder, or the nearest folder above it that exists.
        var near = appURL.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: near.path), near.path != "/" { near.deleteLastPathComponent() }
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: near, create: true)
        let bundle = folder.appendingPathComponent(appURL.lastPathComponent)
        do {
            let contents = bundle.appendingPathComponent("Contents")
            let macOS = contents.appendingPathComponent("MacOS")
            let resources = contents.appendingPathComponent("Resources")
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: launcher, to: macOS.appendingPathComponent(executableName))

            var info: [String: Any] = [
                "CFBundleName": name,
                "CFBundleDisplayName": name,
                "CFBundleIdentifier": identifierPrefix + identifierPart(bundleIdentifier ?? name),
                "CFBundleExecutable": executableName,
                "CFBundlePackageType": "APPL",
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "CFBundleGetInfoString": "Archived by App Archiver. Open it to restore \(name).",
                "LSMinimumSystemVersion": "14.0",
                // No Dock icon of its own: it opens App Archiver and quits.
                "LSUIElement": true,
                marker: [Key.archiveID: archiveID, Key.archivePath: archivePath,
                         Key.bundleIdentifier: bundleIdentifier].compactMapValues { $0 },
            ]
            if let icon = archivedLook(of: sourceIcon(picture: picture, appPath: appPath)),
               writeICNS(icon, to: resources.appendingPathComponent("AppIcon.icns")) {
                info["CFBundleIconFile"] = "AppIcon.icns"
            }
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            try sign(bundle)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return bundle
    }

    /// Copies of the app with this bundle ID that macOS knows about, such as one moved to another
    /// folder. Not ones in the Trash, nor shortcuts.
    public static func installedCopies(of bundleIdentifier: String) -> [String] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleIdentifier).map(\.path)
            .filter { !$0.contains("/.Trash/") && !$0.contains("/.Trashes/") && !isShortcut($0) && Paths.exists($0) }
    }

    /// Leaves a shortcut for an archive whose app isn't on this Mac, at the app's old path. Its
    /// icon comes from the picture the library keeps, since the app's own icon files are gone.
    /// With `replacing`, a shortcut already there is replaced, such as one made by an older App Archiver.
    public static func leave(for info: ArchiveInfo, archivePath: String, launcher: URL? = nil, replacing: Bool = false) throws {
        guard let kind = Profile.Kind(rawValue: info.item.kind), suits(profile: info.item.profile, kind: kind, path: info.item.path) else {
            throw ArchiverError("Only apps get shortcuts.")
        }
        guard let launcher = launcher ?? defaultLauncher else { throw ArchiverError("The shortcut program is missing from App Archiver.") }
        let existing = replacing && isShortcut(info.item.path)
        guard existing || !Paths.exists(info.item.path) else { throw ArchiverError("Something is already at \(info.item.path).") }
        // A folder the restore puts back would exist because of the shortcut, and stop the restore.
        guard info.roots.contains(info.item.path), !info.roots.contains(where: { $0 != info.item.path && Paths.isInside(info.item.path, $0) }) else {
            throw ArchiverError("The archive puts back a folder the app is in, so a shortcut there would stop the restore.")
        }
        let built = try build(appPath: info.item.path, name: info.item.name, bundleIdentifier: info.item.bundleIdentifier,
                              archiveID: info.id, archivePath: archivePath, picture: Library.iconURL(for: info), launcher: launcher)
        guard existing else {
            try install(built, at: info.item.path)
            return
        }
        let old = try moveAside(info.item.path)
        do {
            try install(built, at: info.item.path)
        } catch {
            try? FileManager.default.moveItem(atPath: old, toPath: info.item.path)
            throw error
        }
        try? FileManager.default.removeItem(atPath: old)
    }

    /// Moves a built shortcut to `path`, where nothing may be. With the user's own rights: the
    /// helper only puts back files a restore unpacked.
    static func install(_ built: URL, at path: String) throws {
        defer { try? FileManager.default.removeItem(at: built.deletingLastPathComponent()) }
        guard !Paths.exists(path) else { throw ArchiverError("\(path) already exists.") }
        do {
            // The folder the app was in may have gone with it. A restore would make it again too.
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: built.path, toPath: path)
        } catch {
            throw ArchiverError("App Archiver can't write to \((path as NSString).deletingLastPathComponent): \(error.localizedDescription)")
        }
        LSRegisterURL(URL(fileURLWithPath: path) as CFURL, true)
    }

    /// Removes the shortcut at `path`. It's App Archiver's own, so it doesn't go to the Trash.
    public static func remove(at path: String) throws {
        guard isShortcut(path) else { throw ArchiverError("\(path) isn't an App Archiver shortcut.") }
        try FileManager.default.removeItem(atPath: path)
    }

    /// Renames the shortcut at `path` aside, so a restore can put the app there. Returns where it went.
    static func moveAside(_ path: String) throws -> String {
        let aside = ((path as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".apparchiver-shortcut-\(UUID().uuidString)")
        try FileManager.default.moveItem(atPath: path, toPath: aside)
        return aside
    }

    // MARK: Parts

    /// Keeps letters, digits, dots and hyphens, which is what a bundle identifier allows.
    static func identifierPart(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        let kept = String(text.unicodeScalars.map { allowed.contains($0) && $0.isASCII ? Character($0) : "-" })
        return kept.isEmpty ? "app" : kept
    }

    static func sourceIcon(picture: URL?, appPath: String) -> CGImage? {
        if let picture, let source = CGImageSourceCreateWithURL(picture as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return image
        }
        let icon = Paths.exists(appPath) ? NSWorkspace.shared.icon(forFile: appPath) : NSWorkspace.shared.icon(for: .application)
        var rect = NSRect(x: 0, y: 0, width: 1024, height: 1024)
        return icon.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// The app's icon in gray with less contrast, and an archive box badge in the corner, so it's
    /// clear the app isn't on this Mac. macOS 26 shrinks an icon into a dark frame when any of it
    /// is see-through or it leaves the rounded square, so the icon stays opaque and the badge
    /// stays inside the square's margin.
    static func archivedLook(of icon: CGImage?, size: Int = 1024) -> CGImage? {
        guard let icon, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = CGFloat(size)
        let all = CGRect(x: 0, y: 0, width: side, height: side)
        let gray = CIImage(cgImage: icon).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        guard let grayIcon = CIContext().createCGImage(gray, from: gray.extent) else { return nil }
        context.interpolationQuality = .high
        context.draw(grayIcon, in: all)
        // Toward mid gray, only where the icon is: dark icons lighten and light ones darken.
        context.setBlendMode(.sourceAtop)
        context.setFillColor(CGColor(gray: 0.5, alpha: fade))
        context.fill(all)
        context.setBlendMode(.normal)

        // No shadow: one falling outside the rounded square would get the icon framed too.
        let badge = badgeRect(side: side)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillEllipse(in: badge)
        context.setFillColor(CGColor(srgbRed: 0.36, green: 0.36, blue: 0.40, alpha: 1))
        context.fillEllipse(in: badge.insetBy(dx: badge.width * 0.065, dy: badge.width * 0.065))

        let configuration = NSImage.SymbolConfiguration(pointSize: badge.width * 0.42, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let symbol = NSImage(systemSymbolName: "archivebox.fill", accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            let size = symbol.size
            symbol.draw(in: NSRect(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2, width: size.width, height: size.height))
            NSGraphicsContext.restoreGraphicsState()
        }
        return context.makeImage()
    }

    /// How far the icon moves toward mid gray.
    static let fade: CGFloat = 0.3

    /// The badge's place, in the bottom right corner of the rounded square, which macOS app icons
    /// draw 100 of 1024 points in from each edge, with corners of about 185. Set in further, so the
    /// circle stays clear of the corner's curve, also when macOS 26 enlarges the square to fill the
    /// icon. Core Graphics counts up from the bottom.
    static func badgeRect(side: CGFloat) -> CGRect {
        let inset = side * 140 / 1024
        let diameter = side * 0.30
        return CGRect(x: side - inset - diameter, y: inset, width: diameter, height: diameter)
    }

    /// ImageIO won't write an icns from one picture alone, so this writes the sizes macOS uses.
    static func writeICNS(_ image: CGImage, to url: URL) -> Bool {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let sizes = [16, 32, 64, 128, 256, 512, 1024].filter { $0 <= max(image.width, 16) }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, sizes.count, nil) else { return false }
        for size in sizes {
            guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            guard let scaled = context.makeImage() else { return false }
            CGImageDestinationAddImage(destination, scaled, nil)
        }
        return CGImageDestinationFinalize(destination)
    }

    /// Signs the shortcut ad hoc. Macs with Apple silicon only run signed code, and copying the
    /// launcher into a new bundle with its own Info.plist needs a new signature.
    static func sign(_ bundle: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", bundle.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ArchiverError("Signing the shortcut failed: \(String(decoding: message, as: UTF8.self))")
        }
    }
}
