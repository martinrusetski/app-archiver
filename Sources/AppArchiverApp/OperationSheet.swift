import AppArchiverCore
import AppKit
import SwiftUI

/// Progress while an operation runs, then its result.
struct OperationSheet: View {
    let operation: Operation

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(operation.title).font(.title2.bold())
            if let outcome = operation.outcome {
                result(outcome)
            } else {
                progress
            }
            HStack {
                Spacer()
                if !operation.isRunning {
                    if case .archived(let result, _) = operation.outcome {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([result.package.url])
                        }
                    }
                    Button("Done") { model.operation = nil }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 560)
        .frame(minHeight: 220)
        .interactiveDismissDisabled(operation.isRunning)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let total = operation.totalBytes, total > 0 {
                ProgressView(value: Double(min(operation.doneBytes, total)), total: Double(total))
                Text("\(operation.step). \(Bytes.format(operation.doneBytes)) of \(Bytes.format(total)).")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                Text(operation.doneBytes > 0 ? "\(operation.step). \(Bytes.format(operation.doneBytes)) written." : operation.step)
                    .foregroundStyle(.secondary)
            }
            TimelineView(.periodic(from: operation.startedAt, by: 1)) { context in
                Text("Elapsed \(Duration.seconds(context.date.timeIntervalSince(operation.startedAt)).formatted(.time(pattern: .minuteSecond)))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            Text(operation.isJournaled
                 ? "Don't disconnect the drive or put the Mac to sleep until this finishes. If it's interrupted, App Archiver offers to finish or undo it on the next launch."
                 : "Don't disconnect the drive until this finishes.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func result(_ outcome: Operation.Outcome) -> some View {
        switch outcome {
        case .archived(let result, let freed):
            ResultLine(symbol: "checkmark.circle.fill", color: .green,
                       text: "Archived and verified \(result.verification.entries) files and folders.")
            details([
                ("Archive", "\(Bytes.format(result.info.totals.archiveBytes)) in \(counted(result.info.parts.count, "part"))"),
                ("Saved to", result.package.url.deletingLastPathComponent().path),
                ("Originals", result.deletedRoots.isEmpty ? "Kept" : "Moved to the Trash"),
                ("Took", duration),
            ])
            if !result.trashFolders.isEmpty {
                HStack {
                    Text("Empty the Trash to free about \(Bytes.format(freed)).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Show in Trash") {
                        NSWorkspace.shared.activateFileViewerSelecting(result.trashFolders.map { URL(fileURLWithPath: $0) })
                    }
                    .controlSize(.small)
                }
            }
        case .restored(let report):
            if report.restored.isEmpty {
                ResultLine(symbol: "info.circle.fill", color: .secondary, text: report.notes.first ?? "Nothing was restored.")
            } else {
                ResultLine(symbol: "checkmark.circle.fill", color: .green,
                           text: "Restored \(report.restored.count == 1 ? (report.restored[0] as NSString).lastPathComponent : "\(report.restored.count) paths").")
            }
            details(report.restored.map { ("Restored", $0) } + report.skipped.map { ("Skipped", $0) } + [("Took", duration)])
            if report.provenanceTagged > 0 {
                Text("macOS tagged \(report.provenanceTagged) restored files with com.apple.provenance, which records which app wrote them. This doesn't change the files.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(report.notes.filter { !report.restored.isEmpty || $0 != report.notes.first }, id: \.self) { note in
                Text(note).font(.callout)
            }
            if !report.attributeDifferences.isEmpty {
                DisclosureGroup("\(counted(report.attributeDifferences.count, "item")) \(report.attributeDifferences.count == 1 ? "differs" : "differ") in attributes macOS didn't let App Archiver set") {
                    ScrollView {
                        Text(report.attributeDifferences.map(\.description).joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
            }
        case .verified(let report):
            if report.passed {
                ResultLine(symbol: "checkmark.shield.fill", color: .green, text: "The archive is intact.")
            } else {
                ResultLine(symbol: "xmark.shield.fill", color: .red, text: "The archive is damaged.")
            }
            ScrollView {
                Text(report.summary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            details([("Took", duration)])
        case .failed(let message):
            ResultLine(symbol: "xmark.octagon.fill", color: .red, text: "This didn't finish.")
            ScrollView {
                Text(message)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 200)
        }
    }

    private var duration: String {
        let seconds = (operation.finishedAt ?? Date()).timeIntervalSince(operation.startedAt)
        return Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }

    private func details(_ rows: [(String, String)]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    Text(row.1).textSelection(.enabled).truncationMode(.middle).lineLimit(2)
                }
            }
        }
    }
}

private struct ResultLine: View {
    let symbol: String
    let color: Color
    let text: String

    var body: some View {
        Label {
            Text(text).font(.headline)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }
}
