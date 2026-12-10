import Foundation

/// What the user changed about an item's paths: found paths ticked or unticked against the
/// defaults, and paths added by hand. Stored as changes, so paths found later still start with
/// their defaults.
public struct ItemChoices: Codable, Sendable, Equatable {
    /// Found paths the user ticked that start unticked, such as caches and guesses.
    public var ticked: Set<String> = []
    /// Found paths the user unticked that start ticked.
    public var unticked: Set<String> = []
    /// Paths the search didn't find, added by the user.
    public var extraPaths: [String] = []

    public init(ticked: Set<String> = [], unticked: Set<String> = [], extraPaths: [String] = []) {
        self.ticked = ticked
        self.unticked = unticked
        self.extraPaths = extraPaths
    }

    public var isEmpty: Bool { ticked.isEmpty && unticked.isEmpty && extraPaths.isEmpty }

    /// Ticks or unticks a found path, remembering only what differs from its default.
    public mutating func set(_ candidate: Candidate, ticked on: Bool) {
        ticked.remove(candidate.path)
        unticked.remove(candidate.path)
        if on != candidate.includedByDefault {
            if on { ticked.insert(candidate.path) } else { unticked.insert(candidate.path) }
        }
    }

    /// The ticked found paths: the defaults with the user's changes.
    func selection(from candidates: [Candidate]) -> Set<String> {
        Set(candidates.filter(\.includedByDefault).map(\.path)).union(ticked).subtracting(unticked)
    }
}

/// Remembers each item's choices, by the item's path.
public struct ChoiceStore: Sendable {
    public let url: URL

    public init(url: URL = SupportDirectory.url.appendingPathComponent("Choices.json")) {
        self.url = url
    }

    public func all() -> [String: ItemChoices] {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: ItemChoices].self, from: data) else { return [:] }
        return stored
    }

    public func choices(for item: Item) -> ItemChoices {
        all()[item.path] ?? ItemChoices()
    }

    /// Saves the item's choices. Empty choices are removed.
    public func save(_ choices: ItemChoices, for item: Item) throws {
        var stored = all()
        stored[item.path] = choices.isEmpty ? nil : choices
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(stored).write(to: url, options: .atomic)
    }
}
