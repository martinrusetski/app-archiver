import Foundation

/// A path that might belong to an item, found by a profile or by searching the Library folders.
public struct Candidate: Codable, Sendable, Equatable, Hashable {
    public enum Category: String, Sendable, Codable, CaseIterable {
        /// The app bundle, wrapper or bottle itself.
        case app
        /// Settings, saved state and app data.
        case data
        /// Caches and logs. The app rebuilds them.
        case caches
        /// Under /Library and other system folders. Deleting and restoring them needs App Archiver's helper.
        case system
    }

    public var path: String
    public var category: Category
    /// Matched by bundle ID, team ID or the app's exact name. Other matches are guesses.
    public var isConfident: Bool
    /// Why it matched, for the review screen.
    public var reason: String

    /// Archived unless the user unticks it. Caches and guesses start unticked.
    public var includedByDefault: Bool {
        isConfident && category != .caches
    }

    /// The user can tick it.
    public var isSelectable: Bool { true }
}

/// Searches the user and system Library folders for paths named after an app.
public struct Discovery: Sendable {
    struct Folder: Sendable {
        var path: String
        var category: Candidate.Category
        /// Match entries named after the team ID, as in Group Containers.
        var byTeam = false
        /// Match entries named after the app.
        var byName = false
    }

    struct Entry: Sendable {
        var name: String
        var lower: String
    }

    let folders: [Folder]
    let userLibrary: String
    /// Entries of each folder, read once and sorted by lowercased name for prefix lookups.
    let listings: [String: [Entry]]
    /// Lowercased name to entries, per folder, for exact lookups.
    let byName: [String: [String: [Entry]]]
    /// Names reduced to lowercase letters and digits, to entries, per folder searched by name.
    /// Finds developer folders such as "MacNativeGames" from a bundle ID's "macnativegames".
    let byKey: [String: [String: [Entry]]]
    let launchAgents: [(plist: String, program: String)]
    let receipts: Receipts
    let families: [Family]
    let pattern: PathPattern
    /// Paths each family claims, by family ID.
    let claimed: [String: [String]]
    /// Folders outside the Library that may belong to an app.
    public let outside: OutsideFolders

    public init(home: String, systemLibrary: String = "/Library", receipts: String = "/var/db/receipts", receiptsRoot: String = "/",
                families: [Family] = []) {
        let user = (home as NSString).appendingPathComponent("Library")
        userLibrary = user
        outside = OutsideFolders(home: home)
        self.families = families
        let pattern = PathPattern(home: home, library: systemLibrary)
        self.pattern = pattern
        var claimed: [String: [String]] = [:]
        for family in families { claimed[family.id] = (family.claims ?? []).flatMap { pattern.expand($0, item: nil) } }
        self.claimed = claimed
        func u(_ name: String, _ category: Candidate.Category = .data, team: Bool = false, name byName: Bool = false) -> Folder {
            Folder(path: (user as NSString).appendingPathComponent(name), category: category, byTeam: team, byName: byName)
        }
        func s(_ name: String, _ category: Candidate.Category = .system, name byName: Bool = false) -> Folder {
            Folder(path: (systemLibrary as NSString).appendingPathComponent(name), category: category, byName: byName)
        }
        folders = [
            u("Application Support", name: true),
            u("Preferences", name: true),
            u("Preferences/ByHost"),
            u("Containers"),
            u("Group Containers", team: true),
            u("Application Scripts", team: true),
            u("Saved Application State"),
            u("HTTPStorages"),
            u("WebKit"),
            u("Cookies"),
            u("LaunchAgents"),
            u("Caches", .caches, name: true),
            u("Logs", .caches, name: true),
            s("Application Support", name: true),
            s("Preferences", name: true),
            s("Caches", .caches, name: true),
            s("Logs", .caches, name: true),
            s("LaunchAgents"),
            s("LaunchDaemons"),
            s("PrivilegedHelperTools"),
        ]
        var listings: [String: [Entry]] = [:]
        var byName: [String: [String: [Entry]]] = [:]
        var byKey: [String: [String: [Entry]]] = [:]
        for folder in folders {
            let entries = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .map { Entry(name: $0, lower: $0.lowercased()) }
                .sorted { $0.lower < $1.lower }
            listings[folder.path] = entries
            byName[folder.path] = Dictionary(grouping: entries, by: \.lower)
            if folder.byName { byKey[folder.path] = Dictionary(grouping: entries) { Self.key($0.name) } }
        }
        self.listings = listings
        self.byName = byName
        self.byKey = byKey

        var agents: [(String, String)] = []
        for folder in folders where folder.path.hasSuffix("/LaunchAgents") || folder.path.hasSuffix("/LaunchDaemons") {
            for name in (listings[folder.path] ?? []).map(\.name) where name.hasSuffix(".plist") {
                let plist = (folder.path as NSString).appendingPathComponent(name)
                if let program = Self.program(ofLaunchPlist: plist) { agents.append((plist, program)) }
            }
        }
        launchAgents = agents
        self.receipts = Receipts(folder: receipts, root: receiptsRoot)
    }

    func applyFamilies(to found: inout [String: Candidate], item: Item) {
        for family in families {
            var ruled = Set<String>()
            if family.contains(item) {
                let rules = (family.paths ?? []).map { ($0, true) } + (family.app(for: item)?.paths ?? []).map { ($0, false) }
                for (rule, shared) in rules {
                    let confident = rule.guess != true
                    for path in pattern.expand(rule.path, item: item) {
                        ruled.insert(path)
                        if let existing = found[path], existing.isConfident, !confident { continue }
                        let reason = rule.reason
                            ?? (shared ? "Shared by \(family.displayName) apps"
                                : confident ? "Where \(family.displayName) keeps this app's files"
                                : "Might belong to the app")
                        found[path] = Candidate(path: path, category: rule.category ?? category(of: path),
                                                isConfident: confident, reason: reason)
                    }
                }
                // Leave drops what the search found there, but not paths the family's rules name.
                for leave in family.leave ?? [] {
                    for path in pattern.expand(leave, item: item) {
                        found = found.filter { !Paths.isInside($0.key, path) || ruled.contains($0.key) }
                    }
                }
            }
            // Claimed paths belong to the family's apps whose rules list them, and to no other app.
            for claim in claimed[family.id] ?? [] {
                found = found.filter { !Paths.isInside($0.key, claim) || ruled.contains($0.key) }
            }
        }
    }

    func category(of path: String) -> Candidate.Category {
        if Paths.isInside(path, userLibrary) {
            let relative = path.dropFirst(userLibrary.count + 1)
            return relative.hasPrefix("Caches/") || relative.hasPrefix("Logs/") ? .caches : .data
        }
        let home = (userLibrary as NSString).deletingLastPathComponent
        return Paths.isInside(path, home) || Paths.isInside(path, "/Users/Shared") ? .data : .system
    }

    /// Warnings from the families `item` belongs to.
    public func warnings(for item: Item) -> [String] {
        families.filter { $0.contains(item) }.flatMap { ($0.warnings ?? []) + ($0.app(for: item)?.warnings ?? []) }
    }

    /// The name without a trailing year, as in "Adobe Photoshop 2026" or "Football Manager 2024".
    /// Other trailing numbers stay: "Portal 2" is not "Portal".
    static func withoutVersion(_ name: String) -> String {
        var words = name.split(separator: " ")
        while words.count > 1, let last = words.last, last.count == 4, last.allSatisfy(\.isNumber),
              last.hasPrefix("19") || last.hasPrefix("20") {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }

    static func program(ofLaunchPlist path: String) -> String? {
        guard let plist = NSDictionary(contentsOfFile: path) else { return nil }
        if let program = plist["Program"] as? String { return program }
        return (plist["ProgramArguments"] as? [String])?.first
    }

    /// The name in lowercase letters and digits only, so "Team Cherry" matches "teamcherry".
    static func key(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Entries of `folder` whose lowercased name starts with `prefix`.
    func entries(in folder: String, prefix: String) -> ArraySlice<Entry> {
        guard let entries = listings[folder], !prefix.isEmpty else { return [] }
        var low = 0, high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].lower < prefix { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < entries.count, entries[end].lower.hasPrefix(prefix) { end += 1 }
        return entries[low..<end]
    }

    /// Paths in the Library folders that belong to `item`, not counting the item itself.
    public func candidates(for item: Item) -> [Candidate] {
        guard item.profile.discovery == true else { return [] }
        let bundleID = item.bundleIdentifier?.lowercased()
        let names = Set(([item.name] + item.otherNames).map { $0.lowercased() }.filter { $0.count >= 3 })
        var guesses = Set<String>()
        if let last = item.bundleIdentifier?.split(separator: ".").last, last.count >= 4 { guesses.insert(last.lowercased()) }
        if let executable = item.executableName, executable.count >= 4 { guesses.insert(executable.lowercased()) }
        let squashed = item.name.lowercased().filter { $0 != " " && $0 != "-" }
        if squashed.count >= 4 { guesses.insert(squashed) }
        // "Adobe InDesign 2026" keeps its settings in "Adobe InDesign". Earlier and later versions
        // may use the same folder, so it's a guess.
        let unversioned = Self.withoutVersion(item.name).lowercased()
        if unversioned != item.name.lowercased(), unversioned.count >= 4 { guesses.insert(unversioned) }
        guesses.subtract(names)

        var found: [String: Candidate] = [:]
        func add(_ path: String, _ category: Candidate.Category, confident: Bool, reason: String) {
            if let existing = found[path], existing.isConfident || !confident { return }
            found[path] = Candidate(path: path, category: category, isConfident: confident, reason: reason)
        }
        func add(_ folder: Folder, _ entry: Entry, confident: Bool, reason: String) {
            add((folder.path as NSString).appendingPathComponent(entry.name), folder.category, confident: confident, reason: reason)
        }
        for folder in folders {
            if let bundleID, let original = item.bundleIdentifier {
                for entry in entries(in: folder.path, prefix: bundleID)
                where entry.lower == bundleID || [".", "-", "_"].contains(where: { entry.lower.hasPrefix(bundleID + $0) }) {
                    add(folder, entry, confident: true, reason: "Named after the bundle ID \(original)")
                }
                if folder.byTeam {
                    for entry in entries(in: folder.path, prefix: "group.\(bundleID)")
                    where entry.lower == "group.\(bundleID)" || entry.lower.hasPrefix("group.\(bundleID).") {
                        add(folder, entry, confident: true, reason: "App group of \(original)")
                    }
                }
            }
            if let team = item.teamIdentifier, folder.byTeam {
                for entry in entries(in: folder.path, prefix: team.lowercased() + ".") where entry.name.hasPrefix(team + ".") {
                    let suffix = entry.lower.dropFirst(team.count + 1)
                    if let bundleID, suffix == bundleID || suffix.hasPrefix(bundleID + ".") {
                        add(folder, entry, confident: true, reason: "App group of \(item.bundleIdentifier!)")
                    } else if suffix.split(separator: ".").count >= 3 {
                        // Named after another app from the same developer, such as Cardhop next to Fantastical.
                        add(folder, entry, confident: false, reason: "Belongs to another app from the same developer (team ID \(team)). Tick it if this app uses it too")
                    } else {
                        add(folder, entry, confident: true, reason: "Shared by apps from the developer with team ID \(team)")
                    }
                }
            }
            if folder.byName {
                for name in names { for entry in byName[folder.path]?[name] ?? [] {
                    add(folder, entry, confident: true, reason: "Named after the app")
                } }
                for guess in guesses { for entry in byName[folder.path]?[guess] ?? [] {
                    add(folder, entry, confident: false, reason: "Name matches the app")
                } }
            }
        }
        let taken = Set(found.values.filter(\.isConfident).map(\.path))
        for match in developerFolders(for: item, names: names, guesses: guesses, taken: taken) {
            add(match.path, match.category, confident: match.confident, reason: match.reason)
        }
        for receipt in receipts.candidates(for: item.path) where found[receipt.path]?.isConfident != true {
            let category: Candidate.Category = Paths.isInside(receipt.path, userLibrary) ? .data : .system
            let reason = receipt.isConfident
                ? "Installed with the app by the package \(receipt.package)"
                : "Installed by \(receipt.package), another package of the same product. Tick it if it belongs to the app"
            found[receipt.path] = Candidate(path: receipt.path, category: category, isConfident: receipt.isConfident, reason: reason)
        }
        for agent in launchAgents where found[agent.plist] == nil && Paths.isInside(agent.program, item.path) {
            let category: Candidate.Category = Paths.isInside(agent.plist, userLibrary) ? .data : .system
            found[agent.plist] = Candidate(path: agent.plist, category: category, isConfident: true,
                                           reason: "Starts a program inside the app")
        }
        applyFamilies(to: &found, item: item)
        // A guess above or inside a confident path adds nothing: "Adobe InDesign" next to
        // "Adobe InDesign/Version 21.0", or a package's subfolder of a folder already taken.
        let confident = found.values.filter(\.isConfident).map(\.path)
        found = found.filter { entry in
            entry.value.isConfident || !confident.contains { Paths.isInside($0, entry.key) || Paths.isInside(entry.key, $0) }
        }
        return found.values
            .filter { !Paths.isInside($0.path, item.path) && !Paths.isInside(item.path, $0.path) }
            .sorted { $0.path < $1.path }
    }
}

extension Discovery {
    /// Developers often keep each app's files in a folder of its own inside one named after the
    /// developer, as the middle of the bundle ID says: org.macnativegames.botw keeps them in
    /// "MacNativeGames/BotW", and Unity games in "<Company>/<Product>". A subfolder named after the
    /// app, or after the end of the bundle ID, is confident: together with the developer folder it
    /// spells out the bundle ID. One named after the executable is a guess. Apps in a family are
    /// left to the family's rules.
    fileprivate func developerFolders(
        for item: Item, names: Set<String>, guesses: Set<String>, taken: Set<String>
    ) -> [(path: String, category: Candidate.Category, confident: Bool, reason: String)] {
        // A family's rules know its developer folders better, such as Adobe's folders shared by versions.
        guard let original = item.bundleIdentifier, !families.contains(where: { $0.contains(item) }) else { return [] }
        let parts = original.split(separator: ".").map(String.init)
        guard parts.count >= 3 else { return [] }
        var matches: [(path: String, category: Candidate.Category, confident: Bool, reason: String)] = []
        let last = Self.key(parts[parts.count - 1])
        let confidentKeys = Set(names.map(Self.key) + (last.count >= 3 ? [last] : [])).filter { !$0.isEmpty }
        let guessKeys = Set(guesses.map(Self.key)).subtracting(confidentKeys).filter { $0.count >= 4 }
        for folder in folders where folder.byName {
            for developer in Set(parts.dropFirst().dropLast().map(Self.key)) where developer.count >= 3 {
                for entry in byKey[folder.path]?[developer] ?? [] {
                    let developerPath = (folder.path as NSString).appendingPathComponent(entry.name)
                    // Taken whole already, such as a folder named after the app that is also the developer's.
                    if taken.contains(developerPath) { continue }
                    let inside = ((try? FileManager.default.contentsOfDirectory(atPath: developerPath)) ?? []).filter { !$0.hasPrefix(".") }
                    for name in inside {
                        let path = (developerPath as NSString).appendingPathComponent(name)
                        let key = Self.key(name)
                        if confidentKeys.contains(key) {
                            matches.append((path, folder.category, true, "In \(entry.name), the developer's folder, named after the app"))
                        } else if guessKeys.contains(key) {
                            matches.append((path, folder.category, false, "In \(entry.name), the developer's folder. Name matches the app"))
                        }
                    }
                }
            }
        }
        return matches
    }
}

/// Which installed items use each discovered path, so shared paths aren't deleted while another item needs them.
public struct Ownership: Sendable {
    /// Path to the names of items that use it.
    let owners: [String: [(path: String, name: String)]]
    /// The paths in `owners`, sorted, so the ones inside a path are next to each other.
    let ownedPaths: [String]
    /// What discovery found for each item while this was built, so planning doesn't look again.
    let found: [String: (item: Item, candidates: [Candidate])]

    public init(items: [Item], discovery: Discovery) {
        var owners: [String: [(String, String)]] = [:]
        var found: [String: (Item, [Candidate])] = [:]
        for item in items where item.profile.discovery == true {
            let candidates = discovery.candidates(for: item)
            found[item.path] = (item, candidates)
            for candidate in candidates where candidate.isConfident {
                owners[candidate.path, default: []].append((item.path, item.name))
            }
        }
        self.owners = owners
        self.found = found
        ownedPaths = owners.keys.sorted()
    }

    /// What discovery found for the item, if it was one of the items this was built from.
    func candidates(for item: Item) -> [Candidate]? {
        guard let found = found[item.path], found.item == item else { return nil }
        return found.candidates
    }

    /// Names of other installed items that use `path`, something inside it, or a folder it's in.
    public func otherUsers(of path: String, except item: Item) -> [String] {
        var names = Set<String>()
        func add(_ owned: String) {
            for user in owners[owned] ?? [] where user.path != item.path { names.insert(user.name) }
        }
        var folder = path
        while true {
            add(folder)
            let parent = (folder as NSString).deletingLastPathComponent
            if parent == folder || parent.isEmpty { break }
            folder = parent
        }
        let prefix = path.hasSuffix("/") ? path : path + "/"
        var low = 0
        var high = ownedPaths.count
        while low < high {
            let middle = (low + high) / 2
            if ownedPaths[middle] < prefix { low = middle + 1 } else { high = middle }
        }
        while low < ownedPaths.count, ownedPaths[low].hasPrefix(prefix) {
            add(ownedPaths[low])
            low += 1
        }
        return names.sorted()
    }
}

/// Everything planning needs to know about the other installed items. Build it once per scan.
public struct DiscoveryContext: Sendable {
    public let discovery: Discovery
    public let ownership: Ownership

    public init(engine: ProfileEngine, items: [Item]? = nil) {
        discovery = Discovery(home: engine.home, systemLibrary: engine.systemLibrary,
                              receipts: engine.receiptsFolder, receiptsRoot: engine.receiptsRoot, families: engine.families)
        ownership = Ownership(items: items ?? engine.scan(), discovery: discovery)
    }
}
