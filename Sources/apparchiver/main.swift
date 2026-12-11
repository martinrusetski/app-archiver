import AppArchiverCore
import Foundation

let usage = """
apparchiver: archive apps, Wine wrappers and CrossOver bottles, and restore them exactly.

Usage:
  apparchiver scan
      List items App Archiver recognises.
  apparchiver plan <item> [--include PATH]... [--with PATH]... [--without PATH]...
      Show what archiving <item> would include, its size and warnings.
      For apps, it lists every path found in the Library folders: [x] goes in the archive.
  apparchiver archive <item> [--to FOLDER] [--include PATH]... [--with PATH]... [--without PATH]...
                      [--delete-originals [--shortcut]] [--yes] [--compression lzfse|lzma] [--part-size SIZE]
      Write <item> to FOLDER as one .apparchive, read it back and check it. Without --to, it
      goes to the default folder set in the app's Settings.
      With --delete-originals, move the originals to the Trash after the check passes.
      With --shortcut too, leave a shortcut where the app was: opening it opens App Archiver to
      restore the app. A restore replaces the shortcut.
  apparchiver verify <archive> [--against-disk]
      Read an archive back and check every part and entry.
  apparchiver info <archive>
      Show what an archive contains.
  apparchiver restore <archive> [--root FOLDER] [--skip-existing] [--force]
      Put everything back where it was. --root restores under FOLDER instead, for a trial run.
  apparchiver recover [--apply]
      Show, or with --apply finish or undo, operations that a crash or quit interrupted.
  apparchiver shortcuts [--add] [--refresh]
      List archived apps and whether a shortcut is where each was. With --add, leave one for
      each archived app that can have one and has none: opening it opens App Archiver to
      restore the app. Not for apps installed somewhere else, Steam games or PlayCover apps.
      With --refresh, make the shortcuts already there again, with this version's icon.
  apparchiver helper
      Say whether App Archiver's helper is installed. It does what needs admin rights:
      reading root-only files, deleting and restoring paths under /Library, launch daemons.
      Install it from the app. This tool can use it only when it's the copy built by
      scripts/build-app.sh, which is signed like the app.

<item> is a path, or a name from `apparchiver scan`.
--with ticks a path `plan` lists, such as a cache. --without unticks one. --include adds any path.
SIZE accepts suffixes k, m, g, as in 512m or 3.9g.

An archive can be in any folder, including ones iCloud Drive, Dropbox or Google Drive sync. When
a sync service has removed the local copy, verify and restore download what they need and remove
those downloads again afterwards.
"""

struct Arguments {
    var positional: [String] = []
    var options: [String: [String]] = [:]
    var flags: Set<String> = []

    static let valued: Set<String> = ["--include", "--to", "--compression", "--part-size", "--root", "--with", "--without"]

    init(_ raw: [String]) throws {
        var index = 0
        while index < raw.count {
            let arg = raw[index]
            if Self.valued.contains(arg) {
                guard index + 1 < raw.count else { throw ArchiverError("\(arg) needs a value.") }
                options[arg, default: []].append(raw[index + 1])
                index += 2
            } else if arg.hasPrefix("--") {
                flags.insert(arg)
                index += 1
            } else {
                positional.append(arg)
                index += 1
            }
        }
    }

    func value(_ name: String) -> String? { options[name]?.last }
    func values(_ name: String) -> [String] { options[name] ?? [] }
    func has(_ flag: String) -> Bool { flags.contains(flag) }

    func check(allowedFlags: Set<String>, allowedOptions: Set<String>, positionalCount: Int) throws {
        if let unknown = flags.subtracting(allowedFlags).first { throw ArchiverError("Unknown option \(unknown).") }
        if let unknown = Set(options.keys).subtracting(allowedOptions).first { throw ArchiverError("\(unknown) doesn't apply here.") }
        guard positional.count == positionalCount else { throw ArchiverError("Wrong number of arguments.\n\n\(usage)") }
    }
}

final class Output {
    let interactive = isatty(STDERR_FILENO) != 0
    private var lastUpdate = Date.distantPast
    private var lineOpen = false

    func step(_ text: String) {
        endLine()
        FileHandle.standardError.write("• \(text)\n".data(using: .utf8)!)
    }

    func bytes(_ done: Int64, _ total: Int64?) {
        guard interactive, Date().timeIntervalSince(lastUpdate) > 0.2 else { return }
        lastUpdate = Date()
        var text = "  \(Bytes.format(done))"
        if let total, total > 0 { text += " of \(Bytes.format(total)) (\(Int(Double(done) / Double(total) * 100))%)" }
        FileHandle.standardError.write("\r\u{1B}[K\(text)".data(using: .utf8)!)
        lineOpen = true
    }

    func endLine() {
        if lineOpen { FileHandle.standardError.write("\r\u{1B}[K".data(using: .utf8)!) }
        lineOpen = false
    }

    var events: Events {
        Events(step: { self.step($0) }, bytes: { self.bytes($0, $1) }, isCancelled: { Interrupt.requested })
    }
}

/// The first Ctrl-C stops the running archive, restore or check at its next safe point, which
/// undoes what it did so far. A second one quits at once and leaves the journal for `recover`.
enum Interrupt {
    nonisolated(unsafe) private static var count: sig_atomic_t = 0
    static var requested: Bool { count > 0 }

    static func install() {
        signal(SIGINT) { _ in
            Interrupt.count += 1
            if Interrupt.count > 1 { _exit(130) }
            let message = "\nStopping. Press Ctrl-C again to quit at once.\n"
            message.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
        }
    }
}

func engine() throws -> ProfileEngine {
    ProfileEngine(profiles: try ProfileEngine.bundledProfiles())
}

func resolveItem(_ text: String, engine: ProfileEngine) throws -> Item {
    if text.contains("/") {
        let path = Paths.absolute(text)
        guard let item = engine.item(at: path) else {
            throw ArchiverError("No profile matches \(path). App Archiver handles apps, Sikarugir wrappers and CrossOver bottles.")
        }
        return item
    }
    let items = engine.scan()
    if let exact = items.first(where: { $0.name.caseInsensitiveCompare(text) == .orderedSame }) { return exact }
    let partial = items.filter { $0.name.localizedCaseInsensitiveContains(text) }
    if partial.count == 1 { return partial[0] }
    if partial.isEmpty { throw ArchiverError("No item called \(text). Run `apparchiver scan` to list items.") }
    throw ArchiverError("\(text) matches several items: \(partial.map(\.name).joined(separator: ", ")).")
}

func packageURL(_ text: String) -> ArchivePackage {
    ArchivePackage(url: URL(fileURLWithPath: Paths.absolute(text)))
}

/// Builds a plan, with --with and --without applied to the default selection.
func makePlan(_ item: Item, engine: ProfileEngine, args: Arguments) throws -> Plan {
    var plan = try makeSelectedPlan(item, engine: engine, args: args)
    if item.profile.kind == .appBundle, let problem = CodeSignature.problem(at: item.path) { plan.warnings.insert(problem, at: 0) }
    return plan
}

func makeSelectedPlan(_ item: Item, engine: ProfileEngine, args: Arguments) throws -> Plan {
    let extras = args.values("--include")
    // The choices saved in the app apply here too. --with and --without change them for this run only.
    var choices = ChoiceStore().choices(for: item)
    let with = Set(args.values("--with").map(Paths.absolute))
    let without = Set(args.values("--without").map(Paths.absolute))
    guard !with.isEmpty || !without.isEmpty else {
        return try Planner.plan(item, engine: engine, extraPaths: extras, choices: choices)
    }
    let context = DiscoveryContext(engine: engine)
    let saved = try Planner.plan(item, engine: engine, extraPaths: extras, choices: choices, context: context)
    let known = Set(saved.candidates.map(\.path))
    if let unknown = with.union(without).first(where: { !known.contains($0) }) {
        throw ArchiverError("\(unknown) isn't one of the paths `plan` lists. Use --include for other paths.")
    }
    for candidate in saved.candidates {
        if with.contains(candidate.path) { choices.set(candidate, ticked: true) }
        if without.contains(candidate.path) { choices.set(candidate, ticked: false) }
    }
    return try Planner.plan(item, engine: engine, extraPaths: extras, choices: choices, context: context)
}

func printPlan(_ plan: Plan) {
    print("\(plan.item.name)  (\(plan.item.profile.displayName))")
    print("  Size on disk: \(Bytes.format(plan.allocatedBytes)), \(plan.files) files, \(plan.directories) folders, \(plan.symlinks) symlinks")
    if !ChoiceStore().choices(for: plan.item).isEmpty {
        print("  Uses the paths you chose in App Archiver's inspector.")
    }
    print("  Paths:")
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    func short(_ path: String) -> String { path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path }
    func size(_ path: String) -> String {
        if let folder = plan.unlistedFolders[path] {
            if folder == path { return "can't read" }
            let inside = folder.hasPrefix(path + "/") ? String(folder.dropFirst(path.count + 1)) : short(folder)
            return "at least \(Bytes.format(plan.sizes[path] ?? 0)), can't read \(inside)"
        }
        return plan.emptyFolders.contains(path) ? "empty" : Bytes.format(plan.sizes[path] ?? 0)
    }
    var listed = Set<String>()
    // Several empty folders of a kind print as one line, with their paths under it.
    var folded: [Candidate.Category: [Candidate]] = [:]
    for category in Candidate.Category.allCases {
        let empty = plan.candidates.filter {
            $0.category == category && plan.emptyFolders.contains($0.path) && $0.isSelectable && !plan.requiredRoots.contains($0.path)
        }
        if empty.count >= 2 { folded[category] = empty }
    }
    var printedFolds = Set<Candidate.Category>()
    for candidate in plan.candidates {
        listed.insert(candidate.path)
        if let group = folded[candidate.category], group.contains(where: { $0.path == candidate.path }) {
            guard printedFolds.insert(candidate.category).inserted else { continue }
            let ticked = group.filter { plan.roots.contains($0.path) }.count
            let mark = ticked == group.count ? "[x]" : ticked == 0 ? "[ ]" : "[-]"
            print("    \(mark) \(group.count) empty folders  (\(candidate.category.rawValue))")
            for folder in group { print("          \(short(folder.path))") }
            continue
        }
        let mark = plan.roots.contains(candidate.path) ? "[x]" : candidate.isSelectable ? "[ ]" : " - "
        var notes = [candidate.category.rawValue, size(candidate.path)]
        if !candidate.isConfident { notes.append("guess") }
        if let others = plan.sharedWith[candidate.path] { notes.append("shared with \(others.joined(separator: ", ")), kept when deleting") }
        if let reason = plan.cannotDelete[candidate.path] { notes.append("can't delete: \(reason)") }
        if plan.needsAdmin[candidate.path] != nil, plan.roots.contains(candidate.path) { notes.append("needs the helper") }
        print("    \(mark) \(short(candidate.path))  (\(notes.joined(separator: ", ")))")
    }
    for root in plan.roots where !listed.contains(root) {
        print("    [x] \(short(root))  (added, \(size(root)))")
    }
    if plan.needsFullDiskAccess {
        print("  Can't read \(plan.unreadable.count) path(s), so archiving will fail:")
        for path in plan.unreadable.prefix(10) { print("    \(path)") }
        print("  macOS protects other apps' data. Give the app running this command Full Disk Access under System Settings > Privacy & Security > Full Disk Access.")
    } else if plan.readNeedsAdmin {
        print("  Only an admin can read \(plan.unreadable.count) path(s), so App Archiver's helper reads them\(Privileges.helper == nil ? " (not installed)" : "").")
    }
    for warning in plan.warnings {
        print("  Warning: \(warning)")
    }
}

func confirmDeletion(_ plan: Plan) -> Bool {
    print("After the archive is verified, these go to the Trash (\(Bytes.format(plan.freedBytes))):")
    for root in plan.rootsToDelete { print("  \(root)") }
    guard isatty(STDIN_FILENO) != 0 else {
        print("Not asking because input isn't a terminal. Pass --yes to confirm.")
        return false
    }
    print("Type delete to continue: ", terminator: "")
    return readLine()?.trimmingCharacters(in: .whitespaces) == "delete"
}

func run() throws {
    var raw = Array(CommandLine.arguments.dropFirst())
    guard let command = raw.first else {
        print(usage)
        return
    }
    raw.removeFirst()
    let args = try Arguments(raw)
    let output = Output()
    if ["plan", "archive", "verify", "restore", "recover", "helper"].contains(command) {
        Privileges.helper = HelperClient.connect(timeout: 3)
    }

    switch command {
    case "scan":
        try args.check(allowedFlags: [], allowedOptions: [], positionalCount: 0)
        let items = try engine().scan()
        if items.isEmpty { print("No items found.") }
        for item in items {
            print("\(item.name)\t\(item.profile.displayName)\t\(item.path)")
        }

    case "plan":
        try args.check(allowedFlags: [], allowedOptions: ["--include", "--with", "--without"], positionalCount: 1)
        let engine = try engine()
        let item = try resolveItem(args.positional[0], engine: engine)
        printPlan(try makePlan(item, engine: engine, args: args))

    case "archive":
        try args.check(allowedFlags: ["--delete-originals", "--shortcut", "--yes"],
                       allowedOptions: ["--include", "--with", "--without", "--to", "--compression", "--part-size"], positionalCount: 1)
        let destination = args.value("--to").map(Paths.absolute) ?? Library().defaultFolder
        if !FileManager.default.fileExists(atPath: destination) {
            guard FileManager.default.fileExists(atPath: (destination as NSString).deletingLastPathComponent) else {
                throw ArchiverError("\(destination) isn't reachable. Connect its drive or pass --to FOLDER.")
            }
            try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        }
        var compression = CompressionChoice.lzfse
        if let name = args.value("--compression") {
            guard let choice = CompressionChoice(rawValue: name) else { throw ArchiverError("Compression must be lzfse or lzma.") }
            compression = choice
        }
        var partSize: Int64?
        if let text = args.value("--part-size") {
            guard let size = Bytes.parse(text), size >= 4096 else { throw ArchiverError("Part size \(text) isn't valid.") }
            partSize = size
        }
        let engine = try engine()
        let item = try resolveItem(args.positional[0], engine: engine)
        let plan = try makePlan(item, engine: engine, args: args)
        printPlan(plan)
        let deleteOriginals = args.has("--delete-originals")
        if deleteOriginals, !args.has("--yes"), !confirmDeletion(plan) {
            print("Cancelled.")
            return
        }
        let options = ArchiveOptions(destination: URL(fileURLWithPath: destination),
                                     compression: compression, partSize: partSize, deleteOriginals: deleteOriginals,
                                     leaveShortcut: args.has("--shortcut"))
        let result = try Archiver.archive(plan, options: options, events: output.events)
        try? Library().addFolder(options.destination.path)
        output.endLine()
        print("Archived to \(result.package.url.path)")
        print("  \(Bytes.format(result.info.totals.archiveBytes)) in \(result.info.parts.count) part(s), from \(Bytes.format(plan.logicalBytes)) of files")
        print("  \(result.verification.summary)")
        if result.deletedRoots.isEmpty {
            print("  Originals kept.")
        } else {
            print("  Moved the originals to the Trash. Empty it to free about \(Bytes.format(plan.freedBytes)).")
            for folder in result.trashFolders { print("  In the Trash: \(folder)") }
            let kept = plan.roots.filter { !result.deletedRoots.contains($0) }
            if !kept.isEmpty { print("  Kept \(kept.count) shared path(s) other apps use.") }
        }
        if let shortcut = result.shortcutPath {
            print("  Left a shortcut at \(shortcut). Opening it opens App Archiver to restore the app.")
        } else if let problem = result.shortcutProblem {
            print("  Didn't leave a shortcut: \(problem)")
        }

    case "verify":
        try args.check(allowedFlags: ["--against-disk"], allowedOptions: [], positionalCount: 1)
        let package = packageURL(args.positional[0])
        var info = try package.whileDownloaded(events: output.events) { try package.readInfo() }
        let report = try package.whileDownloaded(events: output.events) {
            try Verifier.verify(package, info: info, writeManifest: !FileManager.default.fileExists(atPath: package.manifestURL.path),
                                compareWithDisk: args.has("--against-disk"), events: output.events)
        }
        output.endLine()
        print(report.summary)
        if report.passed, info.state != .verified, args.has("--against-disk") {
            info.state = .verified
            info.verifiedAt = Date()
            info.totals.entries = report.entries
            try package.writeInfo(info)
            print("Marked the archive as verified.")
        }
        if !report.passed { exit(1) }

    case "info":
        try args.check(allowedFlags: [], allowedOptions: [], positionalCount: 1)
        let package = packageURL(args.positional[0])
        let notHere = package.datalessItems().isEmpty ? nil : package
        let info = try package.readInfo()
        print("\(info.item.name)  (\(info.item.profile), \(info.state.rawValue))")
        print("  Created \(info.createdAt.formatted()) on \(info.macOSVersion) by \(info.userName)")
        print("  \(Bytes.format(info.totals.logicalBytes)) of files in \(Bytes.format(info.totals.archiveBytes)), \(info.parts.count) part(s), \(info.compression)")
        print("  \(info.totals.files) files, \(info.totals.directories) folders, \(info.totals.symlinks) symlinks")
        if notHere != nil {
            print("  Its sync service had removed some of it from this Mac. Verify and restore download it when they need it.")
        }
        print("  Restores to:")
        for root in info.roots { print("    \(root)") }
        for warning in info.warnings { print("  Warning: \(warning)") }

    case "shortcuts":
        try args.check(allowedFlags: ["--add", "--refresh"], allowedOptions: [], positionalCount: 0)
        try listShortcuts(add: args.has("--add"), refresh: args.has("--refresh"))

    case "restore":
        try args.check(allowedFlags: ["--skip-existing", "--force"], allowedOptions: ["--root"], positionalCount: 1)
        let options = RestoreOptions(rootPrefix: args.value("--root").map(Paths.absolute),
                                     skipExisting: args.has("--skip-existing"), force: args.has("--force"))
        let report = try Restorer.restore(packageURL(args.positional[0]), options: options, events: output.events)
        output.endLine()
        for path in report.restored { print("Restored \(path)") }
        for path in report.skipped { print("Skipped \(path), it already exists") }
        if !report.attributeDifferences.isEmpty {
            print("macOS didn't keep these attributes exactly:")
            for difference in report.attributeDifferences.prefix(30) { print("  \(difference)") }
            if report.attributeDifferences.count > 30 { print("  and \(report.attributeDifferences.count - 30) more") }
        }
        if report.provenanceTagged > 0 {
            print("macOS tagged \(report.provenanceTagged) restored item(s) with com.apple.provenance, which records which app wrote a file. The archive can't prevent this, and it doesn't change the files.")
        }
        for note in report.notes { print(note) }

    case "recover":
        try args.check(allowedFlags: ["--apply"], allowedOptions: [], positionalCount: 0)
        let journal = Journal()
        let pending = journal.pending()
        if pending.isEmpty { print("Nothing to recover.") }
        for entry in pending {
            print(Recovery.describe(entry))
            if args.has("--apply") {
                try Recovery.recover(entry, journal: journal)
                print("  Done.")
            }
        }
        if !pending.isEmpty, !args.has("--apply") { print("Run with --apply to do this.") }

    case "helper":
        try args.check(allowedFlags: [], allowedOptions: [], positionalCount: 0)
        if let helper = Privileges.helper as? HelperClient {
            print("App Archiver's helper is installed and answering.")
            switch helper.hasFullDiskAccess() {
            case true?: print("It has Full Disk Access.")
            case false?: print("It doesn't have Full Disk Access. It needs it only for apps with files only an admin can read and data somewhere macOS protects.")
            case nil: break
            }
        } else {
            print("App Archiver's helper isn't answering. Install it from the app (Settings > Helper). This tool can only use it when it's the copy scripts/build-app.sh builds and signs.")
        }

    case "help", "--help", "-h":
        print(usage)

    default:
        throw ArchiverError("Unknown command \(command).\n\n\(usage)")
    }
}

Interrupt.install()
// Idle sleep would stop an archive or restore part way.
let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "apparchiver")
do {
    try run()
    ProcessInfo.processInfo.endActivity(activity)
} catch {
    FileHandle.standardError.write("\nError: \(error)\n".data(using: .utf8)!)
    exit(1)
}

/// Each archived app once, by its newest archive, and whether it has or can have a shortcut.
func listShortcuts(add: Bool, refresh: Bool) throws {
    let entries = Library().entries().sorted { $0.info.createdAt > $1.info.createdAt }
    var seen = Set<String>()
    var added = 0
    var failed = 0
    for entry in entries where seen.insert(entry.info.item.path).inserted {
        let item = entry.info.item
        let status: String
        if Shortcut.isShortcut(item.path), refresh {
            do {
                try Shortcut.leave(for: entry.info, archivePath: entry.path, replacing: true)
                status = "made the shortcut again"
                added += 1
            } catch {
                status = "couldn't make the shortcut again: \(error)"
                failed += 1
            }
        } else if Shortcut.isShortcut(item.path) {
            status = "has a shortcut"
        } else if Paths.exists(item.path) {
            status = "installed"
        } else if let kind = Profile.Kind(rawValue: item.kind), !Shortcut.suits(profile: item.profile, kind: kind, path: item.path) {
            status = "can't have one (\(item.profile == "steam" ? "Steam game" : item.profile == "playcover" ? "PlayCover app" : "not an app"))"
        } else if let id = item.bundleIdentifier, let other = Shortcut.installedCopies(of: id).first {
            status = "installed at \(other)"
        } else if add {
            do {
                try Shortcut.leave(for: entry.info, archivePath: entry.path)
                status = "added a shortcut"
                added += 1
            } catch {
                status = "couldn't add one: \(error)"
                failed += 1
            }
        } else {
            status = "no shortcut, --add leaves one"
        }
        print("\(item.name): \(status)")
        print("  \(item.path)")
    }
    if add || refresh { print("\(refresh ? "Made" : "Added") \(added) shortcut(s).\(failed > 0 ? " \(failed) failed." : "")") }
}
