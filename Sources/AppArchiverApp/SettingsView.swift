import AppArchiverCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var working = false

    var body: some View {
        Form {
            Section {
                ForEach(folders, id: \.self) { folder in
                    folderRow(folder)
                }
                Button("Add Folder…") {
                    if let folder = AppModel.chooseArchiveFolder() { Task { await model.addArchiveFolder(folder) } }
                }
                .help("List the archives in another folder, such as one on an external drive")
            } header: {
                Text("Archive folders")
            } footer: {
                Text("App Archiver lists the archives in these folders, and new archives go to the default one. Removing a folder only stops listing it. Nothing is deleted.")
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if working {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(statusText, systemImage: statusSymbol)
                                .labelStyle(StatusLabelStyle(color: statusColor))
                                .foregroundStyle(.secondary)
                        }
                        helperButtons.disabled(working)
                    }
                } label: {
                    Text("Helper")
                    Text(helperDetail)
                }

                LabeledContent {
                    if hasFullDiskAccess {
                        Label("Allowed", systemImage: "checkmark.circle.fill")
                            .labelStyle(StatusLabelStyle(color: .green))
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Open Settings…") { AppModel.openFullDiskAccessSettings() }
                    }
                } label: {
                    Text("Full Disk Access")
                    Text("Needed to read other apps' data.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .task { await model.updateHelper() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasFullDiskAccess = ProtectedData.processHasFullDiskAccess()
            Task { await model.updateHelper() }
        }
    }

    @State private var hasFullDiskAccess = ProtectedData.processHasFullDiskAccess()

    @ViewBuilder
    private var helperButtons: some View {
        switch model.helper {
        case .notInstalled, .failed:
            Button("Install…") { run { await model.installHelper() } }
        case .needsApproval:
            Button("Open Settings…") { SMAppServiceSettings.open() }
        case .running:
            Button("Remove") { run { await model.removeHelper() } }
        case .notAnswering:
            Button("Check Again") { run { await model.updateHelper() } }
            Button("Remove") { run { await model.removeHelper() } }
        case .checking, .unavailable:
            EmptyView()
        }
    }

    /// The row's second line: what the helper is for, or why it can't be used.
    private var helperDetail: String {
        switch model.helper {
        case .unavailable(let reason): return reason
        case .failed(let reason): return "Couldn't install it: \(reason)"
        default: return "Needed for files that need admin rights."
        }
    }

    /// The default folder first, then the others by name.
    private var folders: [String] {
        [model.defaultFolder] + model.archiveFolders.filter { $0 != model.defaultFolder }
            .sorted { Locations.label(for: $0).localizedStandardCompare(Locations.label(for: $1)) == .orderedAscending }
    }

    private func folderRow(_ folder: String) -> some View {
        let isDefault = folder == model.defaultFolder
        let count = model.archives.filter { $0.folder == folder }.count
        let archives = count == 0 ? "No archives" : count == 1 ? "1 archive" : "\(count) archives"
        return LabeledContent {
            HStack(spacing: 8) {
                if isDefault {
                    Button("Choose…") { chooseDefaultFolder() }
                        .help("Make another folder the default")
                } else {
                    Button("Make Default") { Task { await model.setDefaultFolder(folder) } }
                    Button {
                        Task { await model.removeArchiveFolder(folder) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Stop listing this folder and its archives. Nothing is deleted.")
                }
            }
        } label: {
            Text(Locations.label(for: folder, markUnreachable: true))
                .truncationMode(.middle)
                .help(folder)
            Text(isDefault ? "Default · \(archives)" : archives)
        }
    }

    private func chooseDefaultFolder() {
        guard let folder = AppModel.chooseArchiveFolder(message: "Choose where new archives go", prompt: "Choose",
                                                        startingAt: model.defaultFolder) else { return }
        Task { await model.setDefaultFolder(folder) }
    }

    private func run(_ action: @escaping () async -> Void) {
        working = true
        Task {
            await action()
            working = false
        }
    }

    private var statusText: String {
        switch model.helper {
        case .checking: return "Checking…"
        case .notInstalled: return "Not installed"
        case .needsApproval: return "Needs approval"
        case .running: return "Running"
        case .notAnswering: return "Not answering"
        case .unavailable: return "Unavailable"
        case .failed: return "Not installed"
        }
    }

    private var statusSymbol: String {
        switch model.helper {
        case .running: return "checkmark.circle.fill"
        case .needsApproval, .notAnswering: return "exclamationmark.circle.fill"
        case .failed, .unavailable: return "xmark.circle.fill"
        case .checking, .notInstalled: return "circle.dashed"
        }
    }

    private var statusColor: Color {
        switch model.helper {
        case .running: return .green
        case .needsApproval, .notAnswering: return .orange
        case .failed, .unavailable: return .red
        case .checking, .notInstalled: return .secondary
        }
    }
}

import ServiceManagement

/// A status with a coloured symbol and plain text.
struct StatusLabelStyle: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(color)
            configuration.title
        }
    }
}

enum SMAppServiceSettings {
    static func open() { SMAppService.openSystemSettingsLoginItems() }
}
