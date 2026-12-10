import AppArchiverCore
import AppKit

enum Locations {
    /// A folder's path the way Finder's path bar shows it, from a place the user knows, such as
    /// "iCloud Drive › App Archives", "Google Drive › My Drive › Backups", "Crucial X9 › App
    /// Archives" or "Home › App Archives".
    static func label(for folder: String, markUnreachable: Bool = false) -> String {
        let folder = Paths.normalize(folder)
        let (root, rootName) = start(of: folder)
        var names = [rootName]
        var path = root
        for part in folder.dropFirst(root.count).split(separator: "/") {
            path = (path as NSString).appendingPathComponent(String(part))
            names.append(FileManager.default.displayName(atPath: path))
        }
        var label = names.joined(separator: " › ")
        if markUnreachable && !FileManager.default.fileExists(atPath: folder) {
            label += folder.hasPrefix("/Volumes/") ? " (not connected)" : " (not found)"
        }
        return label
    }

    /// The folder the path starts from, and its name.
    private static func start(of folder: String) -> (String, String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // Each sync service's folder, and iCloud Drive and each app's iCloud folder.
        for (parent, name) in [("\(home)/Library/CloudStorage", providerName), ("\(home)/Library/Mobile Documents", finderName)] {
            if Paths.isInside(folder, parent), folder != parent,
               let first = folder.dropFirst(parent.count + 1).split(separator: "/").first {
                let root = "\(parent)/\(first)"
                return (root, name(root))
            }
        }
        let parts = folder.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes" { return ("/Volumes/\(parts[1])", String(parts[1])) }
        if Paths.isInside(folder, home) { return (home, "Home") }
        return ("/", FileManager.default.displayName(atPath: "/"))
    }

    private static func finderName(_ path: String) -> String { FileManager.default.displayName(atPath: path) }

    nonisolated(unsafe) private static var providerNames: [String: String] = [:]
    private static let providerNamesLock = NSLock()

    /// A sync service's folder is named like "GoogleDrive-name@example.com". Finder shows the
    /// service's app name instead, found from the File Provider domain recorded on the folder.
    private static func providerName(_ root: String) -> String {
        if let known = providerNamesLock.withLock({ providerNames[root] }) { return known }
        let folderName = (root as NSString).lastPathComponent
        var name = folderName.split(separator: "-").first.map(String.init) ?? folderName
        let key = "com.apple.file-provider-domain-id"
        let size = getxattr(root, key, nil, 0, 0, 0)
        if size > 0 {
            var bytes = [UInt8](repeating: 0, count: size)
            if getxattr(root, key, &bytes, size, 0, 0) == size,
               let domain = String(bytes: bytes, encoding: .utf8)?.split(separator: "/").first {
                // The extension's ID starts with its app's: com.google.drivefs.fpext belongs to com.google.drivefs.
                var parts = domain.split(separator: ".")
                while parts.count >= 2 {
                    if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: parts.joined(separator: ".")) {
                        name = FileManager.default.displayName(atPath: app.path)
                        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
                        break
                    }
                    parts.removeLast()
                }
            }
        }
        providerNamesLock.withLock { providerNames[root] = name }
        return name
    }
}

enum DiskSpace {
    /// Free space on the volume holding `path`, or nil if it isn't reachable.
    static func free(at path: String) -> Int64? {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    static func volumeName(at path: String) -> String? {
        try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeNameKey]).volumeName
    }
}
