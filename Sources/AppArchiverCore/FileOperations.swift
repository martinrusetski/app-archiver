@preconcurrency import AppleArchive
import Darwin
import Foundation
import System

/// What `FileOperations.writeArchive` writes.
public struct WriteRequest: Codable, Sendable, Equatable {
    /// Roots relative to `base`.
    public var relativeRoots: [String]
    public var base: String
    /// Apple Archive field keys, such as Keys.archive.
    public var keys: String
    /// Store files with the same data once.
    public var deduplicate: Bool

    public init(relativeRoots: [String], base: String, keys: String, deduplicate: Bool) {
        self.relativeRoots = relativeRoots
        self.base = base
        self.keys = keys
        self.deduplicate = deduplicate
    }
}

/// The file system steps that can need admin rights. App Archiver runs them itself, or asks its
/// helper, which runs the same code as root.
public protocol FileOperations: Sendable {
    /// Writes an uncompressed Apple Archive stream of the request's roots to `output`.
    func writeArchive(_ request: WriteRequest, to output: FileHandle) throws
    /// Unpacks an uncompressed Apple Archive stream from `input` into `staging`.
    /// `relativeRoots` are the archive's roots; folders above them belong to the user afterwards.
    func extract(from input: FileHandle, to staging: String, relativeRoots: [String]) throws
    /// Removes extended attributes `expected` doesn't list from files in `staging`.
    func removeExtraAttributes(_ expected: [EntryRecord], staging: String) throws
    /// Moves `source` to `target`, which must not exist.
    func place(_ source: String, at target: String, mtime: String?) throws
    /// Renames `root` aside for deleting. Returns the lock flags it cleared.
    func moveAside(_ root: String, tag: String) throws -> UInt32
    /// Undoes `moveAside`.
    func moveBack(_ root: String, tag: String, lockedFlags: UInt32) throws
    /// Moves a root that `moveAside` moved into the Trash folder `folderName`, at its original
    /// path inside it. Returns where it went.
    func trashAside(_ root: String, tag: String, folderName: String) throws -> String
    /// Deletes `path` and everything inside it. Only for App Archiver's own staging folders.
    func remove(_ path: String) throws
    /// Runs launchctl. Returns its exit status.
    func launchctl(_ arguments: [String]) -> Int32
}

/// Runs the operations in this process, with this process's rights.
public struct LocalFileOperations: FileOperations {
    /// When running as root for another user: that user. Folders a restore creates above the
    /// archived roots go to them, so the app can move its own files out of staging.
    public var callerUID: uid_t?

    public init(callerUID: uid_t? = nil) {
        self.callerUID = callerUID
    }

    public func writeArchive(_ request: WriteRequest, to output: FileHandle) throws {
        let fd = output.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        guard let keySet = ArchiveHeader.FieldKeySet(request.keys) else { throw ArchiverError("Unknown archive keys \(request.keys).") }
        try ArchiveByteStream.withFileStream(fd: FileDescriptor(rawValue: fd), automaticClose: false) { file in
            try ArchiveStream.withEncodeStream(writingTo: file) { encoder in
                try Records.writeRoots(request.relativeRoots, base: request.base, to: encoder, keySet: keySet,
                                       flags: request.deduplicate ? [.archiveDeduplicateData] : [])
            }
        }
    }

    public func extract(from input: FileHandle, to staging: String, relativeRoots: [String]) throws {
        try ArchiveByteStream.withFileStream(fd: FileDescriptor(rawValue: input.fileDescriptor), automaticClose: false) { file in
            try ArchiveStream.withDecodeStream(readingFrom: file) { decoder in
                // Keep going when macOS refuses an attribute. The manifest check reports what's missing.
                try ArchiveStream.withExtractStream(extractingTo: FilePath(staging), flags: [.ignoreOperationNotPermitted]) { extractor in
                    _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
                }
            }
        }
        if let callerUID { giveFoldersAboveRoots(in: staging, relativeRoots: relativeRoots, to: callerUID) }
    }

    /// Apple Archive creates the folders above each root, which aren't in the archive. As root
    /// they would belong to root, and the user couldn't move their own roots out of them.
    func giveFoldersAboveRoots(in staging: String, relativeRoots: [String], to uid: uid_t) {
        var done = Set<String>()
        for root in relativeRoots {
            var parts = root.split(separator: "/").map(String.init)
            parts.removeLast()
            var path = staging
            for part in parts {
                path = (path as NSString).appendingPathComponent(part)
                if done.insert(path).inserted { lchown(path, uid, gid_t(UInt32.max)) }
            }
        }
    }

    public func removeExtraAttributes(_ expected: [EntryRecord], staging: String) throws {
        Restorer.removeExtraAttributes(expected: expected, staging: staging)
    }

    public func place(_ source: String, at target: String, mtime: String?) throws {
        guard !Paths.exists(target) else { throw ArchiverError("\(target) already exists.") }
        let missing = Self.missingFolders(above: target)
        try Restorer.place(source, at: target, mtime: mtime)
        // As root, folders the restore had to create would belong to root, even in the user's
        // home folder. Give them the owner and group of the folder they were created in.
        if callerUID != nil { Self.matchOwner(of: missing) }
    }

    /// The folders above `target` that don't exist, nearest the existing one first.
    static func missingFolders(above target: String) -> [String] {
        var missing: [String] = []
        var current = (target as NSString).deletingLastPathComponent
        while !Paths.exists(current), current != "/" {
            missing.insert(current, at: 0)
            current = (current as NSString).deletingLastPathComponent
        }
        return missing
    }

    /// Gives each new folder the owner and group of the existing folder above the first one.
    static func matchOwner(of created: [String]) {
        guard let first = created.first else { return }
        var st = stat()
        guard lstat((first as NSString).deletingLastPathComponent, &st) == 0 else { return }
        for folder in created { lchown(folder, st.st_uid, st.st_gid) }
    }

    public func moveAside(_ root: String, tag: String) throws -> UInt32 {
        var st = stat()
        guard lstat(root, &st) == 0 else { return 0 }
        let aside = Deleter.asidePath(for: root, tag: tag)
        let locked = st.st_flags & Deleter.lockFlags
        if locked != 0 { lchflags(root, st.st_flags & ~locked) }
        guard rename(root, aside) == 0 else {
            let code = errno
            if locked != 0 { lchflags(root, st.st_flags) }
            var message = "Couldn't move \(root) aside to delete it: \(String(cString: strerror(code)))."
            if code == EPERM || code == EACCES {
                message += root.hasSuffix(".app") && getuid() != 0
                    ? " macOS protects apps from being changed by other apps. Allow App Archiver under System Settings > Privacy & Security > App Management, then try again."
                    : getuid() == 0 ? " macOS protects it, even from admins." : " Deleting it needs admin rights."
            }
            throw ArchiverError(message)
        }
        return locked
    }

    public func moveBack(_ root: String, tag: String, lockedFlags: UInt32) throws {
        let aside = Deleter.asidePath(for: root, tag: tag)
        guard rename(aside, root) == 0 else {
            throw ArchiverError("Couldn't move \(aside) back to \(root): \(String(cString: strerror(errno))).")
        }
        if lockedFlags != 0 {
            var st = stat()
            if lstat(root, &st) == 0 { lchflags(root, st.st_flags | lockedFlags) }
        }
    }

    public func trashAside(_ root: String, tag: String, folderName: String) throws -> String {
        let aside = Deleter.asidePath(for: root, tag: tag)
        // Locks and deny-delete rules inside would stop the Trash from being emptied. The archive
        // keeps them.
        Deleter.unlock(aside)
        return try Trash.move(aside, originalPath: root, folderName: folderName, uid: callerUID ?? getuid())
    }

    public func remove(_ path: String) throws {
        try Deleter.remove(path)
    }

    public func launchctl(_ arguments: [String]) -> Int32 {
        LaunchJobs.run(arguments)
    }
}

/// Which operations App Archiver uses: its own, or its helper's.
public enum Privileges {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current: (any FileOperations)?

    /// The helper, if it's installed and answering. The app and the command-line tool set it.
    public static var helper: (any FileOperations)? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    public static let local: any FileOperations = LocalFileOperations()

    public static let installHint = "Install App Archiver's helper from the app (Settings > Helper), then try again."

    /// The operations for paths that need admin rights when `admin` is true.
    static func operations(admin: Bool, for what: @autoclosure () -> String) throws -> any FileOperations {
        guard admin else { return local }
        guard let helper else { throw ArchiverError("\(what()) needs admin rights. \(installHint)") }
        return helper
    }
}

/// Connects an operation that writes or reads a stream to code in this process, through a pipe.
enum Pipeline {
    private final class Outcome: @unchecked Sendable {
        let lock = NSLock()
        var error: Error?
        var failedAt: Date?
        func fail(_ error: Error) { lock.withLock { self.error = error; failedAt = Date() } }
        var snapshot: (Error?, Date?) { lock.withLock { (error, failedAt) } }
    }

    /// Runs `operation` on another thread, writing into a pipe, while `consume` reads the pipe here.
    static func read<T>(from operation: @escaping @Sendable (FileHandle) throws -> Void,
                        _ consume: (FileDescriptor) throws -> T) throws -> T {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw ArchiverError("Couldn't create a pipe: \(String(cString: strerror(errno))).") }
        let (readFD, writeFD) = (fds[0], fds[1])
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        return try run(operationFD: writeFD, localFD: readFD, operation: operation) { try consume(FileDescriptor(rawValue: readFD)) }
    }

    /// Runs `operation` on another thread, reading from a pipe, while `produce` writes the pipe here.
    static func write(to operation: @escaping @Sendable (FileHandle) throws -> Void,
                      _ produce: (FileDescriptor) throws -> Void) throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw ArchiverError("Couldn't create a pipe: \(String(cString: strerror(errno))).") }
        let (readFD, writeFD) = (fds[0], fds[1])
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        try run(operationFD: readFD, localFD: writeFD, operation: operation) { try produce(FileDescriptor(rawValue: writeFD)) }
    }

    /// Each side closes its end when it's done, so the other side sees the end of the stream, or a
    /// broken pipe instead of waiting forever. The error reported is the one that happened first.
    private static func run<T>(operationFD: Int32, localFD: Int32,
                               operation: @escaping @Sendable (FileHandle) throws -> Void,
                               local: () throws -> T) throws -> T {
        let outcome = Outcome()
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            do {
                try operation(FileHandle(fileDescriptor: operationFD, closeOnDealloc: false))
            } catch {
                outcome.fail(error)
            }
            close(operationFD)
            finished.signal()
        }
        thread.stackSize = 8 << 20
        thread.start()

        var result: Result<T, Error>
        var localFailedAt: Date?
        do {
            result = .success(try local())
        } catch {
            result = .failure(error)
            localFailedAt = Date()
        }
        close(localFD)
        finished.wait()

        let (operationError, operationFailedAt) = outcome.snapshot
        switch (operationError, localFailedAt) {
        case (let error?, nil):
            throw error
        case (let error?, let localTime?):
            if let operationFailedAt, operationFailedAt <= localTime { throw error }
            return try result.get()
        default:
            return try result.get()
        }
    }
}
