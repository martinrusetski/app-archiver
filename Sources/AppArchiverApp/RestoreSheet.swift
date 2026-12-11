import AppArchiverCore
import SwiftUI

struct RestoreSheet: View {
    let entry: LibraryEntry

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var skipExisting = false

    private var shared: Set<String> { Set(entry.info.sharedRoots ?? []) }
    /// Existing paths that block a full restore. Shared paths that exist stay as they are.
    private var existing: [String] { entry.info.roots.filter { Paths.exists($0) && !shared.contains($0) && !isShortcut($0) } }
    private var missing: [String] { entry.info.roots.filter { !Paths.exists($0) || isShortcut($0) } }
    /// A shortcut App Archiver left there, which the restore replaces.
    private func isShortcut(_ root: String) -> Bool { model.shortcuts[root] != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: model.icon(for: entry))
                    .resizable()
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Restore \(entry.info.item.name)").font(.title2.bold())
                    Text("Archived \(entry.info.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(Bytes.format(entry.info.totals.logicalBytes)) of files")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            Form {
                Section("Puts back") {
                    ForEach(entry.info.roots, id: \.self) { root in
                        HStack {
                            let blocks = existing.contains(root)
                            Image(systemName: blocks ? "exclamationmark.triangle.fill" : "arrow.uturn.backward.circle")
                                .foregroundStyle(blocks ? Color.yellow : Color.secondary)
                            Text((root as NSString).abbreviatingWithTildeInPath).truncationMode(.middle).lineLimit(1).help(root)
                            Spacer()
                            if blocks {
                                Text("Already exists").foregroundStyle(.secondary)
                            } else if isShortcut(root) {
                                Text("Replaces the shortcut").foregroundStyle(.secondary)
                            } else if shared.contains(root), Paths.exists(root) {
                                Text("Shared, kept as is").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !existing.isEmpty {
                    Section {
                        Toggle("Restore only what's missing", isOn: $skipExisting)
                            .disabled(missing.isEmpty)
                    } footer: {
                        Text(missing.isEmpty
                             ? "Everything is already on this Mac. Move the installed copy to the Trash to restore over it."
                             : "Existing files are never overwritten.")
                            .foregroundStyle(.secondary)
                    }
                }
                if needsHelper {
                    Section {
                        Label("Some files need the helper to put back.",
                              systemImage: "lock.shield")
                            .foregroundStyle(.orange)
                        HStack {
                            Spacer()
                            SettingsLink { Text("Install the Helper…") }
                        }
                    }
                }
                if entry.isDamaged {
                    Section {
                        Label("The last check found this archive damaged. A restore stops at the first damaged part.", systemImage: "xmark.shield.fill")
                            .foregroundStyle(.red)
                    }
                }
                if entry.info.state != .verified {
                    Section {
                        Label("This archive was never verified. Check it before restoring.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    LabeledContent("Needs", value: Bytes.format(entry.info.totals.allocatedBytes + downloadSpace))
                    if let free = DiskSpace.free(at: "/") {
                        LabeledContent("Free on this Mac", value: Bytes.format(free))
                    }
                } header: {
                    Text("Space")
                } footer: {
                    if downloadSpace > 0 {
                        Text("Includes \(Bytes.format(downloadSpace)) to download, removed again afterwards.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560, height: 480)
        // macOS puts these at the bottom of the sheet, with the main action last.
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Restore") {
                    dismiss()
                    model.restore(entry, skipExisting: skipExisting)
                }
                .disabled(!canRestore)
            }
        }
    }

    private var downloadSpace: Int64 {
        ArchivePackage(url: URL(fileURLWithPath: entry.path)).downloadSpaceNeeded(entry.info)
    }

    private var needsHelper: Bool {
        !(entry.info.adminRoots ?? []).isEmpty && !model.helper.isRunning
    }

    private var canRestore: Bool {
        guard entry.isAvailable, entry.info.state == .verified, !missing.isEmpty, !needsHelper else { return false }
        return existing.isEmpty || skipExisting
    }
}
