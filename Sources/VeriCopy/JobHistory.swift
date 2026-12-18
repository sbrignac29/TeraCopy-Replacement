import Foundation
import VeriCopyCore

/// A finished job's line for the history log (`HistoryLog`, `GET /api/history`).
extension TransferJob {

    /// This job as the history keeps it, or nil while it isn't over. Only a final status gets
    /// an entry: `interrupted` is not final, so an interrupted job gets its entry when it really
    /// ends (finished after a resume, or cancelled). Nil too for the empty draft VeriCopy keeps
    /// at the bottom of its list, the same one `GET /api/jobs` leaves out.
    ///
    /// Read just after the job finishes, while its file list still holds the run's results.
    func historyEntry() -> HistoryEntry? {
        guard state == .finished, !(items.isEmpty && destination == nil) else { return nil }
        let tally = apiTally
        let status = APIJobStatus.of(self, tally: tally)
        switch status {
        case .verified, .failed, .cancelled, .completedUnverified: break
        case .queued, .copying, .verifying, .interrupted: return nil
        }
        let failed = items.filter { $0.status == .failed }
        let counts = statusCounts
        return HistoryEntry(
            jobId: id.uuidString,
            name: name,
            origin: createdViaAPI ? "api" : "ui",
            mode: mode.rawValue.lowercased(),
            algorithm: algorithm.apiName,
            status: status.rawValue,
            destination: destination?.path,
            sources: HistoryEntry.Source.counts(items: items, roots: Array(sourceRoots), destination: destination),
            bytesCopied: progressDone,
            bytesTotal: totalBytes,
            filesTotal: items.count,
            filesCopied: counts.copied,
            filesVerified: counts.verified,
            filesFailed: counts.failed,
            filesUnverified: tally.unverified,
            startedAt: startedAt,
            finishedAt: finishedAt,
            fatalError: summary?.fatalError,
            failedFiles: failed.prefix(HistoryEntry.failedFilesKept).map {
                HistoryEntry.FailedFile(path: $0.relativePath, message: $0.message ?? "Failed")
            },
            failedFilesTotal: failed.count,
            appVersion: AppVersion.mhlToolVersion)
    }
}
