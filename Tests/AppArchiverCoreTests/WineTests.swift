import Foundation
import Testing
@testable import AppArchiverCore

struct WineSaveTests {
    let base = realPath(NSTemporaryDirectory()) + "/apparchiver-wine-\(UUID().uuidString)"
    var home: String { "\(base)/home" }
    var applications: String { "\(base)/Applications" }
    var bottles: String { "\(home)/Library/Application Support/CrossOver/Bottles" }

    func folder(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func engine() throws -> ProfileEngine {
        ProfileEngine(profiles: try ProfileEngine.bundledProfiles(), home: home,
                      searchRootsOverride: ["wine": [applications], "crossover": [bottles], "native": [],
                                            "playcover": [], "steam": []])
    }

    /// A Wine app whose My Documents links to ~/Documents, installed in Program Files.
    func makeWineApp(linksOn: Any = "1") throws -> String {
        let app = "\(applications)/Fake Game.app"
        let prefix = "\(app)/Contents/SharedSupport/prefix"
        try folder("\(prefix)/dosdevices")
        try folder("\(prefix)/drive_c/Program Files/Fake Game")
        try folder("\(prefix)/drive_c/Program Files/Common Files")
        try folder("\(prefix)/drive_c/users/me/AppData/LocalLow/Fake Studio")
        try folder("\(prefix)/drive_c/users/me/AppData/Local/Microsoft")
        let info: NSDictionary = [
            "CFBundleIdentifier": "com.example.fakegame",
            "Program Name and Path": "/Program Files/Fake Game/FakeGameWin64.exe",
            "Symlinks In User Folder": linksOn,
            "Symlink My Documents": "$HOME/Documents",
            "Symlink My Music": "$HOME/Music",
        ]
        info.write(toFile: "\(app)/Contents/Info.plist", atomically: true)
        return app
    }

    @Test func offersSaveFoldersInLinkedHomeFolders() throws {
        defer { try? FileManager.default.removeItem(atPath: base) }
        let app = try makeWineApp()
        let documents = "\(home)/Documents"
        for name in ["My Games/Fake Game", "FakeGameWin64", "Fake Studio", "Microsoft", "Other Game", "Common Files"] {
            try folder("\(documents)/\(name)")
        }
        try folder("\(home)/Music/fake game")
        try folder("\(home)/Pictures/Fake Game")  // Not linked.

        let engine = try engine()
        let item = try #require(engine.scan().first { $0.path == app })
        let plan = try Planner.plan(item, engine: engine)
        let found = Dictionary(uniqueKeysWithValues: plan.candidates.filter { $0.category == .data }.map { ($0.path, $0) })
        #expect(Set(found.keys) == ["\(documents)/My Games/Fake Game", "\(documents)/FakeGameWin64",
                                    "\(documents)/Fake Studio", "\(home)/Music/fake game"])
        #expect(found["\(documents)/My Games/Fake Game"]?.isConfident == true)
        #expect(found["\(documents)/FakeGameWin64"]?.isConfident == true)
        #expect(found["\(documents)/Fake Studio"]?.isConfident == false, "a developer's folder is only a guess")
        #expect(Set(plan.roots) == [app, "\(documents)/My Games/Fake Game", "\(documents)/FakeGameWin64", "\(home)/Music/fake game"])
        #expect(plan.warnings.contains { $0.contains("My Documents -> \(documents)") })
    }

    @Test func linksTurnedOffMeanNoWarningAndNoSearch() throws {
        defer { try? FileManager.default.removeItem(atPath: base) }
        let app = try makeWineApp(linksOn: false)
        try folder("\(home)/Documents/Fake Game")

        let engine = try engine()
        let item = try #require(engine.scan().first { $0.path == app })
        let plan = try Planner.plan(item, engine: engine)
        #expect(plan.roots == [app])
        #expect(!plan.warnings.contains { $0.contains("Windows folders link") })
    }

    @Test func findsSavesThroughABottlesLinks() throws {
        defer { try? FileManager.default.removeItem(atPath: base) }
        let bottle = "\(bottles)/Gacha"
        try folder("\(bottle)/dosdevices")
        try folder("\(bottle)/drive_c/Neowiz/Brown Dust")
        try folder("\(bottle)/drive_c/users/crossover")
        try Data().write(to: URL(fileURLWithPath: "\(bottle)/cxbottle.conf"))
        try folder("\(home)/Documents/Brown Dust")
        symlink("\(home)/Documents", "\(bottle)/drive_c/users/crossover/Documents")

        let engine = try engine()
        let item = try #require(engine.scan().first { $0.path == bottle })
        let plan = try Planner.plan(item, engine: engine)
        let found = try #require(plan.candidates.first { $0.path == "\(home)/Documents/Brown Dust" })
        #expect(!found.isConfident, "named after a folder the game made, not the bottle")
        #expect(found.reason.contains("Documents"))
    }
}

struct WineProcessTests {
    let base = realPath(NSTemporaryDirectory()) + "/apparchiver-wineproc-\(UUID().uuidString)"

    /// A copy of sleep signed ad hoc, like Wine. macOS hides the environment of its own programs.
    func sleepCopy() throws -> String {
        let copy = "\(base)/sleep"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: copy) {
            try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: copy)
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "-s", "-", copy]
            sign.standardError = FileHandle.nullDevice
            try sign.run()
            sign.waitUntilExit()
        }
        return copy
    }

    func sleeper(environment: [String: String] = [:], in folder: String = "/") throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try sleepCopy())
        process.arguments = ["30"]
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        try process.run()
        usleep(200_000)
        return process
    }

    @Test func findsAProgramRunningABottleFromElsewhere() throws {
        defer { try? FileManager.default.removeItem(atPath: base) }
        let bottle = "\(base)/Bottles/Game"
        try FileManager.default.createDirectory(atPath: "\(bottle)/dosdevices", withIntermediateDirectories: true)
        let inBottle = try sleeper(environment: ["WINEPREFIX": bottle])
        let elsewhere = try sleeper(environment: ["WINEPREFIX": "\(base)/Bottles/Other"])
        defer { inBottle.terminate(); elsewhere.terminate() }

        let pids = Set(ProcessCheck.processes(using: [bottle]).map(\.pid))
        #expect(pids.contains(inBottle.processIdentifier))
        #expect(!pids.contains(elsewhere.processIdentifier))
    }

    @Test func findsTheWineserverOfAPrefixInsideAnApp() throws {
        defer { try? FileManager.default.removeItem(atPath: base) }
        let app = "\(base)/Game.app"
        let prefix = "\(app)/Contents/SharedSupport/prefix"
        try FileManager.default.createDirectory(atPath: "\(prefix)/dosdevices", withIntermediateDirectories: true)
        let servers = "\(base)/wine-servers"
        let folder = try #require(ProcessCheck.serverFolder(of: prefix, in: servers))
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let server = try sleeper(in: folder)
        defer { server.terminate() }

        #expect(ProcessCheck.processes(using: [app], wineServers: servers).map(\.pid).contains(server.processIdentifier))
        #expect(ProcessCheck.processes(using: ["\(base)/Other.app"], wineServers: servers).isEmpty)
    }
}
