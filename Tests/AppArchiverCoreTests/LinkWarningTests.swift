import Testing
@testable import AppArchiverCore

/// The warning about symlinks that point outside the archive.
struct LinkWarningTests {
    let home = "/Users/someone"
    let app = "/Applications/Games/Game.app"
    var prefix: String { "\(app)/Contents/SharedSupport/prefix/drive_c" }

    @Test func homeFolderLinksAreNamedAndOthersListed() throws {
        let links = [
            (path: "\(prefix)/users/Sikarugir/My Pictures", target: "\(home)/Pictures"),
            (path: "\(prefix)/users/Sikarugir/My Music", target: "\(home)/Music"),
            (path: "\(prefix)/users/Sikarugir/Desktop", target: "\(home)/Desktop"),
            (path: "\(prefix)/users/Sikarugir/Also Pictures", target: "\(home)/Pictures"),
            (path: "\(prefix)/Program Files/Game/UserData", target: "\(home)/Documents/Wine GameSaves/Game/UserData"),
            (path: "\(app)/Contents/Resources/shared", target: "/Users/Shared/Game"),
        ]
        let warning = try #require(Planner.linkWarning(links, roots: [app], home: home))
        #expect(warning == """
            6 links point outside the archive, and their targets aren't archived.
            4 lead to Desktop, Music and Pictures in your home folder, which stay put.
            2 lead somewhere else, which may hold data such as saves. If those belong to the app, add them so they're archived too:
              drive_c/Program Files/Game/UserData → ~/Documents/Wine GameSaves/Game/UserData
              Game.app/Contents/Resources/shared → /Users/Shared/Game
            """)
    }

    @Test func oneLinkAndLongLists() throws {
        let one = try #require(Planner.linkWarning([(path: "\(prefix)/save", target: "\(home)/Saves/Game")], roots: [app], home: home))
        #expect(one.hasPrefix("1 link points outside the archive, and its target isn't archived.\nIt leads somewhere else"))
        #expect(one.contains("If that belongs to the app, add it so it's archived too:\n  drive_c/save → ~/Saves/Game"))

        let all = try #require(Planner.linkWarning([(path: "\(prefix)/a", target: "\(home)/Music")], roots: [app], home: home))
        #expect(all.hasSuffix("It leads to Music in your home folder, which stays put."))

        let many = (1...7).map { (path: "\(prefix)/l\($0)", target: "/Volumes/Data/\($0)") }
        let long = try #require(Planner.linkWarning(many, roots: [app], home: home))
        #expect(long.contains("They lead somewhere else"))
        #expect(long.hasSuffix("  and 2 more"))

        let home = try #require(Planner.linkWarning([(path: "\(prefix)/h", target: self.home), (path: "\(prefix)/m", target: "\(self.home)/Music")], roots: [app], home: self.home))
        #expect(home.hasSuffix("All lead to your home folder and Music in it, which stay put."))
        #expect(Planner.linkWarning([], roots: [app], home: home) == nil)
    }
}
