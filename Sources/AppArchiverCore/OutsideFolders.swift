import Foundation

/// Finds folders outside the Library that may hold an app's files: folders the app's own settings
/// and data files mention, such as a library folder the user picked, and folders in Documents or
/// Games named after the app, such as a game's save folder. Both are guesses, so they start unticked.
public struct OutsideFolders: Sendable {
    let home: String
    /// Folder names, lowercased and without spaces or punctuation, to the folders with that name.
    let byName: [String: [String]]

    /// Folders in the home folder too broad to suggest, such as Documents itself.
    static let broad: Set<String> = [
        "Applications", "Desktop", "Developer", "Documents", "Downloads", "Games", "Library", "Movies",
        "Music", "Pictures", "Public", "Sites",
    ]
    /// More folders than this mentioned by one app are probably recent documents or projects, not
    /// where the app keeps its files, so none are suggested.
    static let maxMentioned = 3
    /// Limits on reading an app's files, so a refresh stays quick.
    static let maxEntriesVisited = 3000
    static let maxFileSize = 2 << 20
    static let maxBytesRead = 16 << 20
    static let textExtensions: Set<String> = [
        "plist", "json", "ini", "cfg", "conf", "config", "toml", "yaml", "yml", "xml", "txt", "settings", "prefs", "properties",
    ]
    static let databaseExtensions: Set<String> = ["db", "sqlite", "sqlite3", "realm", "db-wal", "sqlite-wal", "sqlite3-wal"]
    /// Plist keys that hold recently opened files and folders, not where the app keeps its files.
    static func isRecentKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        return lower.contains("recent") || lower.hasPrefix("nsnav") || lower.hasPrefix("nsosp")
    }

    public init(home: String) {
        self.home = home
        var index: [String: [String]] = [:]
        var budget = 20_000
        func scan(_ folder: String, depth: Int) {
            guard depth > 0, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return }
            for name in names.sorted() where !name.hasPrefix(".") && !ProfileEngine.isBundle(name) {
                budget -= 1
                guard budget > 0 else { return }
                let path = (folder as NSString).appendingPathComponent(name)
                guard Self.isFolder(path) else { continue }
                let key = Self.squash(name)
                if key.count >= 4 { index[key, default: []].append(path) }
                scan(path, depth: depth - 1)
            }
        }
        scan((home as NSString).appendingPathComponent("Documents"), depth: 3)
        scan((home as NSString).appendingPathComponent("Games"), depth: 3)
        // Folders an app made right in the home folder.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        where !name.hasPrefix(".") && !Self.broad.contains(name) {
            let path = (home as NSString).appendingPathComponent(name)
            let key = Self.squash(name)
            if key.count >= 4, Self.isFolder(path) { index[key, default: []].append(path) }
        }
        byName = index
    }

    /// "CASTLE QUEST 2" and "CastleQuest2" both become "castlequest2".
    static func squash(_ name: String) -> String {
        String(String.UnicodeScalarView(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    static func isFolder(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
    }

    /// Guesses for `item`, not counting paths already `found` or anything above or inside them.
    /// Reading the app's files takes a while for apps with a lot of data, so it's skipped unless
    /// `readingFiles` is set, as when the user looks at one item.
    public func candidates(for item: Item, found: [Candidate], readingFiles: Bool) -> [Candidate] {
        let taken = found.map(\.path) + [item.path]
        func isNew(_ path: String) -> Bool {
            !taken.contains { Paths.isInside(path, $0) || Paths.isInside($0, path) }
        }
        var result: [String: Candidate] = [:]
        let sources = found.filter { $0.isConfident && $0.category == .data }.map(\.path)
        for (path, file) in readingFiles ? mentioned(in: sources) : [] where isNew(path) {
            result[path] = Candidate(path: path, category: .data, isConfident: false,
                                     reason: "Mentioned in the app's file \(file). Tick it if it holds the app's files")
        }
        for path in named(after: item) where isNew(path) && result[path] == nil {
            let parent = ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
            result[path] = Candidate(path: path, category: .data, isConfident: false,
                                     reason: "Named after the app, in \(parent). Tick it if it holds the app's files")
        }
        // A guess inside another guess adds nothing.
        let paths = Array(result.keys)
        return result.values
            .filter { candidate in !paths.contains { $0 != candidate.path && Paths.isInside(candidate.path, $0) } }
            .sorted { $0.path < $1.path }
    }

    /// Folders in Documents, Games and the home folder named after the app.
    func named(after item: Item) -> [String] {
        var keys = Set(([item.name, Discovery.withoutVersion(item.name)] + item.otherNames).map(Self.squash))
        if let executable = item.executableName { keys.insert(Self.squash(executable)) }
        if let last = item.bundleIdentifier?.split(separator: ".").last { keys.insert(Self.squash(String(last))) }
        return keys.filter { $0.count >= 4 }.flatMap { byName[$0] ?? [] }
    }

    /// Folders that files inside `roots` mention, each with the name of a file that mentions it.
    func mentioned(in roots: [String]) -> [(String, String)] {
        var found: [String: String] = [:]
        var queue = roots
        var visited = 0
        var bytesRead = 0
        while !queue.isEmpty, visited < Self.maxEntriesVisited, bytesRead < Self.maxBytesRead {
            let path = queue.removeFirst()
            visited += 1
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFDIR {
                guard !ProfileEngine.isBundle(path),
                      let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { continue }
                queue += names.sorted().map { (path as NSString).appendingPathComponent($0) }
                continue
            }
            let ext = (path as NSString).pathExtension.lowercased()
            let isText = Self.textExtensions.contains(ext)
            guard st.st_mode & S_IFMT == S_IFREG, isText || Self.databaseExtensions.contains(ext),
                  st.st_size <= Self.maxFileSize, let data = FileManager.default.contents(atPath: path) else { continue }
            bytesRead += data.count
            let file = (path as NSString).lastPathComponent
            for folder in folders(in: data, ext: ext) where found[folder] == nil { found[folder] = file }
        }
        // Keep the outermost of nested folders, as a library folder and the folders inside it.
        let paths = Array(found.keys)
        let outer = paths.filter { path in !paths.contains { $0 != path && Paths.isInside(path, $0) } }
        guard outer.count <= Self.maxMentioned else { return [] }
        return outer.sorted().map { ($0, found[$0]!) }
    }

    /// Existing folders the file's contents mention.
    func folders(in data: Data, ext: String) -> [String] {
        var strings: [String] = []
        var bookmarks: [String] = []
        if ext == "plist" || ext == "json" {
            let object = ext == "plist"
                ? try? PropertyListSerialization.propertyList(from: data, format: nil)
                : try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            if let object {
                collect(object, strings: &strings, bookmarks: &bookmarks)
                return strings.flatMap { pathStrings(in: Data($0.utf8), binary: false) }.compactMap { resolve($0, allowTail: false) }
                    + bookmarks.compactMap { resolve($0, allowTail: false) }
            }
        }
        let binary = Self.databaseExtensions.contains(ext)
        return pathStrings(in: data, binary: binary).compactMap { resolve($0, allowTail: binary) }
    }

    /// Strings and bookmarked paths in a plist or JSON value, skipping recent-items keys.
    func collect(_ object: Any, strings: inout [String], bookmarks: inout [String]) {
        switch object {
        case let string as String:
            if string.contains(home) || string.contains("~/") || string.contains("$HOME/") { strings.append(string) }
        case let data as Data:
            if data.starts(with: Data("book".utf8)),
               let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data)?.path {
                bookmarks.append(path)
            }
        case let array as [Any]:
            for value in array { collect(value, strings: &strings, bookmarks: &bookmarks) }
        case let dictionary as [String: Any]:
            for (key, value) in dictionary where !Self.isRecentKey(key) {
                collect(value, strings: &strings, bookmarks: &bookmarks)
            }
        default:
            break
        }
    }

    /// Paths in the home folder written out in `data`, as absolute paths, file URLs, ~/ or $HOME/.
    func pathStrings(in data: Data, binary: Bool) -> [String] {
        let bytes = [UInt8](data)
        var result: [String] = []
        let needles: [([UInt8], String)] = [
            (Array((home + "/").utf8), home + "/"), (Array("~/".utf8), home + "/"), (Array("$HOME/".utf8), home + "/"),
        ]
        func ends(_ byte: UInt8) -> Bool {
            byte < 0x20 || byte == 0x7F || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'")
                || byte == UInt8(ascii: "<") || byte == UInt8(ascii: ">") || byte == UInt8(ascii: "`")
        }
        for (needle, replacement) in needles {
            let pattern = Data(needle)
            var searchFrom = 0
            while searchFrom < bytes.count,
                  let found = data.range(of: pattern, in: (data.startIndex + searchFrom)..<data.endIndex) {
                let index = found.lowerBound - data.startIndex
                searchFrom = index + needle.count
                // "~/" and "$HOME/" only count at the start of a value.
                if replacement != String(decoding: needle, as: UTF8.self), index > 0 {
                    let before = bytes[index - 1]
                    if !(ends(before) || before == UInt8(ascii: " ") || before == UInt8(ascii: "=") || before == UInt8(ascii: ":")) {
                        continue
                    }
                }
                var end = index + needle.count
                while end < bytes.count, end - index < 1024, !ends(bytes[end]) { end += 1 }
                var text = replacement + String(decoding: bytes[(index + needle.count)..<end], as: UTF8.self)
                if text.contains("%"), let decoded = text.removingPercentEncoding { text = decoded }
                while let last = text.last, " ,;)]}".contains(last) { text.removeLast() }
                if !binary, text.hasSuffix("/") { text.removeLast() }
                result.append(text)
                searchFrom = end
            }
        }
        return result
    }

    /// The folder `text` names, if it exists, is in the home folder and isn't too broad. With
    /// `allowTail`, the last name may run on into other bytes, as in a database record.
    func resolve(_ text: String, allowTail: Bool) -> String? {
        guard Paths.isInside(text, home), text != home else { return nil }
        var current = home
        var rest = Substring(text.dropFirst(home.count + 1))
        while !rest.isEmpty {
            let part = rest.prefix { $0 != "/" }
            let next = (current as NSString).appendingPathComponent(String(part))
            if part.count > 0, Self.isFolder(next) {
                current = next
            } else if allowTail, !rest.contains("/"),
                      let names = try? FileManager.default.contentsOfDirectory(atPath: current),
                      let name = names.filter({ rest.hasPrefix($0) && $0.count >= 3 }).max(by: { $0.count < $1.count }),
                      Self.isFolder((current as NSString).appendingPathComponent(name)) {
                current = (current as NSString).appendingPathComponent(name)
                break
            } else {
                // A file, or a path that doesn't exist anymore.
                return nil
            }
            rest = rest.dropFirst(part.count)
            if rest.first == "/" { rest = rest.dropFirst() }
        }
        let relative = current.dropFirst(home.count + 1)
        let top = String(relative.prefix { $0 != "/" })
        guard !relative.isEmpty, !Self.broad.contains(String(relative)), top != "Library", top != ".Trash",
              !current.split(separator: "/").contains(where: { ProfileEngine.isBundle(String($0)) }) else { return nil }
        // Applications in the home folder are items of their own.
        if top == "Applications" { return nil }
        return current
    }
}
