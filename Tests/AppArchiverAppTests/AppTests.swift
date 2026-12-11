import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AppArchiverApp
@testable import AppArchiverCore

/// An archive record for tests, made `daysAgo` days ago.
func entry(_ name: String, path: String, daysAgo: Double, state: ArchiveInfo.State = .verified,
           check: CheckRecord? = nil, available: Bool = true, bytes: Int64 = 1000) -> LibraryEntry {
    let created = Date(timeIntervalSinceNow: -daysAgo * 86_400)
    let info = ArchiveInfo(
        formatVersion: 1, id: UUID().uuidString,
        item: .init(name: name, profile: "native", kind: "appBundle", path: path, bundleIdentifier: "com.example.\(name)"),
        roots: [path], createdAt: created, verifiedAt: state == .verified ? created : nil, macOSVersion: "", userID: getuid(),
        userName: "", compression: "lzfse", partSize: 1, parts: [],
        totals: .init(entries: 1, files: 1, directories: 0, symlinks: 0, logicalBytes: bytes, allocatedBytes: bytes, archiveBytes: bytes),
        state: state, warnings: [], postRestore: [])
    return LibraryEntry(path: "/Archives/\(name) \(daysAgo).apparchive", info: info, isAvailable: available, isInstalled: false,
                        lastCheck: check)
}

func installed(_ name: String, path: String) -> InstalledItem {
    let profile = Profile(id: "native", displayName: "App", kind: .appBundle, searchRoots: [], searchDepth: 1,
                          match: .init(requiredPaths: []), include: ["{item}"])
    return InstalledItem(item: Item(name: name, path: path, profile: profile, bundleIdentifier: "com.example.\(name)"))
}

struct RowTests {
    @Test func archivesJoinTheirAppNewestFirst() {
        let rows = AppRow.make(
            installed: [installed("A", path: "/Applications/A.app")],
            archives: [entry("A", path: "/Applications/A.app", daysAgo: 10), entry("A", path: "/Applications/A.app", daysAgo: 1),
                       entry("B", path: "/Applications/B.app", daysAgo: 3)])
        #expect(rows.count == 2)
        #expect(rows[0].archives.count == 2)
        #expect(rows[0].archives[0].info.createdAt > rows[0].archives[1].info.createdAt)
        #expect(!rows[1].isInstalled)
        #expect(rows[1].name == "B")
        #expect(rows[1].size == 1000, "an archived app sorts by what it took before it was archived")
    }

    @Test func olderArchivesAreTheOnesPastTheNewestIntactOne() {
        let newestUnverified = entry("A", path: "/A.app", daysAgo: 1, state: .unverified)
        let newestIntact = entry("A", path: "/A.app", daysAgo: 2)
        let old = entry("A", path: "/A.app", daysAgo: 30)
        let older = entry("A", path: "/A.app", daysAgo: 60)
        #expect(AppRow.olderArchives(in: [newestUnverified, newestIntact, old, older]).map(\.path) == [old.path, older.path])

        // A damaged newest archive doesn't count as the one to keep.
        let damaged = entry("A", path: "/A.app", daysAgo: 1, check: CheckRecord(date: .now, passed: false))
        #expect(AppRow.olderArchives(in: [damaged, newestIntact, old]).map(\.path) == [old.path])

        // With nothing known to be intact, nothing is older.
        #expect(AppRow.olderArchives(in: [newestUnverified, damaged]).isEmpty)
        #expect(AppRow.olderArchives(in: [newestIntact]).isEmpty)
    }

    @Test func lastIntactUsesTheLatestCheck() {
        let made = entry("A", path: "/A.app", daysAgo: 5)
        #expect(made.lastIntact == made.info.verifiedAt)
        let checked = entry("A", path: "/A.app", daysAgo: 5, check: CheckRecord(date: Date(timeIntervalSince1970: 9), passed: true))
        #expect(checked.lastIntact == Date(timeIntervalSince1970: 9))
        #expect(entry("A", path: "/A.app", daysAgo: 5, check: CheckRecord(date: .now, passed: false)).lastIntact == nil)
    }
}

struct TextTests {
    @Test func relativeDates() {
        let now = Date()
        #expect(LastOpened.text(now, now: now) == "Today")
        #expect(LastOpened.text(now.addingTimeInterval(-86_400), now: now) == "Yesterday")
        #expect(LastOpened.text(now.addingTimeInterval(-5 * 86_400), now: now) == "5 days ago")
        #expect(LastOpened.text(now.addingTimeInterval(-21 * 86_400), now: now) == "3 weeks ago")
        // Calendar months: 90 days before 11 December is only 2 months ago.
        let threeMonths = Calendar.current.date(byAdding: .month, value: -3, to: now)!
        #expect(LastOpened.text(threeMonths, now: now) == "3 months ago")
        #expect(LastOpened.text(now.addingTimeInterval(-800 * 86_400), now: now) == "2 years ago")
    }

    @Test func folderLabelsStartFromAPlaceTheUserKnows() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(Locations.label(for: "\(home)/App Archives").hasPrefix("Home › "))
        #expect(Locations.label(for: "/Volumes/Crucial X9/App Archives") == "Crucial X9 › App Archives")
        #expect(Locations.label(for: "/Volumes/Nowhere \(UUID().uuidString)/A", markUnreachable: true).hasSuffix("(not connected)"))
        #expect(counted(1, "app") == "1 app")
        #expect(counted(3, "App") == "3 Apps")
        #expect("2 failed".capitalizedFirst == "2 failed")
        #expect("failed".capitalizedFirst == "Failed")
    }
}

@MainActor
struct OperationTests {
    @Test func titlesAndCancelling() {
        let single = Operation(.archive, names: ["Game"])
        #expect(single.title == "Archiving Game")
        #expect(!single.isBatch)
        let batch = Operation(.check, names: ["A", "B", "C"])
        #expect(batch.title == "Checking 3 archives")
        #expect(!batch.isJournaled)

        batch.canCancel = false
        batch.cancel()
        #expect(!batch.cancelFlag.isSet, "a step that can't stop ignores Cancel")
        batch.canCancel = true
        batch.cancel()
        #expect(batch.cancelFlag.isSet)
        #expect(batch.isCancelling)

        batch.finish()
        #expect(!batch.isRunning)
        batch.finish()  // Finishing twice doesn't end the sleep assertion twice.
    }

    @Test func outcomes() {
        #expect(Operation.Outcome(OperationCancelled()).succeeded == false)
        if case .cancelled = Operation.Outcome(OperationCancelled()) {} else { Issue.record("cancelled maps to .cancelled") }
        if case .failed(let message) = Operation.Outcome(ArchiverError("No space")) { #expect(message == "No space") } else {
            Issue.record("errors map to .failed")
        }
        var damaged = VerifyReport()
        damaged.badParts = ["part-0000"]
        #expect(!Operation.Outcome.verified(damaged).succeeded)
        #expect(Operation.Outcome.verified(VerifyReport()).succeeded)
    }
}
