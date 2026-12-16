import AppArchiverCore
import SwiftUI

@main
struct AppArchiverApp: App {
    @State private var model = AppModel()
    private let updates = Updates.shared
    @AppStorage("filter") private var filter: ListFilter = .all

    var body: some Scene {
        Window("App Archiver", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 820, minHeight: 480)
                .task {
                    model.checkRecovery()
                    await model.updateHelper()
                    await model.refresh()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    // The user may have just allowed the helper in System Settings.
                    if !model.helper.isRunning { Task { await model.updateHelper() } }
                }
                .onOpenURL { url in
                    Task { await model.open(url) }
                }
        }
        .defaultSize(width: 1040, height: 680)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About App Archiver") { AppLinks.showAbout() }
                CheckForUpdatesButton()
            }
            CommandGroup(replacing: .help) {
                Link("App Archiver Help", destination: AppLinks.help)
            }
            CommandGroup(after: .newItem) {
                Button("Refresh") { Task { await model.refresh() } }
                    .keyboardShortcut("r")
                    .disabled(model.isRefreshing)
                Divider()
                Button("Check All Archives…") { model.isConfirmingCheckAll = true }
                    .disabled(model.checkableArchives.isEmpty || model.operation != nil)
                Button("Move Older Archives to Trash…") { model.tidyRequest = model.olderArchives }
                    .disabled(model.olderArchives.isEmpty || model.operation != nil)
            }
            CommandGroup(before: .toolbar) {
                ForEach(Array(ListFilter.allCases.enumerated()), id: \.element) { index, item in
                    Button(item.rawValue) { filter = item }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
                Divider()
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("filter") private var filter: ListFilter = .all
    @State private var recoveryError: String?

    var body: some View {
        LibraryView()
        // A line along the bottom of the toolbar, across the list and the details panel.
        .overlay(alignment: .top) { Divider() }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $filter) {
                    ForEach(ListFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("Show every app, only the ones on this Mac, or only archived ones (⌘1, ⌘2, ⌘3)")
            }
            ToolbarItem(placement: .primaryAction) {
                if model.isRefreshing {
                    RefreshStatus()
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isRefreshing)
                .help("Look for items and archives again. App Archiver also does this when apps are added or removed.")
            }
        }
        .sheet(item: Binding(get: { model.operation }, set: { model.operation = $0 })) { operation in
            OperationSheet(operation: operation)
        }
        .alert("Finish an interrupted operation?", isPresented: Binding(
            get: { !model.pendingRecovery.isEmpty && model.operation == nil },
            set: { _ in }
        ), presenting: model.pendingRecovery.first) { entry in
            Button("Finish Now") {
                Task { recoveryError = await model.recover(entry) }
            }
            Button("Later", role: .cancel) { model.pendingRecovery.removeFirst() }
        } message: { entry in
            Text(Recovery.describe(entry))
        }
        .alert("Couldn't finish the operation", isPresented: Binding(
            get: { recoveryError != nil }, set: { if !$0 { recoveryError = nil } }
        )) {
            Button("OK") { recoveryError = nil }
        } message: {
            Text(recoveryError ?? "")
        }
        .overlay {
            if let error = model.startupError {
                ContentUnavailableView("App Archiver can't start", systemImage: "exclamationmark.triangle", description: Text(error))
                    .background(.background)
            }
        }
    }
}

/// "1 archive", "4 archives".
func counted(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)\(count == 1 ? "" : "s")"
}

/// A spinner and how far the refresh is, in the toolbar while one runs.
struct RefreshStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .help("App Archiver is looking for changes: apps added or removed, and how much space each takes now.")
    }

    private var text: String {
        guard let progress = model.refreshProgress else { return "Looking for apps…" }
        return "Checking \(progress.checked) of \(progress.total)"
    }
}
