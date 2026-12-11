import AppArchiverCore
import AppKit
import SwiftUI

/// The paths found for an item, with ticks, sizes and the paths the user added. The inspector and
/// the review sheet both show them, and both save changes as the item's choices.
struct PathSections: View {
    let item: Item
    let plan: Plan
    let choices: ItemChoices
    let helperRunning: Bool
    let change: (ItemChoices) -> Void

    var body: some View {
        // One list, in order: the item, its settings and data, caches, system files, then what
        // the user added. A note under a path says what it is when that matters.
        let order = Candidate.Category.allCases
        let candidates = plan.candidates.sorted {
            (order.firstIndex(of: $0.category)!, $0.path) < (order.firstIndex(of: $1.category)!, $1.path)
        }
        let empty = Self.foldedEmptyFolders(candidates, in: plan)
        Section {
            ForEach(candidates.filter { c in !empty.contains { $0.path == c.path } }, id: \.path) { candidateRow($0) }
            if !empty.isEmpty { emptyFolderGroup(empty) }
            ForEach(choices.extraPaths, id: \.self) { path in
                row {
                    Text(Self.short(path)).truncationMode(.middle).lineLimit(1).help(path)
                    Text("Added by you").font(.caption).foregroundStyle(.secondary)
                } size: {
                    sizeLabel(path)
                } control: {
                    Button {
                        var new = choices
                        new.extraPaths.removeAll { $0 == path }
                        change(new)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Don't archive this path")
                }
            }
        } header: {
            HStack {
                Text("What goes in the archive")
                Spacer()
                Button("Add…") { addPaths() }
                    .controlSize(.small)
                    .help("Add a folder or file the search didn't find, such as saves kept somewhere else")
            }
        } footer: {
            Text("Switched-off paths stay as they are and aren't archived.")
                .foregroundStyle(.secondary)
        }
    }

    /// A path row: the path and a note on the left, then its size and its switch or button in
    /// fixed columns on the right, so they line up from row to row whatever the path's length.
    private func row<Label: View, Size: View, Control: View>(
        @ViewBuilder _ label: () -> Label,
        @ViewBuilder size: () -> Size,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) { label() }
                .frame(maxWidth: .infinity, alignment: .leading)
            size()
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 76, alignment: .trailing)
            control()
                .frame(width: 40, alignment: .trailing)
        }
    }

    private func candidateRow(_ candidate: Candidate) -> some View {
        let required = plan.requiredRoots.contains(candidate.path)
        return row {
            Text(Self.short(candidate.path)).truncationMode(.middle).lineLimit(1)
            if let note = note(for: candidate, required: required) {
                Text(note.text)
                    .font(.caption)
                    .foregroundStyle(note.isGuess ? Color.orange : Color.secondary)
            }
        } size: {
            sizeLabel(candidate.path)
        } control: {
            Toggle(Self.short(candidate.path), isOn: Binding(
                get: { plan.roots.contains(candidate.path) },
                set: { on in
                    var new = choices
                    new.set(candidate, ticked: on)
                    change(new)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(required || !candidate.isSelectable)
        }
        .help("\(candidate.path)\n\(candidate.reason)")
    }

    /// What the path is, when that matters: a guess, a path other apps share, a cache, or a system file.
    private func note(for candidate: Candidate, required: Bool) -> (text: String, isGuess: Bool)? {
        if let others = plan.sharedWith[candidate.path] {
            return ("Also used by \(others.joined(separator: ", ")). Archived, but stays.", false)
        }
        if !required && !candidate.isConfident {
            // Once ticked, drop the advice to tick it.
            let ticked = plan.roots.contains(candidate.path)
            let reason = ticked ? candidate.reason.components(separatedBy: " Tick it").first ?? candidate.reason : candidate.reason
            return (reason, !ticked)
        }
        switch candidate.category {
        case .caches: return ("Cache or log. The app makes it again.", false)
        case .system: return (helperRunning ? "System file" : "System file. Needs the helper: install it in Settings, or switch this off.", false)
        case .app, .data: return nil
        }
    }

    /// Empty folders the user can untick, when there are several. They're shown as one row.
    static func foldedEmptyFolders(_ candidates: [Candidate], in plan: Plan) -> [Candidate] {
        let empty = candidates.filter {
            plan.emptyFolders.contains($0.path) && $0.isSelectable && !plan.requiredRoots.contains($0.path)
        }
        return empty.count >= 2 ? empty : []
    }

    private func emptyFolderGroup(_ folders: [Candidate]) -> some View {
        DisclosureGroup {
            ForEach(folders, id: \.path) { candidateRow($0) }
        } label: {
            row {
                Text("\(folders.count) empty folders")
            } size: {
                Text("Empty").foregroundStyle(.secondary)
            } control: {
                Toggle("\(folders.count) empty folders", isOn: Binding(
                    get: { folders.allSatisfy { plan.roots.contains($0.path) } },
                    set: { on in
                        var new = choices
                        for folder in folders { new.set(folder, ticked: on) }
                        change(new)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }
            .help(folders.map { Self.short($0.path) }.joined(separator: "\n"))
        }
    }

    @ViewBuilder
    private func sizeLabel(_ path: String) -> some View {
        if let folder = plan.unlistedFolders[path] {
            Text(folder == path ? "Can't read" : "At least \(Bytes.format(plan.sizes[path] ?? 0))")
                .foregroundStyle(.orange)
                .monospacedDigit()
                .help("App Archiver can't read \(Self.short(folder)), so it doesn't know the size. If another app's data is in it, give App Archiver Full Disk Access in System Settings > Privacy & Security > Full Disk Access.")
        } else if plan.emptyFolders.contains(path) {
            Text("Empty").foregroundStyle(.secondary)
        } else {
            Text(Bytes.format(plan.sizes[path] ?? 0)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    @ViewBuilder
    private func addPaths() {
        let new = Self.choosePaths(for: item, excluding: choices.extraPaths)
        guard !new.isEmpty else { return }
        var updated = choices
        updated.extraPaths += new
        change(updated)
    }

    /// Asks for folders or files to archive with the item.
    static func choosePaths(for item: Item, excluding existing: [String]) -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.message = "Choose folders or files to archive with \(item.name)"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.map(\.path).filter { !existing.contains($0) }
    }

    static func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}
