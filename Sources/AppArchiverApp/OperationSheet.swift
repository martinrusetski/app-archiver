import AppArchiverCore
import AppKit
import SwiftUI

/// Progress while an operation runs, then its result. An operation on several items lists them
/// with how each went.
struct OperationSheet: View {
    let operation: Operation

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(operation.title).font(.title2.bold())
            if operation.isBatch {
                if operation.isRunning { progress } else { batchSummary }
                JobList(operation: operation)
            } else if let outcome = operation.outcome {
                result(outcome)
            } else {
                progress
            }
            HStack {
                Spacer()
                if operation.isRunning {
                    Button(operation.isCancelling ? "Stopping…" : "Cancel") { operation.cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(!operation.canCancel || operation.isCancelling)
                        .help(operation.canCancel ? cancelHelp : "This step can't be stopped. It finishes in a moment.")
                } else {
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

    private var cancelHelp: String {
        switch operation.kind {
        case .archive: "Stop and remove the unfinished archive. The originals stay."
        case .restore: "Stop before anything is put back."
        case .check: "Stop checking."
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 8) {
            if operation.isBatch {
                Text("\(operation.jobs[operation.current].name), \(operation.current + 1) of \(operation.jobs.count)")
                    .font(.headline)
            }
            let step = operation.isCancelling ? "Stopping" : operation.step
            if let total = operation.totalBytes, total > 0 {
                ProgressView(value: Double(min(operation.doneBytes, total)), total: Double(total))
                Text("\(step). \(Bytes.format(operation.doneBytes)) of \(Bytes.format(total)).")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                Text(operation.doneBytes > 0 ? "\(step). \(Bytes.format(operation.doneBytes)) written." : step)
                    .foregroundStyle(.secondary)
            }
            TimelineView(.periodic(from: operation.startedAt, by: 1)) { context in
                Text("Elapsed \(Duration.seconds(context.date.timeIntervalSince(operation.startedAt)).formatted(.time(pattern: .minuteSecond)))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            Text("The Mac stays awake until this is done. Don't disconnect drives it uses.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// One line on how the whole batch went.
    @ViewBuilder
    private var batchSummary: some View {
        let outcomes = operation.jobs.compactMap(\.outcome)
        let succeeded = outcomes.filter(\.succeeded).count
        let failed = outcomes.filter { if case .failed = $0 { true } else { false } }.count
        let cancelled = outcomes.filter { if case .cancelled = $0 { true } else { false } }.count
        let damaged = outcomes.filter { if case .verified(let report) = $0 { !report.passed } else { false } }.count
        let total = operation.jobs.count
        if cancelled == total {
            ResultLine(symbol: "stop.circle.fill", color: .secondary, text: "Cancelled.")
            Text(cancelledNote(operation.kind)).foregroundStyle(.secondary)
        } else {
            let others = [failed > 0 ? "\(failed) failed" : nil, cancelled > 0 ? "\(cancelled) cancelled" : nil].compactMap { $0 }
            let rest = others.isEmpty ? "" : " " + others.joined(separator: ", ").capitalizedFirst + "."
            switch operation.kind {
            case .archive:
                ResultLine(symbol: succeeded == total ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                           color: succeeded == total ? .green : .orange,
                           text: "Archived \(succeeded) of \(counted(total, "app")).\(rest)")
                trashNote(outcomes)
            case .restore:
                ResultLine(symbol: succeeded == total ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                           color: succeeded == total ? .green : .orange,
                           text: "Restored \(succeeded) of \(counted(total, "app")).\(rest)")
            case .check:
                if damaged > 0 {
                    ResultLine(symbol: "xmark.shield.fill", color: .red,
                               text: "\(counted(damaged, "archive")) \(damaged == 1 ? "is" : "are") damaged.\(rest)")
                } else if succeeded == total {
                    ResultLine(symbol: "checkmark.shield.fill", color: .green, text: "All \(counted(total, "archive")) are intact.")
                } else {
                    ResultLine(symbol: "exclamationmark.circle.fill", color: .orange, text: "\(succeeded) intact.\(rest)")
                }
            }
        }
    }

    /// For archives whose originals went to the Trash: how much emptying it frees.
    @ViewBuilder
    private func trashNote(_ outcomes: [Operation.Outcome]) -> some View {
        let freed = outcomes.reduce(Int64(0)) { if case .archived(_, let bytes) = $1 { $0 + bytes } else { $0 } }
        let trash: [String] = outcomes.flatMap { outcome -> [String] in
            if case .archived(let result, _) = outcome { return result.trashFolders }
            return []
        }
        if !trash.isEmpty {
            HStack {
                Text("Empty the Trash to free about \(Bytes.format(freed)).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Show in Trash") {
                    NSWorkspace.shared.activateFileViewerSelecting(Set(trash).sorted().map { URL(fileURLWithPath: $0) })
                }
                .controlSize(.small)
            }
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
            ] + (result.shortcutPath.map { [("Shortcut", PathSections.short($0))] } ?? []) + [
                ("Took", duration),
            ])
            if let problem = result.shortcutProblem {
                Label("Didn't leave a shortcut: \(problem)", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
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
        case .cancelled:
            ResultLine(symbol: "stop.circle.fill", color: .secondary, text: "Cancelled.")
            Text(cancelledNote(operation.kind)).foregroundStyle(.secondary)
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

extension String {
    /// "2 failed" -> "2 failed", "failed" -> "Failed".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

func cancelledNote(_ kind: Operation.Kind) -> String {
    switch kind {
    case .archive: "The unfinished archive was removed. The originals are untouched."
    case .restore: "Nothing was put back."
    case .check: "The check stopped before it finished."
    }
}

/// Each item of a batch, with how it went. Failures and damaged archives open to show why.
private struct JobList: View {
    let operation: Operation

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(operation.jobs.enumerated()), id: \.element.id) { index, job in
                    if let detail = detail(job.outcome) {
                        DisclosureGroup {
                            Text(detail)
                                .font(.caption)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            row(index, job)
                        }
                    } else {
                        row(index, job)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
    }

    private func row(_ index: Int, _ job: Operation.Job) -> some View {
        HStack(spacing: 8) {
            status(index, job)
                .frame(width: 16)
            Text(job.name).lineLimit(1)
            Spacer()
            Text(label(index, job)).foregroundStyle(.secondary).font(.callout)
        }
    }

    @ViewBuilder
    private func status(_ index: Int, _ job: Operation.Job) -> some View {
        switch job.outcome {
        case nil:
            if operation.isRunning && index == operation.current {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "circle.dotted").foregroundStyle(.tertiary)
            }
        case .some(let outcome):
            switch outcome {
            case .verified(let report) where !report.passed:
                Image(systemName: "xmark.shield.fill").foregroundStyle(.red)
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            case .cancelled:
                Image(systemName: "stop.circle").foregroundStyle(.secondary)
            default:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
    }

    private func label(_ index: Int, _ job: Operation.Job) -> String {
        switch job.outcome {
        case nil: return operation.isRunning && index == operation.current ? "In progress" : "Waiting"
        case .archived(let result, _)?: return Bytes.format(result.info.totals.archiveBytes)
        case .restored?: return "Restored"
        case .verified(let report)?: return report.passed ? "Intact" : "Damaged"
        case .failed?: return "Failed"
        case .cancelled?: return "Cancelled"
        }
    }

    private func detail(_ outcome: Operation.Outcome?) -> String? {
        switch outcome {
        case .failed(let message)?: message
        case .verified(let report)? where !report.passed: report.summary
        default: nil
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
