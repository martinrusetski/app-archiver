import Foundation

/// Apps that start a CrossOver bottle. CrossOver's own launchers name the bottle in their
/// Info.plist. Launchers people write themselves, such as a script app, usually name it in the
/// script. They belong to the bottle: archiving it archives them, and they aren't listed apart.
extension ProfileEngine {
    /// Launchers of the bottle in the folders apps are looked for in.
    public func launchers(of bottle: Item) -> [String] {
        guard bottle.profile.id == "crossover" else { return [] }
        return appBundles().filter { Self.bottleLaunched(by: $0) == bottle.name }
    }

    /// Every app in the folders apps are looked for in, as deep as they're looked for.
    func appBundles() -> [String] {
        var apps: [String] = []
        for profile in profiles where profile.discovery == true {
            for root in searchRootsOverride[profile.id] ?? profile.searchRoots.map({ expand($0) }) {
                collectApps(in: root, depth: profile.searchDepth, into: &apps)
            }
        }
        return Array(Set(apps)).sorted()
    }

    private func collectApps(in folder: String, depth: Int, into apps: inout [String]) {
        guard depth > 0, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return }
        for name in names where !name.hasPrefix(".") {
            let path = (folder as NSString).appendingPathComponent(name)
            if name.hasSuffix(".app") {
                apps.append(path)
            } else if !Self.isBundle(name) {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                    collectApps(in: path, depth: depth - 1, into: &apps)
                }
            }
        }
    }

    /// The name of the CrossOver bottle the app starts, if it's a launcher.
    static func bottleLaunched(by app: String) -> String? {
        let contents = (app as NSString).appendingPathComponent("Contents")
        guard let info = NSDictionary(contentsOfFile: (contents as NSString).appendingPathComponent("Info.plist")) else {
            return nil
        }
        if let bottle = info["CXHelperAppBottleName"] as? String, !bottle.isEmpty { return bottle }
        // A script that names the bottle, such as `BOTTLE=Name`, `--bottle "Name"` or a path in
        // CrossOver's Bottles folder.
        guard let executable = info["CFBundleExecutable"] as? String else { return nil }
        let path = (contents as NSString).appendingPathComponent("MacOS/\(executable)")
        guard let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int, size < 1 << 20,
              let data = FileManager.default.contents(atPath: path), data.starts(with: Array("#!".utf8)),
              let script = String(data: data, encoding: .utf8) else { return nil }
        let patterns = [
            #"(?m)^\s*(?:export\s+)?[A-Za-z_]*BOTTLE[A-Za-z_]*=["']?([^"'$\s][^"'\n]*?)["']?\s*$"#,
            #"--bottle[= ]+["']?([^"'$\s][^"'\n]*?)["']?(?:\s|$)"#,
            #"/CrossOver/Bottles/([^/"'$\n]+)/"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
                  let range = Range(match.range(at: 1), in: script) else { continue }
            return String(script[range])
        }
        return nil
    }
}
