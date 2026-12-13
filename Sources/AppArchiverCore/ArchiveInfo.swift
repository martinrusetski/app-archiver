import Foundation

/// Contents of Info.json inside a .apparchive package.
public struct ArchiveInfo: Codable, Sendable, Equatable {
    public struct ItemInfo: Codable, Sendable, Equatable {
        public var name: String
        public var profile: String
        public var kind: String
        public var path: String
        public var bundleIdentifier: String?
        public var version: String?
    }

    public struct Totals: Codable, Sendable, Equatable {
        public var entries: Int
        public var files: Int
        public var directories: Int
        public var symlinks: Int
        public var logicalBytes: Int64
        public var allocatedBytes: Int64
        public var archiveBytes: Int64
    }

    public enum State: String, Codable, Sendable {
        /// Written, but not read back and checked yet. Never delete originals in this state.
        case unverified
        case verified
    }

    public var formatVersion: Int
    public var id: String
    public var item: ItemInfo
    /// Absolute paths, restored to the same place.
    public var roots: [String]
    public var createdAt: Date
    public var verifiedAt: Date?
    public var macOSVersion: String
    public var userID: UInt32
    public var userName: String
    public var compression: String
    public var partSize: Int64
    public var parts: [PartInfo]
    public var totals: Totals
    public var state: State
    public var warnings: [String]
    public var postRestore: [String]
    /// Roots other installed items used when archiving. They weren't deleted, and a restore
    /// leaves an existing copy alone.
    public var sharedRoots: [String]?
    /// Launch agent and daemon plists that were loaded when archiving. A restore loads them again.
    public var launchAgents: [String]?
    /// Roots that need admin rights to put back. The helper restores them.
    public var adminRoots: [String]?
    /// Some files could only be read with admin rights, so the helper compares them with the originals.
    public var readNeedsAdmin: Bool?

    public static let currentFormatVersion = 1
}

public struct PartInfo: Codable, Sendable, Equatable {
    public var name: String
    public var size: Int64
    public var sha256: String
}

/// Paths inside a .apparchive package.
public struct ArchivePackage: Sendable {
    public static let fileExtension = "apparchive"
    public let url: URL

    public init(url: URL) { self.url = url }

    public var infoURL: URL { url.appendingPathComponent("Info.json") }
    public var manifestURL: URL { url.appendingPathComponent("manifest.aar") }
    public var iconURL: URL { url.appendingPathComponent("Icon.png") }
    public var dataURL: URL { url.appendingPathComponent("data", isDirectory: true) }

    /// Downloads Info.json first if a sync service removed its local copy. In iCloud Drive that
    /// downloads the whole archive, since iCloud keeps a package as one item.
    public func readInfo() throws -> ArchiveInfo {
        let provider = Cloud.provider
        if provider.isDataless(url) { try provider.materialize(url) }
        if provider.isDataless(infoURL) { try provider.materialize(infoURL) }
        guard FileManager.default.fileExists(atPath: infoURL.path) else {
            throw ArchiverError("\(url.path) has no Info.json. It is not an archive, or archiving it didn't finish.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let info = try decoder.decode(ArchiveInfo.self, from: Data(contentsOf: infoURL))
        guard info.formatVersion <= ArchiveInfo.currentFormatVersion else {
            throw ArchiverError("This archive uses format \(info.formatVersion), which is newer than this app understands.")
        }
        return info
    }

    public func writeInfo(_ info: ArchiveInfo) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(info).write(to: infoURL, options: .atomic)
    }
}

extension ArchiveInfo.ItemInfo {
    /// Profiles that were renamed, so archives made before keep finding theirs.
    static let renamedProfiles = ["sikarugir": "wine"]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        let profile = try container.decode(String.self, forKey: .profile)
        self.profile = Self.renamedProfiles[profile] ?? profile
        kind = try container.decode(String.self, forKey: .kind)
        path = try container.decode(String.self, forKey: .path)
        bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        version = try container.decodeIfPresent(String.self, forKey: .version)
    }
}
