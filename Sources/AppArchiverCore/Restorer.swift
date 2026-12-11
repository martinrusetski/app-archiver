@preconcurrency import AppleArchive
import Darwin
import Foundation
import System

public struct RestoreOptions: Sendable {
    /// Restore under this folder instead of the original paths. For trying out a restore.
    public var rootPrefix: String?
    /// Leave paths that already exist alone and restore the rest. Without this, any existing path stops the restore.
    public var skipExisting: Bool
    /// Restore an archive that isn't marked verified.
    public var force: Bool

    public init(rootPrefix: String? = nil, skipExisting: Bool = false, force: Bool = false) {
        self.rootPrefix = rootPrefix
        self.skipExisting = skipExisting
        self.force = force
    }
}

public struct RestoreReport: Sendable {
    public var restored: [String] = []
    public var skipped: [String] = []
    /// Attributes macOS didn't let App Archiver set, or that it changed.
    public var attributeDifferences: [Difference] = []
    /// Entries macOS tagged with com.apple.provenance while they were written. Reported apart
    /// because macOS adds it to files any tracked process creates, and App Archiver can't prevent it.
    public var provenanceTagged = 0
    public var notes: [String] = []
}

public enum Restorer {
    public static func target(for root: String, prefix: String?) -> String {
        guard let prefix else { return root }
        return (prefix as NSString).appendingPathComponent(root)
    }

    public static func restore(
        _ package: ArchivePackage,
        options: RestoreOptions = RestoreOptions(),
        journal: Journal = Journal(),
        events: Events = .none
    ) throws -> RestoreReport {
        try package.whileDownloaded(events: events) {
            try restoreDownloaded(package, options: options, journal: journal, events: events)
        }
    }

    private static func restoreDownloaded(
        _ package: ArchivePackage,
        options: RestoreOptions,
        journal: Journal,
        events: Events
    ) throws -> RestoreReport {
        let info = try package.readInfo()
        guard info.state == .verified || options.force else {
            throw ArchiverError("This archive was never verified. Run `apparchiver verify` on it first, or pass --force.")
        }
        if options.rootPrefix == nil, info.userID != getuid() {
            throw ArchiverError("This archive belongs to user \(info.userName). Restoring for another user isn't supported yet.")
        }
        for part in info.parts {
            let url = package.dataURL.appendingPathComponent(part.name)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? -1
            guard size == part.size else {
                throw ArchiverError("Part \(part.name) is missing or has the wrong size. Nothing was restored.")
            }
        }
        if let prefix = options.rootPrefix {
            try FileManager.default.createDirectory(atPath: prefix, withIntermediateDirectories: true)
        }

        var report = RestoreReport()
        var toPlace: [String] = []
        // Shortcuts App Archiver left where the app was make way for it.
        var shortcuts: Set<String> = []
        for root in info.roots {
            let path = target(for: root, prefix: options.rootPrefix)
            if Paths.exists(path), Shortcut.isShortcut(path) {
                shortcuts.insert(root)
                toPlace.append(root)
            } else if Paths.exists(path) {
                report.skipped.append(root)
            } else {
                toPlace.append(root)
            }
        }
        // Another installed item uses a shared path that exists, so its copy stays.
        let shared = Set(info.sharedRoots ?? [])
        let keptShared = report.skipped.filter(shared.contains)
        let blocking = report.skipped.filter { !shared.contains($0) }
        if !keptShared.isEmpty {
            report.notes.append("Kept the installed copy of \(keptShared.count) shared path(s) other apps use: \(keptShared.joined(separator: ", ")).")
        }
        if !blocking.isEmpty, !options.skipExisting {
            let list = blocking.map { target(for: $0, prefix: options.rootPrefix) }.joined(separator: "\n  ")
            throw ArchiverError("These paths already exist, so nothing was restored:\n  \(list)\nMove them away, or pass --skip-existing to restore only the rest.")
        }
        guard !toPlace.isEmpty else {
            report.notes.append("Everything in this archive already exists. Nothing to restore.")
            return report
        }

        // Roots with files of other owners, or in folders only an admin can change, go through the helper.
        let adminRoots = Set(info.adminRoots ?? [])
        let admin = !adminRoots.isEmpty
        let operations = try Privileges.operations(admin: admin, for: "Restoring \(info.item.name)")
        func placing(_ root: String) throws -> any FileOperations {
            try Privileges.operations(admin: adminRoots.contains(root), for: "Restoring \(root)")
        }

        // A root on a drive that isn't connected would be put in an empty folder of the drive's
        // name in /Volumes, on this Mac's disk, instead.
        for root in toPlace {
            if let drive = volume(of: target(for: root, prefix: options.rootPrefix)), !Library.isReachable(drive) {
                throw ArchiverError("\(root) is on \((drive as NSString).lastPathComponent), which isn't connected. Connect it and try again.")
            }
        }
        let staging = try makeStagingFolder(prefix: options.rootPrefix, id: UUID().uuidString)
        let needed = info.totals.allocatedBytes + package.downloadSpaceNeeded(info)
        if let free = try? URL(fileURLWithPath: staging).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < needed {
            try? Deleter.remove(staging)
            throw ArchiverError("Restoring needs \(Bytes.format(needed)) but only \(Bytes.format(free)) is free.")
        }

        var entry = JournalEntry(kind: .restore, state: .extracting, itemName: info.item.name,
                                 archivePath: package.url.path, roots: info.roots)
        entry.stagingPath = staging
        entry.rootPrefix = options.rootPrefix
        entry.rootsToPlace = toPlace
        entry.adminRoots = info.adminRoots
        try journal.save(entry)

        do {
            events.step("Unpacking into a staging folder")
            try extract(package, info: info, to: staging, operations: operations, events: events)

            var mtimes: [String: String] = [:]
            if FileManager.default.fileExists(atPath: package.manifestURL.path) {
                events.step("Checking the unpacked files against the manifest")
                let expected = try Records.readManifest(package.manifestURL)
                try operations.removeExtraAttributes(expected, staging: staging)
                let actual = try Records.scan(base: staging, relativeRoots: info.roots.map(Paths.relativeToRoot), operations: operations)
                let differences = Compare.differences(expected: expected, actual: actual)
                let fatal = differences.filter(\.isFatal)
                guard fatal.isEmpty else {
                    let list = fatal.prefix(20).map { "  \($0)" }.joined(separator: "\n")
                    throw ArchiverError("The unpacked files don't match the manifest, so nothing was put in place:\n\(list)")
                }
                (report.attributeDifferences, report.provenanceTagged) = separatingProvenance(differences)
                for record in expected { mtimes[record.path] = record.mtime }
            } else {
                report.notes.append("This archive has no manifest, so the unpacked files weren't checked.")
            }

            // Roots on another drive are copied there from the staging folder, so that drive needs room for them.
            for (drive, bytes) in otherVolumeSizes(toPlace, staging: staging, prefix: options.rootPrefix) {
                if let free = try? URL(fileURLWithPath: drive).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
                   Int64(free) < bytes {
                    throw ArchiverError("Restoring needs \(Bytes.format(bytes)) on \((drive as NSString).lastPathComponent) but only \(Bytes.format(Int64(free))) is free.")
                }
            }

            // Past this point the restore can't stop: some files may already be in place.
            try events.checkCancelled()
            events.cancellable(false)
            events.step("Moving files into place")
            entry.state = .placing
            try journal.save(entry)
            for root in toPlace {
                let source = (staging as NSString).appendingPathComponent(Paths.relativeToRoot(root))
                let path = target(for: root, prefix: options.rootPrefix)
                let shortcut = shortcuts.contains(root) ? try Shortcut.moveAside(path) : nil
                do {
                    try placing(root).place(source, at: path, mtime: mtimes[Paths.relativeToRoot(root)])
                } catch {
                    if let shortcut { try? FileManager.default.moveItem(atPath: shortcut, toPath: path) }
                    throw error
                }
                if let shortcut { try? FileManager.default.removeItem(atPath: shortcut) }
                entry.placedRoots.append(root)
                try journal.save(entry)
                report.restored.append(target(for: root, prefix: options.rootPrefix))
            }
        } catch {
            // Before anything is placed, undo everything. After that, leave the journal so
            // `recover` can finish moving the rest into place.
            if entry.state == .extracting {
                try? operations.remove(staging)
                journal.finish(entry)
            }
            throw error
        }

        try operations.remove(staging)
        journal.finish(entry)

        if options.rootPrefix == nil {
            report.notes += runPostRestore(info.postRestore, roots: toPlace, launchAgents: info.launchAgents ?? [])
        }
        return report
    }

    /// The /Volumes/<name> folder `path` is on, or nil when it's on this Mac's own disk.
    static func volume(of path: String) -> String? {
        let parts = Paths.normalize(path).split(separator: "/")
        guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
        return "/Volumes/\(parts[1])"
    }

    /// What the staged copy of each root on a volume other than the staging folder's takes, by
    /// the folder that exists nearest the root on that volume.
    static func otherVolumeSizes(_ roots: [String], staging: String, prefix: String?) -> [String: Int64] {
        var sizes: [String: Int64] = [:]
        for root in roots {
            let parent = Paths.existingAncestor(of: (target(for: root, prefix: prefix) as NSString).deletingLastPathComponent)
            guard Paths.device(of: parent) != Paths.device(of: staging) else { continue }
            var bytes: Int64 = 0
            Planner.walk((staging as NSString).appendingPathComponent(Paths.relativeToRoot(root))) { _, st in
                bytes += Int64(st.st_blocks) * 512
            }
            let key = volume(of: parent) ?? parent
            sizes[key, default: 0] += bytes
        }
        return sizes
    }

    static let provenance = "com.apple.provenance"

    /// Splits out differences that are only macOS adding or changing com.apple.provenance.
    static func separatingProvenance(_ differences: [Difference]) -> ([Difference], Int) {
        var kept: [Difference] = []
        var tagged = 0
        for var difference in differences {
            let details = difference.details.filter { !$0.hasPrefix("xattr \(provenance) ") || $0.hasSuffix(" missing") }
            if details.count != difference.details.count { tagged += 1 }
            guard !details.isEmpty else { continue }
            difference.details = details
            kept.append(difference)
        }
        return (kept, tagged)
    }

    /// Apple Archive restores a file with the same data as an earlier one as a clone of it, and a
    /// clone starts with the earlier file's extended attributes. Removes attributes the archive
    /// doesn't list for a file, except the ones macOS adds itself.
    static func removeExtraAttributes(expected: [EntryRecord], staging: String) {
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: 64 << 10)
        defer { buffer.deallocate() }
        for record in expected where record.type == "F" {
            let path = (staging as NSString).appendingPathComponent(record.path)
            let length = listxattr(path, buffer, 64 << 10, XATTR_NOFOLLOW)
            guard length > 0 else { continue }
            var names: [String] = []
            var start = 0
            for index in 0..<length where buffer[index] == 0 {
                names.append(String(cString: buffer + start))
                start = index + 1
            }
            for name in names where record.xattrs[name] == nil && name != provenance {
                removexattr(path, name, XATTR_NOFOLLOW)
            }
        }
    }

    /// Staging folder names start with this. The helper only unpacks into and deletes such folders.
    static let stagingPrefix = ".apparchiver-staging-"

    static func makeStagingFolder(prefix: String?, id: String) throws -> String {
        let folder: String
        if let prefix {
            folder = (prefix as NSString).appendingPathComponent("\(stagingPrefix)\(id)")
        } else {
            folder = SupportDirectory.url.appendingPathComponent("Staging/\(stagingPrefix)\(id)").path
        }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    static func extract(_ package: ArchivePackage, info: ArchiveInfo, to staging: String,
                        operations: any FileOperations = Privileges.local, events: Events) throws {
        let reader = PartReader(folder: package.dataURL, parts: info.parts)
        let total = info.parts.reduce(0) { $0 + $1.size }
        reader.onProgress = { events.bytes($0, total) }
        reader.events = events
        do {
            if operations is LocalFileOperations {
                try ArchiveByteStream.withStream(wrapping: reader) { raw in
                    try ArchiveByteStream.withDecompressionStream(readingFrom: raw) { decompressed in
                        try ArchiveStream.withDecodeStream(readingFrom: decompressed) { decoder in
                            // Keep going when macOS refuses an attribute. The manifest check reports what's missing.
                            try ArchiveStream.withExtractStream(extractingTo: FilePath(staging), flags: [.ignoreOperationNotPermitted]) { extractor in
                                _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
                            }
                        }
                    }
                    try reader.drain()
                }
            } else {
                // The helper unpacks, so files keep their owners. It reads the stream through a pipe.
                let roots = info.roots.map(Paths.relativeToRoot)
                try Pipeline.write(to: { try operations.extract(from: $0, to: staging, relativeRoots: roots) }) { fd in
                    try ArchiveByteStream.withStream(wrapping: reader) { raw in
                        try ArchiveByteStream.withDecompressionStream(readingFrom: raw) { decompressed in
                            try ArchiveByteStream.withFileStream(fd: fd, automaticClose: false) { output in
                                _ = try ArchiveByteStream.process(readingFrom: decompressed, writingTo: output)
                            }
                        }
                        try reader.drain()
                    }
                }
            }
        } catch {
            if reader.failure is OperationCancelled { throw OperationCancelled() }
            throw ArchiverError("Unpacking failed: \(reader.failure.map { "\($0)" } ?? "\(error)"). Nothing was put in place.")
        }
        guard reader.badParts.isEmpty else {
            throw ArchiverError("Part(s) \(reader.badParts.joined(separator: ", ")) are damaged. Nothing was put in place.")
        }
    }

    /// Moves `source` to `target` with a rename. Works around a locked flag or a read-only folder
    /// on the moved item, then puts them back.
    static func place(_ source: String, at target: String, mtime: String?) throws {
        let parent = (target as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        var st = stat()
        guard lstat(source, &st) == 0 else { throw ArchiverError("\(source) is missing from the staging folder.") }
        let isDirectory = st.st_mode & S_IFMT == S_IFDIR
        let lockedFlags = st.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND)
        let needsWrite = isDirectory && st.st_mode & S_IWUSR == 0
        if lockedFlags != 0 { lchflags(source, st.st_flags & ~lockedFlags) }
        if needsWrite { chmod(source, (st.st_mode & 0o7777) | S_IWUSR) }

        if rename(source, target) != 0 {
            let code = errno
            do {
                guard code == EXDEV else { throw ArchiverError(String(cString: strerror(code))) }
                try copyAcrossVolumes(source, to: target)
            } catch {
                if needsWrite { chmod(source, st.st_mode & 0o7777) }
                if lockedFlags != 0 { lchflags(source, st.st_flags) }
                throw ArchiverError("Couldn't move \(target) into place: \(error)")
            }
        }
        if needsWrite { chmod(target, st.st_mode & 0o7777) }
        // Moving a folder can touch its modification time. Put the archived one back.
        if let mtime, let time = timespec(mtime) {
            var times = [time, time]
            utimensat(AT_FDCWD, target, &times, AT_SYMLINK_NOFOLLOW)
        }
        if lockedFlags != 0 { lchflags(target, st.st_flags) }
    }

    /// Prefix of the copy made next to a root on another volume before it's renamed into place.
    static let placingPrefix = ".apparchiver-placing-"

    /// Moves `source` to `target` on another volume. Apple Archive copies it into a folder next
    /// to the target, the same way a restore unpacks, so it keeps everything the archive did:
    /// attributes, ACLs, flags, hard links and, as root, owners. Then the copy is renamed into
    /// place and the source deleted. A copy left by an interrupted try is replaced.
    static func copyAcrossVolumes(_ source: String, to target: String) throws {
        let folder = (target as NSString).deletingLastPathComponent
        let name = (source as NSString).lastPathComponent
        let holder = (folder as NSString).appendingPathComponent(placingPrefix + (target as NSString).lastPathComponent)
        if Paths.exists(holder) { try Deleter.remove(holder) }
        try FileManager.default.createDirectory(atPath: holder, withIntermediateDirectories: false)
        do {
            try ArchiveStream.withExtractStream(extractingTo: FilePath(holder), flags: [.ignoreOperationNotPermitted]) { extractor in
                try Records.writeRoots([name], base: (source as NSString).deletingLastPathComponent, to: extractor,
                                       keySet: Keys.archiveSet, flags: [])
            }
            guard rename((holder as NSString).appendingPathComponent(name), target) == 0 else {
                throw ArchiverError(String(cString: strerror(errno)))
            }
        } catch {
            try? Deleter.remove(holder)
            throw ArchiverError("Copying to the other drive failed: \(error)")
        }
        try Deleter.remove(holder)
        try Deleter.remove(source)
    }

    static func timespec(_ text: String) -> Darwin.timespec? {
        let parts = text.split(separator: ".")
        guard parts.count == 2, let seconds = Int(parts[0]), let nanoseconds = Int(parts[1]) else { return nil }
        return Darwin.timespec(tv_sec: seconds, tv_nsec: nanoseconds)
    }

    static func runPostRestore(_ steps: [String], roots: [String], launchAgents: [String] = []) -> [String] {
        var notes: [String] = []
        for step in steps {
            switch step {
            case "launchServices":
                let tool = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
                for root in roots where root.hasSuffix(".app") {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: tool)
                    process.arguments = ["-f", root]
                    try? process.run()
                    process.waitUntilExit()
                }
            case "preferences":
                // cfprefsd caches preferences and may still remember the deleted ones. Restarting
                // it makes apps read the restored files. launchd starts it again on demand.
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                let preferences = (home as NSString).appendingPathComponent("Library/Preferences")
                if roots.contains(where: { Paths.isInside($0, preferences) || Paths.isInside(preferences, $0) }) {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
                    process.arguments = ["-u", NSUserName(), "cfprefsd"]
                    process.standardError = FileHandle.nullDevice
                    try? process.run()
                    process.waitUntilExit()
                }
            case "launchd":
                for job in launchAgents where roots.contains(where: { Paths.isInside(job, $0) }) {
                    if !LaunchJobs.load(job) {
                        notes.append("Couldn't start \(job). It starts at the next login or restart, or when the app starts it.")
                    }
                }
            case "steam":
                if ProcessCheck.isRunning(named: "steam_osx") {
                    notes.append("Steam is open. Quit and reopen it so it sees the restored game.")
                }
            case "crossover":
                if ProcessCheck.isRunning(named: "CrossOver") {
                    notes.append("CrossOver is open. Quit and reopen it so it sees the restored bottle.")
                }
            default:
                notes.append("Unknown post-restore step \(step) was skipped.")
            }
        }
        return notes
    }
}
