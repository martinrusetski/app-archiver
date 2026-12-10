import Darwin
import Foundation

/// Places macOS keeps from programs without Full Disk Access, even ones running as root. App
/// Archiver has its own access; its helper is a separate program and needs its own.
public enum ProtectedData {
    /// Folders in the home folder that macOS protects.
    static let homeFolders = [
        "Library/Containers", "Library/Group Containers", "Library/Daemon Containers",
        "Library/Mail", "Library/Messages", "Library/Safari", "Library/Cookies", "Library/HomeKit",
        "Library/Calendars", "Library/Reminders", "Library/Accounts", "Library/Suggestions",
        "Library/IdentityServices", "Library/Metadata/CoreSpotlight", "Library/PersonalizationPortrait",
        "Library/Application Support/AddressBook", "Library/Application Support/CallHistoryDB",
        "Library/Application Support/com.apple.TCC", "Library/Application Support/FileProvider",
        "Library/Application Support/MobileSync", "Library/Application Support/Knowledge",
        "Library/Mobile Documents", "Library/CloudStorage",
        "Desktop", "Documents", "Downloads",
    ]

    /// Whether `path` is in, or holds, a place macOS protects.
    public static func contains(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        homeFolders.contains { folder in
            let protected = "\(home)/\(folder)"
            return Paths.isInside(path, protected) || Paths.isInside(protected, path)
        }
    }

    /// Whether this process has Full Disk Access: macOS's own permissions database opens only with it.
    public static func processHasFullDiskAccess() -> Bool {
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }
}

extension Plan {
    /// Whether archiving goes through the helper, because only an admin can read some files, and
    /// the helper then also reads places macOS protects, which needs its own Full Disk Access.
    public var helperReadsProtectedData: Bool {
        readNeedsAdmin && roots.contains { ProtectedData.contains($0) }
    }
}
