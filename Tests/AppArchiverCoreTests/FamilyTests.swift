import Foundation
import Testing
@testable import AppArchiverCore

extension NativeTests {
    /// A family adds folders named after the app's version and year, shares files between its
    /// apps, leaves the vendor's shared folders alone and keeps other apps off its files.
    @Test func familiesFindWhatTheGenericSearchCant() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let apps = fixture.applications
        let lib = fixture.library
        let system = "\(fixture.base)/SystemLibrary"
        func makeApp(_ path: String, id: String, version: String) throws {
            try NativeFixture.write("\(path)/Contents/MacOS/x", Data([1]))
            try NativeFixture.write("\(path)/Contents/Info.plist", plist: [
                "CFBundleIdentifier": id, "CFBundleExecutable": "x", "CFBundleShortVersionString": version,
            ])
        }
        let folder = "\(apps)/Vendor Paint 2026"
        try makeApp("\(folder)/Vendor Paint 2026.app", id: "com.vendor.paint", version: "27.3.1")
        try makeApp("\(folder)/Vendor Paint 2026 Helper.app", id: "com.vendor.painthelper", version: "27.3.1")
        try NativeFixture.write("\(folder)/Presets/a", Data([1]))
        try makeApp("\(apps)/Vendor Draw.app", id: "com.vendor.draw", version: "5.0")
        for path in ["\(lib)/Preferences/Vendor Paint/27.3/p", "\(lib)/Preferences/Vendor Paint/26.0/p",
                     "\(lib)/Preferences/Vendor Paint 2026 Settings/s", "\(system)/Application Support/Vendor/Paint 2026/x",
                     "\(system)/Application Support/Vendor/Shared/x", "\(lib)/Application Support/Vendor Paint 2026/x"] {
            try NativeFixture.write(path, Data([2]))
        }

        typealias Rule = Family.PathRule
        let family = Family(
            id: "vendor", displayName: "Vendor", bundleIDs: ["com.vendor.*"],
            paths: [Rule(path: "{home}/Library/Group Containers/\(fixture.team).shared")],
            apps: [Family.App(bundleIDs: ["com.vendor.paint", "com.vendor.painthelper"], paths: [
                Rule(path: "{home}/Library/Preferences/Vendor Paint/{major}.*"),
                Rule(path: "{home}/Library/Preferences/Vendor Paint {year} Settings"),
                Rule(path: "{library}/Application Support/Vendor/Paint {year}"),
                Rule(path: "{library}/Application Support/Vendor/Missing {major}"),
            ], warnings: ["Paint warning"])],
            leave: ["{home}/Library/Application Support/Vendor Paint 2026"],
            claims: ["{home}/Library/Group Containers/\(fixture.team).*"],
            warnings: ["Vendor warning"])
        var engine = fixture.engine
        engine.families = [family]
        let items = engine.scan().map { item in
            var item = item
            item.teamIdentifier = fixture.team
            return item
        }
        #expect(!items.contains { $0.name.hasSuffix("Helper") }, "a companion app goes with the app it sits next to")
        let context = DiscoveryContext(engine: engine, items: items)
        let paint = try #require(items.first { $0.name == "Vendor Paint 2026" })
        let plan = try Planner.plan(paint, engine: engine, context: context)
        let byPath = Dictionary(uniqueKeysWithValues: plan.candidates.map { ($0.path, $0) })

        #expect(plan.roots.contains(folder))
        #expect(byPath["\(lib)/Preferences/Vendor Paint/27.3"]?.isConfident == true)
        #expect(byPath["\(lib)/Preferences/Vendor Paint/26.0"] == nil, "another version's settings")
        #expect(byPath["\(lib)/Preferences/Vendor Paint"] == nil, "the guess above a version folder adds nothing")
        #expect(byPath["\(lib)/Preferences/Vendor Paint 2026 Settings"]?.isConfident == true)
        #expect(byPath["\(system)/Application Support/Vendor/Paint 2026"]?.category == .system)
        #expect(byPath["\(lib)/Application Support/Vendor Paint 2026"] == nil, "the family leaves it")
        let shared = "\(lib)/Group Containers/\(fixture.team).shared"
        #expect(byPath[shared]?.isConfident == true)
        #expect(plan.sharedWith[shared] == ["Vendor Draw"])
        #expect(plan.warnings.contains("Vendor warning") && plan.warnings.contains("Paint warning"))

        let testApp = try #require(items.first { $0.name == "Test App" })
        let testPlan = try Planner.plan(testApp, engine: engine, context: context)
        #expect(!testPlan.candidates.contains { $0.path == shared }, "the family claims it")
        #expect(!testPlan.warnings.contains("Vendor warning"))
    }

    @Test func bundledFamiliesLoad() throws {
        let families = try Family.bundled()
        #expect(Set(families.map(\.id)) == ["adobe", "bluestacks", "davinci-resolve", "microsoft-office", "playcover", "steam"])
        let item = Item(name: "Adobe Photoshop 2026", path: "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app",
                        profile: try ProfileEngine.bundledProfiles().first { $0.id == "native" }!,
                        bundleIdentifier: "com.adobe.Photoshop", version: "27.8.0")
        #expect(families.first { $0.id == "adobe" }?.contains(item) == true)
        #expect(PathPattern.year(of: item) == "2026")
    }
}

extension NativeTests {
    /// Only ad hoc signatures are let through: a developer's signature, like Apple's on Calculator, isn't one.
    @Test func developerSignaturesAreNotAdHoc() {
        #expect(!CodeSignature.isAdHoc(at: "/System/Applications/Calculator.app"))
    }

    /// An app signed ad hoc, as wrappers are, opens when restored even after its files changed.
    @Test func changedAdHocAppsAreNotFlagged() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        #expect(CodeSignature.problem(at: app) == nil, "unsigned apps aren't checked")
        // A real executable, so codesign accepts it.
        try FileManager.default.removeItem(atPath: "\(app)/Contents/MacOS/TestApp")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: "\(app)/Contents/MacOS/TestApp")
        try NativeFixture.write("\(app)/Contents/Resources/data.txt", Data("original".utf8))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        #expect(sign.terminationStatus == 0)
        #expect(CodeSignature.problem(at: app) == nil)
        #expect(CodeSignature.isAdHoc(at: app))
        try NativeFixture.write("\(app)/Contents/Resources/data.txt", Data("patched".utf8))
        #expect(CodeSignature.problem(at: app) == nil)
    }
}
