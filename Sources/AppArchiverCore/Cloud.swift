import Darwin
import Foundation

/// Folders synced by iCloud Drive, Dropbox, Google Drive, OneDrive and other File Provider
/// services can have their local copy removed, leaving a dataless placeholder: the file keeps its
/// name and size, and the system downloads the data when a program reads it. App Archiver
/// doesn't care which service or folder an archive is in. It only avoids reading dataless files
/// when it doesn't need to, since that would download them, and frees the space again after a
/// restore or check that had to download them. The real provider is `SyncedFiles`; tests use a fake.
public protocol CloudFileProvider: Sendable {
    /// The item is a placeholder whose data isn't on this Mac.
    func isDataless(_ url: URL) -> Bool
    /// Downloads the item and waits until it's on this Mac. For a folder, its contents. Stops
    /// with OperationCancelled when `isCancelled` says so.
    func materialize(_ url: URL, isCancelled: () -> Bool) throws
    /// Removes the item's local copy and keeps it in the cloud.
    func evict(_ url: URL) throws
}

/// The system's own placeholders, the same for every sync service.
public struct SyncedFiles: CloudFileProvider {
    public init() {}

    public func isDataless(_ url: URL) -> Bool {
        var st = stat()
        // lstat reads only the placeholder, so it never starts a download.
        return lstat(url.path, &st) == 0 && st.st_flags & UInt32(SF_DATALESS) != 0
    }

    public func materialize(_ url: URL, isCancelled: () -> Bool) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        // Ask the service to download it and wait, checking for a cancel, rather than reading it,
        // which blocks until the whole item is here.
        if (try? FileManager.default.startDownloadingUbiquitousItem(at: url)) != nil {
            var idle = 0
            while isDataless(url) {
                if isCancelled() { throw OperationCancelled() }
                Thread.sleep(forTimeInterval: 0.5)
                // Stop waiting once the service says for a minute that it isn't downloading, and read it instead.
                var copy = url
                copy.removeAllCachedResourceValues()
                let downloading = (try? copy.resourceValues(forKeys: [.ubiquitousItemIsDownloadingKey]).ubiquitousItemIsDownloading) ?? nil
                idle = downloading == true ? 0 : idle + 1
                if idle > 120 { break }
            }
            if !isDataless(url) && st.st_mode & S_IFMT != S_IFDIR { return }
        }
        if st.st_mode & S_IFMT == S_IFDIR {
            // Listing a dataless folder downloads it. iCloud Drive downloads a whole package then.
            _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
        } else {
            // Reading any of a dataless file downloads all of it.
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            _ = try handle.read(upToCount: 1)
        }
        if isDataless(url) { throw ArchiverError("\(url.path) didn't download.") }
    }

    public func evict(_ url: URL) throws {
        // Works for iCloud Drive and File Provider services alike.
        try FileManager.default.evictUbiquitousItem(at: url)
    }
}

extension CloudFileProvider {
    public func materialize(_ url: URL) throws { try materialize(url, isCancelled: { false }) }
}

public enum Cloud {
    /// Evicts `url`. iCloud Drive goes on downloading an item after a cancel and accepts an
    /// eviction meanwhile, then finishes the download anyway. So while the service says the item
    /// is downloading, this waits, checking every two seconds for up to ten minutes, and evicts
    /// once it stops.
    static func evictEventually(_ url: URL, provider: CloudFileProvider) {
        guard isDownloading(url) else {
            try? provider.evict(url)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            for _ in 0..<300 where isDownloading(url) { Thread.sleep(forTimeInterval: 2) }
            try? provider.evict(url)
        }
    }

    static func isDownloading(_ url: URL) -> Bool {
        var copy = url
        copy.removeAllCachedResourceValues()
        return (try? copy.resourceValues(forKeys: [.ubiquitousItemIsDownloadingKey]).ubiquitousItemIsDownloading) == true
    }

    nonisolated(unsafe) private static var current: CloudFileProvider = SyncedFiles()
    private static let lock = NSLock()

    /// The provider every operation uses. Tests replace it with a fake.
    public static var provider: CloudFileProvider {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// iCloud Drive keeps a package as one item: removing its download makes the package folder itself
/// dataless, and looking up anything inside it, even checking that a file exists, downloads all
/// of it and waits. Other services keep each file apart, so single parts can be dataless. App
/// Archiver handles both by checking the package first and looking inside only if it isn't dataless.
extension ArchivePackage {
    /// Whether reading Info.json would download something.
    public var infoIsDataless: Bool {
        let provider = Cloud.provider
        return provider.isDataless(url) || provider.isDataless(infoURL)
    }

    /// The archive's items whose data isn't on this Mac: the package itself if it's dataless,
    /// otherwise its dataless files and folders.
    public func datalessItems() -> [URL] {
        let provider = Cloud.provider
        if provider.isDataless(url) { return [url] }
        var items: [URL] = []
        func walk(_ folder: URL) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names.sorted() {
                let child = folder.appendingPathComponent(name)
                var st = stat()
                guard lstat(child.path, &st) == 0 else { continue }
                if provider.isDataless(child) {
                    items.append(child)
                } else if st.st_mode & S_IFMT == S_IFDIR {
                    walk(child)
                }
            }
        }
        walk(url)
        return items
    }

    /// Extra disk space reading the archive needs for what isn't on this Mac.
    public func downloadSpaceNeeded(_ info: ArchiveInfo) -> Int64 {
        var total: Int64 = 0
        for item in datalessItems() {
            var st = stat()
            // A dataless folder's size isn't known without listing it. Count the whole archive.
            guard item.path != url.path, lstat(item.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
                return info.totals.archiveBytes
            }
            total += Int64(st.st_size)
        }
        return total
    }

    /// Downloads whatever of the archive isn't on this Mac, runs `body`, and then removes those
    /// downloads again, so the archive takes no more space than before.
    public func whileDownloaded<T>(events: Events = .none, _ body: () throws -> T) throws -> T {
        let provider = Cloud.provider
        var items = datalessItems()
        var downloaded: [URL] = []
        defer { for item in downloaded.reversed() { Cloud.evictEventually(item, provider: provider) } }
        while let item = items.first {
            try events.checkCancelled()
            items.removeFirst()
            events.step("Downloading \(item.path == url.path ? "the archive" : item.lastPathComponent)")
            do {
                try provider.materialize(item, isCancelled: events.isCancelled)
            } catch {
                // Whatever came down so far is removed again. iCloud Drive goes on downloading a
                // package after a cancel and refuses to evict it meanwhile, so this keeps trying.
                Cloud.evictEventually(item, provider: provider)
                throw error
            }
            downloaded.append(item)
            // A folder that was dataless may hold dataless files of its own, the package too: they
            // download one at a time, so a cancel stops between them rather than after reading all.
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                items.insert(contentsOf: ArchivePackage(url: item).datalessItems().filter { $0 != item }, at: 0)
            }
        }
        try events.checkCancelled()
        return try body()
    }
}
