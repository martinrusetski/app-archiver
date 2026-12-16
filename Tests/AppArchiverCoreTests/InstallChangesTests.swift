import Foundation
import Testing
@testable import AppArchiverCore

/// Holds the changes so #expect, which can't mutate, can call them.
final class Tracker {
    var changes: InstallChanges
    init(_ folders: [String: Int]) { changes = InstallChanges(folders: folders) }
    func matters(_ path: String, added: Bool, removed: Bool, renamed: Bool, rescan: Bool = false, at now: Date = Date()) -> Bool {
        changes.matters(path, added: added, removed: removed, renamed: renamed, rescan: rescan, at: now)
    }
}

struct InstallChangesTests {
    let folders = ["/Applications": 3, "/Users/me/Library/Application Support/Steam/steamapps/common": 1]

    @Test func appsAddedRemovedOrRenamedMatter() {
        let changes = Tracker(folders)
        #expect(changes.matters("/Applications/New.app", added: true, removed: false, renamed: false))
        #expect(changes.matters("/Applications/Old.app", added: false, removed: true, renamed: false))
        #expect(changes.matters("/Applications/Games/Renamed.app", added: false, removed: false, renamed: true))
        #expect(changes.matters("/Applications/Adobe Photoshop 2026", added: true, removed: false, renamed: false))
        #expect(changes.matters("/Users/me/Library/Application Support/Steam/steamapps/common/Game",
                                added: true, removed: false, renamed: false))
    }

    @Test func changesInsideAnAppDont() {
        let changes = Tracker(folders)
        let prefix = "/Applications/Games/Wine Game.app/Contents/SharedSupport/prefix/drive_c/users/me/save.dat"
        #expect(!changes.matters(prefix, added: true, removed: true, renamed: true))
        #expect(!changes.matters("/Applications/Old.app/Contents/Info.plist", added: false, removed: false, renamed: true))
        #expect(!changes.matters("/Applications/Old.app", added: false, removed: false, renamed: false), "only modified")
        #expect(!changes.matters("/Users/me/Library/Application Support/Steam/steamapps/common/Game/data/level1",
                                 added: true, removed: false, renamed: false))
        #expect(!changes.matters("/Users/me/Documents/Notes.txt", added: true, removed: false, renamed: false))
        #expect(!changes.matters("/Applications/A/B/C/Deep.app", added: true, removed: false, renamed: false), "too deep")
    }

    @Test func anItemStillCopyingInKeepsMattering() {
        let changes = Tracker(folders)
        let start = Date()
        #expect(changes.matters("/Applications/Big.app", added: true, removed: false, renamed: false, at: start))
        #expect(changes.matters("/Applications/Big.app/Contents/Resources/data.bin", added: true, removed: false,
                                renamed: false, at: start.addingTimeInterval(60)))
        #expect(!changes.matters("/Applications/Big.app/Contents/Resources/data.bin", added: true, removed: false,
                                 renamed: false, at: start.addingTimeInterval(3600)), "settled long ago")
        let game = "/Users/me/Library/Application Support/Steam/steamapps/common/Game"
        #expect(changes.matters(game, added: true, removed: false, renamed: false, at: start))
        #expect(changes.matters("\(game)/data/level1", added: true, removed: false, renamed: false, at: start.addingTimeInterval(5)))
    }

    @Test func theFolderItselfAppearingMatters() {
        let changes = Tracker(folders)
        #expect(changes.matters("/Users/me/Library/Application Support/Steam", added: true, removed: false, renamed: false))
        #expect(changes.matters("/Users/me/Elsewhere", added: false, removed: false, renamed: false, rescan: true))
    }
}
