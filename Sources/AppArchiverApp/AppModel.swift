import AppArchiverCore
import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class AppModel {
    var installed: [InstalledItem] = [] {
        didSet { rowsChanged() }
    }
    var archives: [LibraryEntry] = [] {
        didSet { rowsChanged() }
    }

    // MARK: Rows

    /// Goes up whenever the apps or the archives change, which makes the rows below stale.
    @ObservationIgnored private var rowGeneration = 0
    @ObservationIgnored private var rowCache: (generation: Int, rows: [AppRow])?
    @ObservationIgnored private var visibleRowCache: (key: VisibleRowsKey, rows: [AppRow])?

    private func rowsChanged() {
        rowGeneration += 1
        rowCache = nil
        visibleRowCache = nil
    }

    /// Every app in the list, installed or archived. Built once per change to the apps or the
    /// archives, not on every redraw: the list asks for it several times whenever anything changes,
    /// such as a sheet opening.
    var allRows: [AppRow] {
        // Read both, so views that use the rows update when either changes.
        let installed = installed
        let archives = archives
        if let rowCache, rowCache.generation == rowGeneration { return rowCache.rows }
        let rows = AppRow.make(installed: installed, archives: archives)
        rowCache = (rowGeneration, rows)
        return rows
    }

    struct VisibleRowsKey: Equatable {
        var generation: Int
        var filter: ListFilter
        var search: String
        var sortOrder: [KeyPathComparator<AppRow>]
    }

    /// The rows the list shows, filtered and sorted. Kept like `allRows`.
    func visibleRows(filter: ListFilter, search: String) -> [AppRow] {
        let all = allRows
        let key = VisibleRowsKey(generation: rowGeneration, filter: filter, search: search, sortOrder: sortOrder)
        if let visibleRowCache, visibleRowCache.key == key { return visibleRowCache.rows }
        let rows = all
            .filter { filter.includes($0) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
            // By name within equal sizes, so apps that are only archived keep a steady order.
            .sorted(using: sortOrder + [KeyPathComparator(\AppRow.name)])
        visibleRowCache = (key, rows)
        return rows
    }

    /// The selected rows, saved so they're still selected after a relaunch.
    var selection: Set<AppRow.ID> = AppModel.savedSelection() {
        didSet { UserDefaults.standard.set(Array(selection), forKey: "selectedRows") }
    }
    /// How the list is sorted, saved for the same reason.
    var sortOrder = AppModel.savedSortOrder() {
        didSet { AppModel.saveSortOrder(sortOrder) }
    }
    /// Sheets and dialogs that the list and the details panel both open.
    var archiveRequest: InstalledItem?
    /// Several apps to review and archive together.
    var batchArchiveRequest: BatchRequest?
    var restoreRequest: LibraryEntry?
    var deleteRequest: LibraryEntry?
    /// Older archives to move to the Trash, for one app or all of them, waiting for the user to confirm.
    var tidyRequest: [LibraryEntry]?
    /// Check All Archives waits for the user to confirm.
    var isConfirmingCheckAll = false
    var alertMessage: String?
    /// A shortcut was opened whose archive App Archiver can't find. Holds the shortcut's path.
    var orphanedShortcut: String?
    /// Shortcuts left where archived apps were, by path.
    var shortcuts: [String: Shortcut.Target] = [:]
    var isRefreshing = false
    /// How far the running refresh is: nil while it looks for items, then how many it has checked.
    var refreshProgress: (checked: Int, total: Int)?
    /// Something changed while a refresh was running, such as a restore finishing after the
    /// refresh had looked at the disk. The running refresh stops and starts over.
    @ObservationIgnored private var refreshRequested = false
    /// Archives whose files are being deleted right now, by path.
    var deletingArchives: Set<String> = []
    /// Goes up whenever the archives on disk change, so a refresh that listed them before the
    /// change doesn't put back what it saw.
    @ObservationIgnored var archiveChanges = 0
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
    @ObservationIgnored var context: DiscoveryContext?
    /// Counts plans started for each item, so an older plan that finishes late doesn't replace a newer one.
    @ObservationIgnored private var planGeneration: [String: Int] = [:]
    /// What the refreshes found walking each path, so the next refresh walks only what changed.
    @ObservationIgnored let scans: ScanCache
    /// When the last finished refresh started. Nil walks everything again.
    @ObservationIgnored private var scanMark: ScanMark?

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
        let saved = SavedScans.load()
        scans = ScanCache(saved?.scans ?? [:])
        scanMark = saved?.mark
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
            if let operation = self.operation, operation.isRunning { return }
            Task { await self.reloadArchives() }
        }
        folderWatcher?.watch(archiveFolders)
        installWatcher = InstallWatcher { [weak self] in
            guard let self else { return }
            // Archiving and restoring change these folders, and refresh when they finish.
            if let operation = self.operation, operation.isRunning { return }
            Task { await self.refresh() }
        }
        installWatcher?.watch(engine.watchedFolders)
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
    var archiveFolders: [String] = [] {
        didSet { folderWatcher?.watch(archiveFolders) }
    }
    @ObservationIgnored private var folderWatcher: FolderWatcher?
    @ObservationIgnored private var installWatcher: InstallWatcher?

    // MARK: Loading

    /// Looks at the installed items and the archives again. Asked while a refresh runs, it makes
    /// that refresh start over, since what it already saw may be out of date.
    func refresh() async {
        if isRefreshing {
            refreshRequested = true
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            refreshProgress = nil
        }
        repeat {
            refreshRequested = false
            await refreshOnce()
        } while refreshRequested
    }

    private func refreshOnce() async {
        refreshProgress = nil
        choices = choiceStore.all()
        let choices = choices
        let engine = engine
        let library = library
        let scans = scans
        let mark = scanMark
        // Taken before looking at the disk, so the next refresh also sees changes made during this one.
        let moment = FolderChanges.now
        let (items, context, opened) = await Task.detached(priority: .utility) {
            scans.forget(mark?.changes() ?? .all)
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
        let (listed, shortcuts) = await Task.detached {
            let entries = library.entries()
            return (entries, Self.shortcuts(for: entries))
        }.value
        if changes == archiveChanges {
            archives = listed
            self.shortcuts = shortcuts
        }
        archiveFolders = library.folders
        // Steam may have gained a library folder, such as one on another drive.
        installWatcher?.watch(engine.watchedFolders)
        refreshProgress = (0, items.count)

        // Work out sizes a few items at a time. Big apps take a while to walk, so this runs at
        // background priority, which keeps it on the efficiency cores. Unchanged paths aren't walked again.
        scans.startPass()
        await withTaskGroup(of: (String, Result<Plan, Error>).self) { group in
            var pending = items[...]
            func startNext() {
                guard let item = pending.popFirst() else { return }
                group.addTask(priority: .background) {
                    (item.path, Result {
                        try Planner.plan(item, engine: engine, choices: choices[item.path] ?? ItemChoices(), context: context,
                                         readingAppFiles: false, scans: scans)
                    })
                }
            }
            for _ in 0..<4 { startNext() }
            // Results are applied a batch at a time: each change to the list redraws and re-sorts
            // it on the main thread, which per item took longer than planning the items did.
            var batch: [(path: String, result: Result<Plan, Error>)] = []
            var applied = Date()
            for await (path, result) in group {
                if refreshRequested {
                    // Plans already started finish, but their results may be stale; the next pass redoes them.
                    pending = []
                    break
                }
                startNext()
                batch.append((path, result))
                if Date().timeIntervalSince(applied) > 0.5 {
                    apply(batch, generations: generations)
                    batch = []
                    applied = Date()
                }
            }
            if !refreshRequested { apply(batch, generations: generations) }
        }
        if refreshRequested { return }
        for index in installed.indices { installed[index].size = installed[index].currentSize }
        needsFullDiskAccess = installed.contains { $0.plan?.needsFullDiskAccess == true }
        scans.finishPass()
        let newMark = ScanMark(moment: moment)
        scanMark = newMark
        let snapshot = installed
        await Task.detached(priority: .background) {
            InstalledCache.save(snapshot)
            SavedScans.save(scans, mark: newMark)
        }.value
    }

    /// Puts finished plans in the list in one change, skipping any made stale by a newer plan.
    private func apply(_ batch: [(path: String, result: Result<Plan, Error>)], generations: [String: Int]) {
        guard !batch.isEmpty else { return }
        var rows = installed
        let index = Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { a, _ in a })
        for (path, result) in batch where planGeneration[path] == generations[path] {
            guard let i = index[path] else { continue }
            switch result {
            case .success(let plan): rows[i].plan = plan; rows[i].planError = nil
            case .failure(let error): rows[i].plan = nil; rows[i].planError = "\(error)"
            }
        }
        installed = rows
        refreshProgress?.checked += batch.count
    }

    func update(_ path: String, _ change: (inout InstalledItem) -> Void) {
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

    // MARK: Icons

    @ObservationIgnored private var iconCache: [String: NSImage] = [:]

    func icon(forItemAt path: String, profile: String) -> NSImage {
        let key = "\(profile):\(path)"
        if let cached = iconCache[key] { return cached }
        let image: NSImage
        if profile == "crossover" {
            image = Self.crossOverIcon
        } else if profile == "steam" {
            image = Steam.mainApp(in: path).map { NSWorkspace.shared.icon(forFile: $0) } ?? NSWorkspace.shared.icon(for: .folder)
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
