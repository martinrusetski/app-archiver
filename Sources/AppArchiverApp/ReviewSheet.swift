import AppArchiverCore
import AppKit
import SwiftUI

/// Shows what archiving an item involves and asks where to put the archive.
struct ReviewSheet: View {
    let item: Item

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var plan: Plan?
    @State private var planError: String?
    @State private var destination: String?
    @State private var compression: CompressionChoice = .lzfse
    @State private var deleteOriginals = true
    @State private var confirmingDelete = false
    /// Set when the app's signature doesn't match its files, so a restored copy may not open.
    @State private var signatureProblem: String?
    @State private var running: [ProcessCheck.Match] = []

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                contentsSection
                if let plan, !plan.warnings.isEmpty || !canRead(plan) || helperNeedsAccess(plan) || !running.isEmpty || signatureProblem != nil {
                    problemsSection(plan)
                }
                destinationSection
                Section {
                    Toggle("Move the originals to the Trash after the archive is verified", isOn: Binding(
                        get: { deleteOriginals && blockedDeletes.isEmpty },
                        set: { deleteOriginals = $0 }
                    ))
                    .disabled(!blockedDeletes.isEmpty)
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
            }
            .formStyle(.grouped)
        }
        .frame(width: 620, height: 600)
        .toolbar { actions }
        .task(id: model.choices(for: item)) { await loadPlan() }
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
                Text("Once the archive is verified, \(counted(plan.rootsToDelete.count, "path")) taking \(Bytes.format(plan.freedBytes)) go to the Trash, \(kept > 0 ? ", and \(counted(kept, "shared path")) \(kept == 1 ? "stays" : "stay")" : "").")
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
                    Text("Quit \(item.name) first. Its files are in use by \(running.count) process(es).")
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
                Label {
                    Text(signatureProblem).textSelection(.enabled)
                } icon: {
                    Image(systemName: "xmark.shield.fill").foregroundStyle(.orange)
                }
            }
            ForEach(plan.warnings, id: \.self) { warning in
                Label {
                    Text(warning).textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
            }
        }
    }

    private var destinationSection: some View {
        Section {
            LabeledContent("Save to") {
                HStack(spacing: 8) {
                    if let destination {
                        Text(Locations.label(for: destination, markUnreachable: true))
                            .truncationMode(.middle)
                            .help(destination)
                    }
                    Button("Choose…", action: chooseDestination)
                        .help("Save this archive somewhere else. The default folder is set in Settings.")
                }
            }
            Picker("Compression", selection: $compression) {
                Text("Fast (LZFSE)").tag(CompressionChoice.lzfse)
                Text("Smaller, much slower (LZMA)").tag(CompressionChoice.lzma)
            }
        } footer: {
            if let destination, let plan {
                destinationNote(destination, plan: plan)
            }
        }
    }

    @ViewBuilder
    private func destinationNote(_ folder: String, plan: Plan) -> some View {
        if !Self.isReachable(folder) {
            Text("This folder isn't reachable. Connect its drive or choose another folder.").foregroundStyle(.red)
        } else if let free = DiskSpace.free(at: FileManager.default.fileExists(atPath: folder) ? folder : (folder as NSString).deletingLastPathComponent) {
            if free < plan.logicalBytes {
                Text("\(Bytes.format(free)) free. The archive is usually smaller than \(Bytes.format(plan.logicalBytes)), but it might not fit.")
                    .foregroundStyle(.orange)
            } else {
                Text("\(Bytes.format(free)) free on \(DiskSpace.volumeName(at: folder) ?? "this volume").")
                    .foregroundStyle(.secondary)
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

    /// The folder exists, or App Archiver can make it because the folder it goes in exists.
    static func isReachable(_ folder: String) -> Bool {
        FileManager.default.fileExists(atPath: folder)
            || FileManager.default.fileExists(atPath: (folder as NSString).deletingLastPathComponent)
    }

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
        return Self.isReachable(destination)
    }

    private func loadPlan() async {
        do {
            let newPlan = try await model.plan(item)
            plan = newPlan
            planError = nil
            running = ProcessCheck.processes(using: newPlan.roots)
        } catch {
            planError = "\(error)"
        }
    }

    private func addPath() {
        let choices = model.choices(for: item)
        let new = PathSections.choosePaths(for: item, excluding: choices.extraPaths)
        guard !new.isEmpty else { return }
        var updated = choices
        updated.extraPaths += new
        Task { await model.setChoices(updated, for: item) }
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where to save the archive, such as a folder on an external drive"
        if let destination { panel.directoryURL = URL(fileURLWithPath: destination) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destination = url.path
    }

    private func start() {
        guard let plan, let destination else { return }
        try? FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
        let options = ArchiveOptions(destination: URL(fileURLWithPath: destination), compression: compression,
                                     deleteOriginals: deleteOriginals && blockedDeletes.isEmpty)
        dismiss()
        model.archive([plan], options: options)
    }
}
