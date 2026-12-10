import AppArchiverCore
import AppKit

/// Archiving, restoring and checking, and the folders archives are kept in.
extension AppModel {
    func checkRecovery() {
        pendingRecovery = journal.pending()
    }

    func archive(_ plan: Plan, options: ArchiveOptions) {
        let operation = Operation(title: "Archiving \(plan.item.name)")
        self.operation = operation
        let path = plan.item.path
        try? library.addFolder(options.destination.path)
        let journal = journal
        let relay = ProgressRelay(operation: operation)
        Task.detached {
            let outcome: Operation.Outcome
            do {
                let result = try Archiver.archive(plan, options: options, journal: journal, events: relay.events)
                outcome = .archived(result, freedBytes: result.deletedRoots.isEmpty ? 0 : plan.freedBytes)
            } catch {
                outcome = .failed("\(error)")
            }
            var deleted = false
            if case .archived(let result, _) = outcome { deleted = result.deletedRoots.contains { Paths.isInside(path, $0) } }
            await self.finish(operation, outcome, removing: deleted ? path : nil)
        }
    }

    func restore(_ entry: LibraryEntry, skipExisting: Bool) {
        let operation = Operation(title: "Restoring \(entry.info.item.name)")
        self.operation = operation
        let journal = journal
        let relay = ProgressRelay(operation: operation)
        let package = ArchivePackage(url: URL(fileURLWithPath: entry.path))
        Task.detached {
            let outcome: Operation.Outcome
            do {
                let report = try Restorer.restore(package, options: RestoreOptions(skipExisting: skipExisting),
                                                  journal: journal, events: relay.events)
                outcome = .restored(report)
            } catch {
                outcome = .failed("\(error)")
            }
            await self.finish(operation, outcome)
        }
    }

    func verify(_ entry: LibraryEntry) {
        let operation = Operation(title: "Checking \(entry.info.item.name)", isJournaled: false)
        self.operation = operation
        let relay = ProgressRelay(operation: operation)
        let package = ArchivePackage(url: URL(fileURLWithPath: entry.path))
        Task.detached {
            let outcome: Operation.Outcome
            do {
                // What a sync service removed from this Mac is downloaded for the check and removed again after.
                let report = try package.whileDownloaded(events: relay.events) {
                    relay.events.step("Reading every part back and checking every file")
                    let info = try package.readInfo()
                    return try Verifier.verify(package, info: info, writeManifest: false, compareWithDisk: false,
                                               events: relay.events)
                }
                outcome = .verified(report)
            } catch {
                outcome = .failed("\(error)")
            }
            await self.finish(operation, outcome)
        }
    }

    /// Reads the archive folders again, without the slow look at installed items a full refresh
    /// does first.
    func reloadArchives() async {
        archiveChanges += 1
        let library = library
        archives = await Task.detached { library.entries() }.value
        archiveFolders = library.folders
    }

    func deleteArchive(_ entry: LibraryEntry) async -> String? {
        let path = entry.path
        deletingArchives.insert(path)
        defer { deletingArchives.remove(path) }
        do {
            // In a synced folder this uses the service's own Trash, without downloading the archive.
            try await Task.detached { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }.value
        } catch {
            await reloadArchives()
            if (error as NSError).domain == NSCocoaErrorDomain, (error as NSError).code == NSFeatureUnsupportedError {
                // Dropbox and Google Drive folders have no Trash on this Mac. App Archiver doesn't delete instead.
                return "The folder this archive is in has no Trash on this Mac, which happens in folders Dropbox or Google Drive sync. App Archiver doesn't delete archives outright. Delete it in Finder, or move it out of that folder first."
            }
            return "Couldn't move the archive to the Trash: \(error.localizedDescription)"
        }
        await reloadArchives()
        return nil
    }

    func recover(_ entry: JournalEntry) async -> String? {
        let journal = journal
        do {
            try await Task.detached { try Recovery.recover(entry, journal: journal) }.value
        } catch {
            checkRecovery()
            return "\(error)"
        }
        checkRecovery()
        await refresh()
        return nil
    }

    /// The archive's drive is connected and it isn't being deleted.
    func isUsable(_ entry: LibraryEntry) -> Bool {
        entry.isAvailable && !deletingArchives.contains(entry.path)
    }

    /// Asks for a folder that holds archives.
    static func chooseArchiveFolder(message: String = "Choose a folder that holds .apparchive files", prompt: String = "Add",
                                    startingAt folder: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        if let folder, FileManager.default.fileExists(atPath: folder) { panel.directoryURL = URL(fileURLWithPath: folder) }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }

    func addArchiveFolder(_ folder: String) async {
        try? library.addFolder(folder)
        await reloadArchives()
    }

    func removeArchiveFolder(_ folder: String) async {
        try? library.removeFolder(folder)
        await reloadArchives()
    }

    /// Opening a .apparchive from Finder adds its folder to the library.
    func open(_ url: URL) async {
        guard url.pathExtension == ArchivePackage.fileExtension else { return }
        await addArchiveFolder(url.deletingLastPathComponent().path)
    }

    /// `removing` is an item whose originals were deleted: it leaves the list now rather than when the refresh finishes.
    func finish(_ operation: Operation, _ outcome: Operation.Outcome, removing path: String? = nil) async {
        // Let queued progress updates land before the result replaces them.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        operation.outcome = outcome
        operation.finishedAt = Date()
        if let path {
            installed.removeAll { $0.id == path }
            // Show the new archive in the app's row now, not after the slow look at installed items.
            await reloadArchives()
        }
        checkRecovery()
        await refresh()
    }
}
