import Foundation

/// Loads and unloads launch agents and daemons with launchctl. Agents run in the user's
/// session. Daemons run as root in the system domain, so the helper loads and unloads them.
public enum LaunchJobs {
    static var userDomain: String { "gui/\(getuid())" }

    static func isDaemon(_ plist: String) -> Bool {
        (plist as NSString).deletingLastPathComponent.hasSuffix("/LaunchDaemons")
    }

    static func domain(of plist: String) -> String { isDaemon(plist) ? "system" : userDomain }

    /// Launch agent and daemon plists among `roots`: plist files in a LaunchAgents or
    /// LaunchDaemons folder, or inside a root that is one.
    static func plists(in roots: [String]) -> [String] {
        var plists: [String] = []
        for root in roots {
            let folder = (root as NSString).deletingLastPathComponent
            if root.hasSuffix(".plist"), folder.hasSuffix("/LaunchAgents") || folder.hasSuffix("/LaunchDaemons") {
                plists.append(root)
            } else if root.hasSuffix("/LaunchAgents") || root.hasSuffix("/LaunchDaemons"),
                      let names = try? FileManager.default.contentsOfDirectory(atPath: root) {
                plists += names.filter { $0.hasSuffix(".plist") }.map { (root as NSString).appendingPathComponent($0) }
            }
        }
        return plists
    }

    static func label(of plist: String) -> String? {
        NSDictionary(contentsOfFile: plist)?["Label"] as? String
    }

    /// True if launchd has the job loaded.
    static func isLoaded(_ plist: String) -> Bool {
        guard let label = label(of: plist) else { return false }
        return run(["print", "\(domain(of: plist))/\(label)"]) == 0
    }

    /// The jobs among `roots` that are loaded now.
    public static func loaded(in roots: [String]) -> [String] {
        plists(in: roots).filter(isLoaded)
    }

    static func operations(for plist: String) -> (any FileOperations)? {
        isDaemon(plist) ? Privileges.helper : Privileges.local
    }

    static func unload(_ plist: String) {
        guard let label = label(of: plist), let operations = operations(for: plist) else { return }
        _ = operations.launchctl(["bootout", "\(domain(of: plist))/\(label)"])
    }

    /// Loads the job. Returns false if launchctl refused, or a daemon has no helper to load it.
    static func load(_ plist: String) -> Bool {
        guard let operations = operations(for: plist) else { return false }
        return operations.launchctl(["bootstrap", domain(of: plist), plist]) == 0
    }

    @discardableResult
    static func run(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
