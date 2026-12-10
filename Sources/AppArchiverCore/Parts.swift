@preconcurrency import AppleArchive
import CryptoKit
import Foundation
import System

/// A byte stream that cuts what it receives into part files of a fixed size and hashes each part.
final class PartWriter: ArchiveByteStreamProtocol {
    let folder: URL
    let partSize: Int64
    private(set) var parts: [PartInfo] = []
    private(set) var totalBytes: Int64 = 0
    /// The real error behind a failed write. The framework only reports a generic I/O error.
    private(set) var failure: Error?
    var onProgress: ((Int64) -> Void)?
    /// Checked before each write. When it says stop, the write fails with OperationCancelled.
    var isCancelled: () -> Bool = { false }

    private var file: FileDescriptor?
    private var currentName = ""
    private var currentSize: Int64 = 0
    private var hasher = SHA256()

    init(folder: URL, partSize: Int64) {
        self.folder = folder
        self.partSize = partSize
    }

    func write(from buffer: UnsafeRawBufferPointer) throws -> Int {
        do {
            if isCancelled() { throw OperationCancelled() }
            var offset = 0
            while offset < buffer.count {
                if file == nil { try openNextPart() }
                let count = min(Int(partSize - currentSize), buffer.count - offset)
                let slice = UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + count)])
                _ = try file!.writeAll(slice)
                hasher.update(bufferPointer: slice)
                currentSize += Int64(count)
                totalBytes += Int64(count)
                offset += count
                if currentSize == partSize { try finishPart() }
            }
            onProgress?(totalBytes)
            return buffer.count
        } catch {
            failure = failure ?? error
            throw error
        }
    }

    private func openNextPart() throws {
        currentName = String(format: "part-%04d", parts.count)
        let path = FilePath(folder.appendingPathComponent(currentName).path)
        file = try FileDescriptor.open(path, .writeOnly, options: [.create, .exclusiveCreate],
                                       permissions: [.ownerReadWrite, .groupRead, .otherRead])
        currentSize = 0
        hasher = SHA256()
    }

    private func finishPart() throws {
        guard let file else { return }
        // Make sure the part is on the drive, not in a cache, before anyone relies on it.
        _ = fcntl(file.rawValue, F_FULLFSYNC)
        try file.close()
        self.file = nil
        parts.append(PartInfo(name: currentName, size: currentSize, sha256: hasher.finalize().hex))
    }

    func close() throws {
        do {
            try finishPart()
        } catch {
            failure = failure ?? error
            throw error
        }
    }

    func cancel() { try? file?.close(); file = nil }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int { throw ArchiveError.ioError }
    func read(into buffer: UnsafeMutableRawBufferPointer, atOffset offset: Int64) throws -> Int { throw ArchiveError.ioError }
    func write(from buffer: UnsafeRawBufferPointer, atOffset offset: Int64) throws -> Int { throw ArchiveError.ioError }
    func seek(toOffset offset: Int64, relativeTo origin: FileDescriptor.SeekOrigin) throws -> Int64 { throw ArchiveError.ioError }
}

/// A byte stream that reads part files in order as one stream and checks each part's size and hash.
/// An archive in a synced folder is downloaded first, see `ArchivePackage.whileDownloaded`.
final class PartReader: ArchiveByteStreamProtocol {
    let folder: URL
    let parts: [PartInfo]
    private(set) var totalBytes: Int64 = 0
    /// Parts whose size or hash didn't match Info.json.
    private(set) var badParts: [String] = []
    private(set) var failure: Error?
    var onProgress: ((Int64) -> Void)?
    var events: Events = .none

    private var index = 0
    private var file: FileDescriptor?
    private var currentSize: Int64 = 0
    private var hasher = SHA256()

    init(folder: URL, parts: [PartInfo]) {
        self.folder = folder
        self.parts = parts
    }

    private func url(_ index: Int) -> URL { folder.appendingPathComponent(parts[index].name) }

    private func openPart() throws {
        file = try FileDescriptor.open(FilePath(url(index).path), .readOnly)
        currentSize = 0
        hasher = SHA256()
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        do {
            if events.isCancelled() { throw OperationCancelled() }
            while index < parts.count {
                if file == nil { try openPart() }
                let count = try file!.read(into: buffer)
                if count > 0 {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
                    currentSize += Int64(count)
                    totalBytes += Int64(count)
                    onProgress?(totalBytes)
                    return count
                }
                try finishPart()
            }
            return 0
        } catch {
            failure = failure ?? error
            throw error
        }
    }

    private func finishPart() throws {
        try file?.close()
        file = nil
        let expected = parts[index]
        if currentSize != expected.size || hasher.finalize().hex != expected.sha256 {
            badParts.append(expected.name)
        }
        index += 1
    }

    /// Reads whatever the decoder didn't ask for, so every part's hash gets checked.
    func drain() throws {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        while try read(into: buffer) > 0 {}
    }

    func close() throws { try file?.close(); file = nil }
    func cancel() { try? file?.close(); file = nil }
    func read(into buffer: UnsafeMutableRawBufferPointer, atOffset offset: Int64) throws -> Int { throw ArchiveError.ioError }
    func write(from buffer: UnsafeRawBufferPointer) throws -> Int { throw ArchiveError.ioError }
    func write(from buffer: UnsafeRawBufferPointer, atOffset offset: Int64) throws -> Int { throw ArchiveError.ioError }
    func seek(toOffset offset: Int64, relativeTo origin: FileDescriptor.SeekOrigin) throws -> Int64 { throw ArchiveError.ioError }
}
