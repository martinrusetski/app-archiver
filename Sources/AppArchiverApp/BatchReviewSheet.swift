import AppArchiverCore
import AppKit
import SwiftUI

/// Reviews several apps at once and archives them one after another. Each app uses the paths
/// saved for it, or the defaults. Apps that can't be archived right now are listed with why, and
/// left out.
struct BatchReviewSheet: View {
    let items: [InstalledItem]

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [Entry] = []
    @State private var destination: String?
    @State private var compression: CompressionChoice = .lzfse
    @State private var deleteOriginals = true
    @AppStorage("leaveShortcut") private var leaveShortcut = false
    @State private var confirmingDelete = false

    struct Entry: Identifiable {
        let item: Item
        var plan: Plan?
        var planError: String?
        var running: [ProcessCheck.Match] = []
        var signatureProblem: String?
        var isChecked = false
        var included = true
        var id: String { item.path }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                Section("Apps") {
                    ForEach($entries) { $entry in
                        EntryRow(entry: $entry, problem: problem(entry), keptBecause: deleteOriginals ? keepsOriginals(entry) : nil,
                                 icon: model.icon(forItemAt: entry.item.path, profile: entry.item.profile.id))
                    }
                }
                DestinationSection(destination: $destination, compression: $compression, neededBytes: totalLogical)
                Section {
                    Toggle("Move the originals to the Trash after each archive is verified", isOn: $deleteOriginals)
                    if ready.contains(where: { $0.plan.map(Shortcut.canLeave) == true }) {
                        Toggle("Leave a shortcut where each app was", isOn: Binding(
                            get: { leaveShortcut && deleteOriginals },
                            set: { leaveShortcut = $0 }
                        ))
                        .disabled(!deleteOriginals)
                        .help("A small app with the app's name and icon, so the Dock, Launchpad and Spotlight still find it. Opening it opens App Archiver to restore the app. Steam games don't get one.")
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 620, height: 600)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(startTitle) {
                    if deletingCount > 0 { confirmingDelete = true } else { start() }
                }
                .disabled(!canStart)
            }
        }
        .onAppear {
            destination = model.defaultFolder
            entries = items.map { Entry(item: $0.item) }
        }
        .task { await check() }
        .confirmationDialog("Move \(counted(deletingCount, "app")) to the Trash after archiving?", isPresented: $confirmingDelete) {
            Button("Archive and Move to Trash", role: .destructive) { start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            let kept = ready.count - deletingCount
            Text("Once each archive is verified, its originals go to the Trash, freeing about \(Bytes.format(freedBytes)).\(kept > 0 ? " \(counted(kept, "app")) \(kept == 1 ? "keeps its" : "keep their") originals." : "")")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "archivebox")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text("Archive \(counted(items.count, "App"))").font(.title2.bold())
                Text(headerNote).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(20)
    }

    // MARK: Logic

    /// Works out each app's plan, a few at a time, and checks whether it's open.
    private func check() async {
        await withTaskGroup(of: (Int, Entry).self) { group in
            var next = 0
            func startNext() {
                guard next < entries.count else { return }
                let index = next
                var entry = entries[index]
                next += 1
                group.addTask {
                    do {
                        let plan = try await model.plan(entry.item)
                        entry.plan = plan
                        let item = entry.item
                        let (running, signature) = await Task.detached {
                            (ProcessCheck.processes(using: plan.roots),
                             item.profile.kind == .appBundle ? CodeSignature.problem(at: item.path) : nil)
                        }.value
                        entry.running = running
                        entry.signatureProblem = signature
                    } catch {
                        entry.planError = "\(error)"
                    }
                    entry.isChecked = true
                    return (index, entry)
                }
            }
            for _ in 0..<3 { startNext() }
            for await (index, entry) in group {
                var entry = entry
                entry.included = problem(entry) == nil
                entries[index] = entry
                startNext()
            }
        }
    }

    /// Why the app can't be archived right now.
    private func problem(_ entry: Entry) -> String? {
        if let error = entry.planError { return error }
        guard let plan = entry.plan else { return nil }
        if !entry.running.isEmpty { return "Quit it first. Its files are in use." }
        if !plan.unreadable.isEmpty && (plan.needsFullDiskAccess || !model.helper.isRunning) {
            return plan.needsFullDiskAccess ? "App Archiver needs Full Disk Access to read it." : "Only an admin can read some files. Install the helper."
        }
        if plan.helperReadsProtectedData && model.helper.isRunning && model.helperHasFullDiskAccess == false {
            return "The helper needs Full Disk Access to archive it."
        }
        return nil
    }

    /// Why the app's originals stay after archiving, even with moving them to the Trash on.
    private func keepsOriginals(_ entry: Entry) -> String? {
        guard let plan = entry.plan else { return nil }
        if let blocker = plan.deleteBlockers(helperInstalled: model.helper.isRunning).sorted(by: { $0.key < $1.key }).first {
            return blocker.value
        }
        if entry.signatureProblem != nil { return "Its signature doesn't match its files, so a restored copy may not open." }
        return nil
    }

    private var ready: [Entry] {
        entries.filter { $0.included && $0.plan != nil && problem($0) == nil }
    }

    private var deletingCount: Int {
        deleteOriginals ? ready.filter { keepsOriginals($0) == nil }.count : 0
    }

    private var freedBytes: Int64 {
        ready.filter { keepsOriginals($0) == nil }.compactMap(\.plan).map(\.freedBytes).reduce(0, +)
    }

    private var totalLogical: Int64? {
        entries.contains { !$0.isChecked } ? nil : ready.compactMap(\.plan).map(\.logicalBytes).reduce(0, +)
    }

    private var headerNote: String {
        if entries.contains(where: { !$0.isChecked }) { return "Checking what belongs to each app" }
        if ready.isEmpty { return "None of them can be archived right now." }
        let bytes = ready.compactMap(\.plan).map(\.allocatedBytes).reduce(0, +)
        return "\(counted(ready.count, "app")) ready · \(Bytes.format(bytes)) on disk"
    }

    private var startTitle: String {
        if ready.isEmpty { return "Archive" }
        let count = counted(ready.count, "App")
        return deletingCount > 0 ? "Archive \(count) and Move to Trash…" : "Archive \(count)"
    }

    private var canStart: Bool {
        guard !ready.isEmpty, !entries.contains(where: { !$0.isChecked }), let destination else { return false }
        return DestinationSection.isReachable(destination)
    }

    private func start() {
        guard let destination else { return }
        try? FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        let folder = URL(fileURLWithPath: destination)
        let jobs = ready.compactMap { entry -> (plan: Plan, options: ArchiveOptions)? in
            guard let plan = entry.plan else { return nil }
            let delete = deleteOriginals && keepsOriginals(entry) == nil
            return (plan, ArchiveOptions(destination: folder, compression: compression, deleteOriginals: delete,
                                         leaveShortcut: delete && leaveShortcut))
        }
        dismiss()
        model.archive(jobs)
    }
}

/// One app in the batch: whether it's included, its size, and what stops it or keeps its originals.
private struct EntryRow: View {
    @Binding var entry: BatchReviewSheet.Entry
    let problem: String?
    let keptBecause: String?
    let icon: NSImage

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: $entry.included)
                .labelsHidden()
                .disabled(problem != nil || !entry.isChecked)
            Image(nsImage: icon).resizable().frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.item.name)
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.red).lineLimit(2).help(problem)
                } else if entry.included, let keptBecause {
                    Text("Originals stay: \(keptBecause)").font(.caption).foregroundStyle(.secondary).lineLimit(2).help(keptBecause)
                }
            }
            Spacer()
            if !entry.isChecked {
                ProgressView().controlSize(.small)
            } else if let plan = entry.plan {
                Text(Bytes.format(plan.allocatedBytes)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
}

/// The details panel when several rows are selected.
struct SelectionSummary: View {
    let rows: [AppRow]
    let archive: () -> Void

    var body: some View {
        let installed = rows.compactMap(\.installed)
        VStack(spacing: 10) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("\(counted(rows.count, "App")) Selected").font(.title3.bold())
            Group {
                if !installed.isEmpty {
                    Text("\(Bytes.format(installed.map(\.currentSize).reduce(0, +))) on this Mac")
                }
                if installed.count < rows.count {
                    let archived = rows.count - installed.count
                    Text("\(archived) only in archives")
                }
            }
            .foregroundStyle(.secondary)
            Button("Archive \(counted(installed.count, "App"))…", action: archive)
                .disabled(installed.isEmpty)
                .padding(.top, 4)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
