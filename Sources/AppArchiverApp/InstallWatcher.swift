import AppArchiverCore
import CoreServices
import Foundation

/// Calls `onChange` when an app, game or bottle is added, removed or renamed in the folders items
/// are found in, such as a new app dragged into Applications. It waits until the changes stop for
/// a moment, so an app being copied in or a game being installed refreshes once, not per file.
@MainActor
final class InstallWatcher {
    private var stream: FSEventStreamRef?
    private var changes: InstallChanges?
    private var pending: Task<Void, Never>?
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    /// Watches these folders, replacing what was watched before. Folders that don't exist yet,
    /// such as Steam's before it's installed, are watched from the nearest folder that does.
    func watch(_ folders: [String: Int]) {
        guard folders != changes?.folders else { return }
        stop()
        changes = InstallChanges(folders: folders)
        var paths = Set<String>()
        for folder in folders.keys {
            var path = folder
            while !FileManager.default.fileExists(atPath: path), path != "/" { path = (path as NSString).deletingLastPathComponent }
            paths.insert(path)
        }
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<InstallWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let events = (0..<min(count, paths.count)).map { (paths[$0], Int(flags[$0])) }
            MainActor.assumeIsolated { watcher.received(events) }
        }
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagWatchRoot
        guard let stream = FSEventStreamCreate(nil, callback, &context, Array(paths) as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                               FSEventStreamCreateFlags(flags)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func received(_ events: [(path: String, flags: Int)]) {
        guard var changes else { return }
        var matters = false
        for (path, flags) in events {
            let rescan = flags & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged) != 0
            if changes.matters(path, added: flags & kFSEventStreamEventFlagItemCreated != 0,
                               removed: flags & kFSEventStreamEventFlagItemRemoved != 0,
                               renamed: flags & kFSEventStreamEventFlagItemRenamed != 0, rescan: rescan) {
                matters = true
            }
        }
        self.changes = changes
        guard matters else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.onChange()
        }
    }
}
