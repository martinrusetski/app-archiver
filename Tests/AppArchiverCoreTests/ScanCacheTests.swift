import Foundation
import Testing
@testable import AppArchiverCore

/// Scans kept between refreshes, and the record of changes that says which to walk again.
struct ScanCacheTests {
    func encoded(_ plan: Plan) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(plan), as: UTF8.self)
    }

    func plan(_ fixture: Fixture, scans: ScanCache?) throws -> Plan {
        let engine = ProfileEngine(profiles: [Fixture.profile])
        let item = Item(name: "Item", path: fixture.itemRoot, profile: Fixture.profile)
        return try Planner.plan(item, engine: engine, extraPaths: [fixture.saveFile], scans: scans)
    }

    @Test func plansFromSavedScansMatchFreshOnes() throws {
        let fixture = try Fixture()
        let fresh = try plan(fixture, scans: nil)
        let scans = ScanCache()
        #expect(try encoded(plan(fixture, scans: scans)) == encoded(fresh))

        // Saved and loaded, the scans give the same plan without walking.
        let url = URL(fileURLWithPath: "\(fixture.base)/Scans.json")
        SavedScans.save(scans, mark: ScanMark(moment: FolderChanges.now), to: url)
        let loaded = ScanCache(try #require(SavedScans.load(from: url)).scans)
        #expect(loaded.all == scans.all)
        #expect(try encoded(plan(fixture, scans: loaded)) == encoded(fresh))
    }

    @Test func changedFoldersAreWalkedAgain() throws {
        let fixture = try Fixture()
        let scans = ScanCache()
        let before = try plan(fixture, scans: scans).allocatedBytes
        // Adding a folder to the item changes the item folder's date, so it's walked again.
        let deep = "\(fixture.itemRoot)/new/deeper"
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 200_000).write(to: URL(fileURLWithPath: "\(deep)/big"))
        let reused = try plan(fixture, scans: scans).allocatedBytes
        #expect(reused > before)

        // A file added deeper doesn't change the item folder's date. Only the record knows.
        try Data(repeating: 8, count: 400_000).write(to: URL(fileURLWithPath: "\(deep)/bigger"))
        #expect(try plan(fixture, scans: scans).allocatedBytes == reused, "nothing told the cache about the change")
        scans.forget(FolderChanges(folders: [deep]))
        #expect(try plan(fixture, scans: scans).allocatedBytes > reused)

        // A changed file is walked again when its folder changed.
        let save = fixture.saveFile
        #expect(scans.all[save] != nil)
        scans.forget(FolderChanges(folders: [(save as NSString).deletingLastPathComponent]))
        #expect(scans.all[save] == nil)
        #expect(scans.all[fixture.itemRoot] != nil)

        scans.forget(FolderChanges(trees: [fixture.base]))
        #expect(scans.all.isEmpty)
    }

    @Test func passesDropScansNoLongerUsed() throws {
        let fixture = try Fixture()
        let scans = ScanCache()
        _ = try plan(fixture, scans: scans)
        let gone = "\(fixture.base)/gone"
        _ = scans.scan(gone)
        scans.startPass()
        _ = try plan(fixture, scans: scans)
        scans.finishPass()
        #expect(scans.all[gone] == nil)
        #expect(scans.all[fixture.itemRoot] != nil)
    }

    @Test func theRecordReportsAChangedFolder() throws {
        let fixture = try Fixture()
        let moment = FolderChanges.now
        let folder = "\(fixture.itemRoot)/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: "\(folder)/file"))
        // The record takes a moment to see changes.
        var changes = FolderChanges()
        for _ in 0..<20 where !changes.folders.contains(folder) {
            Thread.sleep(forTimeInterval: 0.25)
            changes = FolderChanges.since(moment, timeout: 10)
        }
        #expect(!changes.everything)
        #expect(changes.folders.contains(folder))
        #expect(ScanMark(recordID: nil, moment: moment).changes().everything)
    }
}
