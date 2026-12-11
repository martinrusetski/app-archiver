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
        (archives, shortcuts) = await Task.detached {
            let entries = library.entries()
            return (entries, Self.shortcuts(for: entries))
        }.value
        archiveFolders = library.folders
    }

    /// The shortcuts at the paths archived apps were at.
    nonisolated static func shortcuts(for entries: [LibraryEntry]) -> [String: Shortcut.Target] {
        var found: [String: Shortcut.Target] = [:]
        for path in Set(entries.map(\.info.item.path)) {
            if let target = Shortcut.target(at: path) { found[path] = target }
        }
        return found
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
        // A shortcut to the app's last archive would lead nowhere.
        let removeShortcut = removesShortcut(entry)
        await reloadArchives()
        if removeShortcut, !archives.contains(where: { $0.info.item.path == entry.info.item.path }) {
            await self.removeShortcut(at: entry.info.item.path)
        }
        return nil
    }

    /// Moving the archive to the Trash removes the shortcut to the app too, since it's the app's last archive.
    func removesShortcut(_ entry: LibraryEntry) -> Bool {
        shortcuts[entry.info.item.path] != nil && !archives.contains { $0.path != entry.path && $0.info.item.path == entry.info.item.path }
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
        if url.scheme == "apparchiver" {
            await openShortcut(url)
            return
        }
        guard url.pathExtension == ArchivePackage.fileExtension else { return }
        await addArchiveFolder(url.deletingLastPathComponent().path)
    }

    /// A shortcut left where an archived app was was opened: offers to restore the app from its
    /// archive. If that archive is gone, the newest other archive of the app at that path.
    func openShortcut(_ url: URL) async {
        guard url.host == "restore", let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let query = Dictionary((components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
                               uniquingKeysWith: { a, _ in a })
        guard let shortcutPath = query["shortcut"] else { return }
        func find() -> LibraryEntry? {
            let usable = archives.filter(isUsable)
            if let id = query["id"], let entry = usable.first(where: { $0.info.id == id }) { return entry }
            return usable.filter { $0.info.item.path == shortcutPath && $0.info.state == .verified && !$0.isDamaged }
                .max { $0.info.createdAt < $1.info.createdAt }
        }
        await reloadArchives()
        var entry = find()
        // The archive may be in a folder App Archiver doesn't look in yet.
        if entry == nil, let path = query["archive"], FileManager.default.fileExists(atPath: path) {
            await addArchiveFolder((path as NSString).deletingLastPathComponent)
            entry = find()
        }
        guard let entry else {
            orphanedShortcut = shortcutPath
            return
        }
        selection = [entry.info.item.path]
        if operation != nil {
            alertMessage = "App Archiver is busy. Restore \(entry.info.item.name) when it's done."
        } else if archiveRequest == nil, batchArchiveRequest == nil, deleteRequest == nil, tidyRequest == nil {
            restoreRequest = entry
        }
    }

    /// Leaves a shortcut where the archive's app was.
    func leaveShortcut(for entry: LibraryEntry) async {
        let info = entry.info
        let path = entry.path
        do {
            try await Task.detached { try Shortcut.leave(for: info, archivePath: path) }.value
        } catch {
            alertMessage = "Couldn't leave a shortcut: \(error)"
        }
        await reloadArchives()
    }

    func removeShortcut(at path: String) async {
        do {
            try await Task.detached { try Shortcut.remove(at: path) }.value
        } catch {
            alertMessage = "Couldn't remove the shortcut: \(error)"
        }
        await reloadArchives()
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
