import Foundation
import Testing
@testable import AppArchiverCore

struct OutsideFolderTests {
    @Test func foldersTheAppMentionsOrIsNamedAfterAreGuesses() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let home = fixture.home
        let support = "\(fixture.library)/Application Support/Test App"
        let library = "\(home)/Documents/Big Library"
        let roms = "\(home)/Games/Roms"
        let saves = "\(home)/Documents/Engine/Savegames/TestApp"
        for folder in [library + "/inside", roms, saves, "\(home)/Documents/Recent Project", "\(home)/Documents/Gone/.."] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try NativeFixture.write("\(home)/Documents/report.txt", Data([1]))

        // A setting in JSON, a folder inside it, a file, Documents itself and a path that's gone.
        let json: [String: Any] = ["library": library, "cover": "\(library)/inside", "last": "\(home)/Documents/report.txt",
                                   "root": "\(home)/Documents", "old": "\(home)/Documents/Deleted"]
        try NativeFixture.write("\(support)/settings.json", try JSONSerialization.data(withJSONObject: json))
        // A database record, where the path runs on into the next bytes.
        try NativeFixture.write("\(support)/app.db", Data("\u{1}\u{5}data_dir\(roms)seeding\u{0}".utf8))
        // Recently opened folders in a plist aren't where the app keeps its files.
        try NativeFixture.write("\(support)/state.plist", plist: ["NSRecentDocuments": ["\(home)/Documents/Recent Project"]])

        let items = fixture.items()
        let item = try #require(items.first { $0.name == "Test App" })
        let context = DiscoveryContext(engine: fixture.engine, items: items)
        let plan = try Planner.plan(item, engine: fixture.engine, context: context)
        let outside = plan.candidates.filter { Paths.isInside($0.path, home) && !Paths.isInside($0.path, fixture.library) }
        #expect(Set(outside.map(\.path)) == [library, roms, saves])
        #expect(outside.allSatisfy { !$0.includedByDefault }, "they start unticked")
        #expect(outside.first { $0.path == library }?.reason.contains("settings.json") == true)
        #expect(outside.first { $0.path == roms }?.reason.contains("app.db") == true)
        #expect(outside.first { $0.path == saves }?.reason.contains("Named after the app") == true)
        #expect(!plan.roots.contains(library))

        // A refresh doesn't read the app's files, so only the folder named after the app shows up,
        // and a mentioned folder the user ticked stays in the plan.
        let quick = try Planner.plan(item, engine: fixture.engine, context: context, readingAppFiles: false)
        #expect(!quick.readAppFiles)
        #expect(quick.candidates.contains { $0.path == saves } && !quick.candidates.contains { $0.path == library })
        var choices = ItemChoices()
        choices.set(try #require(outside.first { $0.path == library }), ticked: true)
        let ticked = try Planner.plan(item, engine: fixture.engine, choices: choices, context: context, readingAppFiles: false)
        #expect(ticked.roots.contains(library))

        // An app that mentions many folders is listing recent work, so none are suggested.
        var many: [String: String] = [:]
        for index in 1...4 {
            let folder = "\(home)/Projects/p\(index)"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            many["p\(index)"] = folder
        }
        try NativeFixture.write("\(support)/settings.json", try JSONSerialization.data(withJSONObject: many))
        try FileManager.default.removeItem(atPath: "\(support)/app.db")
        let busy = try Planner.plan(item, engine: fixture.engine, context: DiscoveryContext(engine: fixture.engine, items: items))
        #expect(!busy.candidates.contains { Paths.isInside($0.path, "\(home)/Projects") })
    }

    @Test func namesAreComparedWithoutCaseSpacesOrPunctuation() {
        #expect(OutsideFolders.squash("CASTLE QUEST 2") == OutsideFolders.squash("CastleQuest2"))
        #expect(OutsideFolders.squash("Odin Sphere - Leifthrasir") == "odinsphereleifthrasir")
    }
}
