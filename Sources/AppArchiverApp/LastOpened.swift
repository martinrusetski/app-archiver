import AppArchiverCore
import CoreServices
import Foundation

/// When an app was last opened, for the list's Last Opened column.
enum LastOpened {
    /// The latest of: the date macOS recorded when the app was last opened; for a PlayCover game,
    /// its launcher's; for a Steam game, the app inside and when Steam last started it; and for a
    /// Wine bottle or a wrapper with a Wine prefix, when Wine last saved the prefix's settings,
    /// which it does each time a program in it runs, even one started without opening the bundle.
    static func date(for item: Item) -> Date? {
        var dates: [Date] = []
        var opened = [item.path]
        // PlayCover games are opened from launchers it keeps in ~/Applications/PlayCover, which is
        // where macOS records the date.
        if item.path.contains("/io.playcover.PlayCover/") {
            opened.append(FileManager.default.homeDirectoryForCurrentUser.path + "/Applications/PlayCover/\(item.name).app")
        }
        // A Steam game is a folder: macOS records the date on the app inside, Steam its own.
        if item.profile.id == "steam" {
            if let app = Steam.mainApp(in: item.path) { opened.append(app) }
            if let played = Steam.manifest(forGameAt: item.path)?.lastPlayed { dates.append(played) }
        }
        for path in opened {
            if let md = MDItemCreate(kCFAllocatorDefault, path as CFString),
               let used = MDItemCopyAttribute(md, kMDItemLastUsedDate) as? Date {
                dates.append(used)
            }
        }
        for prefix in [item.path, "\(item.path)/Contents/SharedSupport/prefix"] {
            var info = stat()
            if lstat("\(prefix)/user.reg", &info) == 0 {
                dates.append(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))
            }
        }
        return dates.max()
    }

    /// "Today", "Yesterday", "3 days ago", "2 months ago".
    static func text(_ date: Date, now: Date = .now) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days < 14 { return "\(days) days ago" }
        if days < 60 { return "\(days / 7) weeks ago" }
        if days < 730 { return "\(days / 30) months ago" }
        return "\(days / 365) years ago"
    }
}
