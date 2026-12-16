import Foundation

/// Decides which file system events in the folders items are found in change the list of items:
/// an app or bottle added, removed or renamed. Changes inside an item, such as a Wine app writing
/// to its prefix while it runs or an app updating itself, don't count. The exception is an item
/// added a short while ago, which may still be copying in, so the list sees it once it's complete.
public struct InstallChanges: Sendable {
    /// Folders items are found in, and how many levels below them items may be.
    public let folders: [String: Int]
    /// How long after an item appears changes inside it still count.
    public var settling: TimeInterval = 600
    /// Items that appeared recently, and when.
    private var added: [String: Date] = [:]

    public init(folders: [String: Int]) {
        self.folders = folders
    }

    /// Whether this event may change the list of items. `added`, `removed` and `renamed` are the
    /// event's flags; `rescan` means the record lost track and anything may have changed.
    public mutating func matters(_ path: String, added isAdded: Bool, removed: Bool, renamed: Bool,
                                 rescan: Bool = false, at now: Date = Date()) -> Bool {
        if rescan { return true }
        let path = Paths.normalize(path)
        added = added.filter { now.timeIntervalSince($0.value) < settling }
        var matters = false
        for (folder, depth) in folders {
            // The folder itself appearing or going, or a folder it's in.
            if path == folder || Paths.isInside(folder, path) {
                if isAdded || removed || renamed { matters = true }
                continue
            }
            guard Paths.isInside(path, folder) else { continue }
            let parts = path.dropFirst(folder.count).split(separator: "/").map(String.init)
            let item: String
            let isItself: Bool
            if let bundle = parts.firstIndex(where: { $0.hasSuffix(".app") }) {
                // An app is an item wherever it is, as long as it's within reach.
                guard bundle < depth else { continue }
                item = ([folder] + parts[...bundle]).joined(separator: "/")
                isItself = bundle == parts.count - 1
            } else if parts.count <= depth {
                item = path
                isItself = true
            } else {
                item = ([folder] + parts[..<depth]).joined(separator: "/")
                isItself = false
            }
            if isItself, isAdded || removed || renamed {
                if isAdded || renamed { added[item] = now }
                matters = true
            } else if !isItself, added[item] != nil {
                matters = true
            }
        }
        return matters
    }
}
