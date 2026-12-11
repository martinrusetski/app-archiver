import AppArchiverCore
import AppKit
import SwiftUI

/// The Status column: when the app was archived, and whether its archive can be used. Table cells
/// get what they show passed in: the table updates cells that already left the window, where the
/// environment's model is gone.
struct RowStatus: View {
    let row: AppRow
    let isDeleting: Bool

    var body: some View {
        if isDeleting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Moving to Trash…").foregroundStyle(.secondary)
            }
        } else if let installed = row.installed {
            HStack(spacing: 6) {
                if let opened = installed.lastOpened {
                    Text(LastOpened.text(opened))
                        .help(opened.formatted(date: .long, time: .shortened))
                } else {
                    Text("Unknown")
                        .foregroundStyle(.tertiary)
                        .help("macOS hasn't recorded when this was opened")
                }
                if let archive = row.newestArchive {
                    Image(systemName: "archivebox")
                        .foregroundStyle(.secondary)
                        .help("Has an archive from \(archive.info.createdAt.formatted(.dateTime.day().month(.abbreviated)))")
                }
            }
            .font(.callout)
        } else if let archive = row.newestArchive {
            let date = archive.info.createdAt.formatted(.dateTime.day().month(.abbreviated))
            if archive.isDamaged {
                badge("Damaged", "xmark.shield.fill", .red)
                    .help("The last check found this archive damaged")
            } else if !archive.isAvailable {
                badge("Drive not connected", "externaldrive.badge.xmark", .secondary)
                    .help("Connect the drive that holds the archive to restore it")
            } else if archive.info.state != .verified {
                badge("Unverified", "exclamationmark.triangle", .orange)
                    .help("The archive wasn't read back and checked. Check it before relying on it.")
            } else {
                badge("Archived \(date)", "archivebox.fill", .green)
                    .help("Not on this Mac. Restore puts it back.")
            }
        }
    }

    private func badge(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label(text, systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(color)
            .font(.callout)
    }
}

/// What can be done with one archive, for the list's context menu and the details panel. The
/// model is passed in, since a menu may be built outside the window's environment.
struct ArchiveMenuItems: View {
    let entry: LibraryEntry
    let model: AppModel

    var body: some View {
        let usable = model.isUsable(entry)
        Button("Restore…") { model.restoreRequest = entry }.disabled(!usable)
        Button("Check") { model.verify([entry]) }.disabled(!usable)
        Button("Show Archive in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
        }
        .disabled(!usable)
        Divider()
        Button("Stop Listing “\(Locations.label(for: entry.folder))”") {
            Task { await model.removeArchiveFolder(entry.folder) }
        }
        .help("Stops showing this folder's archives. Doesn't delete anything.")
        Divider()
        Button("Move Archive to Trash…", role: .destructive) { model.deleteRequest = entry }.disabled(!usable)
    }
}

/// An app's archives in the details panel, newest first.
struct ArchivesSection: View {
    let archives: [LibraryEntry]
    /// The version on this Mac, or nil when the app isn't installed.
    let installedVersion: String?
    let isInstalled: Bool

    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            ForEach(archives) { entry in
                ArchiveRow(entry: entry, installedVersion: installedVersion, isInstalled: isInstalled)
            }
        } header: {
            Text(archives.count == 1 ? "Archive" : "Archives")
        } footer: {
            if archives.count > 1 {
                let older = AppRow.olderArchives(in: archives).filter(model.isUsable)
                HStack {
                    Text("\(archives.count) archives take \(Bytes.format(archives.map(\.info.totals.archiveBytes).reduce(0, +))).")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !older.isEmpty {
                        Button("Move Older to Trash…") { model.tidyRequest = older }
                            .controlSize(.small)
                            .help("Keep the newest intact archive and move \(counted(older.count, "older one")) to the Trash")
                    }
                }
            }
        }
    }
}

private struct ArchiveRow: View {
    let entry: LibraryEntry
    let installedVersion: String?
    let isInstalled: Bool
    @Environment(AppModel.self) private var model

    private var info: ArchiveInfo { entry.info }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(info.createdAt.formatted(date: .abbreviated, time: .shortened))
                Text(Locations.label(for: entry.folder))
                    .truncationMode(.middle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(entry.path)
                Text([Bytes.format(info.totals.archiveBytes), info.item.version.map { "version \($0)" }, checked]
                    .compactMap { $0 }.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let problem {
                    Label(problem.text, systemImage: problem.symbol)
                        .font(.caption)
                        .foregroundStyle(problem.color)
                }
            }
            Spacer(minLength: 4)
            if model.deletingArchives.contains(entry.path) {
                ProgressView().controlSize(.small)
            } else {
                if !isInstalled {
                    Button("Restore…") { model.restoreRequest = entry }
                        .controlSize(.small)
                        .disabled(!model.isUsable(entry))
                }
                Menu {
                    ArchiveMenuItems(entry: entry, model: model)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More for this archive")
            }
        }
    }

    /// When it was last found intact, by a check or when it was made.
    private var checked: String? {
        guard let date = entry.lastIntact else { return nil }
        return "checked \(LastOpened.text(date).lowercased())"
    }

    private var problem: (text: String, symbol: String, color: Color)? {
        if let check = entry.lastCheck, !check.passed {
            return ("Damaged at the last check, \(check.date.formatted(date: .abbreviated, time: .omitted))", "xmark.shield.fill", .red)
        }
        if !entry.isAvailable {
            return ("Drive not connected", "externaldrive.badge.xmark", .secondary)
        }
        if info.state != .verified {
            return ("Not checked yet", "exclamationmark.triangle.fill", .orange)
        }
        if isInstalled, let archived = info.item.version, let installedVersion, archived != installedVersion {
            return ("This Mac has version \(installedVersion). Restoring leaves existing files alone.",
                    "exclamationmark.triangle.fill", .orange)
        }
        return nil
    }
}

/// The details panel for an app that's only in archives.
struct ArchiveInspector: View {
    let row: AppRow
    @Environment(AppModel.self) private var model

    private var newest: LibraryEntry { row.archives[0] }
    private var item: ArchiveInfo.ItemInfo { newest.info.item }
    /// A Mac app, not a Steam game, whose old path is free or holds its shortcut.
    private var canHaveShortcut: Bool {
        Profile.Kind(rawValue: item.kind).map { Shortcut.suits(profile: item.profile, kind: $0, path: item.path) } == true
            && (model.shortcuts[item.path] != nil || !Paths.exists(item.path))
    }

    var body: some View {
        Form {
            InspectorHeader(icon: model.icon(for: newest), title: item.name, subtitle: "Not on this Mac")
            Section("Details") {
                LabeledContent("Kind") { Text(kindName) }
                if let version = item.version {
                    LabeledContent("Version") { Text(version) }
                }
                LabeledContent("Was at") {
                    Text(PathSections.short(item.path))
                        .truncationMode(.middle)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .help(item.path)
                }
                if let id = item.bundleIdentifier {
                    LabeledContent("Bundle ID") { Text(id).textSelection(.enabled) }
                }
                if canHaveShortcut {
                    LabeledContent("Shortcut") {
                        HStack(spacing: 6) {
                            if model.shortcuts[item.path] != nil {
                                Text("Where it was")
                                Button("Remove") { Task { await model.removeShortcut(at: item.path) } }
                                    .controlSize(.small)
                                    .help("Remove the shortcut at \(item.path). The archive stays.")
                            } else {
                                Text("None").foregroundStyle(.secondary)
                                Button("Add") { Task { await model.leaveShortcut(for: newest) } }
                                    .controlSize(.small)
                                    .disabled(!model.isUsable(newest))
                                    .help("Leave a shortcut at \(item.path). Opening it opens App Archiver to restore \(item.name).")
                            }
                        }
                    }
                }
            }
            ArchivesSection(archives: row.archives, installedVersion: nil, isInstalled: false)
            Section {
                ForEach(newest.info.roots, id: \.self) { root in
                    Text(PathSections.short(root))
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .help(root)
                }
            } header: {
                Text("Restore puts back")
            } footer: {
                Text("\(Bytes.format(newest.info.totals.logicalBytes)) from the newest archive.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var kindName: String {
        model.engine.profiles.first { $0.id == item.profile }?.displayName ?? item.profile
    }
}

