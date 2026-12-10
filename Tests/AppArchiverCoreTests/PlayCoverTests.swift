import Foundation
import Testing
@testable import AppArchiverCore

struct PlayCoverTests {
    @Test func playCoverGamesAreItemsWithTheirOwnFiles() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let lib = fixture.library
        let playCover = "\(lib)/Containers/io.playcover.PlayCover"
        let id = "com.example.mobilegame"
        // An iOS bundle, named after its bundle ID, with Info.plist at the top.
        try NativeFixture.write("\(playCover)/Applications/\(id).app/Info.plist",
                                plist: ["CFBundleIdentifier": id, "CFBundleDisplayName": "Mobile Game", "CFBundleExecutable": "Game"])
        try NativeFixture.write("\(playCover)/Applications/\(id).app/Game", Data(repeating: 1, count: 3000))
        try NativeFixture.write("\(lib)/Containers/\(id)/Data/Documents/save", Data(repeating: 2, count: 500))
        try NativeFixture.write("\(playCover)/App Settings/\(id).plist", plist: ["resolution": 2])
        try NativeFixture.write("\(playCover)/Keymapping/\(id)/default.plist", plist: ["keys": 1])
        try NativeFixture.write("\(playCover)/PlayChain/\(id).db", Data([3]))
        try NativeFixture.write("\(playCover)/App Settings/com.example.uninstalled.plist", plist: ["x": 1])
        try NativeFixture.write("\(playCover)/Sources.plist", plist: ["sources": 1])
        try FileManager.default.createDirectory(atPath: "\(fixture.home)/Applications/PlayCover/Mobile Game.app",
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: "\(fixture.home)/Applications/PlayCover/Mobile Game.app/Game",
                                                   withDestinationPath: "\(playCover)/Applications/\(id).app/Game")
        try NativeFixture.makeApp("\(fixture.applications)/PlayCover.app", id: "io.playcover.PlayCover",
                                  name: "PlayCover", executable: "PlayCover")
        // An app in a third-level folder is found; one inside a plug-in bundle isn't.
        try NativeFixture.makeApp("\(fixture.applications)/Games/Studio/Deep.app", id: "com.example.deep", name: "Deep", executable: "Deep")
        try NativeFixture.makeApp("\(fixture.applications)/Tools/Driver.bundle/Helper.app", id: "com.example.helper",
                                  name: "Helper", executable: "Helper")

        var profiles = try ProfileEngine.bundledProfiles()
        for index in profiles.indices { profiles[index].postRestore = [] }
        let engine = ProfileEngine(profiles: profiles, home: fixture.home, systemLibrary: "\(fixture.base)/SystemLibrary",
                                   searchRootsOverride: ["sikarugir": [fixture.applications], "crossover": [], "native": [fixture.applications]],
                                   receiptsFolder: "\(fixture.base)/receipts", receiptsRoot: fixture.base)
        let items = engine.scan()
        #expect(items.contains { $0.name == "Deep" })
        #expect(!items.contains { $0.name == "Helper" })

        let game = try #require(items.first { $0.profile.id == "playcover" })
        #expect(game.name == "Mobile Game")
        #expect(game.bundleIdentifier == id)
        let context = DiscoveryContext(engine: engine, items: items)
        let plan = try Planner.plan(game, engine: engine, context: context)
        #expect(plan.roots == [
            "\(fixture.home)/Applications/PlayCover/Mobile Game.app",
            "\(lib)/Containers/\(id)",
            "\(playCover)/App Settings/\(id).plist",
            "\(playCover)/Applications/\(id).app",
            "\(playCover)/Keymapping/\(id)",
            "\(playCover)/PlayChain/\(id).db",
        ])
        #expect(plan.unreadable.isEmpty)

        // PlayCover's own plan keeps its files and leaves the games' files to the games.
        let app = try #require(items.first { $0.name == "PlayCover" })
        let own = try Planner.plan(app, engine: engine, context: context)
        #expect(own.roots.contains("\(playCover)/Sources.plist"))
        #expect(!own.roots.contains { Paths.isInside($0, "\(playCover)/Applications") || $0 == playCover })
    }
}
