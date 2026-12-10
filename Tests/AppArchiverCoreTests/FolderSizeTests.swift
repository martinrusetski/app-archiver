import Foundation
import Testing
@testable import AppArchiverCore

struct FolderSizeTests {
    @Test func emptyAndUnreadableFoldersAreMarked() throws {
        let fixture = try NativeFixture()
        let base = fixture.base
        let locked = ["\(base)/Partial/Locked", "\(base)/LockedRoot"]
        defer {
            for path in locked { chmod(path, 0o755) }
            fixture.cleanUp()
        }
        // An empty folder macOS makes for the app, found by the search.
        let scripts = "\(fixture.library)/Application Scripts/com.example.TestAppMac"
        try FileManager.default.createDirectory(atPath: scripts, withIntermediateDirectories: true)
        // A folder holding only empty folders counts as empty.
        try FileManager.default.createDirectory(atPath: "\(base)/Empty/Sub", withIntermediateDirectories: true)
        try NativeFixture.write("\(base)/Partial/file", Data(repeating: 1, count: 5000))
        for path in locked {
            try NativeFixture.write("\(path)/hidden", Data([1]))
            chmod(path, 0)
        }

        let items = fixture.items()
        let item = try #require(items.first { $0.name == "Test App" })
        let context = DiscoveryContext(engine: fixture.engine, items: items)
        let plan = try Planner.plan(item, engine: fixture.engine,
                                    extraPaths: ["\(base)/Empty", "\(base)/Partial", "\(base)/LockedRoot"], context: context)

        #expect(plan.candidates.contains { $0.path == scripts })
        #expect(plan.emptyFolders.contains(scripts))
        #expect(plan.emptyFolders.contains("\(base)/Empty"))
        #expect(!plan.emptyFolders.contains("\(base)/Partial"))
        #expect(!plan.emptyFolders.contains("\(base)/LockedRoot"), "a folder that can't be read isn't called empty")
        #expect(plan.unlistedFolders["\(base)/Partial"] == "\(base)/Partial/Locked")
        #expect(plan.unlistedFolders["\(base)/LockedRoot"] == "\(base)/LockedRoot")
        #expect(plan.unlistedFolders[item.path] == nil)
        #expect(!plan.emptyFolders.contains(item.path))
    }
}
