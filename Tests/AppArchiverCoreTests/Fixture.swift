import CryptoKit
import Darwin
import Foundation
@testable import AppArchiverCore

/// Originals that tests archive with Delete go to this folder, not the Trash of whoever runs them.
enum TestTrash {
    static let folder: String = {
        let path = realPath(NSTemporaryDirectory()) + "/apparchiver-test-trash"
        setenv("APPARCHIVER_TRASH", path, 1)
        return path
    }()
}

/// A temporary folder holding an item full of hard cases, plus a destination for archives.
final class Fixture {
    let base: String
    let itemRoot: String
    let saveFile: String
    let destination: String
    let journal: Journal

    /// `folder` is where the fixture goes, such as a mounted disk image. The temporary folder by default.
    init(in folder: String? = nil) throws {
        _ = TestTrash.folder
        let temp = folder ?? realPath(NSTemporaryDirectory())
        base = (temp as NSString).appendingPathComponent("apparchiver-tests-\(UUID().uuidString)")
        itemRoot = "\(base)/orig/Item"
        saveFile = "\(base)/orig/Saves/slot1.sav"
        destination = "\(base)/dest"
        journal = Journal(folder: URL(fileURLWithPath: "\(base)/journal"))
        for folder in [itemRoot, (saveFile as NSString).deletingLastPathComponent, destination] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try build()
    }

    deinit {
        try? Deleter.remove(base)
    }

    var roots: [String] { [itemRoot, saveFile] }

    func path(_ relative: String) -> String { "\(itemRoot)/\(relative)" }

    private func write(_ relative: String, _ data: Data) throws {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: full))
    }

    private func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    private func setXattr(_ relative: String, _ name: String, _ value: Data) {
        _ = value.withUnsafeBytes { setxattr(path(relative), name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
    }

    private func setMTime(_ full: String, seconds: Int, nanoseconds: Int = 0) {
        var times = [timespec(tv_sec: seconds, tv_nsec: nanoseconds), timespec(tv_sec: seconds, tv_nsec: nanoseconds)]
        utimensat(AT_FDCWD, full, &times, AT_SYMLINK_NOFOLLOW)
    }

    private func build() throws {
        try write("plain.txt", Data("hello\n".utf8))
        setXattr("plain.txt", "user.note", Data("a note".utf8))
        setXattr("plain.txt", "com.apple.ResourceFork", random(300))
        try write("big.bin", random(3 << 20))
        try write("empty.txt", Data())

        // Hard links
        try write("a.txt", Data("linked\n".utf8))
        try FileManager.default.createDirectory(atPath: path("sub"), withIntermediateDirectories: true)
        link(path("a.txt"), path("sub/a-link.txt"))

        // APFS clone
        try write("clone-src.bin", random(1 << 20))
        clonefile(path("clone-src.bin"), path("clone-dst.bin"), 0)

        // Sparse file: 50 MB with data only at the end
        let sparse = open(path("sparse.bin"), O_CREAT | O_WRONLY, 0o644)
        ftruncate(sparse, 50 << 20)
        lseek(sparse, (50 << 20) - 5, SEEK_SET)
        _ = "tail!".withCString { Darwin.write(sparse, $0, 5) }
        close(sparse)

        // Permissions and owners
        try write("exec.sh", Data("#!/bin/sh\necho hi\n".utf8))
        chmod(path("exec.sh"), 0o755)
        try write("private.txt", Data("secret\n".utf8))
        chmod(path("private.txt"), 0o600)
        try write("admin-group.txt", Data("group\n".utf8))
        chown(path("admin-group.txt"), uid_t.max, 80)

        // ACL
        try write("acl.txt", Data("acl\n".utf8))
        let chmodTool = Process()
        chmodTool.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmodTool.arguments = ["+a", "everyone deny delete", path("acl.txt")]
        try chmodTool.run()
        chmodTool.waitUntilExit()

        // Symlinks, including Wine's link to the whole disk
        symlink("plain.txt", path("rel-link"))
        symlink("/", path("abs-link-to-root"))
        symlink("does-not-exist", path("broken-link"))
        symlink("sub", path("dir-link"))
        try FileManager.default.createDirectory(atPath: path("dosdevices"), withIntermediateDirectories: true)
        symlink("../drive_c", path("dosdevices/c:"))
        symlink("/", path("dosdevices/z:"))

        // Names and long paths
        try write("Cafe\u{0301}.txt", Data("nfd\n".utf8))
        try write("Café-nfc.txt", Data("nfc\n".utf8))
        let deep = (0..<10).map { _ in String(repeating: "d", count: 40) }.joined(separator: "/")
        try write("\(deep)/deep.txt", Data("deep\n".utf8))

        // Old modification time with nanoseconds
        try write("old.txt", Data("old\n".utf8))
        setMTime(path("old.txt"), seconds: 1_000_000_000, nanoseconds: 123_456_789)

        // Read-only folder with a file in it
        try write("readonly-dir/inside.txt", Data("inside\n".utf8))
        chmod(path("readonly-dir"), 0o555)

        // Flags, set last because they block other changes
        try write("hidden.txt", Data("hidden\n".utf8))
        chflags(path("hidden.txt"), UInt32(UF_HIDDEN))
        try write("locked.txt", Data("locked\n".utf8))
        chflags(path("locked.txt"), UInt32(UF_IMMUTABLE))

        try Data("save data".utf8).write(to: URL(fileURLWithPath: saveFile))
    }

    /// A test profile that treats the fixture's item folder as a directory item.
    static let profile = Profile(
        id: "test", displayName: "Test item", kind: .directory, searchRoots: [], searchDepth: 1,
        match: .init(requiredPaths: []), include: ["{item}"], optionalInclude: nil,
        expectedExternalLinks: ["/dosdevices/"], plistLinkWarning: nil, warnings: nil, postRestore: nil
    )

    func plan() throws -> Plan {
        let engine = ProfileEngine(profiles: [Fixture.profile])
        let item = Item(name: "Item", path: itemRoot, profile: Fixture.profile)
        return try Planner.plan(item, engine: engine, extraPaths: [saveFile])
    }
}

/// Everything POSIX says about a tree, gathered without Apple Archive so it can check Apple Archive.
struct Snapshot: Equatable {
    struct Entry: Equatable {
        var type: mode_t
        var mode: mode_t
        var uid: uid_t
        var gid: gid_t
        var flags: UInt32
        var mtime: String
        var size: Int64
        var sha256: String?
        var link: String?
        var xattrs: [String: String]
        var acl: String?
        var hardLinkPeers: [String]
    }

    var entries: [String: Entry]
    /// Extended attributes that differ only because macOS manages them, such as com.apple.provenance.
    static let ignoredXattrs: Set<String> = ["com.apple.provenance"]

    /// Snapshot of `roots`, keyed by path relative to `prefix`.
    init(roots: [String], prefix: String = "") {
        var entries: [String: Entry] = [:]
        var inodes: [UInt64: [String]] = [:]
        for root in roots {
            Planner.walk(root) { path, st in
                let key = String(path.dropFirst(prefix.count))
                let type = st.st_mode & S_IFMT
                var entry = Entry(
                    type: type, mode: st.st_mode & 0o7777, uid: st.st_uid, gid: st.st_gid, flags: st.st_flags,
                    mtime: "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)",
                    size: type == S_IFREG ? Int64(st.st_size) : 0,
                    sha256: nil, link: nil, xattrs: Snapshot.xattrs(path), acl: Snapshot.acl(path), hardLinkPeers: []
                )
                if type == S_IFREG {
                    entry.sha256 = (try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped))
                        .map { SHA256.hash(data: $0).hex }
                    if st.st_nlink > 1 { inodes[st.st_ino, default: []].append(key) }
                }
                if type == S_IFLNK { entry.link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) }
                entries[key] = entry
            }
        }
        for group in inodes.values {
            for member in group { entries[member]?.hardLinkPeers = group.filter { $0 != member }.sorted() }
        }
        self.entries = entries
    }

    static func xattrs(_ path: String) -> [String: String] {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: size)
        listxattr(path, &names, size, XATTR_NOFOLLOW)
        var result: [String: String] = [:]
        for nameBytes in names.split(separator: 0) {
            let name = String(decoding: nameBytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if ignoredXattrs.contains(name) { continue }
            let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            var value = [UInt8](repeating: 0, count: max(length, 0))
            if length > 0 { getxattr(path, name, &value, length, 0, XATTR_NOFOLLOW) }
            result[name] = SHA256.hash(data: value).hex
        }
        return result
    }

    static func acl(_ path: String) -> String? {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return nil }
        defer { acl_free(text) }
        return String(cString: text)
    }

    /// Readable list of differences, for test failure messages.
    func differences(from other: Snapshot) -> [String] {
        var result: [String] = []
        for key in Set(entries.keys).union(other.entries.keys).sorted() {
            switch (entries[key], other.entries[key]) {
            case (nil, _): result.append("\(key): only in the second snapshot")
            case (_, nil): result.append("\(key): missing from the second snapshot")
            case let (a?, b?) where a != b: result.append("\(key): \(a) != \(b)")
            default: break
            }
        }
        return result
    }
}

/// The path with every symlink resolved, including /var -> /private/var, which
/// URL.resolvingSymlinksInPath leaves alone.
func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}
