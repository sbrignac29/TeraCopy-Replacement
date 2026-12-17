import Foundation
import VeriCopyCore

/// Moving a job between its form in the window and the record `JobStore` keeps on disk.
extension TransferJob {

    /// The record of this job as it starts: its settings and plan, with no file started yet.
    func startingRecord(plan: TransferPlan, destination: URL,
                        metadataPolicy: MetadataPolicy) -> JobRecord {
        JobRecord.starting(id: id, number: number, name: name, mode: mode, algorithm: algorithm,
                           verification: verification, metadataPolicy: metadataPolicy,
                           createdViaAPI: createdViaAPI, writesASCMHL: writesASCMHLNow, writesReport: writesReportNow,
                           destination: destination,
                           sources: sourceRoots.sorted { $0.path < $1.path }, plan: plan,
                           startedAt: startedAt ?? Date())
    }

    /// A job a previous launch left unfinished, brought back as interrupted. Nil if the record
    /// names a setting this version does not have (the store refuses those before this).
    static func restored(from record: JobRecord, interruptedAt: Date?) -> TransferJob? {
        guard let mode = TransferMode(rawValue: record.mode),
              let algorithm = HashAlgorithm(rawValue: record.algorithm),
              let verification = VerificationPolicy(rawValue: record.verification) else { return nil }
        let job = TransferJob(number: record.number, id: record.id)
        // Restoring a job's settings is not the user choosing them: leave the defaults alone.
        job.persistsSettings = false
        job.name = record.name
        job.mode = mode
        job.algorithm = algorithm
        job.verification = verification
        // After the algorithm, and only where ASC MHL can record it: turning the option on
        // beside one it cannot would switch the job to xxHash64, and every checksum the record
        // holds would then fail to match.
        job.writesASCMHL = record.writesASCMHL && algorithm.ascMHLFormat != nil
        job.writesReport = record.writesReport
        job.persistsSettings = !record.createdViaAPI
        job.createdViaAPI = record.createdViaAPI
        job.destination = URL(fileURLWithPath: record.destination, isDirectory: true)
        job.sourceRoots = Set(record.sources.map { URL(fileURLWithPath: $0.path) })
        job.directories = record.directories
        job.directorySources = record.directorySources.map {
            (source: URL(fileURLWithPath: $0.source, isDirectory: true), relative: $0.relative)
        }
        job.totalBytes = record.totalBytes
        job.startedAt = record.startedAt
        job.resumeInfo = ResumeInfo(
            record: record, interruptedAt: interruptedAt,
            metadataPolicy: MetadataPolicy(rawValue: record.metadataPolicy) ?? .native)
        job.showInterruptedState()
        return job
    }

    /// Shows the file list as the interruption left it, each file saying what a resume will do
    /// with it, and marks the job interrupted.
    func showInterruptedState() {
        guard let info = resumeInfo else { return }
        items = info.record.items.map(Self.interruptedDisplay)
        resetProgressForRun()
        progressDone = info.record.items.reduce(0) { total, item in
            switch item.stage {
            case .landed, .done, .doneNoVerify: return total + item.size
            default: return total
            }
        }
        state = .interrupted
    }

    /// Sets the file list up for a resume and returns the plan to run: every file back at
    /// pending, carrying what it reached before, for the engine to check (see `ResumeRules`).
    func prepareResumePlan() -> TransferPlan? {
        guard let info = resumeInfo else { return nil }
        let plan = info.record.resumePlan(note: Self.waitingNote)
        items = plan.items
        resetProgressForRun()
        return plan
    }

    /// A saved file as the list shows it before the resume: the state it reached, and what
    /// resuming will do with it.
    private static func interruptedDisplay(_ saved: JobRecord.Item) -> FileItem {
        var item = FileItem(id: saved.id, sourceURL: URL(fileURLWithPath: saved.source),
                            relativePath: saved.relativePath, size: saved.size,
                            isSymlink: saved.isSymlink)
        item.destinationName = saved.destinationName
        item.checksum = saved.checksum
        switch saved.stage {
        case .pending:
            item.status = .pending
            item.message = "Not started — will run on resume"
        case .started:
            item.status = .pending
            item.message = "Interrupted mid-copy — will be checked, and copied again if incomplete"
        case .landed:
            item.status = .copied
            item.bytesCopied = saved.size
            item.message = "Copied, not yet verified — will be verified on resume"
        case .done, .doneNoVerify:
            item.status = saved.stage == .done ? .done : .doneNoVerify
            item.bytesCopied = saved.size
            let verdict = saved.message ?? (saved.stage == .done ? "Verified" : "Done")
            item.message = saved.checksum != nil && !saved.isSymlink
                ? "\(verdict) — will be read back and rechecked on resume"
                : "\(verdict) — will be confirmed present on resume"
        case .skipped:
            item.status = .skipped
            item.message = saved.message
        case .failed:
            item.status = .failed
            item.message = (saved.message ?? "Failed") + " — will be retried on resume"
        }
        return item
    }

    /// What a file says while it waits for the resume to reach it.
    private static func waitingNote(_ saved: JobRecord.Item) -> String? {
        switch saved.stage {
        case .pending: return nil
        case .started: return "Waiting — will be checked"
        case .landed: return "Waiting — will be verified"
        case .done, .doneNoVerify:
            return saved.checksum != nil && !saved.isSymlink ? "Waiting — will be rechecked" : "Waiting — will be confirmed"
        case .skipped: return "Waiting"
        case .failed: return "Waiting — will be retried"
        }
    }
}
