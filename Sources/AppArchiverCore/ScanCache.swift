import CoreServices
import Foundation

/// What walking one path found. It doesn't depend on the rest of the plan, so plans that share a
/// path reuse it, and so does the next refresh when nothing inside the path changed.
public struct PathScan: Codable, Sendable, Equatable {
    public struct Link: Codable, Sendable, Equatable {
        public var path: String
        public var target: String
    }

    /// The path itself, when it was walked. A path replaced or changed since gets walked again.
    public struct Stamp: Codable, Sendable, Equatable {
        var device: Int64
        var inode: UInt64
        var modified: Double
        var size: Int64

        init(_ st: stat) {
            device = Int64(st.st_dev)
            inode = UInt64(st.st_ino)
            modified = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
            size = Int64(st.st_size)
        }

        static func of(_ path: String) -> Stamp? {
            var st = stat()
            return lstat(path, &st) == 0 ? Stamp(st) : nil
        }
    }

    var stamp: Stamp?
    var isFolder = false
    var directories = 0
    var files = 0
    var symlinks = 0
    /// Everything inside that isn't a folder, and the path itself if it isn't one.
    var entries = 0
    var logicalBytes: Int64 = 0
    var allocatedBytes: Int64 = 0
    /// The first folder inside that couldn't be listed.
    var unlisted: String?
    /// Why changing or putting back the path needs admin rights, for the first file that does.
    var adminReason: String?
    /// Why macOS doesn't let anyone delete the path.
    var cannotDelete: String?
    var unreadable: [String] = []
    /// macOS privacy protection blocked reading something.
    var privacyBlocked = false
    /// Only an admin can read something.
    var readNeedsAdmin = false
    /// Symlinks inside that point outside the path, with their resolved targets.
    var links: [Link] = []

    static func walking(_ root: String) -> PathScan {
        var scan = PathScan()
        let uid = getuid()
        Planner.walk(root, unlisted: { scan.unlisted = scan.unlisted ?? $0 }) { path, st in
            if path == root {
                scan.stamp = Stamp(st)
                scan.isFolder = st.st_mode & S_IFMT == S_IFDIR
            }
            if st.st_mode & S_IFMT != S_IFDIR { scan.entries += 1 }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                scan.directories += 1
                if st.st_uid != uid, access(path, W_OK) != 0, scan.adminReason == nil {
                    scan.adminReason = "\(path) belongs to another user, such as the system, so deleting it needs admin rights."
                }
            case S_IFLNK:
                scan.symlinks += 1
                if let target = Planner.resolvedLinkTarget(path), !Paths.isInside(target, root) {
                    scan.links.append(Link(path: path, target: target))
                }
            default:
                scan.files += 1
                scan.logicalBytes += Int64(st.st_size)
            }
            scan.allocatedBytes += Int64(st.st_blocks) * 512
            if st.st_flags & UInt32(SF_RESTRICTED) != 0, scan.cannotDelete == nil {
                scan.cannotDelete = "\(path) is protected by macOS (System Integrity Protection)."
            }
            if st.st_flags & UInt32(SF_IMMUTABLE | SF_APPEND) != 0, scan.adminReason == nil {
                scan.adminReason = "\(path) has a system lock that only an admin can remove."
            }
            // Files owned by someone else need admin rights to put back with their owner.
            if st.st_uid != uid, scan.adminReason == nil {
                scan.adminReason = "\(path) belongs to another user, such as the system, so restoring it needs admin rights."
            }
            if access(path, R_OK) != 0, st.st_mode & S_IFMT != S_IFLNK {
                if errno == EPERM {
                    scan.privacyBlocked = true
                } else {
                    scan.readNeedsAdmin = true
                    if scan.adminReason == nil { scan.adminReason = "Only an admin can read \(path)." }
                }
                scan.unreadable.append(path)
            }
        }
        return scan
    }
}

/// Scans of paths, kept between refreshes and launches. A scan is reused until something inside
/// its path changes, which macOS's record of file system changes tells.
public final class ScanCache: @unchecked Sendable {
    private let lock = NSLock()
    private var scans: [String: PathScan]
    /// Paths scanned or reused since `startPass`.
    private var used: Set<String> = []
    /// The volume that the change record covers. Paths elsewhere are always walked again.
    private let device: Int64

    public init(_ scans: [String: PathScan] = [:], device: Int64 = ScanCache.homeDevice) {
        self.scans = scans
        self.device = device
    }

    public static var homeDevice: Int64 {
        var st = stat()
        return stat(Paths.home, &st) == 0 ? Int64(st.st_dev) : -1
    }

    public var all: [String: PathScan] { lock.withLock { scans } }

    func scan(_ path: String) -> PathScan {
        let cached = lock.withLock {
            used.insert(path)
            return scans[path]
        }
        // Scans with unreadable files are walked again: granting Full Disk Access or installing
        // the helper changes them without changing any file.
        if let cached, let stamp = cached.stamp, stamp.device == device, cached.unreadable.isEmpty,
           PathScan.Stamp.of(path) == stamp {
            return cached
        }
        let fresh = PathScan.walking(path)
        lock.withLock { scans[path] = fresh }
        return fresh
    }

    /// Forgets the scans that the changes may have made out of date.
    public func forget(_ changes: FolderChanges) {
        lock.withLock {
            if changes.everything {
                scans = [:]
                return
            }
            var stale: Set<String> = []
            for folder in changes.folders {
                // The changed folder and every folder it's in: their scans counted what changed.
                var path = folder
                while true {
                    if scans[path] != nil { stale.insert(path) }
                    if path == "/" { break }
                    path = (path as NSString).deletingLastPathComponent
                }
            }
            for (path, scan) in scans where !stale.contains(path) {
                // A file's changes show up as changes to its folder.
                if !scan.isFolder, changes.folders.contains((path as NSString).deletingLastPathComponent) {
                    stale.insert(path)
                } else if changes.trees.contains(where: { Paths.isInside(path, $0) }) {
                    stale.insert(path)
                }
            }
            for path in stale { scans[path] = nil }
        }
    }

    public func startPass() {
        lock.withLock { used = [] }
    }

    /// Forgets the scans the pass since `startPass` didn't use, such as those of deleted apps.
    public func finishPass() {
        lock.withLock { scans = scans.filter { used.contains($0.key) } }
    }
}

/// The folders whose contents changed since a moment recorded earlier, from macOS's record of
/// file system changes (FSEvents).
public struct FolderChanges: Sendable {
    /// Folders with an item inside added, removed or changed.
    public var folders: Set<String> = []
    /// Folders where anything inside, at any depth, may have changed.
    public var trees: Set<String> = []
    /// The record couldn't say, so treat everything as changed.
    public var everything = false

    public init(folders: Set<String> = [], trees: Set<String> = [], everything: Bool = false) {
        self.folders = folders
        self.trees = trees
        self.everything = everything
    }

    public static let all = FolderChanges(everything: true)

    /// The latest moment in the record. Save it before a refresh looks at the disk, and ask for
    /// the changes since then at the next one.
    public static var now: UInt64 { FSEventsGetCurrentEventId() }

    /// Identifies the record of the volume the home folder is on. It changes when macOS starts
    /// a new record, and moments from the old one mean nothing then.
    public static var recordID: String? {
        var st = stat()
        guard stat(Paths.home, &st) == 0, let uuid = FSEventsCopyUUIDForDevice(st.st_dev) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// Reads the record from `moment` to now. Gives `all` if that takes longer than `timeout`
    /// seconds or the record has gaps.
    public static func since(_ moment: UInt64, timeout: TimeInterval = 60) -> FolderChanges {
        final class Reader: @unchecked Sendable {
            var changes = FolderChanges()
            let done = DispatchSemaphore(value: 0)
        }
        let reader = Reader()
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(reader).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let reader = Unmanaged<Reader>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            for index in 0..<min(count, paths.count) {
                let flag = Int(flags[index])
                if flag & kFSEventStreamEventFlagHistoryDone != 0 {
                    reader.done.signal()
                    continue
                }
                if flag & (kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged) != 0 {
                    reader.changes.everything = true
                }
                var path = paths[index]
                while path.count > 1, path.hasSuffix("/") { path.removeLast() }
                // The record gives real paths. Stored paths may use the shorter /var and /tmp.
                let forms = path.hasPrefix("/private/") ? [path, String(path.dropFirst("/private".count))] : [path]
                for form in forms {
                    if flag & kFSEventStreamEventFlagMustScanSubDirs != 0 {
                        reader.changes.trees.insert(form)
                    } else {
                        reader.changes.folders.insert(form)
                    }
                }
            }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, ["/"] as CFArray, moment, 0,
                                               UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
        else { return .all }
        let queue = DispatchQueue(label: "com.martinrusetski.apparchiver.folder-changes")
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return .all
        }
        let finished = reader.done.wait(timeout: .now() + timeout) == .success
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        // Callbacks run on the queue; this waits for any still running.
        return queue.sync { finished ? reader.changes : .all }
    }
}

/// When a refresh started, in macOS's record of file system changes.
public struct ScanMark: Codable, Sendable {
    public var recordID: String?
    public var moment: UInt64
    public var savedAt: Date

    public init(recordID: String? = FolderChanges.recordID, moment: UInt64, savedAt: Date = Date()) {
        self.recordID = recordID
        self.moment = moment
        self.savedAt = savedAt
    }

    /// What changed since the mark. Reading a long stretch of the record takes a while, so after
    /// a few days everything counts as changed.
    public func changes() -> FolderChanges {
        guard recordID != nil, recordID == FolderChanges.recordID, Date().timeIntervalSince(savedAt) < 3 * 86_400 else {
            return .all
        }
        return FolderChanges.since(moment)
    }
}

/// The scans as the last finished refresh left them.
public struct SavedScans: Codable {
    static let currentVersion = 1
    var version = currentVersion
    public var mark: ScanMark
    public var scans: [String: PathScan]

    public static var url: URL { SupportDirectory.url.appendingPathComponent("Scans.json") }

    public static func load(from url: URL = url) -> SavedScans? {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(SavedScans.self, from: data),
              saved.version == currentVersion else { return nil }
        return saved
    }

    public static func save(_ cache: ScanCache, mark: ScanMark, to url: URL = url) {
        guard let data = try? JSONEncoder().encode(SavedScans(mark: mark, scans: cache.all)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
