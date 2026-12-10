import Foundation
import Testing
@testable import AppArchiverCore

struct ChoicesTests {
    @Test func savedChoicesChangeThePlan() throws {
        let fixture = try NativeFixture()
        defer { fixture.cleanUp() }
        let items = fixture.items()
        let item = items.first { $0.name == "Test App" }!
        let context = DiscoveryContext(engine: fixture.engine, items: items)
        let defaults = try Planner.plan(item, engine: fixture.engine, context: context)
        let byPath = Dictionary(uniqueKeysWithValues: defaults.candidates.map { ($0.path, $0) })
        let cache = byPath["\(fixture.library)/Caches/com.example.TestAppMac"]!
        let prefs = byPath["\(fixture.library)/Preferences/com.example.TestAppMac.plist"]!

        var choices = ItemChoices()
        choices.set(cache, ticked: true)
        choices.set(prefs, ticked: false)
        #expect(choices.ticked == [cache.path] && choices.unticked == [prefs.path])
        // Going back to a default forgets the change.
        choices.set(prefs, ticked: true)
        #expect(choices.unticked.isEmpty)
        choices.set(prefs, ticked: false)

        let extra = "\(fixture.base)/Saves"
        try NativeFixture.write("\(extra)/slot1", Data([1]))
        choices.extraPaths = [extra, "\(fixture.base)/Gone"]

        let plan = try Planner.plan(item, engine: fixture.engine, choices: choices, context: context)
        #expect(plan.roots.contains(cache.path))
        #expect(!plan.roots.contains(prefs.path))
        #expect(plan.roots.contains(extra))
        #expect(plan.warnings.contains { $0.contains("/Gone") }, "a saved path that's gone is a warning, not an error")

        // An explicit selection wins over saved ticks.
        let explicit = try Planner.plan(item, engine: fixture.engine, selection: [], choices: choices, context: context)
        #expect(!explicit.roots.contains(cache.path))

        let store = ChoiceStore(url: URL(fileURLWithPath: "\(fixture.base)/Choices.json"))
        try store.save(choices, for: item)
        #expect(store.choices(for: item) == choices)
        try store.save(ItemChoices(), for: item)
        #expect(store.all().isEmpty, "empty choices aren't kept")
    }
}
