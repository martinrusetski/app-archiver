import Foundation

/// Installer receipts: what each installed .pkg put on disk. Apps installed from packages often
/// put helpers, launch daemons and support files under /Library, and the receipt lists them exactly.
struct Receipts: Sendable {
    struct Package: Sendable {
        var id: String
        /// Absolute paths the package installed, without the contents of app bundles.
        var paths: Set<String>
        /// App bundles the package installed.
        var apps: Set<String>
    }

    let packages: [Package]
    /// App bundle path to the packages that installed it.
    let byApp: [String: [Int]]
    /// The volume the packages were installed on. Tests use a folder.
    let root: String

    init(folder: String, root: String = "/") {
        self.root = root
        // Apple's own packages are macOS, Xcode and command-line tools: big, and never part of an app's data.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasSuffix(".bom") && !$0.hasPrefix("com.apple.") }
        final class Results: @unchecked Sendable {
            let lock = NSLock()
            var packages: [Int: Package] = [:]
        }
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: names.count) { index in
            let id = String(names[index].dropLast(4))
            let package = Self.load(id: id, folder: folder, root: root)
            results.lock.withLock { results.packages[index] = package }
        }
        packages = results.packages.sorted { $0.key < $1.key }.map(\.value)
        var byApp: [String: [Int]] = [:]
        for (index, package) in packages.enumerated() {
            for app in package.apps { byApp[app, default: []].append(index) }
        }
        self.byApp = byApp
    }

    static let empty = Receipts(folder: "/nonexistent")

    static func load(id: String, folder: String, root: String) -> Package? {
        let receipt = (folder as NSString).appendingPathComponent(id)
        guard let info = NSDictionary(contentsOfFile: receipt + ".plist"),
              let output = run("/usr/bin/lsbom", ["-s", receipt + ".bom"]) else { return nil }
        let prefix = (info["InstallPrefixPath"] as? String) ?? ""
        let base = Paths.normalize(root + "/" + prefix)
        var paths = Set<String>()
        var apps = Set<String>()
        for line in output.split(separator: "\n") {
            // Lines look like "." and "./Library/Foo", relative to the install prefix.
            var relative = line
            if relative.hasPrefix(".") { relative = relative.dropFirst() }
            let path = base == "/" ? (relative.isEmpty ? "/" : String(relative)) : base + relative
            // Keep the app bundle, not what's inside it.
            if let range = path.range(of: ".app/") {
                let app = String(path[..<range.upperBound].dropLast())
                if apps.insert(app).inserted { paths.insert(app) }
            } else if path.hasSuffix(".app") {
                apps.insert(path)
                paths.insert(path)
            } else {
                paths.insert(path)
            }
        }
        return Package(id: id, paths: paths, apps: apps)
    }

    static func run(_ tool: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Package IDs that look like parts of the same product: "com.adobe.acrobat.DC.viewer.app.pkg.MUI"
    /// and "com.adobe.acrobat.DC.viewer.appsupport.pkg.MUI" share "com.adobe.acrobat.DC".
    static func familyPrefix(of id: String) -> String? {
        var parts = id.split(separator: ".").map(String.init)
        while let last = parts.last, ["pkg", "MUI", "app", "component"].contains(last) { parts.removeLast() }
        guard parts.count >= 4 else { return nil }
        parts.removeLast()
        return parts.joined(separator: ".")
    }

    /// Folders where many packages install side by side. Never a candidate themselves.
    static func isSharedFolder(_ path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        return ["/Applications", "/Library", "/usr", "/usr/local", "/usr/local/bin", "/usr/local/lib",
                "/usr/local/share", "/usr/local/share/man", "/opt", "/Library/Audio/Plug-Ins"].contains(path)
            || parent == "/Library" || parent == "/Library/Audio/Plug-Ins" || parent == "/usr/local/share/man"
    }

    /// Places App Archiver never takes files from, even if a package installed them.
    static func isOffLimits(_ path: String) -> Bool {
        ["/System", "/private", "/var", "/etc", "/tmp", "/dev", "/Volumes", "/Users", "/bin", "/sbin", "/cores"]
            .contains { Paths.isInside(path, $0) } || path == "/usr" || Paths.isInside(path, "/usr/bin")
            || Paths.isInside(path, "/usr/lib") || Paths.isInside(path, "/usr/sbin") || Paths.isInside(path, "/usr/share")
    }

    /// `path` as seen from the install volume's root.
    func onVolume(_ path: String) -> String {
        root == "/" ? path : Paths.normalize("/" + path.dropFirst(root.count))
    }

    /// Paths the packages that installed `app` put elsewhere. Paths from the app's own packages are
    /// confident; paths from other packages of the same product are guesses.
    func candidates(for app: String) -> [(path: String, isConfident: Bool, package: String)] {
        guard let own = byApp[app], !own.isEmpty else { return [] }
        let ownIDs = Set(own.map { packages[$0].id })
        let prefixes = Set(ownIDs.compactMap(Self.familyPrefix))
        // Apps in Applications are items of their own, even when one package installs several.
        let otherApps = Set(own.flatMap { packages[$0].apps }).filter { $0 != app }
        func installsAnotherItem(_ package: Package) -> Bool {
            package.apps.contains { $0 != app && onVolume($0).hasPrefix("/Applications/") }
        }
        // Other packages of the product, unless they install another app in Applications.
        let family = packages.indices.filter { index in
            let package = packages[index]
            return !ownIDs.contains(package.id)
                && prefixes.contains { package.id.hasPrefix($0 + ".") }
                && !installsAnotherItem(package)
        }
        var confident: [String: String] = [:]
        for index in own { for path in packages[index].paths { confident[path] = packages[index].id } }
        var guessed: [String: String] = [:]
        for index in family { for path in packages[index].paths where confident[path] == nil { guessed[path] = packages[index].id } }
        func isInstalled(_ path: String) -> Bool { confident[path] != nil || guessed[path] != nil }
        // Folders above installed paths, which receipts don't always list.
        var above = Set<String>()
        for path in Array(confident.keys) + Array(guessed.keys) {
            var parent = (path as NSString).deletingLastPathComponent
            while parent != "/", above.insert(parent).inserted { parent = (parent as NSString).deletingLastPathComponent }
        }

        var found: [(String, Bool, String)] = []
        /// In a folder that also holds other products' files, single files are usually shared too,
        /// such as color profiles every Adobe app installs. Only whole subfolders count there.
        func visit(_ folder: String, mixed: Bool = false) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return }
            for name in names.sorted() {
                let path = folder == "/" ? "/" + name : folder + "/" + name
                guard isInstalled(path) || above.contains(path) else { continue }
                let volumePath = onVolume(path)
                if Paths.isInside(path, app) || otherApps.contains(path) || (Paths.isInside(path, root) && Self.isOffLimits(volumePath)) { continue }
                if !Paths.isInside(path, root) || !isInstalled(path) || Paths.isInside(app, path) || Self.isSharedFolder(volumePath) {
                    visit(path)
                    continue
                }
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                guard exists || Paths.exists(path) else { continue }
                // A folder that also holds files no package of this product installed is shared:
                // look inside it instead.
                let isFolder = isDirectory.boolValue && !Self.isSymlink(path)
                if isFolder, !path.hasSuffix(".app"),
                   let children = try? FileManager.default.contentsOfDirectory(atPath: path),
                   children.contains(where: { !isInstalled(path + "/" + $0) }) {
                    visit(path, mixed: true)
                    continue
                }
                if mixed, !isFolder { continue }
                let package = confident[path] ?? guessed[path] ?? ""
                found.append((path, confident[path] != nil, package))
            }
        }
        visit("/")
        return found
    }

    static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK
    }
}
