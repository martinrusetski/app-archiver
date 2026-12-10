import Foundation

/// An archive the app knows about, including ones on drives that aren't connected right now.
public struct LibraryEntry: Sendable, Identifiable, Equatable {
    public var path: String
    public var info: ArchiveInfo
    /// The archive is reachable now: its drive is connected and Info.json reads.
    public var isAvailable: Bool
    /// At least one of the archive's original paths exists, so a restore would hit existing files.
    public var isInstalled: Bool
    /// The last time the archive was read back and checked after it was made.
    public var lastCheck: CheckRecord?
    public var id: String { path }

    /// When the archive was last found intact: at the last check, or when it was made and verified.
    public var lastIntact: Date? {
        if let lastCheck { return lastCheck.passed ? lastCheck.date : nil }
        return info.verifiedAt
    }

    /// The last check found it damaged.
    public var isDamaged: Bool { lastCheck?.passed == false }
    public var folder: String { (path as NSString).deletingLastPathComponent }
}

/// The result of reading an archive back and checking it.
public struct CheckRecord: Codable, Sendable, Equatable {
    public var date: Date
    public var passed: Bool

    public init(date: Date, passed: Bool) {
        self.date = date
        self.passed = passed
    }
}

/// Remembers folders that hold archives, and what was in them the last time they were reachable.
/// Any folder works: on this Mac, on another drive, or in a folder a sync service such as iCloud
/// Drive, Dropbox or Google Drive keeps.
public struct Library: Sendable {
    struct Stored: Codable {
        var folders: [String] = []
        var archives: [String: ArchiveInfo] = [:]
        /// Where new archives go unless one is given another folder.
        var defaultFolder: String?
        /// The last check of each archive, by archive ID. Kept here rather than in the archive, so
        /// a check doesn't change the archive or make a sync service upload it again.
        var checks: [String: CheckRecord]?
    }

    /// The default folder before one is chosen.
    public static var initialDefaultFolder: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("App Archives").path
    }

    public let url: URL
    /// Every change reads, changes and writes the whole file. This keeps two from overlapping,
    /// such as a check being recorded while the folders are rescanned.
    private static let lock = NSRecursiveLock()

    public init(url: URL = SupportDirectory.url.appendingPathComponent("Library.json")) {
        self.url = url
    }

    private func load() -> Stored {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url), let stored = try? decoder.decode(Stored.self, from: data) else {
            return Stored()
        }
        return stored
    }

    private func save(_ stored: Stored) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(stored).write(to: url, options: .atomic)
    }

    public var folders: [String] { load().folders }

    /// Where new archives go, shared by the app and the command-line tool.
    public var defaultFolder: String { load().defaultFolder ?? Self.initialDefaultFolder }

    public var hasChosenDefaultFolder: Bool { load().defaultFolder != nil }

    /// Makes `folder` the default for new archives and lists its archives.
    public func setDefaultFolder(_ folder: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var stored = load()
        let folder = Paths.normalize(folder)
        stored.defaultFolder = folder
        if !stored.folders.contains(folder) {
            stored.folders.append(folder)
            stored.folders.sort()
        }
        try save(stored)
    }

    public func addFolder(_ folder: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var stored = load()
        let folder = Paths.normalize(folder)
        if !stored.folders.contains(folder) {
            stored.folders.append(folder)
            stored.folders.sort()
            try save(stored)
        }
    }

    public func recordCheck(of info: ArchiveInfo, passed: Bool, at date: Date = Date()) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var stored = load()
        stored.checks = (stored.checks ?? [:]).merging([info.id: CheckRecord(date: date, passed: passed)]) { $1 }
        try save(stored)
    }

    /// Stops listing a folder and its archives. Doesn't touch the files.
    public func removeFolder(_ folder: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var stored = load()
        stored.folders.removeAll { $0 == folder }
        stored.archives = stored.archives.filter { ($0.key as NSString).deletingLastPathComponent != folder }
        try save(stored)
    }

    /// Rescans every reachable folder and returns all known archives, newest first.
    /// Archives in unreachable folders come from the last scan and are marked unavailable.
    public func entries() -> [LibraryEntry] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var stored = load()
        for folder in stored.folders where Self.isReachable(folder) {
            // A folder that can't be listed, such as on a drive being ejected, keeps what it had.
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            let previous = stored.archives
            stored.archives = stored.archives.filter { ($0.key as NSString).deletingLastPathComponent != folder }
            for name in names where name.hasSuffix(".\(ArchivePackage.fileExtension)") {
                let path = (folder as NSString).appendingPathComponent(name)
                let package = ArchivePackage(url: URL(fileURLWithPath: path))
                if package.infoIsDataless {
                    // Reading it would download it, and in iCloud Drive the whole archive. Use what
                    // was read last time. An archive never seen before is listed once it's downloaded.
                    if let known = previous[path] { stored.archives[path] = known }
                } else if let info = try? package.readInfo() {
                    stored.archives[path] = info
                    Self.keepIcon(of: package, info: info)
                } else if let known = previous[path] {
                    stored.archives[path] = known
                }
            }
        }
        try? save(stored)
        let checks = stored.checks ?? [:]
        return stored.archives.map { path, info in
            let package = ArchivePackage(url: URL(fileURLWithPath: path))
            let isAvailable = Paths.exists(path) && (package.infoIsDataless || Paths.exists(package.infoURL.path))
            return LibraryEntry(
                path: path,
                info: info,
                isAvailable: isAvailable,
                isInstalled: info.roots.filter { !(info.sharedRoots ?? []).contains($0) }.contains(where: Paths.exists),
                lastCheck: checks[info.id]
            )
        }
        .sorted { $0.info.createdAt > $1.info.createdAt }
    }

    /// The folder exists and, if it's under /Volumes, its drive is mounted. An ejected drive can
    /// leave an empty folder of its name in /Volumes, which would look like a drive with no archives.
    static func isReachable(_ folder: String) -> Bool {
        guard FileManager.default.fileExists(atPath: folder) else { return false }
        let parts = folder.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Volumes" else { return true }
        // The file system the folder is on. statfs follows links: /Volumes/Macintosh HD is a link to /.
        func mountPoint(_ path: String) -> String? {
            var fs = statfs()
            guard statfs(path, &fs) == 0 else { return nil }
            return withUnsafePointer(to: &fs.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
        }
        guard let drive = mountPoint("/Volumes/\(parts[1])"), let volumes = mountPoint("/Volumes") else { return false }
        return drive != volumes
    }

    /// A copy of the archive's icon, kept so it can be shown without looking inside the archive,
    /// which would download it once a sync service removed its local copy.
    public static func iconURL(for info: ArchiveInfo) -> URL {
        SupportDirectory.url.appendingPathComponent("Icons/\(info.id).png")
    }

    private static func keepIcon(of package: ArchivePackage, info: ArchiveInfo) {
        let kept = iconURL(for: info)
        guard !FileManager.default.fileExists(atPath: kept.path), !Cloud.provider.isDataless(package.iconURL),
              FileManager.default.fileExists(atPath: package.iconURL.path) else { return }
        try? FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: package.iconURL, to: kept)
    }
}
