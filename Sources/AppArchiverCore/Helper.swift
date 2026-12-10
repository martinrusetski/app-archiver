import Darwin
import Foundation
import Security

/// What App Archiver's helper may do. The helper runs as root, so it checks every path before
/// acting, even though it only accepts connections from App Archiver signed by the same developer.
public enum HelperPolicy {
    /// Folders the helper never deletes, renames or replaces, nor anything inside the system ones.
    static func isProtected(_ path: String) -> Bool {
        let parts = canonical(path).split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return true }
        switch parts[0] {
        case "System", "bin", "sbin", "dev", "cores", "etc", "var", "tmp", "opt", "Network":
            return parts[0] == "opt" ? parts.count < 3 : true
        case "usr":
            return !(parts.count >= 4 && parts[1] == "local")
        case "private":
            // Only temporary folders, which tests use. Never /private/var/db, /private/etc and the like.
            if parts.count >= 3, parts[1] == "tmp" { return false }
            return !(parts.count >= 5 && parts[1] == "var" && parts[2] == "folders")
        case "Library":
            return parts.count < 3 || parts[1] == "Apple"
        case "Applications":
            return parts[1] == "Utilities" && parts.count == 2
        case "Users":
            if parts.count <= 3 { return true }
            return parts[2] == "Library" && parts.count == 4
        case "Volumes":
            return parts.count < 3
        default:
            return false
        }
    }

    /// `path` with symlinks in its existing folders resolved, so /var/folders/x becomes /private/var/folders/x.
    static func canonical(_ path: String) -> String {
        let normalized = Paths.normalize(path)
        var existing = (normalized as NSString).deletingLastPathComponent
        var rest = [(normalized as NSString).lastPathComponent]
        while !Paths.exists(existing), existing != "/" {
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard let resolved = realpath(existing, nil) else { return normalized }
        defer { free(resolved) }
        return ([String(cString: resolved)] + rest).joined(separator: "/").replacingOccurrences(of: "//", with: "/")
    }

    static func isStagingFolder(_ path: String) -> Bool {
        (path as NSString).lastPathComponent.hasPrefix(Restorer.stagingPrefix)
    }

    static func isInsideStaging(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0.hasPrefix(Restorer.stagingPrefix) }
    }

    static func check(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw ArchiverError("App Archiver's helper refused: \(message())") }
    }

    static func checkAbsolute(_ path: String) throws {
        try check(path.hasPrefix("/") && Paths.normalize(path) == path && !path.contains("/../"), "\(path) isn't a plain absolute path.")
    }

    /// A staging folder the calling user made.
    static func checkStaging(_ path: String, callerUID: uid_t) throws {
        try checkAbsolute(path)
        try check(isStagingFolder(path), "\(path) isn't a staging folder.")
        var st = stat()
        try check(lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && st.st_uid == callerUID,
                  "\(path) isn't a folder that belongs to you.")
    }

    static func checkRelativeRoots(_ roots: [String]) throws {
        try check(!roots.isEmpty, "no paths to archive.")
        for root in roots {
            try check(!root.isEmpty && !root.hasPrefix("/") && !root.split(separator: "/").contains(".."), "\(root) isn't a plain relative path.")
        }
    }

    static func checkChangeable(_ path: String) throws {
        try checkAbsolute(path)
        try check(!isProtected(path), "\(path) is a system folder.")
    }

    static let labelCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    static func checkLaunchctl(_ arguments: [String]) throws {
        switch arguments.first {
        case "bootout":
            try check(arguments.count == 2 && arguments[1].hasPrefix("system/"), "launchctl \(arguments.joined(separator: " ")).")
            let label = arguments[1].dropFirst("system/".count)
            try check(!label.isEmpty && label.unicodeScalars.allSatisfy(labelCharacters.contains), "the label \(label).")
        case "bootstrap":
            try check(arguments.count == 3 && arguments[1] == "system", "launchctl \(arguments.joined(separator: " ")).")
            let plist = arguments[2]
            try checkAbsolute(plist)
            try check((plist as NSString).deletingLastPathComponent == "/Library/LaunchDaemons" && plist.hasSuffix(".plist"),
                      "\(plist) isn't in /Library/LaunchDaemons.")
        default:
            try check(false, "launchctl \(arguments.first ?? "").")
        }
    }
}

/// The operations the helper offers, each checked against `HelperPolicy` first. Tests use it in
/// place of the helper.
public struct GuardedFileOperations: FileOperations {
    let base: LocalFileOperations
    let callerUID: uid_t

    public init(callerUID: uid_t) {
        self.callerUID = callerUID
        base = LocalFileOperations(callerUID: callerUID == getuid() ? nil : callerUID)
    }

    public func writeArchive(_ request: WriteRequest, to output: FileHandle) throws {
        try HelperPolicy.checkRelativeRoots(request.relativeRoots)
        try HelperPolicy.checkAbsolute(request.base)
        try HelperPolicy.check(request.base == "/" || HelperPolicy.isInsideStaging(request.base), "reading \(request.base).")
        try base.writeArchive(request, to: output)
    }

    public func extract(from input: FileHandle, to staging: String, relativeRoots: [String]) throws {
        try HelperPolicy.checkStaging(staging, callerUID: callerUID)
        try HelperPolicy.checkRelativeRoots(relativeRoots)
        try base.extract(from: input, to: staging, relativeRoots: relativeRoots)
    }

    public func removeExtraAttributes(_ expected: [EntryRecord], staging: String) throws {
        try HelperPolicy.checkStaging(staging, callerUID: callerUID)
        try HelperPolicy.check(expected.allSatisfy { !$0.path.split(separator: "/").contains("..") }, "a path with ..")
        try base.removeExtraAttributes(expected, staging: staging)
    }

    public func place(_ source: String, at target: String, mtime: String?) throws {
        try HelperPolicy.checkAbsolute(source)
        try HelperPolicy.check(HelperPolicy.isInsideStaging(source) && !HelperPolicy.isStagingFolder(source), "\(source) isn't in a staging folder.")
        try HelperPolicy.checkChangeable(target)
        try base.place(source, at: target, mtime: mtime)
    }

    public func moveAside(_ root: String, tag: String) throws -> UInt32 {
        try HelperPolicy.checkChangeable(root)
        try HelperPolicy.check(!tag.isEmpty && tag.unicodeScalars.allSatisfy(HelperPolicy.labelCharacters.contains), "the tag \(tag).")
        return try base.moveAside(root, tag: tag)
    }

    public func moveBack(_ root: String, tag: String, lockedFlags: UInt32) throws {
        try HelperPolicy.checkChangeable(root)
        try HelperPolicy.check(!tag.isEmpty && tag.unicodeScalars.allSatisfy(HelperPolicy.labelCharacters.contains), "the tag \(tag).")
        try base.moveBack(root, tag: tag, lockedFlags: lockedFlags)
    }

    /// Moves only what App Archiver moved aside, and only into the caller's own Trash.
    public func trashAside(_ root: String, tag: String, folderName: String) throws -> String {
        try HelperPolicy.checkChangeable(root)
        try HelperPolicy.check(!tag.isEmpty && tag.unicodeScalars.allSatisfy(HelperPolicy.labelCharacters.contains), "the tag \(tag).")
        try HelperPolicy.check(Trash.isPlainName(folderName), "the Trash folder name \(folderName).")
        let aside = Deleter.asidePath(for: root, tag: tag)
        try HelperPolicy.check(Paths.exists(aside), "\(root) wasn't moved aside for deleting.")
        return try base.trashAside(root, tag: tag, folderName: folderName)
    }

    /// Deletes only staging folders.
    public func remove(_ path: String) throws {
        try HelperPolicy.checkStaging(path, callerUID: callerUID)
        try base.remove(path)
    }

    public func launchctl(_ arguments: [String]) -> Int32 {
        guard (try? HelperPolicy.checkLaunchctl(arguments)) != nil else { return -1 }
        return base.launchctl(arguments)
    }
}

/// The helper's XPC interface. Errors come back as messages; nil means it worked.
@objc public protocol HelperProtocol {
    func version(reply: @escaping @Sendable (Int) -> Void)
    func hasFullDiskAccess(reply: @escaping @Sendable (Bool) -> Void)
    func writeArchive(_ request: Data, output: FileHandle, reply: @escaping @Sendable (String?) -> Void)
    func extract(_ input: FileHandle, staging: String, roots: [String], reply: @escaping @Sendable (String?) -> Void)
    func removeExtraAttributes(_ expected: Data, staging: String, reply: @escaping @Sendable (String?) -> Void)
    func place(_ source: String, target: String, mtime: String?, reply: @escaping @Sendable (String?) -> Void)
    func moveAside(_ root: String, tag: String, reply: @escaping @Sendable (UInt32, String?) -> Void)
    func moveBack(_ root: String, tag: String, lockedFlags: UInt32, reply: @escaping @Sendable (String?) -> Void)
    func trashAside(_ root: String, tag: String, folderName: String, reply: @escaping @Sendable (String?, String?) -> Void)
    func remove(_ path: String, reply: @escaping @Sendable (String?) -> Void)
    func launchctl(_ arguments: [String], reply: @escaping @Sendable (Int32) -> Void)
}

public enum HelperInfo {
    public static let machServiceName = "app.apparchiver.helper"
    public static let fullDiskAccessHint = "Only an admin can read some of this app's files, so App Archiver's helper reads them, and the rest of its data is somewhere macOS protects. Give the helper Full Disk Access: add App Archiver.app/Contents/MacOS/AppArchiverHelper under System Settings > Privacy & Security > Full Disk Access."
    public static let plistName = "app.apparchiver.helper.plist"
    public static let appIdentifier = "app.apparchiver.AppArchiver"
    public static let cliIdentifier = "app.apparchiver.cli"
    /// Changes when the XPC interface changes, so an old helper isn't used by a newer app.
    public static let version = 4

    /// The developer team ID in this process's code signature.
    public static func currentTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Only App Archiver and its command-line tool, signed by the helper's own developer team.
    public static func callerRequirement(team: String) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (identifier \"\(appIdentifier)\" or identifier \"\(cliIdentifier)\")"
    }
}

/// The object the helper exports. Runs each request with `GuardedFileOperations`.
public final class HelperService: NSObject, HelperProtocol, @unchecked Sendable {
    let operations: GuardedFileOperations

    public init(callerUID: uid_t) {
        operations = GuardedFileOperations(callerUID: callerUID)
    }

    static func message(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return "\(error)" }
    }

    public func version(reply: @escaping @Sendable (Int) -> Void) { reply(HelperInfo.version) }

    public func hasFullDiskAccess(reply: @escaping @Sendable (Bool) -> Void) { reply(ProtectedData.processHasFullDiskAccess()) }

    public func writeArchive(_ request: Data, output: FileHandle, reply: @escaping @Sendable (String?) -> Void) {
        reply(Self.message {
            defer { try? output.close() }
            try operations.writeArchive(JSONDecoder().decode(WriteRequest.self, from: request), to: output)
        })
    }

    public func extract(_ input: FileHandle, staging: String, roots: [String], reply: @escaping @Sendable (String?) -> Void) {
        reply(Self.message {
            defer { try? input.close() }
            try operations.extract(from: input, to: staging, relativeRoots: roots)
        })
    }

    public func removeExtraAttributes(_ expected: Data, staging: String, reply: @escaping @Sendable (String?) -> Void) {
        reply(Self.message {
            try operations.removeExtraAttributes(JSONDecoder().decode([EntryRecord].self, from: expected), staging: staging)
        })
    }

    public func place(_ source: String, target: String, mtime: String?, reply: @escaping @Sendable (String?) -> Void) {
        reply(Self.message { try operations.place(source, at: target, mtime: mtime) })
    }

    public func moveAside(_ root: String, tag: String, reply: @escaping @Sendable (UInt32, String?) -> Void) {
        var flags: UInt32 = 0
        let error = Self.message { flags = try operations.moveAside(root, tag: tag) }
        reply(flags, error)
    }

    public func moveBack(_ root: String, tag: String, lockedFlags: UInt32, reply: @escaping @Sendable (String?) -> Void) {
        reply(Self.message { try operations.moveBack(root, tag: tag, lockedFlags: lockedFlags) })
    }

    public func trashAside(_ root: String, tag: String, folderName: String, reply: @escaping @Sendable (String?, String?) -> Void) {
        do {
            reply(try operations.trashAside(root, tag: tag, folderName: folderName), nil)
        } catch {
            reply(nil, "\(error)")
        }
    }

    public func remove(_ path: String, reply: @escaping @Sendable (String?) -> Void) {
        reply(Self.message { try operations.remove(path) })
    }

    public func launchctl(_ arguments: [String], reply: @escaping @Sendable (Int32) -> Void) {
        reply(operations.launchctl(arguments))
    }
}

/// Talks to the installed helper. Each call opens its own connection, so a helper that quit or
/// restarted in between doesn't matter.
public final class HelperClient: FileOperations, @unchecked Sendable {
    public init() {}

    /// The helper if it's installed and answers within `timeout` seconds with the expected version.
    public static func connect(timeout: TimeInterval = 5) -> HelperClient? {
        let connection = makeConnection()
        defer { connection.invalidate() }
        let answered = DispatchSemaphore(value: 0)
        let box = Box<Int>()
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in answered.signal() } as? HelperProtocol
        proxy?.version { version in
            box.set(version)
            answered.signal()
        }
        guard proxy != nil, answered.wait(timeout: .now() + timeout) == .success,
              box.value == HelperInfo.version else { return nil }
        return HelperClient()
    }

    static func makeConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: HelperInfo.machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        connection.resume()
        return connection
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?
        func set(_ value: T) { lock.withLock { stored = value } }
        var value: T? { lock.withLock { stored } }
    }

    /// Calls the helper and waits for its reply.
    func call<T>(_ body: (HelperProtocol, @escaping @Sendable (T) -> Void) -> Void) throws -> T {
        let connection = Self.makeConnection()
        defer { connection.invalidate() }
        let failure = Box<Error>()
        guard let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler({ failure.set($0) }) as? HelperProtocol else {
            throw ArchiverError("App Archiver's helper isn't available. \(Privileges.installHint)")
        }
        let result = Box<T>()
        body(proxy) { result.set($0) }
        if let value = result.value { return value }
        let reason = failure.value.map { $0.localizedDescription } ?? "no answer"
        throw ArchiverError("App Archiver's helper stopped answering (\(reason)). \(Privileges.installHint)")
    }

    func check(_ message: String?) throws {
        if let message { throw ArchiverError(message) }
    }

    /// Whether the helper has Full Disk Access of its own. Nil if it doesn't answer.
    public func hasFullDiskAccess() -> Bool? {
        try? call { proxy, reply in proxy.hasFullDiskAccess(reply: reply) }
    }

    public func writeArchive(_ request: WriteRequest, to output: FileHandle) throws {
        let data = try JSONEncoder().encode(request)
        try check(call { proxy, reply in proxy.writeArchive(data, output: output, reply: reply) })
    }

    public func extract(from input: FileHandle, to staging: String, relativeRoots: [String]) throws {
        try check(call { proxy, reply in proxy.extract(input, staging: staging, roots: relativeRoots, reply: reply) })
    }

    public func removeExtraAttributes(_ expected: [EntryRecord], staging: String) throws {
        let data = try JSONEncoder().encode(expected)
        try check(call { proxy, reply in proxy.removeExtraAttributes(data, staging: staging, reply: reply) })
    }

    public func place(_ source: String, at target: String, mtime: String?) throws {
        try check(call { proxy, reply in proxy.place(source, target: target, mtime: mtime, reply: reply) })
    }

    public func moveAside(_ root: String, tag: String) throws -> UInt32 {
        let (flags, message): (UInt32, String?) = try call { proxy, reply in
            proxy.moveAside(root, tag: tag) { reply(($0, $1)) }
        }
        try check(message)
        return flags
    }

    public func moveBack(_ root: String, tag: String, lockedFlags: UInt32) throws {
        try check(call { proxy, reply in proxy.moveBack(root, tag: tag, lockedFlags: lockedFlags, reply: reply) })
    }

    public func trashAside(_ root: String, tag: String, folderName: String) throws -> String {
        let (path, message): (String?, String?) = try call { proxy, reply in
            proxy.trashAside(root, tag: tag, folderName: folderName) { reply(($0, $1)) }
        }
        try check(message)
        guard let path else { throw ArchiverError("App Archiver's helper didn't say where \(root) went.") }
        return path
    }

    public func remove(_ path: String) throws {
        try check(call { proxy, reply in proxy.remove(path, reply: reply) })
    }

    public func launchctl(_ arguments: [String]) -> Int32 {
        (try? call { proxy, reply in proxy.launchctl(arguments, reply: reply) }) ?? -1
    }
}
