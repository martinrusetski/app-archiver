import Darwin
import Foundation

/// Moves deleted originals to the Trash instead of deleting them. The originals of one archive
/// go into one folder in the Trash, at their original paths inside it, such as
/// `TableEdit (archived 2026-12-09 00.24)/Applications/TableEdit.app`.
public enum Trash {
    /// The name of the folder in the Trash for one archive's originals.
    public static func folderName(itemName: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        var name = itemName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Item" }
        return "\(name) (archived \(formatter.string(from: date)))"
    }

    /// A folder name App Archiver could have made: one plain name, not hidden.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && name.utf8.count <= 255
    }

    /// The Trash of user `uid` on the volume that holds `path`: `~/.Trash` on the home volume,
    /// `.Trashes/<uid>` at the top of any other volume. Made if it's missing.
    static func folder(for path: String, uid: uid_t) throws -> String {
        // The tests put their originals here rather than in the Trash of whoever runs them.
        if let override = ProcessInfo.processInfo.environment["APPARCHIVER_TRASH"], !override.isEmpty {
            try FileManager.default.createDirectory(atPath: override, withIntermediateDirectories: true)
            return override
        }
        guard let entry = getpwuid(uid), let dir = entry.pointee.pw_dir else {
            throw ArchiverError("Couldn't find the home folder of user \(uid).")
        }
        let home = String(cString: dir)
        if Paths.device(of: home) == Paths.device(of: path) {
            let trash = (home as NSString).appendingPathComponent(".Trash")
            try makeFolder(trash, uid: uid, mode: 0o700)
            return trash
        }
        guard let volume = try URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeURLKey]).volume else {
            throw ArchiverError("Couldn't find the volume of \(path).")
        }
        let trashes = volume.appendingPathComponent(".Trashes").path
        if !Paths.exists(trashes) {
            guard mkdir(trashes, 0o1333) == 0 || errno == EEXIST else {
                throw ArchiverError("Couldn't make \(trashes): \(String(cString: strerror(errno))).")
            }
            chmod(trashes, 0o1333)
        }
        let trash = (trashes as NSString).appendingPathComponent(String(uid))
        try makeFolder(trash, uid: uid, mode: 0o700)
        return trash
    }

    /// Makes a folder that belongs to `uid`, or checks that the existing one is a real folder of
    /// theirs, not a link somewhere else.
    static func makeFolder(_ path: String, uid: uid_t, mode: mode_t) throws {
        var st = stat()
        if lstat(path, &st) == 0 {
            guard st.st_mode & S_IFMT == S_IFDIR, st.st_uid == uid || st.st_uid == 0 else {
                throw ArchiverError("\(path) isn't a folder of user \(uid).")
            }
            return
        }
        guard mkdir(path, mode) == 0 || errno == EEXIST else {
            throw ArchiverError("Couldn't make \(path): \(String(cString: strerror(errno))).")
        }
        if getuid() == 0 { lchown(path, uid, gid_t(UInt32.max)) }
    }

    /// Moves `source`, which was at `originalPath`, into the Trash folder `folderName`, at
    /// `originalPath` inside it. Returns where it went. A name that's taken gets a number.
    static func move(_ source: String, originalPath: String, folderName: String, uid: uid_t) throws -> String {
        guard isPlainName(folderName) else { throw ArchiverError("\(folderName) isn't a plain folder name.") }
        var target = try folder(for: source, uid: uid)
        for part in [folderName] + Paths.relativeToRoot((originalPath as NSString).deletingLastPathComponent).split(separator: "/").map(String.init) {
            target = (target as NSString).appendingPathComponent(part)
            try makeFolder(target, uid: uid, mode: 0o755)
        }
        let name = (originalPath as NSString).lastPathComponent
        var destination = (target as NSString).appendingPathComponent(name)
        var number = 2
        while Paths.exists(destination) {
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            destination = (target as NSString).appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        // renamex_np with RENAME_EXCL never replaces something that appeared in the meantime.
        guard renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 else {
            throw ArchiverError("Couldn't move \(source) to the Trash: \(String(cString: strerror(errno))).")
        }
        return destination
    }
}
