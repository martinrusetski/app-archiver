import Foundation

/// A record of an operation in progress, saved before each step so a crash can be cleaned up.
public struct JournalEntry: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case archive, restore }

    public enum State: String, Codable, Sendable {
        // Archive
        case writing
        case verifying
        case verified
        case deleting
        // Restore
        case extracting
        case placing
    }

    public var id: String
    public var kind: Kind
    public var state: State
    public var startedAt: Date
    public var itemName: String
    public var archivePath: String
    public var roots: [String]

    // Archive
    public var deleteOriginals = false
    public var deletedRoots: [String] = []
    /// Roots to delete, without shared ones. Nil in journals from before shared paths.
    public var rootsToDelete: [String]?
    /// Launch agents and daemons to unload before deleting.
    public var launchAgents: [String]?
    /// Roots the helper deletes or puts back.
    public var adminRoots: [String]?

    // Restore
    public var stagingPath: String?
    /// Prefix added to every root, for restoring somewhere other than the original place.
    public var rootPrefix: String?
    public var rootsToPlace: [String] = []
    public var placedRoots: [String] = []

    public init(kind: Kind, state: State, itemName: String, archivePath: String, roots: [String]) {
        self.id = UUID().uuidString
        self.kind = kind
        self.state = state
        self.startedAt = Date()
        self.itemName = itemName
        self.archivePath = archivePath
        self.roots = roots
    }
}

public struct Journal: Sendable {
    public let folder: URL

    public init(folder: URL = SupportDirectory.url.appendingPathComponent("Journal", isDirectory: true)) {
        self.folder = folder
    }

    private func url(for entry: JournalEntry) -> URL {
        folder.appendingPathComponent("\(entry.id).json")
    }

    public func save(_ entry: JournalEntry) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entry)
        try data.write(to: url(for: entry), options: .atomic)
        // The journal is only useful if it reaches the disk before the step it describes.
        if let handle = try? FileHandle(forWritingTo: url(for: entry)) {
            _ = fcntl(handle.fileDescriptor, F_FULLFSYNC)
            try? handle.close()
        }
    }

    public func finish(_ entry: JournalEntry) {
        try? FileManager.default.removeItem(at: url(for: entry))
    }

    public func pending() -> [JournalEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(JournalEntry.self, from: Data(contentsOf: $0)) }
            .sorted { $0.startedAt < $1.startedAt }
    }
}

/// Finishes or undoes operations that a crash, a quit or an unplugged drive interrupted.
public enum Recovery {
    /// What `recover` would do, in one sentence.
    public static func describe(_ entry: JournalEntry) -> String {
        switch (entry.kind, entry.state) {
        case (.archive, .writing), (.archive, .verifying):
            return "Archiving \(entry.itemName) stopped before the archive was checked. Recovery deletes the unfinished archive at \(entry.archivePath). The originals are untouched."
        case (.archive, .verified) where !entry.deleteOriginals:
            return "Archiving \(entry.itemName) finished. Recovery only clears the journal."
        case (.archive, .verified), (.archive, .deleting):
            let left = (entry.rootsToDelete ?? entry.roots).filter { !entry.deletedRoots.contains($0) }
            return "Archiving \(entry.itemName) was verified, but deleting the originals didn't finish. Recovery moves the rest to the Trash: \(left.joined(separator: ", "))."
        case (.restore, .extracting):
            return "Restoring \(entry.itemName) stopped while unpacking. Nothing was put in place yet. Recovery deletes the staging folder \(entry.stagingPath ?? "-")."
        case (.restore, .placing):
            let left = entry.rootsToPlace.filter { !entry.placedRoots.contains($0) }
            return "Restoring \(entry.itemName) stopped while moving files into place. Recovery moves the rest into place: \(left.joined(separator: ", "))."
        default:
            return "Unknown state \(entry.state.rawValue) for \(entry.kind.rawValue) of \(entry.itemName). Recovery only clears the journal."
        }
    }

    public static func recover(_ entry: JournalEntry, journal: Journal) throws {
        var entry = entry
        switch (entry.kind, entry.state) {
        case (.archive, .writing), (.archive, .verifying):
            try Deleter.remove(entry.archivePath)
            // And the scratch folder it was written in, which macOS names NSIRD_ in TemporaryItems.
            let folder = (entry.archivePath as NSString).deletingLastPathComponent
            if folder.contains("/TemporaryItems/"), (try? FileManager.default.contentsOfDirectory(atPath: folder))?.isEmpty == true {
                try? FileManager.default.removeItem(atPath: folder)
            }
        case (.archive, .verified), (.archive, .deleting):
            guard entry.deleteOriginals else { break }
            let info = try ArchivePackage(url: URL(fileURLWithPath: entry.archivePath)).readInfo()
            guard info.state == .verified else {
                throw ArchiverError("The archive at \(entry.archivePath) isn't marked verified, so the originals stay.")
            }
            let tag = Deleter.tag(for: entry)
            let left = (entry.rootsToDelete ?? entry.roots).filter { !entry.deletedRoots.contains($0) }
            for job in entry.launchAgents ?? [] { LaunchJobs.unload(job) }
            let admin = Set(entry.adminRoots ?? [])
            func operations(_ root: String) throws -> any FileOperations {
                try Privileges.operations(admin: admin.contains(root), for: "Deleting \(root)")
            }
            // Roots already moved aside go to the Trash from there. The rest are moved aside first, all or nothing.
            let aside = left.filter { !Paths.exists($0) && Paths.exists(Deleter.asidePath(for: $0, tag: tag)) }
            let notYet = left.filter { Paths.exists($0) }
            try Deleter.moveAside(notYet, tag: tag, operations: operations)
            let folderName = Trash.folderName(itemName: entry.itemName, date: entry.startedAt)
            for root in aside + notYet {
                _ = try Deleter.trashAside(of: root, tag: tag, folderName: folderName, operations: operations(root))
                entry.deletedRoots.append(root)
                try journal.save(entry)
            }
        case (.restore, .extracting):
            if let staging = entry.stagingPath {
                try Privileges.operations(admin: !(entry.adminRoots ?? []).isEmpty, for: "Removing \(staging)").remove(staging)
            }
        case (.restore, .placing):
            guard let staging = entry.stagingPath else { break }
            let admin = Set(entry.adminRoots ?? [])
            for root in entry.rootsToPlace where !entry.placedRoots.contains(root) {
                let source = (staging as NSString).appendingPathComponent(Paths.relativeToRoot(root))
                let target = Restorer.target(for: root, prefix: entry.rootPrefix)
                if Paths.exists(source), !Paths.exists(target) {
                    try Privileges.operations(admin: admin.contains(root), for: "Restoring \(root)")
                        .place(source, at: target, mtime: nil)
                }
                entry.placedRoots.append(root)
                try journal.save(entry)
            }
            try Privileges.operations(admin: !admin.isEmpty, for: "Removing \(staging)").remove(staging)
        default:
            break
        }
        journal.finish(entry)
    }
}
