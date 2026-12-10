@preconcurrency import AppleArchive
import CryptoKit
import Foundation
import System

/// The metadata of one archive entry, in a form that is easy to compare.
public struct EntryRecord: Codable, Sendable, Equatable {
    public var path: String
    /// Entry type as Apple Archive stores it: "F" file, "D" directory, "L" symlink, and so on.
    public var type: String
    public var link: String?
    public var uid: UInt64?
    public var gid: UInt64?
    public var mode: UInt64?
    public var flags: UInt64?
    /// Modification time as "seconds.nanoseconds".
    public var mtime: String?
    public var size: UInt64?
    public var sha256: String?
    /// Extended attribute name -> SHA-256 of its value.
    public var xattrs: [String: String] = [:]
    /// SHA-256 of the encoded ACL.
    public var acl: String?
    public var hardLinkCluster: UInt64?
    /// Entries with the same data share this number. Only the first one carries the data.
    public var sameDataCluster: UInt64?

    init(path: String, type: String) {
        self.path = path
        self.type = type
    }
}

enum Keys {
    /// Everything Apple Archive can store about a file, plus a SHA-256 of its data.
    static let archive = "TYP,PAT,LNK,DEV,UID,GID,MOD,FLG,MTM,BTM,CTM,DAT,SIZ,XAT,ACL,HLC,CLC,SLC,SH2"
    /// What a scan of files on disk compares. No data hash: reading every byte again is slow,
    /// and the part hashes already prove the data.
    static let diskScan = "TYP,PAT,LNK,DEV,UID,GID,MOD,FLG,MTM,SIZ,XAT,ACL,HLC"

    static var data: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("DAT") }

    static var archiveSet: ArchiveHeader.FieldKeySet { ArchiveHeader.FieldKeySet(archive)! }
    static var diskScanSet: ArchiveHeader.FieldKeySet { ArchiveHeader.FieldKeySet(diskScan)! }
}

enum Records {
    static func record(from header: ArchiveHeader, blobs: [String: [UInt8]]) -> EntryRecord {
        var record = EntryRecord(path: "", type: "?")
        for field in header {
            switch field {
            case .string(let key, let value):
                switch key.description {
                case "PAT": record.path = value
                case "LNK": record.link = value
                default: break
                }
            case .uint(let key, let value):
                switch key.description {
                case "TYP": record.type = UnicodeScalar(UInt32(value)).map { String(Character($0)) } ?? "?"
                case "UID": record.uid = value
                case "GID": record.gid = value
                case "MOD": record.mode = value
                case "FLG": record.flags = value
                case "SIZ": record.size = value
                case "HLC": record.hardLinkCluster = value
                case "SLC": record.sameDataCluster = value
                default: break
                }
            case .timespec(let key, let value):
                if key.description == "MTM" {
                    record.mtime = "\(value.tv_sec).\(String(format: "%09ld", value.tv_nsec))"
                }
            case .hash(let key, _, let value):
                if key.description == "SH2" { record.sha256 = value.hex }
            case .blob, .flag:
                break
            @unknown default:
                break
            }
        }
        if let xat = blobs["XAT"] { record.xattrs = parseXAT(xat) }
        if let acl = blobs["ACL"], !acl.isEmpty { record.acl = SHA256.hash(data: acl).hex }
        return record
    }

    /// The XAT blob is a list of { uint32 size; char key[] (NUL-terminated); uint8 value[] },
    /// where size counts the whole entry. See AAEntryXATBlob.h.
    static func parseXAT(_ bytes: [UInt8]) -> [String: String] {
        var result: [String: String] = [:]
        var offset = 0
        while offset + 4 <= bytes.count {
            let size = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
            guard size > 4, offset + size <= bytes.count else { break }
            let entry = bytes[(offset + 4)..<(offset + size)]
            if let nul = entry.firstIndex(of: 0) {
                let name = String(decoding: entry[entry.startIndex..<nul], as: UTF8.self)
                result[name] = SHA256.hash(data: Array(entry[(nul + 1)...])).hex
            }
            offset += size
        }
        return result
    }

    /// Reads every entry of a decode stream. Hashes file data in chunks and reads the other blobs whole.
    static func forEachEntry(
        in stream: ArchiveStream,
        _ body: (_ header: ArchiveHeader, _ blobs: [String: [UInt8]], _ dataSHA256: String?) throws -> Void
    ) throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 16)
        defer { buffer.deallocate() }
        while let header = try stream.readHeader() {
            var blobs: [String: [UInt8]] = [:]
            var dataHash: String?
            for field in header {
                guard case .blob(let key, let size, _) = field else { continue }
                if key == Keys.data {
                    var hasher = SHA256()
                    var remaining = size
                    while remaining > 0 {
                        let count = Int(min(remaining, UInt64(buffer.count)))
                        let chunk = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<count])
                        try stream.readBlob(key: key, into: chunk)
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(chunk))
                        remaining -= UInt64(count)
                    }
                    dataHash = hasher.finalize().hex
                } else {
                    var bytes = [UInt8](repeating: 0, count: Int(size))
                    if size > 0 { try bytes.withUnsafeMutableBytes { try stream.readBlob(key: key, into: $0) } }
                    blobs[key.description] = bytes
                }
            }
            try body(header, blobs, dataHash)
        }
    }

    /// A copy of `header` without file data, for the manifest. Blob fields are rebuilt so their
    /// offsets don't refer to the removed data.
    static func manifestHeader(from header: ArchiveHeader) -> ArchiveHeader {
        let copy = ArchiveHeader()
        var blobFields: [ArchiveHeader.Field] = []
        for field in header {
            if case .blob(let key, let size, _) = field {
                if key != Keys.data { blobFields.append(.blob(key: key, size: size)) }
            } else {
                copy.append(field)
            }
        }
        for field in blobFields { copy.append(field) }
        return copy
    }

    static func writeManifestEntry(_ header: ArchiveHeader, blobs: [String: [UInt8]], to stream: ArchiveStream) throws {
        let copy = manifestHeader(from: header)
        try stream.writeHeader(copy)
        for field in copy {
            if case .blob(let key, _, _) = field, let bytes = blobs[key.description] {
                try bytes.withUnsafeBytes { try stream.writeBlob(key: key, from: $0) }
            }
        }
    }

    /// Writes each root, relative to `base`, into `stream`. Apple Archive only takes folders as
    /// roots, so a file or symlink root is written by searching its parent folder for just that entry.
    /// Writes every root in one pass over `base`, skipping everything that isn't a root, inside
    /// one, or a folder on the way to one.
    ///
    /// One pass matters: Apple Archive numbers hard-link, clone and same-data clusters per call.
    /// With one call per root, two roots reuse the same numbers, and a restore fills a file with
    /// another file's data.
    static func writeRoots(
        _ relativeRoots: [String], base: String, to stream: ArchiveStream,
        keySet: ArchiveHeader.FieldKeySet, flags: ArchiveFlags
    ) throws {
        for root in relativeRoots {
            var st = stat()
            guard lstat((base as NSString).appendingPathComponent(root), &st) == 0 else {
                throw ArchiverError("/\(root) disappeared while archiving.")
            }
        }
        let roots = relativeRoots.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        func isInsideRoot(_ path: String) -> Bool { roots.contains { Paths.isInside(path, $0) } }
        func leadsToRoot(_ path: String) -> Bool { path.isEmpty || roots.contains { $0.hasPrefix(path + "/") } }
        try stream.writeDirectoryContents(
            archiveFrom: FilePath(base), path: nil, keySet: keySet,
            selectUsing: { message, path, _ in
                let text = path.string.hasPrefix("./") ? String(path.string.dropFirst(2)) : path.string
                switch message {
                case .searchPruneDirectory:
                    return isInsideRoot(text) || leadsToRoot(text) ? .ok : .skip
                case .searchExclude:
                    return isInsideRoot(text) ? .ok : .skip
                default:
                    return .ok
                }
            },
            // Without this, Apple Archive stops at a mount point and leaves out roots on another
            // drive, such as an app in /Volumes/Games, without an error.
            flags: flags.union(crossVolumeBoundaries)
        )
    }

    /// AA_FLAG_CROSS_VOLUME_BOUNDARIES, which the Swift overlay doesn't name.
    static let crossVolumeBoundaries = ArchiveFlags(rawValue: 1 << 6)

    /// Records for files on disk, scanned the same way the archiver reads them.
    /// `relativeRoots` are relative to `base`. `operations` reads the files: this process, or the helper.
    static func scan(base: String, relativeRoots: [String], operations: any FileOperations = Privileges.local) throws -> [EntryRecord] {
        if operations is LocalFileOperations {
            let sink = RecordSink()
            let keys = Keys.diskScanSet
            try ArchiveStream.withStream(wrapping: sink) { stream in
                try writeRoots(relativeRoots, base: base, to: stream, keySet: keys, flags: [])
            }
            sink.flush()
            return sink.records
        }
        let request = WriteRequest(relativeRoots: relativeRoots, base: base, keys: Keys.diskScan, deduplicate: false)
        return try Pipeline.read(from: { try operations.writeArchive(request, to: $0) }) { fd in
            var records: [EntryRecord] = []
            try ArchiveByteStream.withFileStream(fd: fd, automaticClose: false) { file in
                try ArchiveStream.withDecodeStream(readingFrom: file) { decoder in
                    try forEachEntry(in: decoder) { header, blobs, _ in
                        records.append(record(from: header, blobs: blobs))
                    }
                }
            }
            return records
        }
    }

    /// Records from a manifest.aar file.
    static func readManifest(_ url: URL) throws -> [EntryRecord] {
        var records: [EntryRecord] = []
        try ArchiveByteStream.withFileStream(path: FilePath(url.path), mode: .readOnly, options: [], permissions: []) { file in
            try ArchiveByteStream.withDecompressionStream(readingFrom: file) { decompressed in
                try ArchiveStream.withDecodeStream(readingFrom: decompressed) { decoder in
                    try forEachEntry(in: decoder) { header, blobs, _ in
                        records.append(record(from: header, blobs: blobs))
                    }
                }
            }
        }
        return records
    }
}

/// An archive stream that turns what an encoder writes into records instead of bytes.
final class RecordSink: ArchiveStreamProtocol {
    private(set) var records: [EntryRecord] = []
    private var header: ArchiveHeader?
    private var blobs: [String: [UInt8]] = [:]

    func writeHeader(_ header: ArchiveHeader) throws {
        flush()
        self.header = ArchiveHeader(copying: header)
    }

    func writeBlob(key: ArchiveHeader.FieldKey, from buffer: UnsafeRawBufferPointer) throws {
        blobs[key.description, default: []].append(contentsOf: buffer)
    }

    func flush() {
        if let header { records.append(Records.record(from: header, blobs: blobs)) }
        header = nil
        blobs = [:]
    }

    func close() throws { flush() }
    func cancel() {}
    func readHeader() throws -> ArchiveHeader? { throw ArchiveError.ioError }
    func readBlob(key: ArchiveHeader.FieldKey, into buffer: UnsafeMutableRawBufferPointer) throws { throw ArchiveError.ioError }
}

/// One way two sets of records differ.
public struct Difference: Sendable, CustomStringConvertible, Equatable {
    public enum Kind: String, Sendable {
        case missing
        case unexpected
        case changed
    }

    public var path: String
    public var kind: Kind
    public var details: [String]
    /// The entry's type, data or size differs, or it is missing. Attribute-only differences aren't fatal.
    public var isFatal: Bool

    public var description: String {
        switch kind {
        case .missing: return "/\(path): missing"
        case .unexpected: return "/\(path): not in the archive"
        case .changed: return "/\(path): \(details.joined(separator: ", "))"
        }
    }
}

public enum Compare {
    /// Differences between `expected` and `actual`. Paths must use the same base.
    public static func differences(expected: [EntryRecord], actual: [EntryRecord]) -> [Difference] {
        var result: [Difference] = []
        let actualByPath = Dictionary(actual.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let expectedPaths = Set(expected.map(\.path))
        let expectedLinks = hardLinkPeers(expected)
        let actualLinks = hardLinkPeers(actual)

        for wanted in expected {
            guard let found = actualByPath[wanted.path] else {
                result.append(Difference(path: wanted.path, kind: .missing, details: [], isFatal: true))
                continue
            }
            var fatal: [String] = []
            var attributes: [String] = []
            if wanted.type != found.type { fatal.append("type \(wanted.type) -> \(found.type)") }
            if wanted.link != found.link { fatal.append("link target") }
            if wanted.type == "F", wanted.size != found.size {
                fatal.append("size \(wanted.size ?? 0) -> \(found.size ?? 0)")
            }
            if let a = wanted.sha256, let b = found.sha256, a != b { fatal.append("data") }
            if wanted.uid != found.uid { attributes.append("owner \(wanted.uid ?? 0) -> \(found.uid ?? 0)") }
            if wanted.gid != found.gid { attributes.append("group \(wanted.gid ?? 0) -> \(found.gid ?? 0)") }
            if wanted.mode != found.mode {
                attributes.append("mode \(octal(wanted.mode)) -> \(octal(found.mode))")
            }
            if wanted.flags != found.flags {
                attributes.append("flags \(hex(wanted.flags)) -> \(hex(found.flags))")
            }
            if wanted.mtime != found.mtime { attributes.append("modified \(wanted.mtime ?? "-") -> \(found.mtime ?? "-")") }
            if wanted.acl != found.acl { attributes.append("ACL") }
            for name in Set(wanted.xattrs.keys).union(found.xattrs.keys).sorted() {
                switch (wanted.xattrs[name], found.xattrs[name]) {
                case (.some, nil): attributes.append("xattr \(name) missing")
                case (nil, .some): attributes.append("xattr \(name) added")
                case let (a?, b?) where a != b: attributes.append("xattr \(name) changed")
                default: break
                }
            }
            if expectedLinks[wanted.path] != actualLinks[wanted.path] { attributes.append("hard links") }
            if !fatal.isEmpty || !attributes.isEmpty {
                result.append(Difference(path: wanted.path, kind: .changed, details: fatal + attributes, isFatal: !fatal.isEmpty))
            }
        }
        for found in actual where !expectedPaths.contains(found.path) {
            result.append(Difference(path: found.path, kind: .unexpected, details: [], isFatal: true))
        }
        return result
    }

    /// For each hard-linked path, the other paths in its cluster.
    static func hardLinkPeers(_ records: [EntryRecord]) -> [String: Set<String>] {
        var clusters: [UInt64: Set<String>] = [:]
        for record in records where record.type == "F" {
            if let cluster = record.hardLinkCluster { clusters[cluster, default: []].insert(record.path) }
        }
        var peers: [String: Set<String>] = [:]
        for members in clusters.values where members.count > 1 {
            for member in members { peers[member] = members.subtracting([member]) }
        }
        return peers
    }

    private static func octal(_ value: UInt64?) -> String { value.map { String($0, radix: 8) } ?? "-" }
    private static func hex(_ value: UInt64?) -> String { value.map { "0x" + String($0, radix: 16) } ?? "-" }
}
