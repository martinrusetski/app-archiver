import AppArchiverCore
import AppKit
import Observation
import ServiceManagement
import SwiftUI

struct InstalledItem: Identifiable, Codable {
    var item: Item
    var plan: Plan?
    var planError: String?
    /// The size the list sorts by. It changes only when a refresh finishes, so rows don't move
    /// while sizes come in. Unknown sizes sort as zero.
    var size: Int64 = 0
    /// When the app was last opened, if macOS or Wine recorded it.
    var lastOpened: Date?
    var id: String { item.path }

    /// The latest known size on disk.
    var currentSize: Int64 { plan?.allocatedBytes ?? 0 }
}

/// One app in the list: on this Mac, archived, or both.
struct AppRow: Identifiable {
    var installed: InstalledItem?
    /// Newest first.
    var archives: [LibraryEntry]

    /// The app's original path. A row keeps it, and stays selected, when its app is archived and
    /// deleted, or restored.
    var id: String { installed?.item.path ?? archives[0].info.item.path }
    var name: String { installed?.item.name ?? archives[0].info.item.name }
    /// What the list sorts by: the size on this Mac, zero for an app that's only archived.
    var size: Int64 { installed?.size ?? 0 }
    /// What the Last Opened column sorts by. An app that's only archived was last on this Mac when
    /// it was archived, so it sorts by that date; one never seen opened sorts as oldest.
    var lastOpened: Date {
        if let installed { return installed.lastOpened ?? .distantPast }
        return archives[0].info.createdAt
    }
    var isInstalled: Bool { installed != nil }
    var newestArchive: LibraryEntry? { archives.first }

    /// Puts each archive with the installed app it came from: the one at the same path, or
    /// failing that the only installed app of the same kind with the same bundle ID, such as an
    /// app moved to another Applications folder. Archives of an app that isn't installed share a
    /// row by original path.
    static func make(installed: [InstalledItem], archives: [LibraryEntry]) -> [AppRow] {
        var rows = installed.map { AppRow(installed: $0, archives: []) }
        var byPath: [String: Int] = [:]
        var byBundle: [String: [Int]] = [:]
        for (index, row) in installed.enumerated() {
            byPath[row.item.path] = index
            if let id = row.item.bundleIdentifier { byBundle[id, default: []].append(index) }
        }
        var archivedOnly: [String: Int] = [:]
        for entry in archives.sorted(by: { $0.info.createdAt > $1.info.createdAt }) {
            let item = entry.info.item
            var match = byPath[item.path]
            if match == nil, let id = item.bundleIdentifier, let found = byBundle[id], found.count == 1,
               installed[found[0]].item.profile.id == item.profile {
                match = found[0]
            }
            if let index = match ?? archivedOnly[item.path] {
                rows[index].archives.append(entry)
            } else {
                archivedOnly[item.path] = rows.count
                rows.append(AppRow(installed: nil, archives: [entry]))
            }
        }
        return rows
    }
}

/// The installed list as the last refresh left it, so the next launch shows it right away and
/// refreshes in the background.
struct InstalledCache: Codable {
    static let currentVersion = 3
    var version = currentVersion
    var items: [InstalledItem]

    static var url: URL { SupportDirectory.url.appendingPathComponent("Installed.json") }

    static func load() -> [InstalledItem] {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(InstalledCache.self, from: data),
              cache.version == currentVersion else { return [] }
        return cache.items
    }

    static func save(_ items: [InstalledItem]) {
        guard let data = try? JSONEncoder().encode(InstalledCache(items: items)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// A running or finished archive, restore or verify, shown in a sheet.
@MainActor @Observable
final class Operation: Identifiable {
    enum Outcome {
        case archived(ArchiveResult, freedBytes: Int64)
        case restored(RestoreReport)
        case verified(VerifyReport)
        case failed(String)
    }

    let title: String
    var step = "Starting"
    var doneBytes: Int64 = 0
    var totalBytes: Int64?
    let startedAt = Date()
    var finishedAt: Date?
    var outcome: Outcome?

    /// Archive and restore leave a journal, so an interruption can be finished on the next launch.
    let isJournaled: Bool

    init(title: String, isJournaled: Bool = true) {
        self.title = title
        self.isJournaled = isJournaled
    }

    var isRunning: Bool { outcome == nil }
}

/// Forwards progress from a background operation to an Operation on the main thread, in order,
/// at most ten times a second for byte counts.
final class ProgressRelay: @unchecked Sendable {
    private let operation: Operation
    private let lock = NSLock()
    private var lastUpdate = Date.distantPast

    init(operation: Operation) { self.operation = operation }

    var events: Events {
        Events(
            step: { [operation] text in
                DispatchQueue.main.async { MainActor.assumeIsolated { operation.step = text } }
            },
            bytes: { [weak self] done, total in self?.bytes(done, total) }
        )
    }

    private func bytes(_ done: Int64, _ total: Int64?) {
        lock.lock()
        let now = Date()
        let due = now.timeIntervalSince(lastUpdate) >= 0.1
        if due { lastUpdate = now }
        lock.unlock()
        guard due else { return }
        DispatchQueue.main.async { [operation] in
            MainActor.assumeIsolated {
                operation.doneBytes = done
                operation.totalBytes = total
            }
        }
    }
}

@MainActor @Observable
final class AppModel {
    var installed: [InstalledItem] = []
    var archives: [LibraryEntry] = []
    /// The selected row, saved so it's still selected after a relaunch.
    var selection: AppRow.ID? = UserDefaults.standard.string(forKey: "selection")
        ?? UserDefaults.standard.string(forKey: "installedSelection") {
        didSet { UserDefaults.standard.set(selection, forKey: "selection") }
    }
    /// How the list is sorted, saved for the same reason.
    var sortOrder = AppModel.savedSortOrder() {
        didSet { AppModel.saveSortOrder(sortOrder) }
    }
    /// Sheets and dialogs that the list and the details panel both open.
    var archiveRequest: InstalledItem?
    var restoreRequest: LibraryEntry?
    var deleteRequest: LibraryEntry?
    var alertMessage: String?
    var isRefreshing = false
    /// Something changed while a refresh was running, such as a restore finishing after the
    /// refresh had looked at the disk. The running refresh stops and starts over.
    @ObservationIgnored private var refreshRequested = false
    /// Archives whose files are being deleted right now, by path.
    var deletingArchives: Set<String> = []
    /// Goes up whenever the archives on disk change, so a refresh that listed them before the
    /// change doesn't put back what it saw.
    private var archiveChanges = 0
    var operation: Operation?
    var pendingRecovery: [JournalEntry] = []
    var startupError: String?
    /// Some item's files are protected by macOS privacy, so App Archiver needs Full Disk Access.
    var needsFullDiskAccess = false
    var helper: HelperState = .checking
    /// Whether the running helper has Full Disk Access of its own. Nil while unknown.
    var helperHasFullDiskAccess: Bool?
    /// What the user changed about each item's paths, by the item's path.
    private(set) var choices: [String: ItemChoices] = [:]
    /// Set when saving an item's choices failed.
    var choicesError: String?
    @ObservationIgnored private var context: DiscoveryContext?
    /// Counts plans started for each item, so an older plan that finishes late doesn't replace a newer one.
    @ObservationIgnored private var planGeneration: [String: Int] = [:]

    let engine: ProfileEngine
    let library = Library()
    let journal = Journal()
    let choiceStore = ChoiceStore()

    init() {
        do {
            engine = ProfileEngine(profiles: try ProfileEngine.bundledProfiles())
        } catch {
            engine = ProfileEngine(profiles: [])
            startupError = "\(error)"
        }
        installed = InstalledCache.load()
        choices = choiceStore.all()
        needsFullDiskAccess = installed.contains { $0.plan?.needsFullDiskAccess == true }
        // Before the default folder was a setting, the last folder used served as one.
        if !library.hasChosenDefaultFolder, let last = UserDefaults.standard.string(forKey: "lastDestination") {
            try? library.setDefaultFolder(last)
        }
        defaultFolder = library.defaultFolder
        archiveFolders = library.folders
        folderWatcher = FolderWatcher { [weak self] in
            guard let self else { return }
            // An archive being written or restored reloads the list when it finishes.
            if let operation = self.operation, operation.outcome == nil { return }
            Task { await self.reloadArchives() }
        }
        folderWatcher?.watch(archiveFolders)
    }

    /// Where new archives go unless the review sheet picks another folder. Set in Settings.
    private(set) var defaultFolder = Library.initialDefaultFolder

    func setDefaultFolder(_ folder: String) async {
        try? library.setDefaultFolder(folder)
        defaultFolder = library.defaultFolder
        await reloadArchives()
    }

    /// Folders the app looks in for archives. Kept here, not read from the library each time, so
    /// Settings updates when one is added or removed.
    private(set) var archiveFolders: [String] = [] {
        didSet { folderWatcher?.watch(archiveFolders) }
    }
    @ObservationIgnored private var folderWatcher: FolderWatcher?

    // MARK: Loading

    /// Looks at the installed items and the archives again. Asked while a refresh runs, it makes
    /// that refresh start over, since what it already saw may be out of date.
    func refresh() async {
        if isRefreshing {
            refreshRequested = true
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        repeat {
            refreshRequested = false
            await refreshOnce()
        } while refreshRequested
    }

    private func refreshOnce() async {
        choices = choiceStore.all()
        let choices = choices
        let engine = engine
        let library = library
        let (items, context, opened) = await Task.detached {
            let items = engine.scan()
            let opened = Dictionary(items.map { ($0.path, LastOpened.date(for: $0)) }, uniquingKeysWith: { a, _ in a })
            return (items, DiscoveryContext(engine: engine, items: items), opened)
        }.value
        self.context = context
        // Keep what's known about each item until its new plan arrives.
        let previous = Dictionary(installed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        installed = items.map { item in
            var row = previous[item.path] ?? InstalledItem(item: item)
            row.item = item
            row.lastOpened = opened[item.path] ?? nil
            return row
        }
        // A plan started for a changed choice while this refresh runs is newer than this refresh's.
        let generations = planGeneration
        let changes = archiveChanges
        let listed = await Task.detached { library.entries() }.value
        if changes == archiveChanges { archives = listed }
        archiveFolders = library.folders

        // Work out sizes a few items at a time. Big apps take a while to walk.
        await withTaskGroup(of: (String, Result<Plan, Error>).self) { group in
            var pending = items[...]
            func startNext() {
                guard let item = pending.popFirst() else { return }
                group.addTask {
                    (item.path, Result {
                        try Planner.plan(item, engine: engine, choices: choices[item.path] ?? ItemChoices(), context: context,
                                         readingAppFiles: false)
                    })
                }
            }
            for _ in 0..<4 { startNext() }
            for await (path, result) in group {
                if refreshRequested {
                    // Plans already started finish, but their results may be stale; the next pass redoes them.
                    pending = []
                    break
                }
                if planGeneration[path] == generations[path] {
                    switch result {
                    case .success(let plan): update(path) { $0.plan = plan; $0.planError = nil }
                    case .failure(let error): update(path) { $0.plan = nil; $0.planError = "\(error)" }
                    }
                }
                startNext()
            }
        }
        if refreshRequested { return }
        for index in installed.indices { installed[index].size = installed[index].currentSize }
        needsFullDiskAccess = installed.contains { $0.plan?.needsFullDiskAccess == true }
        let snapshot = installed
        await Task.detached { InstalledCache.save(snapshot) }.value
    }

    private func update(_ path: String, _ change: (inout InstalledItem) -> Void) {
        if let index = installed.firstIndex(where: { $0.id == path }) { change(&installed[index]) }
    }

    /// A fresh plan for the item, with its saved choices.
    func plan(_ item: Item) async throws -> Plan {
        let engine = engine
        let context = context
        let choices = choices(for: item)
        return try await Task.detached {
            try Planner.plan(item, engine: engine, choices: choices, context: context)
        }.value
    }

    /// Plans the item again, reading its own files for folders they mention. The refresh skips
    /// that to stay quick, so it's done when the user looks at the item.
    func readAppFiles(of item: Item) async {
        guard let row = installed.first(where: { $0.id == item.path }), row.plan?.readAppFiles == false else { return }
        let generation = planGeneration[item.path]
        guard let plan = try? await plan(item), planGeneration[item.path] == generation,
              installed.first(where: { $0.id == item.path })?.plan?.readAppFiles == false else { return }
        update(item.path) { $0.plan = plan; $0.planError = nil }
    }

    func choices(for item: Item) -> ItemChoices {
        choices[item.path] ?? ItemChoices()
    }

    /// Saves the item's choices and works out its plan again.
    func setChoices(_ new: ItemChoices, for item: Item) async {
        choices[item.path] = new.isEmpty ? nil : new
        do {
            try choiceStore.save(new, for: item)
            choicesError = nil
        } catch {
            choicesError = "App Archiver couldn't save your changes: \(error.localizedDescription)"
        }
        let generation = (planGeneration[item.path] ?? 0) + 1
        planGeneration[item.path] = generation
        let result = await Task.detached { [engine, context] in
            Result { try Planner.plan(item, engine: engine, choices: new, context: context) }
        }.value
        guard planGeneration[item.path] == generation else { return }
        switch result {
        case .success(let plan): update(item.path) { $0.plan = plan; $0.planError = nil }
        case .failure(let error): update(item.path) { $0.planError = "\(error)" }
        }
    }

    // MARK: Helper

    enum HelperState: Equatable {
        case checking
        case notInstalled
        /// Registered, but the user hasn't allowed it in System Settings yet.
        case needsApproval
        case running
        /// Allowed, but it doesn't answer, usually because it was just installed or updated.
        case notAnswering
        /// This copy of the app can't install it, such as one built without a developer signature.
        case unavailable(String)
        case failed(String)

        var isRunning: Bool { self == .running }
    }

    private var helperService: SMAppService { SMAppService.daemon(plistName: HelperInfo.plistName) }

    /// Checks whether the helper is installed and answering, and tells the core to use it.
    func updateHelper() async {
        let status = helperService.status
        switch status {
        case .enabled:
            let client = await Task.detached { HelperClient.connect() }.value
            Privileges.helper = client
            helper = client == nil ? .notAnswering : .running
            helperHasFullDiskAccess = await Task.detached { client?.hasFullDiskAccess() }.value
        case .requiresApproval:
            Privileges.helper = nil
            helper = .needsApproval
        case .notRegistered:
            Privileges.helper = nil
            helper = .notInstalled
        case .notFound:
            // macOS also says this about a helper that was never registered.
            Privileges.helper = nil
            let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(HelperInfo.plistName)")
            helper = FileManager.default.fileExists(atPath: plist.path) && HelperInfo.currentTeamIdentifier() != nil
                ? .notInstalled
                : .unavailable("This copy of App Archiver can't install the helper. Build it with scripts/build-app.sh and an Apple Development certificate.")
        @unknown default:
            Privileges.helper = nil
            helper = .notInstalled
        }
    }

    func installHelper() async {
        do {
            try helperService.register()
        } catch {
            // Registering can fail only because it needs approval. That's the usual first step.
            if helperService.status != .requiresApproval {
                helper = .failed(error.localizedDescription)
                return
            }
        }
        await updateHelper()
        if helper == .needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func removeHelper() async {
        do {
            try await helperService.unregister()
        } catch {
            helper = .failed(error.localizedDescription)
            return
        }
        await updateHelper()
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens the Full Disk Access settings and shows the helper in Finder, to drag into the list.
    static func showHelperForFullDiskAccess() {
        openFullDiskAccessSettings()
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/AppArchiverHelper")
        NSWorkspace.shared.activateFileViewerSelecting([helper])
    }

    static func openAppManagementSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles") {
            NSWorkspace.shared.open(url)
        }
    }

    func checkRecovery() {
        pendingRecovery = journal.pending()
    }

    // MARK: Operations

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
    private func finish(_ operation: Operation, _ outcome: Operation.Outcome, removing path: String? = nil) async {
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

    // MARK: Icons

    @ObservationIgnored private var iconCache: [String: NSImage] = [:]

    func icon(forItemAt path: String, profile: String) -> NSImage {
        let key = "\(profile):\(path)"
        if let cached = iconCache[key] { return cached }
        let image: NSImage
        if profile == "crossover" {
            image = Self.crossOverIcon
        } else if FileManager.default.fileExists(atPath: path) {
            image = NSWorkspace.shared.icon(forFile: path)
        } else {
            image = NSWorkspace.shared.icon(for: .application)
        }
        iconCache[key] = image
        return image
    }

    func icon(for entry: LibraryEntry) -> NSImage {
        // Never the icon inside the archive: once its local copy is removed, reading that downloads
        // the whole archive and blocks the window until it's done. The library keeps a copy.
        let key = "archive:\(entry.info.id)"
        if let cached = iconCache[key] { return cached }
        guard let image = NSImage(contentsOf: Library.iconURL(for: entry.info)) else {
            return icon(forItemAt: entry.info.item.path, profile: entry.info.item.profile)
        }
        iconCache[key] = image
        return image
    }

    static let crossOverIcon: NSImage = {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.codeweavers.CrossOver") {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSWorkspace.shared.icon(for: .folder)
    }()
}

enum Locations {
    /// A folder's path the way Finder's path bar shows it, from a place the user knows, such as
    /// "iCloud Drive › App Archives", "Google Drive › My Drive › Backups", "Crucial X9 › App
    /// Archives" or "Home › App Archives".
    static func label(for folder: String, markUnreachable: Bool = false) -> String {
        let folder = Paths.normalize(folder)
        let (root, rootName) = start(of: folder)
        var names = [rootName]
        var path = root
        for part in folder.dropFirst(root.count).split(separator: "/") {
            path = (path as NSString).appendingPathComponent(String(part))
            names.append(FileManager.default.displayName(atPath: path))
        }
        var label = names.joined(separator: " › ")
        if markUnreachable && !FileManager.default.fileExists(atPath: folder) {
            label += folder.hasPrefix("/Volumes/") ? " (not connected)" : " (not found)"
        }
        return label
    }

    /// The folder the path starts from, and its name.
    private static func start(of folder: String) -> (String, String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // Each sync service's folder, and iCloud Drive and each app's iCloud folder.
        for (parent, name) in [("\(home)/Library/CloudStorage", providerName), ("\(home)/Library/Mobile Documents", finderName)] {
            if Paths.isInside(folder, parent), folder != parent,
               let first = folder.dropFirst(parent.count + 1).split(separator: "/").first {
                let root = "\(parent)/\(first)"
                return (root, name(root))
            }
        }
        let parts = folder.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes" { return ("/Volumes/\(parts[1])", String(parts[1])) }
        if Paths.isInside(folder, home) { return (home, "Home") }
        return ("/", FileManager.default.displayName(atPath: "/"))
    }

    private static func finderName(_ path: String) -> String { FileManager.default.displayName(atPath: path) }

    nonisolated(unsafe) private static var providerNames: [String: String] = [:]
    private static let providerNamesLock = NSLock()

    /// A sync service's folder is named like "GoogleDrive-name@example.com". Finder shows the
    /// service's app name instead, found from the File Provider domain recorded on the folder.
    private static func providerName(_ root: String) -> String {
        if let known = providerNamesLock.withLock({ providerNames[root] }) { return known }
        let folderName = (root as NSString).lastPathComponent
        var name = folderName.split(separator: "-").first.map(String.init) ?? folderName
        let key = "com.apple.file-provider-domain-id"
        let size = getxattr(root, key, nil, 0, 0, 0)
        if size > 0 {
            var bytes = [UInt8](repeating: 0, count: size)
            if getxattr(root, key, &bytes, size, 0, 0) == size,
               let domain = String(bytes: bytes, encoding: .utf8)?.split(separator: "/").first {
                // The extension's ID starts with its app's: com.google.drivefs.fpext belongs to com.google.drivefs.
                var parts = domain.split(separator: ".")
                while parts.count >= 2 {
                    if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: parts.joined(separator: ".")) {
                        name = FileManager.default.displayName(atPath: app.path)
                        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
                        break
                    }
                    parts.removeLast()
                }
            }
        }
        providerNamesLock.withLock { providerNames[root] = name }
        return name
    }
}

enum DiskSpace {
    /// Free space on the volume holding `path`, or nil if it isn't reachable.
    static func free(at path: String) -> Int64? {
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    static func volumeName(at path: String) -> String? {
        try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeNameKey]).volumeName
    }
}

extension AppModel {
    /// The sort order is saved as the column and direction, since comparators can't be saved as
    /// they are. Largest first unless the user picked something else.
    static func savedSortOrder() -> [KeyPathComparator<AppRow>] {
        let defaults = UserDefaults.standard
        let order: SortOrder = defaults.bool(forKey: "installedSortAscending") ? .forward : .reverse
        switch defaults.string(forKey: "installedSortColumn") {
        case "name": return [KeyPathComparator(\AppRow.name, order: order)]
        case "size": return [KeyPathComparator(\AppRow.size, order: order)]
        case "opened": return [KeyPathComparator(\AppRow.lastOpened, order: order)]
        default: return [KeyPathComparator(\AppRow.size, order: .reverse)]
        }
    }

    static func saveSortOrder(_ sortOrder: [KeyPathComparator<AppRow>]) {
        guard let first = sortOrder.first else { return }
        let column = first.keyPath == \AppRow.name ? "name" : first.keyPath == \AppRow.lastOpened ? "opened" : "size"
        UserDefaults.standard.set(column, forKey: "installedSortColumn")
        UserDefaults.standard.set(first.order == .forward, forKey: "installedSortAscending")
    }
}
