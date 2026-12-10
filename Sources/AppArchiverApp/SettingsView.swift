import AppArchiverCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var working = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Image(systemName: statusSymbol).foregroundStyle(statusColor)
                        Text(statusText)
                    }
                }
                HStack {
                    Spacer()
                    if working { ProgressView().controlSize(.small) }
                    switch model.helper {
                    case .notInstalled, .failed:
                        Button("Install Helper…") { run { await model.installHelper() } }
                    case .needsApproval:
                        Button("Open Login Items Settings") { SMAppServiceSettings.open() }
                        Button("Check Again") { run { await model.updateHelper() } }
                    case .running, .notAnswering:
                        Button("Remove Helper") { run { await model.removeHelper() } }
                        if model.helper == .notAnswering {
                            Button("Check Again") { run { await model.updateHelper() } }
                        }
                    case .checking, .unavailable:
                        EmptyView()
                    }
                }
                .disabled(working)
            } header: {
                Text("Helper")
            } footer: {
                Text("The helper does what needs admin rights: reading files only an admin can read, and moving to the Trash and restoring paths under /Library, such as launch daemons and files apps installed with an installer. macOS asks you to allow it under Login Items & Extensions. It only accepts requests from App Archiver.")
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Default folder") {
                    HStack(spacing: 8) {
                        Text(Locations.label(for: model.defaultFolder, markUnreachable: true))
                            .truncationMode(.middle)
                            .help(model.defaultFolder)
                        Button("Choose…") { chooseDefaultFolder() }
                    }
                }
            } header: {
                Text("Archives")
            } footer: {
                Text("New archives go here. You can pick another folder for each archive when you make it. Any folder works, including one on another drive or one iCloud Drive, Dropbox or Google Drive syncs.")
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Text("App Archiver needs Full Disk Access to read other apps' settings and sandboxed apps' data.")
                    Spacer()
                    Button("Open Settings") { AppModel.openFullDiskAccessSettings() }
                }
            } header: {
                Text("Full Disk Access")
            } footer: {
                Text("If an app has both files only an admin can read and data in a container, the helper reads both, so it needs Full Disk Access too. Add App Archiver.app/Contents/MacOS/AppArchiverHelper with the + button.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .task { await model.updateHelper() }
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
        case .needsApproval: return "Waiting for you to allow it in System Settings"
        case .running: return "Installed and running"
        case .notAnswering: return "Installed, but not answering"
        case .unavailable(let reason): return reason
        case .failed(let reason): return "Couldn't install it: \(reason)"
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

enum SMAppServiceSettings {
    static func open() { SMAppService.openSystemSettingsLoginItems() }
}
