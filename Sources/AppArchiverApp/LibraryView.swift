import AppArchiverCore
import AppKit
import SwiftUI

/// Which rows the list shows, picked with the control in the middle of the toolbar.
enum ListFilter: String, Hashable, CaseIterable {
    case all = "All"
    case onThisMac = "On This Mac"
    case archived = "Archived"

    func includes(_ row: AppRow) -> Bool {
        switch self {
        case .all: true
        case .onThisMac: row.isInstalled
        case .archived: !row.archives.isEmpty
        }
    }
}

/// Every app in one list: the ones on this Mac and the ones in archives, with an app's archives
/// in its own row.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("filter") private var filter: ListFilter = .all
    @State private var search = ""
    @State private var searching = false
    @AppStorage("showInspector") private var showInspector = true
    @AppStorage("inspectorWidth") private var inspectorWidth = 340.0

    private var allRows: [AppRow] { AppRow.make(installed: model.installed, archives: model.archives) }

    private var rows: [AppRow] {
        allRows
            .filter { filter.includes($0) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
            // By name within equal sizes, so apps that are only archived keep a steady order.
            .sorted(using: model.sortOrder + [KeyPathComparator(\AppRow.name)])
    }

    /// The selected rows the list shows, in its order.
    private var selectedRows: [AppRow] { rows.filter { model.selection.contains($0.id) } }

    /// The selected row, when only one is selected.
    private var selectedRow: AppRow? {
        let selected = selectedRows
        return selected.count == 1 ? selected[0] : nil
    }

    var body: some View {
        // The details panel is drawn here instead of with the system inspector. The system
        // inspector splits the toolbar in two, which moves the filter off center.
        HStack(spacing: 0) {
            content
                .safeAreaInset(edge: .top, spacing: 0) {
                    if model.needsFullDiskAccess { fullDiskAccessBanner }
                }
                .frame(minWidth: 400, maxWidth: .infinity)
            if showInspector {
                HStack(spacing: 0) {
                    InspectorDivider(width: $inspectorWidth)
                    inspector
                        .frame(width: inspectorWidth)
                }
                .frame(maxHeight: .infinity)
                // The shade the system inspector uses, a little lighter than the list. It runs up
                // behind the toolbar, under the divider too, so the toolbar strip has no seam.
                .background(Color(nsColor: .underPageBackgroundColor))
                .transition(.move(edge: .trailing))
            }
        }
        .animation(.default, value: showInspector)
        .navigationTitle("App Archiver")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                mainAction
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.trailing")
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .help(showInspector ? "Hide the inspector" : "Show the inspector")
            }
            ToolbarItem(placement: .primaryAction) {
                ToolbarSearch(text: $search, isShown: $searching)
            }
        }
        .sheet(item: Bindable(model).archiveRequest) { row in
            ReviewSheet(item: row.item)
        }
        .sheet(item: Bindable(model).batchArchiveRequest) { request in
            BatchReviewSheet(items: request.items)
        }
        .sheet(item: Bindable(model).restoreRequest) { entry in
            RestoreSheet(entry: entry)
        }
        .confirmationDialog(
            "Move the archive of \(model.deleteRequest?.info.item.name ?? "") to the Trash?",
            isPresented: Binding(get: { model.deleteRequest != nil }, set: { if !$0 { model.deleteRequest = nil } }),
            presenting: model.deleteRequest
        ) { entry in
            Button("Move to Trash", role: .destructive) {
                Task { model.alertMessage = await model.deleteArchive(entry) }
            }
        } message: { entry in
            Text(entry.isInstalled
                 ? "The installed copy stays. Empty the Trash to free \(Bytes.format(entry.info.totals.archiveBytes))."
                 : "\(entry.info.item.name) isn't installed, so this archive is the only copy. It stays in the Trash until you empty it.\(model.removesShortcut(entry) ? " Its shortcut is removed." : "")")
        }
        .confirmationDialog(
            "Move \(counted(model.tidyRequest?.count ?? 0, "older archive")) to the Trash?",
            isPresented: Binding(get: { model.tidyRequest != nil }, set: { if !$0 { model.tidyRequest = nil } }),
            presenting: model.tidyRequest
        ) { entries in
            Button("Move to Trash", role: .destructive) {
                Task { model.alertMessage = await model.trashArchives(entries) }
            }
        } message: { entries in
            let apps = Set(entries.map(\.info.item.path)).count
            Text("\(apps == 1 ? "The app keeps its" : "Each of the \(apps) apps keeps its") newest intact archive. Empty the Trash to free \(Bytes.format(entries.map(\.info.totals.archiveBytes).reduce(0, +))).")
        }
        .alert("Check \(counted(model.checkableArchives.count, "archive"))?", isPresented: Bindable(model).isConfirmingCheckAll) {
            Button("Check") { model.verify(model.checkableArchives) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each archive is read back and every part and file is checked. Archives in synced folders are downloaded for the check and removed again afterwards.")
        }
        .alert("App Archiver can't find this app's archive", isPresented: Binding(
            get: { model.orphanedShortcut != nil }, set: { if !$0 { model.orphanedShortcut = nil } }
        ), presenting: model.orphanedShortcut) { path in
            Button("Remove Shortcut", role: .destructive) { Task { await model.removeShortcut(at: path) } }
            Button("Keep", role: .cancel) {}
        } message: { path in
            Text("The shortcut at \(PathSections.short(path)) points at an archive that was moved, deleted or is on a drive that isn't connected. If it moved, add its folder in Settings and open the shortcut again.")
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("OK") { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }

    /// Archive for an app on this Mac, Restore for one that's only archived.
    @ViewBuilder
    private var mainAction: some View {
        let selected = selectedRows
        if selected.count > 1 {
            let installed = selected.compactMap(\.installed)
            Button {
                archive(installed)
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .disabled(installed.isEmpty)
            .help("Review and archive the \(counted(installed.count, "selected app"))")
        } else if let row = selectedRow, !row.isInstalled, let archive = row.newestArchive {
            Button {
                model.restoreRequest = archive
            } label: {
                Label("Restore", systemImage: "arrow.uturn.backward")
            }
            .disabled(!model.isUsable(archive))
            .help("Put \(row.name) back from its archive")
        } else {
            Button {
                model.archiveRequest = selectedRow?.installed
            } label: {
                Label("Archive", systemImage: "archivebox")
            }
            .disabled(selectedRow?.installed == nil)
            .help("Review and archive the selected app")
        }
    }

    /// One app opens the review sheet for it, several open the batch review sheet.
    private func archive(_ items: [InstalledItem]) {
        if items.count == 1 {
            model.archiveRequest = items[0]
        } else if !items.isEmpty {
            model.batchArchiveRequest = BatchRequest(items: items)
        }
    }

    @ViewBuilder
    private var inspector: some View {
        if selectedRows.count > 1 {
            SelectionSummary(rows: selectedRows) { archive(selectedRows.compactMap(\.installed)) }
        } else if let row = selectedRow {
            if let installed = row.installed {
                ItemInspector(row: installed, archives: row.archives)
                    .id(row.id)
            } else {
                ArchiveInspector(row: row)
                    .id(row.id)
            }
        } else {
            ContentUnavailableView("No Selection", systemImage: "sidebar.trailing")
        }
    }

    @ViewBuilder
    private var content: some View {
        if !rows.isEmpty {
            table
        } else if model.installed.isEmpty, model.isRefreshing {
            ProgressView("Looking for apps and games")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if filter == .archived {
            ContentUnavailableView {
                Label("No archives yet", systemImage: "archivebox")
            } description: {
                Text("Archived apps appear here.")
            } actions: {
                Button("Add Folder…") {
                    if let folder = AppModel.chooseArchiveFolder() { Task { await model.addArchiveFolder(folder) } }
                }
            }
        } else {
            ContentUnavailableView(
                "Nothing to archive",
                systemImage: "internaldrive",
                description: Text("No apps, wrappers or bottles found.")
            )
        }
    }

    private var fullDiskAccessBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield").font(.title3).foregroundStyle(.orange)
            // No fixedSize here: asked for its minimum size, a fixed-height text reports one word per
            // line, and that became the window's minimum height.
            Text("Some apps can't be archived without Full Disk Access.")
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Open Settings") { AppModel.openFullDiskAccessSettings() }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .background(.orange.opacity(0.12))
    }

    private var subtitle: String {
        let rows = rows
        let onDisk = rows.compactMap(\.installed).map(\.currentSize).reduce(0, +)
        let archived = rows.compactMap(\.newestArchive).map(\.info.totals.archiveBytes).reduce(0, +)
        var parts = [counted(rows.count, "item")]
        if onDisk > 0 { parts.append("\(Bytes.format(onDisk)) on disk") }
        if archived > 0 { parts.append("\(Bytes.format(archived)) archived") }
        if model.isRefreshing { parts.append("checking for changes") }
        return parts.joined(separator: ", ")
    }

    private var table: some View {
        Table(rows, selection: Bindable(model).selection, sortOrder: Bindable(model).sortOrder) {
            TableColumn("Name", value: \.name) { row in
                HStack(spacing: 8) {
                    RowIcon(row: row, image: icon(row))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.name)
                        Text(kindName(row))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .width(min: 200, ideal: 250)

            TableColumn("Last Opened", value: \.lastOpened) { row in
                RowStatus(row: row, isDeleting: row.archives.contains { model.deletingArchives.contains($0.path) })
            }
            .width(min: 130, ideal: 160)

            TableColumn("Size on Disk", value: \.size) { row in
                sizeCell(row)
            }
            .width(min: 90, ideal: 120, max: 170)

            TableColumn("Location") { row in
                locationCell(row)
            }
            .width(min: 170, ideal: 220)
        }
        .contextMenu(forSelectionType: AppRow.ID.self) { ids in
            if ids.count > 1 {
                let installed = rows.filter { ids.contains($0.id) }.compactMap(\.installed)
                Button("Archive \(counted(installed.count, "App"))…") { archive(installed) }
                    .disabled(installed.isEmpty)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(installed.map { URL(fileURLWithPath: $0.item.path) })
                }
                .disabled(installed.isEmpty)
            } else if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                if let installed = row.installed {
                    Button("Archive…") { model.archiveRequest = installed }
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: installed.item.path)])
                    }
                }
                if let archive = row.newestArchive {
                    if row.isInstalled {
                        Divider()
                        Section("Archive from \(archive.info.createdAt.formatted(date: .abbreviated, time: .omitted))") {
                            ArchiveMenuItems(entry: archive, model: model)
                        }
                    } else {
                        ArchiveMenuItems(entry: archive, model: model)
                    }
                }
            }
        } primaryAction: { ids in
            guard let id = ids.first, let row = rows.first(where: { $0.id == id }) else { return }
            if let installed = row.installed {
                model.archiveRequest = installed
            } else if let archive = row.newestArchive, model.isUsable(archive) {
                model.restoreRequest = archive
            }
        }
    }

    @ViewBuilder
    private func sizeCell(_ row: AppRow) -> some View {
        if let installed = row.installed {
            if let plan = installed.plan {
                HStack(spacing: 4) {
                    Text(Bytes.format(plan.allocatedBytes)).monospacedDigit()
                    if !plan.unreadable.isEmpty {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(.secondary)
                            .help("App Archiver can't read some of this item's files")
                    }
                }
            } else if installed.planError != nil {
                Label("Error", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .help(installed.planError ?? "")
            } else {
                ProgressView().controlSize(.small)
            }
        } else if let archive = row.newestArchive {
            // Not on this Mac, so it takes no space here: what it took is dimmed, since the list
            // sorts by it, with the archive's size under it.
            VStack(alignment: .leading, spacing: 1) {
                Text(Bytes.format(archive.info.totals.allocatedBytes))
                    .foregroundStyle(.tertiary)
                Text("\(Bytes.format(archive.info.totals.archiveBytes)) archive")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .help("Took \(Bytes.format(archive.info.totals.allocatedBytes)) before it was archived. "
                  + "Its archive takes \(Bytes.format(archive.info.totals.archiveBytes)).")
        }
    }

    @ViewBuilder
    private func locationCell(_ row: AppRow) -> some View {
        if let installed = row.installed {
            Text(((installed.item.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
                .help(installed.item.path)
        } else if let archive = row.newestArchive {
            Text(Locations.label(for: archive.folder))
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
                .help(archive.path)
        }
    }

    private func icon(_ row: AppRow) -> NSImage {
        if let installed = row.installed {
            return model.icon(forItemAt: installed.item.path, profile: installed.item.profile.id)
        }
        return model.icon(for: row.archives[0])
    }

    private func kindName(_ row: AppRow) -> String {
        if let installed = row.installed { return installed.item.profile.displayName }
        let profile = row.archives[0].info.item.profile
        return model.engine.profiles.first { $0.id == profile }?.displayName ?? profile
    }
}

/// An app's icon. An app that's only archived has a faded icon with a badge for where its archive is.
private struct RowIcon: View {
    let row: AppRow
    let image: NSImage

    var body: some View {
        if row.isInstalled {
            Image(nsImage: image)
                .resizable()
                .frame(width: 28, height: 28)
        } else if let archive = row.newestArchive {
            Image(nsImage: image)
                .resizable()
                .frame(width: 28, height: 28)
                .saturation(0.2)
                .opacity(0.55)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: badge(archive))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(2)
                        .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                        .offset(x: 3, y: 3)
                }
        }
    }

    private func badge(_ archive: LibraryEntry) -> String {
        if archive.folder.hasPrefix("/Volumes/") { return "externaldrive" }
        return "archivebox"
    }
}

/// A search button that turns into a search field when clicked, and back into a button when the
/// field loses focus with nothing typed or Escape is pressed. It's not the system's toolbar search
/// field because that one can't be narrowed or shown only on demand.
private struct ToolbarSearch: View {
    @Binding var text: String
    @Binding var isShown: Bool

    var body: some View {
        if isShown || !text.isEmpty {
            SearchField(text: $text) {
                if text.isEmpty { isShown = false }
            }
            .frame(width: 170)
        } else {
            Button {
                isShown = true
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
            .keyboardShortcut("f")
            .help("Search by name (⌘F)")
        }
    }
}

/// An AppKit search field that takes focus as soon as it's in the window. SwiftUI's focus state
/// doesn't reach a text field in a toolbar item.
private struct SearchField: NSViewRepresentable {
    @Binding var text: String
    /// Called when the field loses focus or Escape is pressed.
    var onEnd: () -> Void

    func makeNSView(context: Context) -> FocusingSearchField {
        let field = FocusingSearchField()
        field.placeholderString = "Search"
        field.sendsSearchStringImmediately = true
        field.focusRingType = .none
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: FocusingSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SearchField

        init(parent: SearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            parent.onEnd()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            parent.text = ""
            control.stringValue = ""
            control.window?.makeFirstResponder(nil)
            parent.onEnd()
            return true
        }
    }
}

final class FocusingSearchField: NSSearchField {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }
}

/// The line between the list and the details panel. Dragging it resizes the panel.
private struct InspectorDivider: View {
    @Binding var width: Double
    @State private var startWidth: Double?

    var body: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = startWidth ?? width
                                startWidth = start
                                width = min(520, max(280, start - drag.translation.width))
                            }
                            .onEnded { _ in startWidth = nil }
                    )
            }
    }
}
