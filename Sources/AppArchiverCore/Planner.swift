import Foundation

/// What archiving an item would involve: its paths, sizes and warnings.
public struct Plan: Codable, Sendable {
    public var item: Item
    /// The paths that go in the archive.
    public var roots: [String]
    /// Every path found for the item, ticked or not. Roots the profile requires are always ticked.
    public var candidates: [Candidate] = []
    /// Paths the profile requires. The user can't untick them.
    public var requiredRoots: [String] = []
    /// Space each candidate and root takes on disk.
    public var sizes: [String: Int64] = [:]
    /// Roots that other installed items also use, and their names. These are archived but not deleted.
    public var sharedWith: [String: [String]] = [:]
    /// Roots that need admin rights to delete or put back, and why. App Archiver's helper handles them.
    public var needsAdmin: [String: String] = [:]
    /// Roots that macOS doesn't let anyone delete, not even an admin, and why.
    public var cannotDelete: [String: String] = [:]
    /// Some files only an admin can read, so the helper writes the archive.
    public var readNeedsAdmin = false
    public var files = 0
    public var directories = 0
    public var symlinks = 0
    /// Sum of file sizes.
    public var logicalBytes: Int64 = 0
    /// Space the files take on disk. This is what archiving frees, less shared paths.
    public var allocatedBytes: Int64 = 0
    public var warnings: [String] = []
    /// Paths the app can't read itself. The helper reads them when only an admin can; otherwise archiving fails.
    public var unreadable: [String] = []
    /// macOS privacy protection blocked reading some paths. Full Disk Access fixes it.
    public var needsFullDiskAccess = false
    /// The app's own files were read for folders they mention. Without it, those folders are
    /// missing unless the user ticked them.
    public var readAppFiles = true
    /// Found paths and roots that are folders with nothing in them, or only other empty folders,
    /// such as the Application Scripts folders macOS makes for every sandboxed app.
    public var emptyFolders: Set<String> = []
    /// Found paths and roots with a folder inside that couldn't be listed, so their size is
    /// incomplete. The value is that folder; when it's the path itself, its size is unknown.
    public var unlistedFolders: [String: String] = [:]
    public var postRestore: [String] { item.profile.postRestore ?? [] }

    /// Roots deleting the originals removes: all of them except shared ones.
    public var rootsToDelete: [String] { roots.filter { sharedWith[$0] == nil } }

    /// Roots the helper handles: deleting or putting them back needs admin rights.
    public var adminRoots: [String] { roots.filter { needsAdmin[$0] != nil } }

    /// Why the originals can't be deleted, per root. Empty when deleting works.
    public func deleteBlockers(helperInstalled: Bool) -> [String: String] {
        var blockers: [String: String] = [:]
        for root in rootsToDelete {
            if let reason = cannotDelete[root] {
                blockers[root] = reason
            } else if let reason = needsAdmin[root], !helperInstalled {
                blockers[root] = "\(reason) \(Privileges.installHint)"
            }
        }
        return blockers
    }

    /// Space deleting the originals frees.
    public var freedBytes: Int64 { rootsToDelete.map { sizes[$0] ?? 0 }.reduce(0, +) }
}

public enum Planner {
    /// The folder in Applications that an installer put the app in together with files it needs,
    /// such as "Adobe InDesign 2026" with its Presets, Scripts and Plug-Ins next to the app.
    /// Other apps in the folder must be companions named after the app, such as "Adobe After
    /// Effects Render Engine 2026" next to "Adobe After Effects 2026"; they go with it. Nil when
    /// the app sits directly in Applications, or the folder holds other apps or looks like a
    /// folder the user made for several apps.
    public static func installFolder(of item: Item) -> String? {
        let folder = (item.path as NSString).deletingLastPathComponent
        let folderName = (folder as NSString).lastPathComponent
        guard ((folder as NSString).deletingLastPathComponent as NSString).lastPathComponent == "Applications",
              !folderName.hasSuffix(".app"), !Receipts.isSymlink(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let appName = (item.path as NSString).lastPathComponent
        let a = Discovery.withoutVersion(folderName).lowercased()
        let b = Discovery.withoutVersion(item.name).lowercased()
        guard a.count >= 3, b.count >= 3, a.hasPrefix(b) || b.hasPrefix(a) else { return nil }
        let others = names.filter { $0 != appName && $0.hasSuffix(".app") }
        guard others.allSatisfy({ ($0 as NSString).deletingPathExtension.lowercased().hasPrefix(b + " ") }) else { return nil }
        return folder
    }

    /// Plans archiving `item`. `selection` holds the candidate paths to include; nil means the
    /// defaults. `context` describes the other installed items; it's built if not given. Without
    /// `readingAppFiles`, folders the app's files mention aren't looked for, which is quicker.
    public static func plan(
        _ item: Item,
        engine: ProfileEngine,
        extraPaths: [String] = [],
        selection: Set<String>? = nil,
        choices: ItemChoices = ItemChoices(),
        context: DiscoveryContext? = nil,
        readingAppFiles: Bool = true
    ) throws -> Plan {
        var required = try engine.roots(for: item)
        let installFolder = item.profile.discovery == true ? installFolder(of: item) : nil
        if let installFolder { required = ProfileEngine.removingNested(required + [installFolder]) }
        let launchers = engine.launchers(of: item)
        required = ProfileEngine.removingNested(required + launchers)
        var candidates = required.map { path in
            let reason = path == item.path ? "The item itself"
                : path == installFolder ? "The folder the app was installed in. The app needs the files next to it"
                : launchers.contains(path) ? "An app that opens this bottle"
                : "Part of \(item.profile.displayName)"
            return Candidate(path: path, category: .app, isConfident: true, reason: reason)
        }
        var ownership: Ownership?
        var familyWarnings: [String] = []
        if item.profile.discovery == true {
            let context = context ?? DiscoveryContext(engine: engine)
            candidates += context.discovery.candidates(for: item)
            candidates += context.discovery.outside.candidates(for: item, found: candidates, readingFiles: readingAppFiles)
            // A folder the user ticked stays in the plan when the files that mention it weren't read.
            for path in choices.ticked.sorted() where !candidates.contains(where: { $0.path == path }) && Paths.exists(path) {
                candidates.append(Candidate(path: path, category: .data, isConfident: false,
                                            reason: "The app's files mentioned it, and you ticked it"))
            }
            ownership = context.ownership
            familyWarnings = context.discovery.warnings(for: item)
        }
        let chosen = selection ?? choices.selection(from: candidates)
        let selected = candidates.filter { required.contains($0.path) || ($0.isSelectable && chosen.contains($0.path)) }.map(\.path)
        // A saved path that's gone is skipped rather than failing the plan: the user can't fix it
        // from the command that failed.
        let missingSaved = choices.extraPaths.filter { !Paths.exists(Paths.normalize($0)) }
        let saved = choices.extraPaths.filter { !missingSaved.contains($0) }
        let extras = try engine.checkedExtraPaths(extraPaths + saved.filter { !extraPaths.contains($0) })
        let roots = ProfileEngine.removingNested(selected + extras)

        var plan = Plan(item: item, roots: roots)
        plan.readAppFiles = readingAppFiles || item.profile.discovery != true
        plan.candidates = candidates
        plan.requiredRoots = required
        plan.warnings += item.profile.warnings ?? []
        plan.warnings += familyWarnings
        plan.warnings += missingSaved.map { "\($0), which you added, doesn't exist anymore, so it isn't archived." }
        plan.warnings += plistLinkWarnings(item: item, home: engine.home)

        let uid = getuid()
        var externalLinks: [(String, String)] = []
        let expected = item.profile.expectedExternalLinks ?? []
        for root in roots {
            if let others = ownership?.otherUsers(of: root, except: item), !others.isEmpty {
                plan.sharedWith[root] = others
            }
            let parent = (root as NSString).deletingLastPathComponent
            if access(parent, W_OK) != 0 {
                plan.needsAdmin[root] = "Its folder \(parent) can only be changed with admin rights."
            }
            var rootBytes: Int64 = 0
            var rootEntries = 0
            var isFolder = false
            var unlisted: String?
            walk(root, unlisted: { unlisted = unlisted ?? $0 }) { path, st in
                if path == root { isFolder = st.st_mode & S_IFMT == S_IFDIR }
                if st.st_mode & S_IFMT != S_IFDIR { rootEntries += 1 }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    plan.directories += 1
                    if st.st_uid != uid, access(path, W_OK) != 0, plan.needsAdmin[root] == nil {
                        plan.needsAdmin[root] = "\(path) belongs to another user, such as the system, so deleting it needs admin rights."
                    }
                case S_IFLNK:
                    plan.symlinks += 1
                    if let target = resolvedLinkTarget(path),
                       !roots.contains(where: { Paths.isInside(target, $0) }),
                       !expected.contains(where: { path.contains($0) }) {
                        externalLinks.append((path, target))
                    }
                default:
                    plan.files += 1
                    plan.logicalBytes += Int64(st.st_size)
                }
                rootBytes += Int64(st.st_blocks) * 512
                if st.st_flags & UInt32(SF_RESTRICTED) != 0, plan.cannotDelete[root] == nil {
                    plan.cannotDelete[root] = "\(path) is protected by macOS (System Integrity Protection)."
                }
                if st.st_flags & UInt32(SF_IMMUTABLE | SF_APPEND) != 0, plan.needsAdmin[root] == nil {
                    plan.needsAdmin[root] = "\(path) has a system lock that only an admin can remove."
                }
                // Files owned by someone else need admin rights to put back with their owner.
                if st.st_uid != uid, plan.needsAdmin[root] == nil {
                    plan.needsAdmin[root] = "\(path) belongs to another user, such as the system, so restoring it needs admin rights."
                }
                if access(path, R_OK) != 0, st.st_mode & S_IFMT != S_IFLNK {
                    if errno == EPERM {
                        plan.needsFullDiskAccess = true
                    } else {
                        plan.readNeedsAdmin = true
                        if plan.needsAdmin[root] == nil { plan.needsAdmin[root] = "Only an admin can read \(path)." }
                    }
                    plan.unreadable.append(path)
                }
            }
            plan.sizes[root] = rootBytes
            plan.allocatedBytes += rootBytes
            if let unlisted {
                plan.unlistedFolders[root] = unlisted
            } else if isFolder, rootEntries == 0 {
                plan.emptyFolders.insert(root)
            }
        }
        for candidate in candidates where plan.sizes[candidate.path] == nil {
            var bytes: Int64 = 0
            var entries = 0
            var isFolder = false
            var unlisted: String?
            walk(candidate.path, unlisted: { unlisted = unlisted ?? $0 }) { path, st in
                if path == candidate.path { isFolder = st.st_mode & S_IFMT == S_IFDIR }
                if st.st_mode & S_IFMT != S_IFDIR { entries += 1 }
                bytes += Int64(st.st_blocks) * 512
            }
            plan.sizes[candidate.path] = bytes
            if let unlisted {
                plan.unlistedFolders[candidate.path] = unlisted
            } else if isFolder, entries == 0 {
                plan.emptyFolders.insert(candidate.path)
            }
        }
        if let warning = linkWarning(externalLinks, roots: roots, home: engine.home) {
            plan.warnings.append(warning)
        }
        let home = (engine.home as NSString).appendingPathComponent("Library/Containers")
        if roots.contains(where: { Paths.isInside($0, home) }) {
            plan.warnings.append("This app is sandboxed, so its data is in a container that macOS manages. App Archiver needs Full Disk Access to archive and restore it.")
        }
        if !plan.needsAdmin.isEmpty, Privileges.helper == nil {
            plan.warnings.append("\(plan.needsAdmin.count) path(s) need admin rights to delete or restore. \(Privileges.installHint)")
        }
        return plan
    }

    /// Calls `visit` for `root` and everything inside it, without following symlinks. Folders
    /// that can't be listed go to `unlisted`.
    static func walk(_ root: String, unlisted: ((String) -> Void)? = nil, _ visit: (String, stat) -> Void) {
        var st = stat()
        guard lstat(root, &st) == 0 else { return }
        visit(root, st)
        guard st.st_mode & S_IFMT == S_IFDIR else { return }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root) else {
            unlisted?(root)
            return
        }
        for name in names {
            walk((root as NSString).appendingPathComponent(name), unlisted: unlisted, visit)
        }
    }

    /// Says which symlinks point outside the archive. Links to the home folder and the folders
    /// directly in it, as Wine makes for Desktop, Documents and the rest, are only named: those
    /// folders stay, so the links work again after a restore. The others are listed, shortened,
    /// since they may lead to data such as saves.
    static func linkWarning(_ links: [(path: String, target: String)], roots: [String], home: String) -> String? {
        guard !links.isEmpty else { return nil }
        func inHome(_ target: String) -> Bool {
            target == home || (target as NSString).deletingLastPathComponent == home
        }
        func tilde(_ path: String) -> String {
            path == home ? "~" : Paths.isInside(path, home) ? "~" + path.dropFirst(home.count) : path
        }
        // From drive_c in a Wine prefix, otherwise from the folder being archived.
        func short(_ path: String) -> String {
            if let range = path.range(of: "/drive_c/") { return String(path[path.index(after: range.lowerBound)...]) }
            guard let root = roots.filter({ Paths.isInside(path, $0) }).max(by: { $0.count < $1.count }) else { return tilde(path) }
            return (root as NSString).lastPathComponent + path.dropFirst(root.count)
        }
        func list(_ names: [String]) -> String {
            names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
        let homeLinks = links.filter { inHome($0.target) }
        let others = links.filter { !inHome($0.target) }
        var lines = [links.count == 1
            ? "1 link points outside this archive. The link is archived, but not what it points to."
            : "\(links.count) links point outside this archive. The links are archived, but not what they point to."]
        if !homeLinks.isEmpty {
            let names = Set(homeLinks.map { $0.target == home ? "your home folder" : ($0.target as NSString).lastPathComponent }).sorted()
            let lead = homeLinks.count == links.count ? (links.count == 1 ? "It leads" : "All lead")
                : homeLinks.count == 1 ? "1 leads" : "\(homeLinks.count) lead"
            let place = names == ["your home folder"] ? "your home folder"
                : names.count == 1 ? "a folder in your home folder, \(names[0])" : "folders in your home folder: \(list(names))"
            let stays = names.count == 1 && homeLinks.count == 1 ? "That folder stays where it is, so the link works again after a restore."
                : names.count == 1 ? "That folder stays where it is, so the links work again after a restore."
                : "Those folders stay where they are, so the links work again after a restore."
            lines.append("\(lead) to \(place). \(stays)")
        }
        if !others.isEmpty {
            let lead = others.count == links.count ? (links.count == 1 ? "It leads" : "They lead")
                : others.count == 1 ? "1 leads" : "\(others.count) lead"
            lines.append("\(lead) somewhere else, which may hold data such as saves. If \(others.count == 1 ? "that belongs" : "those belong") to the app, add \(others.count == 1 ? "it" : "them") so \(others.count == 1 ? "it's" : "they're") archived too:")
            lines += others.prefix(5).map { "  \(short($0.path)) → \(tilde($0.target))" }
            if others.count > 5 { lines.append("  and \(others.count - 5) more") }
        }
        return lines.joined(separator: "\n")
    }

    static func resolvedLinkTarget(_ path: String) -> String? {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
        if destination.hasPrefix("/") { return Paths.normalize(destination) }
        let folder = (path as NSString).deletingLastPathComponent
        return Paths.normalize(folder + "/" + destination)
    }

    static func plistLinkWarnings(item: Item, home: String) -> [String] {
        guard let rule = item.profile.plistLinkWarning,
              let info = NSDictionary(contentsOfFile: (item.path as NSString).appendingPathComponent("Contents/Info.plist"))
        else { return [] }
        var links: [String] = []
        for case let (key as String, value as String) in info where key.hasPrefix(rule.keyPrefix) && !value.isEmpty {
            let folder = String(key.dropFirst(rule.keyPrefix.count))
            let target = value.replacingOccurrences(of: "$HOME", with: home)
            links.append("\(folder) -> \(target)")
        }
        guard !links.isEmpty else { return [] }
        return [rule.message.replacingOccurrences(of: "{links}", with: links.sorted().joined(separator: ", "))]
    }
}
