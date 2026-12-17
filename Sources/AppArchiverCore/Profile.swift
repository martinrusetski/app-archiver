import Foundation
import Security

/// Describes where an app family keeps its files. Profiles are JSON files in the Profiles folder.
public struct Profile: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// The item is an .app bundle.
        case appBundle
        /// The item is a plain folder, such as a CrossOver bottle.
        case directory
    }

    public struct Match: Codable, Sendable, Equatable {
        /// Paths, relative to the item, that must all exist.
        public var requiredPaths: [String]
    }

    /// Warn about Info.plist keys that link Wine folders to the real home folder.
    public struct PlistLinkWarning: Codable, Sendable, Equatable {
        public var keyPrefix: String
        public var message: String
        /// An Info.plist key that turns the links off when it's false, such as `Symlinks In User Folder`.
        public var enabledKey: String?
    }

    public var id: String
    public var displayName: String
    public var kind: Kind
    /// Folders to search for items. Supports {home}.
    public var searchRoots: [String]
    /// How many folder levels below a search root items may be.
    public var searchDepth: Int
    public var match: Match
    /// Paths in the path set. They must exist. Supports {item}, {name}, {home}, {bundleID}.
    public var include: [String]
    /// Paths added to the path set only if they exist.
    public var optionalInclude: [String]?
    /// Symlinks whose path contains one of these strings are expected to point outside the item.
    public var expectedExternalLinks: [String]?
    public var plistLinkWarning: PlistLinkWarning?
    public var warnings: [String]?
    public var postRestore: [String]?
    /// Used only for items no other profile matches, such as ordinary apps.
    public var fallback: Bool?
    /// Look in the Library folders for the item's settings, data and caches.
    public var discovery: Bool?
    /// Name items after the app's display name rather than the bundle's file name, for bundles
    /// named after their bundle ID, such as PlayCover's.
    public var nameFromBundle: Bool?
    /// Look for game saves in the home folders the item's Wine prefix links to.
    public var wineSaves: Bool?
}

/// One thing the user can archive.
public struct Item: Codable, Sendable, Equatable {
    public var name: String
    /// The main path: the .app bundle or the bottle folder.
    public var path: String
    public var profile: Profile
    public var bundleIdentifier: String?
    public var version: String?
    /// The developer's team ID from the code signature. Apps from one developer share folders named after it.
    public var teamIdentifier: String?
    /// Other names the app's folders might use: the bundle name and display name.
    public var otherNames: [String] = []
    /// The executable's name. Forks of an app often keep it, so a folder named after it is only a guess.
    public var executableName: String?
    /// The game's ID in Steam, for Steam games.
    public var appID: String?
}

public struct ProfileEngine: Sendable {
    /// Profiles in matching order. Fallback profiles come last.
    public var profiles: [Profile]
    public var home: String
    /// The system Library folder. Tests replace it.
    public var systemLibrary: String
    /// Replaces each profile's search roots. Tests use this.
    public var searchRootsOverride: [String: [String]]
    /// Installer receipts, and the volume they describe. Tests replace them.
    public var receiptsFolder: String
    public var receiptsRoot: String
    /// Rules for big apps, such as Adobe's. Nil loads the built-in ones.
    public var families: [Family]

    public init(profiles: [Profile], home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                systemLibrary: String = "/Library", searchRootsOverride: [String: [String]] = [:],
                receiptsFolder: String = "/var/db/receipts", receiptsRoot: String = "/", families: [Family]? = nil) {
        self.families = families ?? ((try? Family.bundled()) ?? [])
        self.profiles = profiles.filter { $0.fallback != true } + profiles.filter { $0.fallback == true }
        self.home = home
        self.systemLibrary = systemLibrary
        self.searchRootsOverride = searchRootsOverride
        self.receiptsFolder = receiptsFolder
        self.receiptsRoot = receiptsRoot
    }

    public static func bundledProfiles() throws -> [Profile] {
        guard let folder = Bundle.module.url(forResource: "Profiles", withExtension: nil) else {
            throw ArchiverError("The built-in profiles are missing from the app bundle.")
        }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try files.map { url in
            do {
                return try JSONDecoder().decode(Profile.self, from: Data(contentsOf: url))
            } catch {
                throw ArchiverError("Profile \(url.lastPathComponent) is invalid: \(error)")
            }
        }
    }

    func expand(_ pattern: String, item: String? = nil, name: String? = nil, bundleID: String? = nil, appID: String? = nil) -> String {
        var result = pattern.replacingOccurrences(of: "{home}", with: home)
        if let appID { result = result.replacingOccurrences(of: "{appID}", with: appID) }
        if let item { result = result.replacingOccurrences(of: "{item}", with: item) }
        if let name { result = result.replacingOccurrences(of: "{name}", with: name) }
        if let bundleID { result = result.replacingOccurrences(of: "{bundleID}", with: bundleID) }
        return Paths.normalize(result)
    }

    /// The pattern's path for the item, or nil when the item lacks a value the pattern uses.
    func expand(_ pattern: String, for item: Item) -> String? {
        if pattern.contains("{bundleID}"), item.bundleIdentifier == nil { return nil }
        if pattern.contains("{appID}"), item.appID == nil { return nil }
        return expand(pattern, item: item.path, name: item.name, bundleID: item.bundleIdentifier, appID: item.appID)
    }

    /// Finds every item that a profile matches, in each profile's search roots.
    public func scan() -> [Item] {
        var items: [Item] = []
        for profile in profiles {
            for root in searchRoots(of: profile) {
                collect(in: root, depth: profile.searchDepth, profile: profile, into: &items)
            }
        }
        var seen = Set<String>()
        items = items.filter { seen.insert($0.path).inserted }
        // Companion apps in another app's install folder are part of that app.
        let folders = items.filter { $0.profile.discovery == true }.compactMap { item in
            Planner.installFolder(of: item).map { (folder: $0, app: item.path) }
        }
        // Launchers of a CrossOver bottle are part of the bottle.
        let bottles = Set(items.filter { $0.profile.id == "crossover" }.map(\.name))
        return items.filter { item in !folders.contains { $0.app != item.path && Paths.isInside(item.path, $0.folder) } }
            .filter { item in
                item.profile.discovery != true || bottles.isEmpty
                    || Self.bottleLaunched(by: item.path).map { !bottles.contains($0) } ?? true
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The folders a profile's items are in.
    func searchRoots(of profile: Profile) -> [String] {
        if let roots = searchRootsOverride[profile.id] { return roots }
        // Steam's other library folders, such as one on an external drive.
        if profile.id == "steam" {
            return Steam.libraries(home: home).map { ($0 as NSString).appendingPathComponent("common") }
        }
        return profile.searchRoots.map { expand($0) }
    }

    /// Every folder items are found in, with how many levels below it they may be.
    public var watchedFolders: [String: Int] {
        var folders: [String: Int] = [:]
        for profile in profiles {
            for root in searchRoots(of: profile) { folders[root] = max(folders[root] ?? 0, profile.searchDepth) }
        }
        return folders
    }

    private func collect(in folder: String, depth: Int, profile: Profile, into items: inout [Item]) {
        guard depth > 0,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return }
        for name in names where !name.hasPrefix(".") {
            let path = (folder as NSString).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
                  !isSymlink(path) else { continue }
            if let item = item(at: path, profile: profile) {
                items.append(item)
            } else if !Self.isBundle(name) {
                collect(in: path, depth: depth - 1, profile: profile, into: &items)
            }
        }
    }

    /// Apps, plug-ins and the like. Apps found inside them belong to them.
    static func isBundle(_ name: String) -> Bool {
        ["app", "bundle", "framework", "plugin", "appex", "kext", "xpc"].contains((name as NSString).pathExtension.lowercased())
    }

    private func isSymlink(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    /// The item at `path` if one of the profiles matches it.
    public func item(at path: String) -> Item? {
        let standardized = Paths.normalize(path)
        for profile in profiles {
            if let item = item(at: standardized, profile: profile) { return item }
        }
        return nil
    }

    func item(at path: String, profile: Profile) -> Item? {
        if profile.kind == .appBundle, !path.hasSuffix(".app") { return nil }
        for required in profile.match.requiredPaths {
            if !FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(required)) {
                return nil
            }
        }
        // Apps on the read-only system volume, such as Safari, are part of macOS.
        if profile.discovery == true, Self.isOnReadOnlyVolume(path) { return nil }
        var name = (path as NSString).lastPathComponent
        var bundleIdentifier: String?
        var version: String?
        var otherNames: [String] = []
        var executableName: String?
        if profile.kind == .appBundle {
            name = (name as NSString).deletingPathExtension
            // iOS apps, such as those PlayCover runs, keep Info.plist at the top of the bundle.
            let infoPath = ["Contents/Info.plist", "Info.plist"].map { (path as NSString).appendingPathComponent($0) }
                .first { FileManager.default.fileExists(atPath: $0) }
            if let infoPath, let info = NSDictionary(contentsOfFile: infoPath) {
                // A shortcut App Archiver left for an archived app, not an app.
                if info[Shortcut.marker] != nil { return nil }
                bundleIdentifier = info["CFBundleIdentifier"] as? String
                version = (info["CFBundleShortVersionString"] as? String) ?? (info["CFBundleVersion"] as? String)
                otherNames = ["CFBundleName", "CFBundleDisplayName"]
                    .compactMap { info[$0] as? String }
                    .filter { $0.caseInsensitiveCompare(name) != .orderedSame }
                executableName = info["CFBundleExecutable"] as? String
                if profile.nameFromBundle == true,
                   let bundleName = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String),
                   !bundleName.isEmpty {
                    otherNames.append(name)
                    name = bundleName
                    otherNames.removeAll { $0.caseInsensitiveCompare(bundleName) == .orderedSame }
                }
            }
        }
        var item = Item(name: name, path: path, profile: profile, bundleIdentifier: bundleIdentifier, version: version)
        item.otherNames = Array(Set(otherNames)).sorted()
        item.executableName = executableName
        if profile.id == "steam" { return steamGame(item) }
        if profile.discovery == true { item.teamIdentifier = Self.teamIdentifier(of: path) }
        return item
    }

    static func isOnReadOnlyVolume(_ path: String) -> Bool {
        var fs = statfs()
        return statfs(path, &fs) == 0 && fs.f_flags & UInt32(MNT_RDONLY) != 0
    }

    /// The team ID in the app's code signature, or nil for unsigned and ad-hoc signed apps.
    /// Team IDs already read, by app path, with what the app's files looked like then.
    private static let teamCache = TeamCache()

    final class TeamCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (stamp: [Int64], team: String?)] = [:]

        func team(at path: String, stamp: [Int64], read: () -> String?) -> String? {
            lock.lock()
            if let entry = entries[path], entry.stamp == stamp { lock.unlock(); return entry.team }
            lock.unlock()
            let team = read()
            lock.lock()
            entries[path] = (stamp, team)
            lock.unlock()
            return team
        }
    }

    /// The developer's team ID from the app's code signature. Reading a signature takes a few
    /// milliseconds, so it's read again only when the bundle, its Info.plist or its executables
    /// folder changes, as they do when the app is replaced or updated.
    static func teamIdentifier(of path: String) -> String? {
        var stamp: [Int64] = []
        for part in ["", "/Contents/Info.plist", "/Contents/MacOS"] {
            var st = stat()
            guard stat(path + part, &st) == 0 else { stamp += [0, 0, 0]; continue }
            stamp += [Int64(bitPattern: st.st_ino), Int64(st.st_mtimespec.tv_sec), Int64(st.st_mtimespec.tv_nsec)]
        }
        return teamCache.team(at: path, stamp: stamp) { readTeamIdentifier(of: path) }
    }

    static func readTeamIdentifier(of path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Absolute paths that make up the item, without paths nested inside other paths.
    public func roots(for item: Item, extraPaths: [String] = []) throws -> [String] {
        var roots: [String] = []
        for pattern in item.profile.include {
            guard let path = expand(pattern, for: item) else {
                throw ArchiverError("\(item.name): \(pattern) needs the app's bundle ID, and it has none.")
            }
            guard Paths.exists(path) else {
                throw ArchiverError("\(item.name): expected \(path) to exist, but it doesn't.")
            }
            roots.append(path)
        }
        for pattern in item.profile.optionalInclude ?? [] {
            if let path = expand(pattern, for: item), Paths.exists(path) { roots.append(path) }
        }
        roots += try checkedExtraPaths(extraPaths)
        return Self.removingNested(roots)
    }

    func checkedExtraPaths(_ extraPaths: [String]) throws -> [String] {
        try extraPaths.map { extra in
            let path = Paths.normalize(extra)
            guard path.hasPrefix("/") else { throw ArchiverError("Use an absolute path for \(extra).") }
            guard Paths.exists(path) else { throw ArchiverError("\(path) doesn't exist.") }
            return path
        }
    }

    static func removingNested(_ paths: [String]) -> [String] {
        let sorted = Array(Set(paths)).sorted()
        var result: [String] = []
        for path in sorted where !result.contains(where: { Paths.isInside(path, $0) }) {
            result.append(path)
        }
        return result
    }
}
