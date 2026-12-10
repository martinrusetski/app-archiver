import Foundation

/// What App Archiver knows about a group of big apps from one vendor, beyond what the generic
/// search finds: version-specific folders, files the apps share with each other, and folders
/// that are never taken because the vendor's other products need them. Families are JSON files
/// in Profiles/Families.
public struct Family: Codable, Sendable, Equatable {
    public struct PathRule: Codable, Sendable, Equatable {
        /// An absolute path. Supports {home}, {library} (the system Library folder), {name},
        /// {version}, {major} (the first part of the version) and {year} (the year in the app's
        /// name or its folder's name), and * and ? within a path component.
        public var path: String
        /// Listed but unticked.
        public var guess: Bool?
        /// Worked out from the path when missing.
        public var category: Candidate.Category?
        /// Shown on the review screen.
        public var reason: String?
    }

    public struct App: Codable, Sendable, Equatable {
        /// Bundle IDs, with * and ? as wildcards, ignoring case.
        public var bundleIDs: [String]
        public var paths: [PathRule]
        public var warnings: [String]?
    }

    public var id: String
    public var displayName: String
    /// Bundle IDs of every app in the family, with * and ? as wildcards, ignoring case.
    public var bundleIDs: [String]
    /// Paths every app in the family uses. Each app claims them, so they're kept when deleting
    /// while another app of the family is installed.
    public var paths: [PathRule]?
    public var apps: [App]?
    /// Folders the family's apps never take, because the vendor's other products use them too.
    /// Paths the family's own rules name inside them are still taken.
    public var leave: [String]?
    /// Paths only this family's rules can claim. Other apps that match them, such as another app
    /// from the same developer, don't get them.
    public var claims: [String]?
    public var warnings: [String]?

    public func contains(_ item: Item) -> Bool {
        guard let id = item.bundleIdentifier else { return false }
        return Self.matches(id, any: bundleIDs)
    }

    func app(for item: Item) -> App? {
        guard let id = item.bundleIdentifier else { return nil }
        return apps?.first { Self.matches(id, any: $0.bundleIDs) }
    }

    static func matches(_ bundleID: String, any patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0.lowercased(), bundleID.lowercased(), 0) == 0 }
    }

    public static func bundled() throws -> [Family] {
        guard let folder = Bundle.module.url(forResource: "Profiles", withExtension: nil)?
            .appendingPathComponent("Families") else { return [] }
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try files.map { url in
            do {
                return try JSONDecoder().decode(Family.self, from: Data(contentsOf: url))
            } catch {
                throw ArchiverError("App family \(url.lastPathComponent) is invalid: \(error)")
            }
        }
    }
}

/// Turns path patterns into the paths that exist.
struct PathPattern {
    var home: String
    var library: String

    /// The values of the placeholders for `item`. Nil values leave patterns that use them unmatched.
    static func values(for item: Item) -> [String: String?] {
        let major = item.version?.split(separator: ".").first.map(String.init)
        return ["{name}": item.name, "{version}": item.version, "{major}": major, "{year}": year(of: item)]
    }

    /// The year in "Adobe Photoshop 2026", or in the folder of "Adobe Illustrator 2026/Adobe Illustrator.app".
    static func year(of item: Item) -> String? {
        let folder = ((item.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        for name in [item.name, folder] {
            if let last = name.split(separator: " ").last, last.count == 4, last.allSatisfy(\.isNumber),
               last.hasPrefix("19") || last.hasPrefix("20") {
                return String(last)
            }
        }
        return nil
    }

    func expand(_ pattern: String, item: Item?) -> [String] {
        var text = pattern.replacingOccurrences(of: "{home}", with: home)
            .replacingOccurrences(of: "{library}", with: library)
        if let item {
            for (key, value) in Self.values(for: item) where text.contains(key) {
                guard let value else { return [] }
                text = text.replacingOccurrences(of: key, with: value)
            }
        }
        guard text.hasPrefix("/"), !text.contains("{") else { return [] }
        var paths = ["/"]
        for component in text.split(separator: "/").map(String.init) {
            var next: [String] = []
            for parent in paths {
                if component.contains(where: { "*?[".contains($0) }) {
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
                    for name in names.sorted() where !name.hasPrefix(".") && fnmatch(component, name, 0) == 0 {
                        next.append(parent == "/" ? "/" + name : parent + "/" + name)
                    }
                } else {
                    next.append(parent == "/" ? "/" + component : parent + "/" + component)
                }
            }
            paths = next
            if paths.isEmpty { return [] }
        }
        return paths.filter(Paths.exists)
    }
}
