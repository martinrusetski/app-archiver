import AppArchiverCore
import AppKit
import SwiftUI

/// Shows what archiving an item involves and asks where to put the archive.
struct ReviewSheet: View {
    let item: Item

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The app's row in the list. Its plan is the one the details panel shows, kept up to date
    /// with the user's choices, so the sheet uses it instead of walking every file again.
    private var row: InstalledItem? { model.installed.first { $0.id == item.path } }
    /// Only a plan that read the app's own files is complete enough to archive with.
    private var plan: Plan? { row?.plan.flatMap { $0.readAppFiles ? $0 : nil } }
    private var planError: String? { row?.planError }
    @State private var destination: String?
    @State private var compression: CompressionChoice = .lzfse
    @State private var deleteOriginals = true
    /// Remembered between archives, here and in the batch sheet.
    @AppStorage("leaveShortcut") private var leaveShortcut = false
    @State private var confirmingDelete = false
    /// Set when the app's signature doesn't match its files, so a restored copy may not open.
    @State private var signatureProblem: String?
    @State private var running: [ProcessCheck.Match] = []

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                DestinationSection(destination: $destination, compression: $compression, neededBytes: plan?.logicalBytes)
                Section {
                    Toggle("Move the originals to the Trash after the archive is verified", isOn: Binding(
                        get: { deleteOriginals && blockedDeletes.isEmpty },
                        set: { deleteOriginals = $0 }
                    ))
                    .disabled(!blockedDeletes.isEmpty)
                    if let plan, Shortcut.canLeave(for: plan) {
                        ShortcutToggle(
                            title: "Leave a shortcut where the app was",
                            isOn: $leaveShortcut, available: deletesOriginals,
                            help: "Keeps \(item.name) in the Dock and Spotlight. Opening it offers to restore \(item.name)."
                        )
                    }
                } footer: {
                    if let reason = blockedDeletes.first {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("App Archiver can't move the originals to the Trash: \(reason)")
                                .foregroundStyle(.secondary)
                            if !model.helper.isRunning, plan?.needsAdmin.isEmpty == false {
                                SettingsLink { Text("Install the Helper…") }.controlSize(.small)
                            }
                        }
                    }
                }
                if let plan, !plan.warnings.isEmpty || !canRead(plan) || helperNeedsAccess(plan) || !running.isEmpty || signatureProblem != nil {
                    problemsSection(plan)
                }
                contentsSection
            }
            .formStyle(.grouped)
        }
        .frame(width: 620, height: 600)
        .toolbar { actions }
        // The list's quick plan skips the app's own files. Complete it, once per plan the refresh makes.
        .task(id: row?.plan?.readAppFiles == false) { await model.readAppFiles(of: item) }
        .task(id: plan?.roots) {
            guard let roots = plan?.roots else { return }
            running = await Task.detached { ProcessCheck.processes(using: roots) }.value
        }
        .onAppear { destination = defaultDestination }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Back from System Settings, perhaps with the helper added.
            if let plan, helperNeedsAccess(plan) { Task { await model.updateHelper() } }
        }
        .task {
            guard item.profile.kind == .appBundle else { return }
            let path = item.path
            let problem = await Task.detached { CodeSignature.problem(at: path) }.value
            signatureProblem = problem
            if problem != nil { deleteOriginals = false }
        }
        .confirmationDialog(
            "Move \(item.name) to the Trash after archiving?",
            isPresented: $confirmingDelete
        ) {
            Button("Archive and Move to Trash", role: .destructive) { start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let plan {
                let kept = plan.roots.count - plan.rootsToDelete.count
                Text("Once the archive is verified, \(counted(plan.rootsToDelete.count, "path")) taking \(Bytes.format(plan.freedBytes)) go to the Trash\(kept > 0 ? ", and \(counted(kept, "shared path")) \(kept == 1 ? "stays" : "stay")" : "").")
            }
        }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: model.icon(forItemAt: item.path, profile: item.profile.id))
                .resizable()
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text("Archive \(item.name)").font(.title2.bold())
                if let plan {
                    Text("\(item.profile.displayName) · \(Bytes.format(plan.allocatedBytes)) on disk · \(plan.files) files")
                        .foregroundStyle(.secondary)
                } else {
                    Text(item.profile.displayName).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(20)
    }

    @ViewBuilder
    private var contentsSection: some View {
        if let plan, planError == nil {
            PathSections(item: item, plan: plan, choices: model.choices(for: item), helperRunning: model.helper.isRunning) { choices in
                Task { await model.setChoices(choices, for: item) }
            }
        } else {
            legacyContentsSection
        }
    }

    private var legacyContentsSection: some View {
        Section {
            if let planError {
                Label(planError, systemImage: "xmark.octagon").foregroundStyle(.red)
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Working out what belongs to \(item.name)").foregroundStyle(.secondary)
                }
            }
        } header: {
            HStack {
                Text("What goes in the archive")
                Spacer()
                Button("Add Folder or File…", action: addPath)
                    .controlSize(.small)
            }
        }
    }

    private func problemsSection(_ plan: Plan) -> some View {
        Section("Check before archiving") {
            if !running.isEmpty {
                Label {
                    Text(item.profile.kind == .directory
                         ? "Quit the programs running in \(item.name) first. \(running.count) process(es) are using it."
                         : "Quit \(item.name) first. Its files are in use by \(running.count) process(es).")
                } icon: {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                }
            }
            if !canRead(plan) {
                Label {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("App Archiver can't read \(counted(plan.unreadable.count, "path")), so it can't archive this item yet.")
                        Text(plan.unreadable.prefix(3).map(PathSections.short).joined(separator: "\n"))
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        if plan.needsFullDiskAccess {
                            Text("Give App Archiver Full Disk Access, then reopen it.")
                                .font(.caption)
                            Button("Open Full Disk Access Settings") { AppModel.openFullDiskAccessSettings() }
                                .controlSize(.small)
                        } else {
                            Text("Only an admin can read them. Install the helper.")
                                .font(.caption)
                            SettingsLink { Text("Install the Helper…") }.controlSize(.small)
                        }
                    }
                } icon: {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                }
            }
            if helperNeedsAccess(plan) {
                Label {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The helper needs Full Disk Access to archive this app.")
                        Text("Drag AppArchiverHelper from the Finder window into the Full Disk Access list.")
                            .font(.caption)
                        HStack {
                            Button("Open Settings") { AppModel.showHelperForFullDiskAccess() }
                            Button("Check Again") { Task { await model.updateHelper() } }
                        }
                        .controlSize(.small)
                    }
                } icon: {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                }
            }
            if let signatureProblem {
                WarningRow(text: signatureProblem, symbol: "xmark.shield.fill", tint: .orange)
            }
            ForEach(plan.warnings, id: \.self) { warning in
                WarningRow(text: warning, symbol: "exclamationmark.triangle.fill", tint: .yellow)
            }
        }
    }

    /// macOS puts these at the bottom of the sheet, with the main action last.
    @ToolbarContentBuilder
    private var actions: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", role: .cancel) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button(deleteOriginals && blockedDeletes.isEmpty ? "Archive and Move to Trash…" : "Archive") {
                if deleteOriginals && blockedDeletes.isEmpty { confirmingDelete = true } else { start() }
            }
            .disabled(!canStart)
        }
    }

    // MARK: Logic

    private var defaultDestination: String? { model.defaultFolder }

    /// Why some originals can't be deleted, for roots that would be deleted.
    private var blockedDeletes: [String] {
        guard let plan else { return [] }
        return plan.deleteBlockers(helperInstalled: model.helper.isRunning).sorted { $0.key < $1.key }.map(\.value)
    }

    /// Files only an admin can read are fine when the helper is running. Privacy-protected ones need Full Disk Access.
    private func canRead(_ plan: Plan) -> Bool {
        plan.unreadable.isEmpty || (!plan.needsFullDiskAccess && model.helper.isRunning)
    }

    /// Only an admin can read some files, so the helper reads them all, and others are somewhere
    /// macOS protects, which the helper can't read without Full Disk Access of its own.
    private func helperNeedsAccess(_ plan: Plan) -> Bool {
        plan.helperReadsProtectedData && model.helper.isRunning && model.helperHasFullDiskAccess == false
    }

    private var canStart: Bool {
        guard let plan, let destination, running.isEmpty, canRead(plan), !helperNeedsAccess(plan) else { return false }
        return DestinationSection.isReachable(destination)
    }

    private func addPath() {
        let choices = model.choices(for: item)
        let new = PathSections.choosePaths(for: item, excluding: choices.extraPaths)
        guard !new.isEmpty else { return }
        var updated = choices
        updated.extraPaths += new
        Task { await model.setChoices(updated, for: item) }
    }

    private var deletesOriginals: Bool { deleteOriginals && blockedDeletes.isEmpty }

    private func start() {
        guard let plan, let destination else { return }
        try? FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        let options = ArchiveOptions(destination: URL(fileURLWithPath: destination), compression: compression,
                                     deleteOriginals: deletesOriginals, leaveShortcut: leaveShortcut && deletesOriginals)
        dismiss()
        model.archive([(plan, options)])
    }
}

/// The shortcut switch, set in under the Trash switch it depends on: a shortcut takes the place
/// of an app that went to the Trash, so with the originals kept it's off and says why.
struct ShortcutToggle: View {
    let title: String
    @Binding var isOn: Bool
    let available: Bool
    let help: String

    var body: some View {
        Toggle(isOn: Binding(get: { isOn && available }, set: { isOn = $0 })) {
            Text(title)
            if !available { Text("Needs the originals moved to the Trash") }
        }
        .disabled(!available)
        .padding(.leading, 20)
        .help(help)
    }
}

/// A warning under "Check before archiving". Its first line shows, and a click on it reveals the
/// rest, so a long warning such as the list of links doesn't push everything else down.
struct WarningRow: View {
    let text: String
    let symbol: String
    let tint: Color
    @State private var expanded = false

    var body: some View {
        let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
        if parts.count > 1 {
            DisclosureGroup(isExpanded: $expanded) {
                Text(parts[1])
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                headline(parts[0])
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation { expanded.toggle() } }
            }
        } else {
            headline(text).textSelection(.enabled)
        }
    }

    private func headline(_ line: String) -> some View {
        Label {
            Text(line)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
    }
}
