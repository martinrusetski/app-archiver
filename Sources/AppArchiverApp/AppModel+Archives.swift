import AppArchiverCore
import AppKit

/// Archiving, restoring and checking, and the folders archives are kept in.
extension AppModel {
    func checkRecovery() {
        pendingRecovery = journal.pending()
    }

    /// Archives each plan in turn.
    func archive(_ jobs: [(plan: Plan, options: ArchiveOptions)]) {
        for folder in Set(jobs.map(\.options.destination.path)) { try? library.addFolder(folder) }
        let journal = journal
        let plans = jobs.map(\.plan)
        let options = jobs.map(\.options)
        run(Operation(.archive, names: plans.map(\.item.name))) { index, events in
            let plan = plans[index]
            let options = options[index]
            do {
                let result = try Archiver.archive(plan, options: options, journal: journal, events: events)
                return .archived(result, freedBytes: result.deletedRoots.isEmpty ? 0 : plan.freedBytes)
            } catch {
                return Operation.Outcome(error)
            }
        } finished: { model, index, outcome in
            // An app whose originals went to the Trash leaves the list now, not when the refresh finishes.
            guard case .archived(let result, _) = outcome else { return }
            let path = plans[index].item.path
            if result.deletedRoots.contains(where: { Paths.isInside(path, $0) }) {
                model.installed.removeAll { $0.id == path }
            }
            // Show the new archive in the app's row now, not after the slow look at installed items.
            await model.reloadArchives()
        }
    }

    func restore(_ entry: LibraryEntry, skipExisting: Bool) {
        let journal = journal
        let package = ArchivePackage(url: URL(fileURLWithPath: entry.path))
        run(Operation(.restore, names: [entry.info.item.name])) { _, events in
            do {
                return .restored(try Restorer.restore(package, options: RestoreOptions(skipExisting: skipExisting),
                                                      journal: journal, events: events))
            } catch {
                return Operation.Outcome(error)
            }
        }
    }

    /// Reads each archive back and checks every part and file, and remembers the result.
    func verify(_ entries: [LibraryEntry]) {
        let packages = entries.map { ArchivePackage(url: URL(fileURLWithPath: $0.path)) }
        let library = library
        run(Operation(.check, names: entries.map(\.info.item.name))) { index, events in
            let package = packages[index]
            do {
                // What a sync service removed from this Mac is downloaded for the check and removed again after.
                return .verified(try package.whileDownloaded(events: events) {
                    events.step("Reading every part back and checking every file")
                    let info = try package.readInfo()
                    return try Verifier.verify(package, info: info, writeManifest: false, compareWithDisk: false, events: events)
                })
            } catch {
                return Operation.Outcome(error)
            }
        } finished: { model, index, outcome in
            // A check that couldn't run, such as on an archive that didn't download, says nothing about the archive.
            guard case .verified(let report) = outcome else { return }
            try? library.recordCheck(of: entries[index].info, passed: report.passed)
            await model.reloadArchives()
        }
    }

    /// Every archive that can be checked now, the longest unchecked first.
    var checkableArchives: [LibraryEntry] {
        archives.filter(isUsable).sorted { ($0.lastCheck?.date ?? $0.info.verifiedAt ?? .distantPast) < ($1.lastCheck?.date ?? $1.info.verifiedAt ?? .distantPast) }
    }

    /// Archives that a newer intact archive of the same app makes unneeded, across every app.
    var olderArchives: [LibraryEntry] {
        AppRow.make(installed: installed, archives: archives).flatMap { AppRow.olderArchives(in: $0.archives) }.filter(isUsable)
    }

    /// Moves each archive to the Trash. Returns what went wrong, if anything.
    func trashArchives(_ entries: [LibraryEntry]) async -> String? {
        var problems: [String] = []
        for entry in entries {
            if let problem = await deleteArchive(entry) {
                problems.append("\(entry.info.item.name), \(entry.info.createdAt.formatted(date: .abbreviated, time: .omitted)): \(problem)")
            }
        }
        return problems.isEmpty ? nil : problems.joined(separator: "\n\n")
    }

    /// Shows the operation and runs its jobs one after another, away from the main thread. After
    /// the user cancels, the running job stops and the rest are marked cancelled without starting.
    /// `finished` runs on the main thread after each job.
    private func run(
        _ operation: Operation,
        _ job: @escaping @Sendable (Int, Events) -> Operation.Outcome,
        finished: @escaping @MainActor (AppModel, Int, Operation.Outcome) async -> Void = { _, _, _ in }
    ) {
        self.operation = operation
        let relay = ProgressRelay(operation: operation)
        let flag = operation.cancelFlag
        let count = operation.jobs.count
        Task.detached {
            for index in 0..<count {
                if flag.isSet {
                    await MainActor.run { operation.jobs[index].outcome = .cancelled }
                    continue
                }
                await MainActor.run { operation.startJob(index) }
                let outcome = job(index, relay.events)
                await self.settle()
                await MainActor.run { operation.jobs[index].outcome = outcome }
                await finished(self, index, outcome)
            }
            await self.finish(operation)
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

    /// Lets queued progress updates land before a result replaces them.
    private func settle() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func finish(_ operation: Operation) async {
        operation.finish()
        checkRecovery()
        await refresh()
    }
}
