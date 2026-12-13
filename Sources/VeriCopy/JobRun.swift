import Foundation
import VeriCopyCore

/// What a job reads and writes, for deciding whether it may run beside others. Volumes are
/// named by UUID (or path, without one). See `DIT_PARITY_PHASE7.md`.
struct JobResources: Equatable {
    /// Drives it reads (a backup reading the primary copy).
    var reads: Set<String> = []
    /// Cards it reads. Two jobs never read one card at once.
    var cards: Set<String> = []
    /// Drives it writes. Two jobs never write one drive at once.
    var writes: Set<String> = []
    /// Of the drives above, those known to be solid-state: one may be written by one job
    /// while others read it. A drive not known to be solid-state is treated as spinning.
    var solidState: Set<String> = []
    /// A drive or card it needs isn't here. It waits, without holding anything up.
    var unavailable = false

    /// Whether the two jobs would get in each other's way.
    func conflicts(with other: JobResources) -> Bool {
        if !writes.isDisjoint(with: other.writes) { return true }
        if !cards.isDisjoint(with: other.cards) { return true }
        let ssd = solidState.union(other.solidState)
        let mixed = writes.intersection(other.reads).union(other.writes.intersection(reads))
        return !mixed.isSubset(of: ssd)
    }
}

/// One running job: the engine's delegate for that job, and the keeper of its saved state.
/// Before several jobs could run at once the queue itself played this part, for its one
/// running job; the engine's callbacks don't say which job they are about.
@MainActor
final class JobRun: TransferEngineDelegate {
    let job: TransferJob
    /// Nil for a job that runs alone (Classic, API, or a project without the setting).
    let resources: JobResources?
    /// Keeps the job's saved state in step with the engine. Nil when nothing is saved.
    var recorder: JobRecorder?
    private weak var queue: QueueViewModel?

    init(job: TransferJob, resources: JobResources?, queue: QueueViewModel) {
        self.job = job
        self.resources = resources
        self.queue = queue
    }

    func engineDidUpdate(item: FileItem, at index: Int) async {
        recorder?.observe([ItemUpdate(index: index, item: item)])
        // O(1) update + coalesced UI refresh. Assigning to `job.items[index]` here would
        // copy the whole array on every call — the cause of the small-file slowdown.
        job.updateItem(item, at: index)
    }

    /// The call the pump actually makes: one hop onto the main actor for a whole delivery
    /// pass, however many files it covers. Taking these one at a time cost a display frame
    /// each, which is what made a 1,200-file job report "copying" for the best part of a
    /// minute after the bytes had landed.
    func engineDidUpdate(batch: [ItemUpdate]) async {
        // Recorded first: a file that has reached a durable state is saved before it is shown.
        recorder?.observe(batch)
        job.applyUpdates(batch)
    }

    /// Unused: the engine reports through `engineDidUpdateProgress`. Part of the protocol.
    func engineDidUpdateOverall(bytesDone: Int64, totalBytes: Int64) async {}

    func engineDidUpdateProgress(_ progress: TransferProgress) async {
        job.applyProgress(progress)
    }

    func engineDidBeginVerificationPhase(fileCount: Int, totalBytes: Int64) async {
        // Purely a label now. `TransferProgress` spans both phases, so neither the bar nor the
        // estimate resets here — the job is not starting over, it is entering its last stretch.
        job.isVerificationPhase = true
    }

    func engineResolveConflict(item: FileItem, existingURL: URL) async -> ConflictResolution {
        if job.replacesExisting {
            return ConflictResolution(choice: .overwrite, applyToAll: true)
        }
        guard let queue else { return ConflictResolution(choice: .skip, applyToAll: true) }
        return await queue.askAboutConflict(job: job, item: item, existingURL: existingURL)
    }
}
