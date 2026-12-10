import AppKit
import Foundation

/// Calls `onChange` shortly after something is added to, removed from or renamed in one of the
/// watched folders, such as an archive moved to the Trash in Finder, and when a drive is
/// connected or disconnected. Changes inside an archive don't count, only the folder's own list.
@MainActor
final class FolderWatcher {
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: Task<Void, Never>?
    private var volumeObservers: [NSObjectProtocol] = []
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            volumeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed() }
            })
        }
    }

    /// Watches exactly these folders. Ones that don't exist, such as on a disconnected drive, are
    /// picked up when the drive is connected and `watch` is called again.
    func watch(_ folders: [String]) {
        for (folder, source) in sources where !folders.contains(folder) || !FileManager.default.fileExists(atPath: folder) {
            source.cancel()
            sources[folder] = nil
        }
        for folder in folders where sources[folder] == nil {
            // O_EVTONLY doesn't stop a drive from being ejected.
            let descriptor = open(folder, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                                   eventMask: [.write, .delete, .rename, .revoke],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.changed() }
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            sources[folder] = source
        }
    }

    /// Waits a moment so a burst of changes, such as Finder moving several archives, reloads once.
    private func changed() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.onChange()
        }
    }
}
