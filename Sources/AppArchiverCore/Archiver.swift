import AppKit
@preconcurrency import AppleArchive
import Foundation
import System

public enum CompressionChoice: String, Sendable, CaseIterable {
    case lzfse
    case lzma

    var archiveCompression: ArchiveCompression {
        switch self {
        case .lzfse: return .lzfse
        case .lzma: return .lzma
        }
    }
}

/// Progress callbacks. Called on the thread that runs the operation.
public struct Events {
    public var step: (String) -> Void
    /// Bytes done so far, and the total if known.
    public var bytes: (Int64, Int64?) -> Void
    /// Asked at points where the operation can stop and undo what it did so far.
    public var isCancelled: () -> Bool
    /// Told false once the operation is past the last point it can stop, such as when it starts
    /// moving originals to the Trash.
    public var cancellable: (Bool) -> Void

    public init(step: @escaping (String) -> Void = { _ in }, bytes: @escaping (Int64, Int64?) -> Void = { _, _ in },
                isCancelled: @escaping () -> Bool = { false }, cancellable: @escaping (Bool) -> Void = { _ in }) {
        self.step = step
        self.bytes = bytes
        self.isCancelled = isCancelled
        self.cancellable = cancellable
    }

    public static var none: Events { Events() }

    func checkCancelled() throws {
        if isCancelled() { throw OperationCancelled() }
    }
}

public struct ArchiveOptions: Sendable {
    public var destination: URL
    public var compression: CompressionChoice
    /// Part size in bytes. nil picks one for the destination's file system.
    public var partSize: Int64?
    public var deleteOriginals: Bool
    /// Leave a shortcut where the app was, once it's in the Trash. See `Shortcut`.
    public var leaveShortcut: Bool
    /// The program the shortcut runs. Nil uses the one next to the running program.
    public var shortcutLauncher: URL?

    public init(destination: URL, compression: CompressionChoice = .lzfse, partSize: Int64? = nil, deleteOriginals: Bool = false,
                leaveShortcut: Bool = false, shortcutLauncher: URL? = nil) {
        self.destination = destination
        self.compression = compression
        self.partSize = partSize
        self.deleteOriginals = deleteOriginals
        self.leaveShortcut = leaveShortcut
        self.shortcutLauncher = shortcutLauncher
    }
}

public struct ArchiveResult: Sendable {
    public var package: ArchivePackage
    public var info: ArchiveInfo
    public var verification: VerifyReport
    /// Originals moved to the Trash.
    public var deletedRoots: [String]
    /// Where they are in the Trash.
    public var trashedPaths: [String] = []
    /// Where the shortcut to the archive went, if one was left.
    public var shortcutPath: String?
    /// Why a shortcut that was asked for wasn't left.
    public var shortcutProblem: String?

    /// The folders in the Trash that hold the originals, one for each volume they were on.
    public var trashFolders: [String] {
        var folders: [String] = []
        for (root, trashed) in zip(deletedRoots, trashedPaths) where trashed.hasSuffix(root) {
            let folder = String(trashed.dropLast(root.count))
            if !folders.contains(folder) { folders.append(folder) }
        }
        return folders
    }
}

public enum Archiver {
    /// The same everywhere: under FAT32's 4 GB file limit, and small enough that sync services
    /// upload, download and resume one part at a time.
    public static let defaultPartSize: Int64 = 1 << 30

    public static func partSize(for destination: URL) -> Int64 {
        defaultPartSize
    }

    public static func archive(
        _ plan: Plan,
        options: ArchiveOptions,
        journal: Journal = Journal(),
        events: Events = .none
    ) throws -> ArchiveResult {
        if plan.needsFullDiskAccess {
            let list = plan.unreadable.prefix(10).joined(separator: "\n  ")
            throw ArchiverError("App Archiver can't read \(plan.unreadable.count) path(s), so it can't archive this item:\n  \(list)\nmacOS protects other apps' data. Give App Archiver (or the Terminal app running this command) Full Disk Access under System Settings > Privacy & Security > Full Disk Access.")
        }
        let reader = try Privileges.operations(admin: plan.readNeedsAdmin, for: "Reading \(plan.unreadable.first ?? "some files")")
        if plan.helperReadsProtectedData, let helper = reader as? HelperClient, helper.hasFullDiskAccess() == false {
            throw ArchiverError(HelperInfo.fullDiskAccessHint)
        }
        try ensureNotRunning(plan.roots)
        // Asked now, while the app is still there to look at.
        let leavesShortcut = options.leaveShortcut && options.deleteOriginals && Shortcut.canLeave(for: plan)
        if options.deleteOriginals {
            let blocked = plan.deleteBlockers(helperInstalled: Privileges.helper != nil).sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
            guard blocked.isEmpty else {
                throw ArchiverError("App Archiver can't delete these originals, so it didn't start:\n  \(blocked.joined(separator: "\n  "))\nArchive without deleting the originals instead.")
            }
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: options.destination.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ArchiverError("The destination \(options.destination.path) isn't a folder that exists.")
        }
        if plan.roots.contains(where: { Paths.isInside(options.destination.path, $0) }) {
            throw ArchiverError("The destination is inside the item being archived.")
        }

        let partSize = options.partSize ?? partSize(for: options.destination)
        // Written in a scratch folder on the same drive and moved into the destination once checked.
        // A sync service such as iCloud Drive then sees one finished archive appear, instead of a
        // package that changes for minutes, and an unfinished or cancelled one never syncs.
        let scratch = scratchFolder(for: options.destination)
        let name = uniquePackageURL(in: options.destination, name: plan.item.name).lastPathComponent
        var package = ArchivePackage(url: scratch?.appendingPathComponent(name) ?? options.destination.appendingPathComponent(name))

        var entry = JournalEntry(kind: .archive, state: .writing, itemName: plan.item.name,
                                 archivePath: package.url.path, roots: plan.roots)
        entry.deleteOriginals = options.deleteOriginals
        entry.rootsToDelete = plan.rootsToDelete
        entry.adminRoots = plan.adminRoots
        let loadedAgents = LaunchJobs.loaded(in: plan.roots)
        entry.launchAgents = loadedAgents
        try journal.save(entry)

        // Stopping before the originals are touched removes the unfinished archive.
        func abandon() -> OperationCancelled {
            try? Deleter.remove(package.url.path)
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
            journal.finish(entry)
            return OperationCancelled()
        }

        // Under a free name: another archive of the item may have appeared while this one was written.
        func moveIntoPlace() throws {
            guard let scratch else { return }
            let destination = uniquePackageURL(in: options.destination, name: plan.item.name)
            try FileManager.default.moveItem(at: package.url, to: destination)
            try? FileManager.default.removeItem(at: scratch)
            package = ArchivePackage(url: destination)
            entry.archivePath = destination.path
        }

        try FileManager.default.createDirectory(at: package.dataURL, withIntermediateDirectories: true)

        events.step("Writing \(package.url.lastPathComponent)")
        let writer = PartWriter(folder: package.dataURL, partSize: partSize)
        writer.onProgress = { events.bytes($0, nil) }
        writer.isCancelled = events.isCancelled
        do {
            try ArchiveByteStream.withStream(wrapping: writer) { raw in
                try ArchiveByteStream.withCompressionStream(
                    using: options.compression.archiveCompression, writingTo: raw, blockSize: 4 << 20
                ) { compressed in
                    if reader is LocalFileOperations {
                        try ArchiveStream.withEncodeStream(writingTo: compressed) { encoder in
                            try Records.writeRoots(plan.roots.map(Paths.relativeToRoot), base: "/", to: encoder,
                                                   keySet: Keys.archiveSet, flags: [.archiveDeduplicateData])
                        }
                    } else {
                        // The helper reads the files and sends the archive stream through a pipe.
                        let request = WriteRequest(relativeRoots: plan.roots.map(Paths.relativeToRoot), base: "/",
                                                   keys: Keys.archive, deduplicate: true)
                        try Pipeline.read(from: { try reader.writeArchive(request, to: $0) }) { fd in
                            try ArchiveByteStream.withFileStream(fd: fd, automaticClose: false) { input in
                                _ = try ArchiveByteStream.process(readingFrom: input, writingTo: compressed)
                            }
                        }
                    }
                }
            }
            try writer.close()
        } catch {
            if writer.failure is OperationCancelled || events.isCancelled() { throw abandon() }
            let reason = writer.failure.map { "\($0)" } ?? "\(error)"
            throw ArchiverError("Writing the archive failed: \(reason). The unfinished archive is at \(package.url.path); run `apparchiver recover` to remove it.")
        }

        if plan.item.profile.kind == .appBundle {
            writeIcon(of: plan.item.path, to: package.iconURL)
        } else if plan.item.profile.id == "steam", let app = Steam.mainApp(in: plan.item.path) {
            writeIcon(of: app, to: package.iconURL)
        }

        var info = ArchiveInfo(
            formatVersion: ArchiveInfo.currentFormatVersion,
            id: entry.id,
            item: .init(name: plan.item.name, profile: plan.item.profile.id, kind: plan.item.profile.kind.rawValue,
                        path: plan.item.path, bundleIdentifier: plan.item.bundleIdentifier, version: plan.item.version),
            roots: plan.roots,
            createdAt: Date(),
            verifiedAt: nil,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            userID: getuid(),
            userName: NSUserName(),
            compression: options.compression.rawValue,
            partSize: partSize,
            parts: writer.parts,
            totals: .init(entries: 0, files: plan.files, directories: plan.directories, symlinks: plan.symlinks,
                          logicalBytes: plan.logicalBytes, allocatedBytes: plan.allocatedBytes,
                          archiveBytes: writer.totalBytes),
            state: .unverified,
            warnings: plan.warnings,
            postRestore: plan.postRestore,
            sharedRoots: plan.sharedWith.isEmpty ? nil : plan.roots.filter { plan.sharedWith[$0] != nil },
            launchAgents: loadedAgents.isEmpty ? nil : loadedAgents,
            adminRoots: plan.adminRoots.isEmpty ? nil : plan.adminRoots,
            readNeedsAdmin: plan.readNeedsAdmin ? true : nil
        )
        try package.writeInfo(info)

        entry.state = .verifying
        try journal.save(entry)
        events.step("Reading the archive back and checking it")
        let report: VerifyReport
        do {
            report = try Verifier.verify(package, info: info, writeManifest: true, compareWithDisk: true, events: events)
        } catch is OperationCancelled {
            throw abandon()
        }
        guard report.passed else {
            // Kept where the user looks for it, as an archive marked unverified.
            try? moveIntoPlace()
            journal.finish(entry)
            throw ArchiverError("The archive didn't pass verification, so nothing was deleted. It stays at \(package.url.path), marked unverified.\n\(report.summary)")
        }
        info.state = .verified
        info.verifiedAt = Date()
        info.totals.entries = report.entries
        try package.writeInfo(info)
        do {
            try moveIntoPlace()
        } catch {
            journal.finish(entry)
            throw ArchiverError("The archive is verified, but it couldn't be moved into \(options.destination.path), so nothing was deleted. It's at \(package.url.path). \(error.localizedDescription)")
        }
        entry.state = .verified
        try journal.save(entry)

        if events.isCancelled() { throw abandon() }
        events.cancellable(false)

        var deleted: [String] = []
        var trashed: [String] = []
        if options.deleteOriginals {
            try ensureNotRunning(plan.roots)
            entry.state = .deleting
            try journal.save(entry)
            for job in loadedAgents { LaunchJobs.unload(job) }
            let tag = Deleter.tag(for: entry)
            let admin = Set(plan.adminRoots)
            func operations(_ root: String) throws -> any FileOperations {
                try Privileges.operations(admin: admin.contains(root), for: "Deleting \(root)")
            }
            events.step("Moving the originals to the Trash")
            do {
                try Deleter.moveAside(plan.rootsToDelete, tag: tag, operations: operations)
            } catch {
                // Nothing was deleted. The archive is complete, so the operation is over.
                for job in loadedAgents { _ = LaunchJobs.load(job) }
                journal.finish(entry)
                throw ArchiverError("The archive is complete and verified at \(package.url.path), but the originals stay. \(error)")
            }
            let folderName = Trash.folderName(itemName: info.item.name, date: entry.startedAt)
            for root in plan.rootsToDelete {
                events.step("Moving \(root) to the Trash")
                trashed.append(try Deleter.trashAside(of: root, tag: tag, folderName: folderName, operations: operations(root)))
                deleted.append(root)
                entry.deletedRoots = deleted
                try journal.save(entry)
            }
        }
        journal.finish(entry)
        var result = ArchiveResult(package: package, info: info, verification: report, deletedRoots: deleted, trashedPaths: trashed)
        if leavesShortcut, deleted.contains(plan.item.path) {
            events.step("Leaving a shortcut to the archive")
            do {
                // Its icon falls back on the copy in the Trash when the archive has no picture.
                let trashedApp = zip(deleted, trashed).first { $0.0 == plan.item.path }?.1 ?? plan.item.path
                guard let launcher = options.shortcutLauncher ?? Shortcut.defaultLauncher else {
                    throw ArchiverError("The shortcut program is missing from App Archiver.")
                }
                let built = try Shortcut.build(appPath: trashedApp, name: plan.item.name, bundleIdentifier: plan.item.bundleIdentifier,
                                               archiveID: info.id, archivePath: package.url.path,
                                               picture: package.iconURL, launcher: launcher)
                try Shortcut.install(built, at: plan.item.path)
                result.shortcutPath = plan.item.path
            } catch {
                result.shortcutProblem = "\(error)"
            }
        }
        return result
    }

    static func ensureNotRunning(_ roots: [String]) throws {
        let running = ProcessCheck.processes(using: roots)
        guard running.isEmpty else {
            let list = running.prefix(5).map(\.description).joined(separator: "\n  ")
            throw ArchiverError("Quit the app first. These processes use its files:\n  \(list)")
        }
    }

    /// A new folder for writing an archive bound for `destination`, on the same drive so moving
    /// the finished archive in is a rename. Nil when there's none, and the archive is written in place.
    static func scratchFolder(for destination: URL) -> URL? {
        guard let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                        appropriateFor: destination, create: true) else { return nil }
        func volume(_ url: URL) -> NSObject? {
            (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        }
        guard let here = volume(folder), let there = volume(destination), here.isEqual(there) else {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        return folder
    }

    static func uniquePackageURL(in folder: URL, name: String) -> URL {
        let safeName = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var candidate = folder.appendingPathComponent("\(safeName).\(ArchivePackage.fileExtension)")
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(safeName) \(number).\(ArchivePackage.fileExtension)")
            number += 1
        }
        return candidate
    }

    static func writeIcon(of path: String, to url: URL) {
        let image = NSWorkspace.shared.icon(forFile: path)
        var rect = NSRect(x: 0, y: 0, width: 512, height: 512)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
