import Foundation
import Testing
@testable import AppArchiverCore

struct SteamTests {
    let home = realPath(NSTemporaryDirectory()) + "/apparchiver-steam-\(UUID().uuidString)"
    var steamapps: String { home + "/Library/Application Support/Steam/steamapps" }

    func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func manifest(_ id: String, _ name: String, _ folder: String, played: Int = 0) -> String {
        """
        "AppState"
        {
        \t"appid"\t\t"\(id)"
        \t"name"\t\t"\(name)"
        \t"installdir"\t\t"\(folder)"
        \t"LastPlayed"\t\t"\(played)"
        \t"InstalledDepots"
        \t{
        \t\t"\(id)1"
        \t\t{
        \t\t\t"manifest"\t\t"123"
        \t\t\t"size"\t\t"10"
        \t\t}
        \t}
        }
        """
    }

    func makeLibrary() throws {
        try write(manifest("427520", "Factorio", "Factorio", played: 1_700_000_000), to: steamapps + "/appmanifest_427520.acf")
        try write("<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>com.example.factorio</string></dict></plist>",
                  to: steamapps + "/common/Factorio/factorio.app/Contents/Info.plist")
        try write("mod", to: steamapps + "/workshop/content/427520/1/mod.zip")
        try write("save", to: steamapps + "/common/Leftover/saves/1.sav")
        try FileManager.default.createDirectory(atPath: steamapps + "/common/Empty", withIntermediateDirectories: true)
        try write("x", to: steamapps + "/common/Steam Controller Configs/1/x")
        try write("prefs", to: home + "/Library/Application Support/factorio/config.ini")
    }

    @Test func readsManifestsAndLibraryFolders() throws {
        let parsed = try #require(Steam.manifest(from: manifest("1", "Game \\\"One\\\"", "Game One", played: 5)))
        #expect(parsed == Steam.Manifest(appID: "1", name: "Game \"One\"", installDir: "Game One", lastPlayed: Date(timeIntervalSince1970: 5)))
        #expect(Steam.manifest(from: manifest("2", "Two", "Two"))?.lastPlayed == nil)

        try write("\"libraryfolders\"\n{\n\t\"0\"\n\t{\n\t\t\"path\"\t\t\"\(home)/Library/Application Support/Steam\"\n\t}\n\t\"1\"\n\t{\n\t\t\"path\"\t\t\"/Volumes/Games/SteamLibrary\"\n\t}\n}",
                  to: steamapps + "/libraryfolders.vdf")
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(Steam.libraries(home: home) == [steamapps, "/Volumes/Games/SteamLibrary/steamapps"])
    }

    @Test func listsGamesWithTheirManifestWorkshopItemsAndSaves() throws {
        try makeLibrary()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let engine = ProfileEngine(profiles: try ProfileEngine.bundledProfiles(), home: home,
                                   searchRootsOverride: ["native": [], "sikarugir": [], "crossover": [], "playcover": []])
        let games = engine.scan().filter { $0.profile.id == "steam" }
        #expect(games.map(\.name) == ["Factorio", "Leftover"], "Steam's own folders and empty ones aren't games")

        let factorio = games[0]
        #expect(factorio.appID == "427520")
        #expect(factorio.bundleIdentifier == "com.example.factorio")
        let plan = try Planner.plan(factorio, engine: engine, context: DiscoveryContext(engine: engine, items: games))
        #expect(Set(plan.roots) == [
            steamapps + "/appmanifest_427520.acf",
            steamapps + "/common/Factorio",
            steamapps + "/workshop/content/427520",
            home + "/Library/Application Support/factorio",
        ])
        #expect(plan.sharedWith.isEmpty)

        let leftover = try Planner.plan(games[1], engine: engine, context: DiscoveryContext(engine: engine, items: games))
        #expect(leftover.roots == [steamapps + "/common/Leftover"], "a folder without a manifest is archived on its own")
        #expect(engine.item(at: "/Applications/Steam.app")?.profile.id != "steam")
    }
}
