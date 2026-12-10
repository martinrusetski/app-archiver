@preconcurrency import AppleArchive
import Foundation
import System

public struct VerifyReport: Sendable {
    /// Parts whose size or SHA-256 doesn't match Info.json.
    public var badParts: [String] = []
    /// Entries whose data doesn't match the SHA-256 stored with them.
    public var corruptEntries: [String] = []
    /// Set when the archive couldn't be decoded at all.
    public var decodeError: String?
    /// Roots the archive should hold but doesn't.
    public var missingRoots: [String] = []
    public var entries = 0
    /// Differences between the archive and the originals on disk. Empty if not compared.
    public var diskDifferences: [Difference] = []
    public var comparedWithDisk = false

    public var passed: Bool {
        badParts.isEmpty && corruptEntries.isEmpty && decodeError == nil && diskDifferences.isEmpty && missingRoots.isEmpty
    }

    public var summary: String {
        var lines: [String] = []
        if let decodeError { lines.append("The archive couldn't be read: \(decodeError)") }
        if !badParts.isEmpty { lines.append("Damaged parts: \(badParts.joined(separator: ", "))") }
        if !missingRoots.isEmpty {
            lines.append("Missing from the archive:")
            lines += missingRoots.prefix(20).map { "  \($0)" }
        }
        if !corruptEntries.isEmpty {
            lines.append("Entries whose data doesn't match its hash:")
            lines += corruptEntries.prefix(20).map { "  /\($0)" }
        }
        if !diskDifferences.isEmpty {
            lines.append("Files that differ from the archive, probably changed while archiving:")
            lines += diskDifferences.prefix(20).map { "  \($0)" }
            if diskDifferences.count > 20 { lines.append("  and \(diskDifferences.count - 20) more") }
        }
        if lines.isEmpty {
            lines.append("\(entries) entries checked\(comparedWithDisk ? " and match the files on disk" : ""). All parts are intact.")
        }
        return lines.joined(separator: "\n")
    }
}

public enum Verifier {
    /// Reads every part back, checks part hashes and every entry's data hash, optionally writes
    /// manifest.aar, and optionally compares the archive with the original files.
    public static func verify(
        _ package: ArchivePackage,
        info: ArchiveInfo,
        writeManifest: Bool,
        compareWithDisk: Bool,
        events: Events = .none
    ) throws -> VerifyReport {
        var report = VerifyReport()
        var records: [EntryRecord] = []
        /// Data hash of each same-data cluster, from the entry that carries the data.
        var clusterHashes: [UInt64: String] = [:]
        let reader = PartReader(folder: package.dataURL, parts: info.parts)
        let total = info.parts.reduce(0) { $0 + $1.size }
        reader.onProgress = { events.bytes($0, total) }
        reader.events = events
        let manifestTemp = package.url.appendingPathComponent("manifest.aar.partial")

        do {
            try ArchiveByteStream.withStream(wrapping: reader) { raw in
                try ArchiveByteStream.withDecompressionStream(readingFrom: raw) { decompressed in
                    try ArchiveStream.withDecodeStream(readingFrom: decompressed) { decoder in
                        try withManifestWriter(writeManifest ? manifestTemp : nil) { manifest in
                            try Records.forEachEntry(in: decoder) { header, blobs, dataHash in
                                let record = Records.record(from: header, blobs: blobs)
                                if let dataHash, record.sha256 != dataHash {
                                    report.corruptEntries.append(record.path)
                                }
                                // An entry without data gets it from its cluster on restore. That data must match its own hash.
                                if let cluster = record.sameDataCluster, let sha = record.sha256 {
                                    if let dataHash {
                                        if let known = clusterHashes[cluster], known != dataHash {
                                            report.corruptEntries.append(record.path)
                                        }
                                        clusterHashes[cluster] = dataHash
                                    } else if (record.size ?? 0) > 0, clusterHashes[cluster] != sha {
                                        report.corruptEntries.append(record.path)
                                    }
                                }
                                records.append(record)
                                if let manifest {
                                    try Records.writeManifestEntry(header, blobs: blobs, to: manifest)
                                }
                            }
                        }
                    }
                }
                try reader.drain()
            }
        } catch {
            if reader.failure is OperationCancelled {
                try? FileManager.default.removeItem(at: manifestTemp)
                throw OperationCancelled()
            }
            report.decodeError = reader.failure.map { "\($0)" } ?? "\(error)"
        }
        report.badParts = reader.badParts
        report.entries = records.count
        if report.decodeError == nil {
            let paths = Set(records.map(\.path))
            report.missingRoots = info.roots.filter { !paths.contains(Paths.relativeToRoot($0)) }
        }

        if writeManifest {
            if report.decodeError == nil {
                try? FileManager.default.removeItem(at: package.manifestURL)
                try FileManager.default.moveItem(at: manifestTemp, to: package.manifestURL)
            } else {
                try? FileManager.default.removeItem(at: manifestTemp)
            }
        }

        if compareWithDisk, report.decodeError == nil {
            events.step("Comparing the archive with the files on disk")
            let operations = try Privileges.operations(admin: info.readNeedsAdmin == true, for: "Reading the originals")
            let onDisk = try Records.scan(base: "/", relativeRoots: info.roots.map(Paths.relativeToRoot), operations: operations)
            report.diskDifferences = Compare.differences(expected: records, actual: onDisk)
            report.comparedWithDisk = true
        }
        return report
    }

    static func withManifestWriter<T>(_ url: URL?, _ body: (ArchiveStream?) throws -> T) throws -> T {
        guard let url else { return try body(nil) }
        try? FileManager.default.removeItem(at: url)
        return try ArchiveByteStream.withFileStream(
            path: FilePath(url.path), mode: .writeOnly, options: [.create, .truncate],
            permissions: [.ownerReadWrite, .groupRead, .otherRead]
        ) { file in
            try ArchiveByteStream.withCompressionStream(using: .lzfse, writingTo: file) { compressed in
                try ArchiveStream.withEncodeStream(writingTo: compressed) { encoder in
                    try body(encoder)
                }
            }
        }
    }
}
