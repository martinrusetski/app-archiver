import AppArchiverCore
import AppKit
import SwiftUI

/// The selected item's details, and the paths that go in its archive. Changes to the paths are
/// saved for the item and used whenever it's archived, from the app or the command line.
/// The inspector's first row: the app's icon, name and kind, side by side.
struct InspectorHeader: View {
    let icon: NSImage
    let title: String
    let subtitle: String

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct ItemInspector: View {
    let row: InstalledItem
    /// The app's archives, newest first.
    var archives: [LibraryEntry] = []

    @Environment(AppModel.self) private var model
    @State private var signature: SignatureState = .checking

    private enum SignatureState: Equatable {
        case checking
        case fine
        case problem(String)
    }

    private var item: Item { row.item }

    var body: some View {
        Form {
            header
            detailsSection
            if !archives.isEmpty {
                ArchivesSection(archives: archives, installedVersion: item.version, isInstalled: true)
            }
            if let plan = row.plan {
                sizeSection(plan)
                PathSections(item: item, plan: plan, choices: model.choices(for: item), helperRunning: model.helper.isRunning) { choices in
                    Task { await model.setChoices(choices, for: item) }
                }
                if !model.choices(for: item).isEmpty || model.choicesError != nil {
                    choicesSection
                }
                if !plan.warnings.isEmpty || signatureProblem != nil {
                    warningsSection(plan)
                }
            } else if let error = row.planError {
                Section {
                    Label(error, systemImage: "xmark.octagon").foregroundStyle(.red).textSelection(.enabled)
                }
            } else {
                Section {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Working out what belongs to \(item.name)").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        // The refresh doesn't read the app's files for folders they mention. Do it now, and again
        // when a refresh replaces this plan.
        .task(id: "\(item.path)|\(row.plan?.readAppFiles == false)") {
            await model.readAppFiles(of: item)
        }
        .task(id: item.path) {
            guard item.profile.kind == .appBundle else {
                signature = .fine
                return
            }
            signature = .checking
            let path = item.path
            let problem = await Task.detached { CodeSignature.problem(at: path) }.value
            signature = problem.map(SignatureState.problem) ?? .fine
        }
    }

    private var signatureProblem: String? {
        if case .problem(let text) = signature { return text }
        return nil
    }

    // MARK: Parts

    private var header: some View {
        InspectorHeader(
            icon: model.icon(forItemAt: item.path, profile: item.profile.id),
            title: item.name,
            subtitle: [item.profile.displayName, item.version.map { "Version \($0)" }].compactMap { $0 }.joined(separator: " · ")
        )
    }

    private var detailsSection: some View {
        Section("Details") {
            LabeledContent("Location") {
                HStack(spacing: 4) {
                    Text(PathSections.short(item.path))
                        .truncationMode(.middle)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .help(item.path)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    } label: {
                        Image(systemName: "arrow.right.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Show in Finder")
                }
            }
            if let opened = row.lastOpened {
                LabeledContent("Last opened") { Text(opened.formatted(date: .abbreviated, time: .shortened)) }
            }
            if let id = item.bundleIdentifier {
                LabeledContent("Bundle ID") { Text(id).textSelection(.enabled) }
            }
            if let team = item.teamIdentifier {
                LabeledContent("Developer team") { Text(team).textSelection(.enabled) }
            }
            if let family = model.engine.families.first(where: { $0.contains(item) }) {
                LabeledContent("Rules") { Text(family.displayName) }
            }
            if item.profile.kind == .appBundle {
                LabeledContent("Signature") {
                    switch signature {
                    case .checking:
                        ProgressView().controlSize(.mini)
                    case .fine:
                        Text("Matches its files")
                    case .problem:
                        Label("Doesn't match its files", systemImage: "xmark.shield.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func sizeSection(_ plan: Plan) -> some View {
        Section("Size") {
            LabeledContent("On disk") { Text(Bytes.format(plan.allocatedBytes)).monospacedDigit() }
            if plan.freedBytes != plan.allocatedBytes {
                LabeledContent("Freed by archiving") { Text(Bytes.format(plan.freedBytes)).monospacedDigit() }
                    .help("Once the Trash is emptied. Paths other apps also use are archived but stay")
            }
            LabeledContent("Contents") {
                Text("\(plan.files.formatted()) files, \(plan.directories.formatted()) folders").monospacedDigit()
            }
        }
    }

    private var choicesSection: some View {
        Section("Your changes") {
            if let error = model.choicesError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            VStack(alignment: .leading, spacing: 8) {
                Button("Use the Found Paths Only") {
                    Task { await model.setChoices(ItemChoices(), for: item) }
                }
                .help("Put back the ticks App Archiver chose and remove the paths you added")
            }
        }
    }

    private func warningsSection(_ plan: Plan) -> some View {
        Section("Check before archiving") {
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
}
