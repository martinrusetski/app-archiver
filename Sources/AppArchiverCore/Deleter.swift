import Darwin
import Foundation

public enum Deleter {
    /// Deletes `path` and everything inside it, permanently. Only for App Archiver's own files,
    /// such as staging folders and unfinished archives; originals go to the Trash. Clears the locked flag, deny ACLs
    /// and missing write permission if they get in the way.
    public static func remove(_ path: String) throws {
        guard Paths.exists(path) else { return }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            unlock(path)
            do {
                try FileManager.default.removeItem(atPath: path)
            } catch {
                throw ArchiverError("Couldn't delete \(path): \(error.localizedDescription)")
            }
        }
    }

    /// A short tag that makes aside names unique to one operation, so recovery can find them.
    public static func tag(for entry: JournalEntry) -> String { String(entry.id.prefix(8)) }

    /// Names of roots moved aside for deleting start with this. The helper only moves such paths to the Trash.
    static let asidePrefix = ".apparchiver-deleting-"

    public static func asidePath(for path: String, tag: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return "\(parent)/\(asidePrefix)\(tag)-\((path as NSString).lastPathComponent)"
    }

    /// Lock flags that stop a rename or delete. Root can also clear the system ones.
    static var lockFlags: UInt32 {
        getuid() == 0 ? UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) : UInt32(UF_IMMUTABLE | UF_APPEND)
    }

    /// Moves every root aside with a rename, all or nothing. If one can't move, the ones
    /// already moved go back and nothing is deleted. `operations` says who moves each root.
    public static func moveAside(_ roots: [String], tag: String,
                                 operations: (String) throws -> any FileOperations = { _ in Privileges.local }) throws {
        var moved: [(root: String, flags: UInt32, operations: any FileOperations)] = []
        for root in roots where Paths.exists(root) {
            do {
                let ops = try operations(root)
                let flags = try ops.moveAside(root, tag: tag)
                moved.append((root, flags, ops))
            } catch {
                for entry in moved.reversed() {
                    try? entry.operations.moveBack(entry.root, tag: tag, lockedFlags: entry.flags)
                }
                throw ArchiverError("\(error) Nothing was deleted.")
            }
        }
    }

    /// Moves a root that `moveAside` moved into the Trash folder `folderName`. Returns where it went.
    public static func trashAside(of root: String, tag: String, folderName: String,
                                  operations: any FileOperations = Privileges.local) throws -> String {
        let aside = asidePath(for: root, tag: tag)
        do {
            return try operations.trashAside(root, tag: tag, folderName: folderName)
        } catch {
            throw ArchiverError("\(root) was moved to \(aside), but moving it to the Trash failed: \(error). Restoring still works. Move that item to the Trash yourself to free the space.")
        }
    }

    static func unlock(_ root: String) {
        Planner.walk(root) { path, st in
            let locked = st.st_flags & lockFlags
            if locked != 0 {
                lchflags(path, st.st_flags & ~locked)
            }
            if st.st_mode & S_IFMT != S_IFLNK, let empty = acl_init(0) {
                acl_set_link_np(path, ACL_TYPE_EXTENDED, empty)
                acl_free(UnsafeMutableRawPointer(empty))
            }
            if st.st_mode & S_IFMT == S_IFDIR, st.st_mode & S_IRWXU != S_IRWXU {
                chmod(path, (st.st_mode & 0o7777) | S_IRWXU)
            }
        }
    }
}
