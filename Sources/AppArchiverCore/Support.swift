import Foundation
import CryptoKit

/// An error with a message meant for the user.
public struct ArchiverError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The user stopped the operation. What it did so far was undone.
public struct OperationCancelled: Error, CustomStringConvertible, Equatable {
    public init() {}
    public var description: String { "Cancelled." }
}

public enum Bytes {
    /// "1.2 GB" style formatting with decimal units, the same as Finder.
    public static func format(_ count: Int64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB"]
        var value = Double(count)
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        if unit == 0 { return "\(count) bytes" }
        return String(format: value >= 100 ? "%.0f %@" : "%.1f %@", value, units[unit])
    }

    /// Parses "512", "64k", "1g", "3.9g" into bytes (binary units).
    public static func parse(_ text: String) -> Int64? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        let multipliers: [Character: Double] = ["k": 1024, "m": 1_048_576, "g": 1_073_741_824, "t": 1_099_511_627_776]
        var number = Substring(lower)
        var multiplier = 1.0
        if let last = lower.last, let m = multipliers[last] {
            multiplier = m
            number = number.dropLast()
        }
        guard let value = Double(number), value > 0 else { return nil }
        return Int64(value * multiplier)
    }
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

extension SHA256.Digest {
    var hex: String { Array(self).hex }
}

public enum Paths {
    public static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    /// Removes ".", ".." and repeated slashes. Unlike NSString.standardizingPath it never rewrites
    /// a real path, such as /private/var to /var, so stored paths match the files.
    public static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        let joined = parts.joined(separator: "/")
        return path.hasPrefix("/") ? "/" + joined : joined
    }

    /// An absolute, normalized path from user input, relative to the current folder if needed.
    public static func absolute(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return normalize(expanded) }
        return normalize(FileManager.default.currentDirectoryPath + "/" + expanded)
    }

    /// "/Applications/X.app" -> "Applications/X.app"
    static func relativeToRoot(_ absolute: String) -> String {
        var path = normalize(absolute)
        while path.hasPrefix("/") { path.removeFirst() }
        return path
    }

    /// True if `path` is `root` or inside it.
    public static func isInside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    public static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    static func device(of path: String) -> dev_t? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_dev : nil
    }

    /// The nearest ancestor of `path` (or `path` itself) that exists.
    static func existingAncestor(of path: String) -> String {
        var current = path
        while !exists(current), current != "/" {
            current = (current as NSString).deletingLastPathComponent
        }
        return current
    }
}

/// Where App Archiver keeps its own state. Tests point this somewhere else with APPARCHIVER_SUPPORT_DIR.
public enum SupportDirectory {
    public static var url: URL {
        if let override = ProcessInfo.processInfo.environment["APPARCHIVER_SUPPORT_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/App Archiver", isDirectory: true)
    }
}
