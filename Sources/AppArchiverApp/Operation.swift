import AppArchiverCore
import Foundation
import Observation
import os

/// Archives, restores or checks one or more items, one after another, shown in a sheet. The Mac
/// stays awake while it runs.
@MainActor @Observable
final class Operation: Identifiable {
    enum Kind {
        case archive, restore, check
    }

    enum Outcome {
        case archived(ArchiveResult, freedBytes: Int64)
        case restored(RestoreReport)
        case verified(VerifyReport)
        case failed(String)
        /// Stopped by the user before it changed anything.
        case cancelled

        init(_ error: Error) {
            self = error is OperationCancelled ? .cancelled : .failed("\(error)")
        }

        var succeeded: Bool {
            switch self {
            case .archived, .restored: true
            case .verified(let report): report.passed
            case .failed, .cancelled: false
            }
        }
    }

    struct Job: Identifiable {
        let id = UUID()
        let name: String
        var outcome: Outcome?
    }

    let kind: Kind
    var jobs: [Job]
    /// The job running now.
    var current = 0
    var step = "Starting"
    var doneBytes: Int64 = 0
    var totalBytes: Int64?
    let startedAt = Date()
    var finishedAt: Date?
    /// The user asked to stop. The running job stops at its next chance, and later ones don't start.
    private(set) var isCancelling = false
    /// False once the running job is past the point it can stop, such as while it moves the
    /// originals to the Trash or puts restored files in place.
    var canCancel = true
    let cancelFlag = CancelFlag()
    @ObservationIgnored private var activity: NSObjectProtocol?

    init(_ kind: Kind, names: [String]) {
        self.kind = kind
        jobs = names.map { Job(name: $0) }
        // Idle sleep would stop the operation part way, and a sync service or a drive may not
        // pick up where it left off. The display may still sleep.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: title)
    }

    var isRunning: Bool { finishedAt == nil }
    var isBatch: Bool { jobs.count > 1 }
    /// Archive and restore leave a journal, so an interruption can be finished on the next launch.
    var isJournaled: Bool { kind != .check }

    /// The outcome of an operation with one job.
    var outcome: Outcome? { isBatch ? nil : jobs.first?.outcome }

    var title: String {
        switch (kind, isBatch) {
        case (.archive, false): "Archiving \(jobs[0].name)"
        case (.restore, false): "Restoring \(jobs[0].name)"
        case (.check, false): "Checking \(jobs[0].name)"
        case (.archive, true): "Archiving \(counted(jobs.count, "app"))"
        case (.restore, true): "Restoring \(counted(jobs.count, "app"))"
        case (.check, true): "Checking \(counted(jobs.count, "archive"))"
        }
    }

    func cancel() {
        guard isRunning, canCancel else { return }
        isCancelling = true
        cancelFlag.set()
    }

    func startJob(_ index: Int) {
        current = index
        step = "Starting"
        doneBytes = 0
        totalBytes = nil
        canCancel = true
    }

    func finish() {
        finishedAt = Date()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
}

/// Set from the main thread, read by the thread that runs the operation.
final class CancelFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    func set() { state.withLock { $0 = true } }
    var isSet: Bool { state.withLock { $0 } }
}

/// Forwards progress from a background operation to an Operation on the main thread, in order,
/// at most ten times a second for byte counts.
final class ProgressRelay: @unchecked Sendable {
    private let operation: Operation
    private let flag: CancelFlag
    private let lock = NSLock()
    private var lastUpdate = Date.distantPast

    @MainActor init(operation: Operation) {
        self.operation = operation
        flag = operation.cancelFlag
    }

    var events: Events {
        Events(
            step: { [operation] text in
                DispatchQueue.main.async { MainActor.assumeIsolated { operation.step = text } }
            },
            bytes: { [weak self] done, total in self?.bytes(done, total) },
            isCancelled: { [flag] in flag.isSet },
            cancellable: { [operation] value in
                DispatchQueue.main.async { MainActor.assumeIsolated { operation.canCancel = value } }
            }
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
