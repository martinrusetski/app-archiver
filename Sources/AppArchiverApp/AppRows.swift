import AppArchiverCore
import Foundation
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
    /// What the list sorts by: the size on this Mac, or for an app that's only archived, what it
    /// took when it was archived, so archiving doesn't move it in a list sorted by size.
    var size: Int64 { installed?.size ?? archives[0].info.totals.allocatedBytes }
    /// What the Last Opened column sorts by. An app that's only archived was last on this Mac when
    /// it was archived, so it sorts by that date; one never seen opened sorts as oldest.
    var lastOpened: Date {
        if let installed { return installed.lastOpened ?? .distantPast }
        return archives[0].info.createdAt
    }
    var isInstalled: Bool { installed != nil }
    var newestArchive: LibraryEntry? { archives.first }

    /// Archives not needed to keep the app: the ones older than its newest archive that's verified
    /// and wasn't found damaged since. Newer archives that aren't verified stay too, as does
    /// everything when no archive is known to be intact. `archives` is newest first.
    static func olderArchives(in archives: [LibraryEntry]) -> [LibraryEntry] {
        guard let keep = archives.firstIndex(where: { $0.info.state == .verified && !$0.isDamaged }) else { return [] }
        return Array(archives[(keep + 1)...])
    }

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

/// Apps picked together for the batch review sheet.
struct BatchRequest: Identifiable {
    let id = UUID()
    var items: [InstalledItem]
}

extension AppModel {
    static func savedSelection() -> Set<AppRow.ID> {
        let defaults = UserDefaults.standard
        if let rows = defaults.stringArray(forKey: "selectedRows") { return Set(rows) }
        // Before several rows could be selected.
        return Set([defaults.string(forKey: "selection")].compactMap { $0 })
    }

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
