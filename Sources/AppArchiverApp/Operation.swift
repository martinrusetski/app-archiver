import AppArchiverCore
import Foundation
import Observation

/// A running or finished archive, restore or verify, shown in a sheet.
@MainActor @Observable
final class Operation: Identifiable {
    enum Outcome {
        case archived(ArchiveResult, freedBytes: Int64)
        case restored(RestoreReport)
        case verified(VerifyReport)
        case failed(String)
    }

    let title: String
    var step = "Starting"
    var doneBytes: Int64 = 0
    var totalBytes: Int64?
    let startedAt = Date()
    var finishedAt: Date?
    var outcome: Outcome?

    /// Archive and restore leave a journal, so an interruption can be finished on the next launch.
    let isJournaled: Bool

    init(title: String, isJournaled: Bool = true) {
        self.title = title
        self.isJournaled = isJournaled
    }

    var isRunning: Bool { outcome == nil }
}

/// Forwards progress from a background operation to an Operation on the main thread, in order,
/// at most ten times a second for byte counts.
final class ProgressRelay: @unchecked Sendable {
    private let operation: Operation
    private let lock = NSLock()
    private var lastUpdate = Date.distantPast

    init(operation: Operation) { self.operation = operation }

    var events: Events {
        Events(
            step: { [operation] text in
                DispatchQueue.main.async { MainActor.assumeIsolated { operation.step = text } }
            },
            bytes: { [weak self] done, total in self?.bytes(done, total) }
        )
    }

    private func bytes(_ done: Int64, _ total: Int64?) {
        lock.lock()
        let now = Date()
        let due = now.timeIntervalSince(lastUpdate) >= 0.1
        if due { lastUpdate = now }
        lock.unlock()
        guard due else { return }
        DispatchQueue.main.async { [operation] in
            MainActor.assumeIsolated {
                operation.doneBytes = done
                operation.totalBytes = total
            }
        }
    }
}
