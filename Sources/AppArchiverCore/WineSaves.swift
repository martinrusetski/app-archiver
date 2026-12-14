import Foundation

/// Finds game saves a Wine app or bottle keeps outside itself. Wine links Windows folders such
/// as My Documents to folders in the home folder, so a game that saves in "My Documents\My Games"
/// writes to ~/Documents/My Games. These are offered as folders to archive with the item.
public enum WineSaves {
    /// The Wine prefix of an item: a bottle is one, and a Wine app keeps one in its bundle.
    public static func prefix(of item: Item) -> String? {
        [item.path, (item.path as NSString).appendingPathComponent("Contents/SharedSupport/prefix")]
            .first { isFolder(($0 as NSString).appendingPathComponent("dosdevices")) }
    }

    /// Folders in the home folder that the item's Windows folders link to, with the Windows
    /// folder's name. Both the links in the prefix and those a Wine app's Info.plist says it makes
    /// when it starts.
    static func linkedFolders(of item: Item, prefix: String, home: String) -> [String: String] {
        var linked: [String: String] = [:]
        let users = (prefix as NSString).appendingPathComponent("drive_c/users")
        for user in (try? FileManager.default.contentsOfDirectory(atPath: users)) ?? [] {
            let folder = (users as NSString).appendingPathComponent(user)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                let path = (folder as NSString).appendingPathComponent(name)
                guard let target = Planner.resolvedLinkTarget(path), target != home,
                      Paths.isInside(target, home), isFolder(target) else { continue }
                linked[target] = name
            }
        }
        for (name, target) in plistLinks(of: item, home: home) where target != home && isFolder(target) {
            linked[target] = linked[target] ?? name
        }
        return linked
    }

    /// The links a Wine app's Info.plist asks for, such as `Symlink My Documents = $HOME/Documents`,
    /// by Windows folder name. None when its `Symlinks In User Folder` setting is off.
    static func plistLinks(of item: Item, home: String) -> [(name: String, target: String)] {
        guard let rule = item.profile.plistLinkWarning,
              let info = NSDictionary(contentsOfFile: (item.path as NSString).appendingPathComponent("Contents/Info.plist"))
        else { return [] }
        if let key = rule.enabledKey, let value = info[key] {
            let on = (value as? Bool) ?? (value as? NSNumber)?.boolValue
                ?? ((value as? String).map { !["false", "0", "no", ""].contains($0.lowercased()) } ?? true)
            if !on { return [] }
        }
        var links: [(String, String)] = []
        for case let (key as String, value as String) in info where key.hasPrefix(rule.keyPrefix) && !value.isEmpty {
            let target = Paths.normalize(value.replacingOccurrences(of: "$HOME", with: home))
            links.append((String(key.dropFirst(rule.keyPrefix.count)), target))
        }
        return links.sorted { $0.0 < $1.0 }
    }

    /// Names a game's save folder might have, reduced to lowercase letters and digits. `sure` are
    /// the item's own name, the program it starts and the folder it's installed in. `guesses` are
    /// the folders the game made in drive_c and AppData, often named after its developer.
    static func names(of item: Item, prefix: String) -> (sure: Set<String>, guesses: Set<String>) {
        var sure: Set<String> = [key(item.name)]
        let info = NSDictionary(contentsOfFile: (item.path as NSString).appendingPathComponent("Contents/Info.plist"))
        if let program = info?["Program Name and Path"] as? String, !program.isEmpty {
            let parts = program.split(separator: "/").map(String.init)
            sure.insert(key((parts.last.map { ($0 as NSString).deletingPathExtension }) ?? ""))
            if parts.count > 1 { sure.insert(key(parts[parts.count - 2])) }
        }
        let driveC = (prefix as NSString).appendingPathComponent("drive_c")
        var guesses: Set<String> = []
        func children(_ path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
                .filter { isFolder((path as NSString).appendingPathComponent($0)) }
        }
        for name in children(driveC) where !standardDriveFolders.contains(name.lowercased()) {
            guesses.insert(key(name))
            children((driveC as NSString).appendingPathComponent(name)).forEach { guesses.insert(key($0)) }
        }
        for programs in ["Program Files", "Program Files (x86)"] {
            children((driveC as NSString).appendingPathComponent(programs)).forEach { guesses.insert(key($0)) }
        }
        let users = (driveC as NSString).appendingPathComponent("users")
        for user in children(users) {
            for appData in ["AppData/Local", "AppData/LocalLow", "AppData/Roaming"] {
                children("\(users)/\(user)/\(appData)").forEach { guesses.insert(key($0)) }
            }
        }
        let generic = Set(genericNames.map(key))
        sure = sure.filter { $0.count >= 4 && !generic.contains($0) }
        guesses = guesses.filter { $0.count >= 4 && !generic.contains($0) }.subtracting(sure)
        return (sure, guesses)
    }

    /// Folders in the linked home folders, or in "My Games" in them, named after the game.
    public static func candidates(for item: Item, home: String) -> [Candidate] {
        guard let prefix = prefix(of: item) else { return [] }
        let linked = linkedFolders(of: item, prefix: prefix, home: home)
        guard !linked.isEmpty else { return [] }
        let (sure, guesses) = names(of: item, prefix: prefix)
        var found: [Candidate] = []
        for (target, windowsName) in linked.sorted(by: { $0.key < $1.key }) {
            for folder in [target, (target as NSString).appendingPathComponent("My Games")] where isFolder(folder) {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                    let path = (folder as NSString).appendingPathComponent(name)
                    let k = key(name)
                    guard isFolder(path), sure.contains(k) || guesses.contains(k),
                          !found.contains(where: { $0.path == path }) else { continue }
                    let place = (target as NSString).lastPathComponent
                    let reason = sure.contains(k)
                        ? "Named after the game, in \(place), which its \(windowsName) folder links to"
                        : "Named like a folder the game made, in \(place), which its \(windowsName) folder links to"
                    found.append(Candidate(path: path, category: .data, isConfident: sure.contains(k), reason: reason))
                }
            }
        }
        return found
    }

    /// Lowercase letters and digits only, so "Dread Delusion" matches "DreadDelusion".
    static func key(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static func isFolder(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Folders every Wine prefix has in drive_c.
    static let standardDriveFolders: Set<String> = ["program files", "program files (x86)", "programdata", "users", "windows"]

    /// Folders Wine, Windows and common runtimes make, which say nothing about the game.
    static let genericNames = [
        "Microsoft", "Temp", "Programs", "Common Files", "Internet Explorer", "Windows Media Player",
        "Windows NT", "Windows", "Unity", "wine_gecko", "Wine", "CrossOver", "Steam", "My Games", "Games",
        "Saved Games", "Documents", "Packages", "Mozilla", "Google", "NVIDIA", "Epic Games", "EpicGamesLauncher",
        "UnrealEngine", "CEF", "D3DSCache", "Apple", "Apple Computer", "Goldberg SteamEmu Saves",
    ]
}
