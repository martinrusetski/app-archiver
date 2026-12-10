import Foundation

/// Steam keeps each game in steamapps/common/<install folder> of a library folder, with
/// steamapps/appmanifest_<app ID>.acf telling Steam it's installed. A library folder can be on
/// another drive; libraryfolders.vdf lists them all.
public enum Steam {
    public struct Manifest: Sendable, Equatable {
        public var appID: String
        public var name: String
        public var installDir: String
        /// When the game was last played through Steam. Nil if never, or if Steam doesn't say.
        public var lastPlayed: Date?
    }

    /// Folders in steamapps/common that are Steam's own, not games.
    static let notGames: Set<String> = ["Steam Controller Configs", "Steamworks Shared"]

    /// The steamapps folder of each library Steam knows, the default one first.
    public static func libraries(home: String) -> [String] {
        let main = (home as NSString).appendingPathComponent("Library/Application Support/Steam/steamapps")
        var libraries = [main]
        let vdf = (main as NSString).appendingPathComponent("libraryfolders.vdf")
        if let text = try? String(contentsOfFile: vdf, encoding: .utf8) {
            for (key, value) in pairs(in: text) where key == "path" {
                let steamapps = Paths.normalize(value + "/steamapps")
                if !libraries.contains(steamapps) { libraries.append(steamapps) }
            }
        }
        return libraries
    }

    /// The manifest of the game installed at `path`, a folder in steamapps/common.
    public static func manifest(forGameAt path: String) -> Manifest? {
        let common = (path as NSString).deletingLastPathComponent
        guard (common as NSString).lastPathComponent == "common" else { return nil }
        let steamapps = (common as NSString).deletingLastPathComponent
        let folder = (path as NSString).lastPathComponent
        return manifests(in: steamapps).first { $0.installDir == folder }
    }

    static func manifests(in steamapps: String) -> [Manifest] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: steamapps)) ?? []
        return names.filter { $0.hasPrefix("appmanifest_") && $0.hasSuffix(".acf") }.sorted().compactMap { name in
            guard let text = try? String(contentsOfFile: (steamapps as NSString).appendingPathComponent(name), encoding: .utf8)
            else { return nil }
            return manifest(from: text)
        }
    }

    static func manifest(from text: String) -> Manifest? {
        var values: [String: String] = [:]
        // The AppState block's own keys come before its nested blocks, and nested keys don't repeat them.
        for (key, value) in pairs(in: text) where values[key] == nil { values[key] = value }
        guard let appID = values["appid"], let installDir = values["installdir"] else { return nil }
        let played = values["LastPlayed"].flatMap(TimeInterval.init).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        return Manifest(appID: appID, name: values["name"] ?? installDir, installDir: installDir, lastPlayed: played)
    }

    /// Every "key" "value" pair in a Valve KeyValues file, in order, at any depth.
    static func pairs(in text: String) -> [(String, String)] {
        var tokens: [String?] = []  // nil stands for a brace
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "\"" {
                var value = ""
                index = text.index(after: index)
                while index < text.endIndex, text[index] != "\"" {
                    if text[index] == "\\", text.index(after: index) < text.endIndex {
                        index = text.index(after: index)
                    }
                    value.append(text[index])
                    index = text.index(after: index)
                }
                tokens.append(value)
            } else if character == "{" || character == "}" {
                tokens.append(nil)
            }
            if index < text.endIndex { index = text.index(after: index) }
        }
        var pairs: [(String, String)] = []
        var position = 0
        while position + 1 < tokens.count {
            if let key = tokens[position], let value = tokens[position + 1] {
                pairs.append((key, value))
                position += 2
            } else {
                position += 1
            }
        }
        return pairs
    }

    /// The game's app, at the top of its folder or one level down. Nil for a game without one,
    /// such as a folder Steam left behind with only saves in it.
    public static func mainApp(in game: String) -> String? {
        func apps(in folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".app") }.sorted()
                .map { (folder as NSString).appendingPathComponent($0) }
        }
        if let app = apps(in: game).first { return app }
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: game)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        for name in folders where !ProfileEngine.isBundle(name) {
            if let app = apps(in: (game as NSString).appendingPathComponent(name)).first { return app }
        }
        return nil
    }
}

extension ProfileEngine {
    /// Fills in what a Steam game's folder doesn't say: its name and app ID from Steam's manifest,
    /// and its bundle ID from the app inside, which finds the settings and saves it keeps in the
    /// Library. Nil for Steam's own folders and empty ones.
    func steamGame(_ item: Item) -> Item? {
        let folder = (item.path as NSString).lastPathComponent
        let common = (item.path as NSString).deletingLastPathComponent
        guard (common as NSString).lastPathComponent == "common",
              ((common as NSString).deletingLastPathComponent as NSString).lastPathComponent == "steamapps",
              !Steam.notGames.contains(folder),
              let contents = try? FileManager.default.contentsOfDirectory(atPath: item.path),
              contents.contains(where: { !$0.hasPrefix(".") }) else { return nil }
        var game = item
        var names = [folder]
        if let manifest = Steam.manifest(forGameAt: item.path) {
            game.name = manifest.name
            game.appID = manifest.appID
        }
        if let app = Steam.mainApp(in: item.path),
           let info = NSDictionary(contentsOfFile: (app as NSString).appendingPathComponent("Contents/Info.plist")) {
            game.bundleIdentifier = info["CFBundleIdentifier"] as? String
            game.version = (info["CFBundleShortVersionString"] as? String) ?? (info["CFBundleVersion"] as? String)
            game.executableName = info["CFBundleExecutable"] as? String
            game.teamIdentifier = Self.teamIdentifier(of: app)
            names.append(((app as NSString).lastPathComponent as NSString).deletingPathExtension)
            names += ["CFBundleName", "CFBundleDisplayName"].compactMap { info[$0] as? String }
        }
        game.otherNames = Array(Set(names.filter { $0.caseInsensitiveCompare(game.name) != .orderedSame })).sorted()
        return game
    }
}
