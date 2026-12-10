import Foundation
import Darwin

/// Executes a transfer plan: chunked copy with streaming checksum, an independent
/// read-back verification pass (bypassing the disk cache), move and verify-only modes,
/// pause/resume/cancel, and per-file error isolation — one bad file never aborts the job.
public final class TransferEngine {

    private static let chunkSize = 8 << 20 // 8 MiB

    /// Dedicated queue for blocking POSIX file I/O (read/write/fsync). Swift's structured-
    /// concurrency cooperative thread pool is sized to the number of cores and is shared with
    /// every other async task in the app, including @MainActor UI updates — it must never be
    /// blocked by a synchronous syscall, or unrelated work (including our own progress
    /// callbacks) can stall waiting for a thread the pool can't grow to provide. Routing every
    /// read()/write()/fsync() through a GCD queue (whose pool grows on demand, unlike Swift's
    /// fixed one) keeps the double-buffered pipeline genuinely concurrent and keeps the app
    /// responsive while a transfer runs.
    private static let ioQueue = DispatchQueue(label: "com.vericopy.io", qos: .userInitiated, attributes: .concurrent)

    /// Bytes written between forced flushes of a large file. Without this, macOS can buffer
    /// a large backlog of writes in the page cache and only pay for it all at once near the
    /// end of a big copy — surfacing as a throughput cliff partway through. Flushing
    /// periodically keeps throughput (and the live speed reading) representative of real
    /// disk performance throughout the transfer instead of a burst of "free" memory-speed
    /// writes followed by a stall.
    private static let flushInterval: Int64 = 256 << 20 // 256 MiB

    /// Files below this get the cheap path: no preallocation, right-sized buffers.
    private static let smallFileThreshold = 1 << 20 // 1 MiB
    private static let minBufferSize = 64 << 10     // 64 KiB

    /// Don't show a time estimate before this much of the job has gone by. An estimate drawn
    /// from the first instant of a transfer is worse than no estimate at all.
    private static let estimateGraceSeconds: TimeInterval = 3
    private static let estimateGraceFiles = 8
    private static let estimateGraceFraction = 0.02

    /// Buffer big enough for the file, capped at `chunkSize`. A whole XMP sidecar fits in
    /// the minimum, so copying one no longer allocates megabytes.
    private static func bufferSize(for expectedSize: Int64) -> Int {
        guard expectedSize > 0 else { return minBufferSize }
        if expectedSize >= Int64(chunkSize) { return chunkSize }
        return max(minBufferSize, Int(expectedSize))
    }

    private let lock = NSLock()
    private var pausedFlag = false
    private var cancelledFlag = false
    /// Total time spent paused so far, and when the pause now in progress began, if one is.
    private var pausedTotal: TimeInterval = 0
    private var pauseStarted: Date?

    /// Test hook: pretend source and destination are on different volumes so
    /// move mode exercises the copy+verify+delete path.
    private let forceCrossVolume: Bool

    /// Reports free bytes on the volume containing a URL, or nil if unknown. Injectable for tests.
    private let capacityProvider: (URL) -> Int64?

    /// How much per-file metadata to carry to the destination.
    private let metadataPolicy: MetadataPolicy

    /// What a previous job onto this destination learned about its speed, if anything.
    private let estimatorSeed: TransferEstimator.Snapshot?

    /// Whether to read a file back while the next one is being copied. nil decides from the
    /// destination: worth doing on flash, actively harmful on a single spinning disk, where it
    /// makes the head alternate between the region being written and the region being read.
    /// Measured on an ExFAT USB disk, concurrent access to one drive cost roughly two thirds of
    /// its throughput, so the fallback when the device won't identify itself is "don't".
    private let overlapVerification: Bool?

    public init(forceCrossVolume: Bool = false,
                capacityProvider: ((URL) -> Int64?)? = nil,
                metadataPolicy: MetadataPolicy = .native,
                estimatorSeed: TransferEstimator.Snapshot? = nil,
                overlapVerification: Bool? = nil) {
        self.forceCrossVolume = forceCrossVolume
        self.capacityProvider = capacityProvider ?? Self.systemAvailableCapacity
        self.metadataPolicy = metadataPolicy
        self.estimatorSeed = estimatorSeed
        self.overlapVerification = overlapVerification
    }

    /// Free space on the volume holding `url`. `volumeAvailableCapacityForImportantUsage`
    /// is APFS-only and reports 0 on ExFAT/FAT32/NTFS/network volumes, so it is only
    /// trusted when positive; otherwise fall back to the standard capacity key, then statfs.
    /// Returns nil when no API can report a value — callers must not refuse the job on nil.
    public static func systemAvailableCapacity(at url: URL) -> Int64? {
        if let important = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let basic = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity, basic > 0 {
            return Int64(basic)
        }
        if let free = ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize]
                       as? NSNumber)?.int64Value, free > 0 {
            return free
        }
        return nil
    }

    // MARK: - Control

    public func pause() { lock.withLock { pausedFlag = true; pauseStarted = pauseStarted ?? Date() } }
    public func resume() { lock.withLock { endPause(); pausedFlag = false } }
    public func cancel() { lock.withLock { cancelledFlag = true; endPause(); pausedFlag = false } }

    public var isPaused: Bool { lock.withLock { pausedFlag } }
    public var isCancelled: Bool { lock.withLock { cancelledFlag } }

    /// Folds a pause that has just ended into the total. Call with `lock` held.
    private func endPause() {
        guard let started = pauseStarted else { return }
        pausedTotal += Date().timeIntervalSince(started)
        pauseStarted = nil
    }

    // MARK: - Active time
    //
    // A file's timing feeds the time estimate, and a pause in the middle of a file would make the
    // drive look as though it had stalled for as long as the pause lasted. So every stopwatch
    // discounts whatever time the job spent paused while it was running.

    struct Stopwatch: Sendable {
        let began: Date
        let pausedAtStart: TimeInterval
    }

    private func startStopwatch() -> Stopwatch {
        Stopwatch(began: Date(), pausedAtStart: pausedTime())
    }

    /// Seconds since the stopwatch started, not counting time spent paused.
    private func activeSeconds(_ watch: Stopwatch) -> TimeInterval {
        max(0, Date().timeIntervalSince(watch.began) - (pausedTime() - watch.pausedAtStart))
    }

    /// Total time spent paused, including a pause still in progress.
    private func pausedTime() -> TimeInterval {
        lock.withLock { pausedTotal + (pauseStarted.map { Date().timeIntervalSince($0) } ?? 0) }
    }

    /// When the copy or the read-back that is running now began. Written by whichever task is
    /// doing the I/O and read by `publish()`, so the estimator can learn from a file while it is
    /// still moving instead of only once it has finished.
    final class RunClock: @unchecked Sendable {
        private let lock = NSLock()
        private var watch: Stopwatch?

        func begin(_ watch: Stopwatch) { lock.withLock { self.watch = watch } }
        func end() { lock.withLock { watch = nil } }
        var current: Stopwatch? { lock.withLock { watch } }
    }

    /// What a copy or read-back in progress has to say about speed, or nil if none is running
    /// or it has not moved a byte yet.
    private func liveEvidence(_ clock: RunClock, bytes: Int64) -> TransferEstimator.InFlight? {
        guard bytes > 0, let watch = clock.current else { return nil }
        return TransferEstimator.InFlight(bytes: bytes, seconds: activeSeconds(watch))
    }

    /// Blocks (async) while paused; throws once cancelled.
    private func checkpoint() async throws {
        while true {
            let (paused, cancelled) = lock.withLock { (pausedFlag, cancelledFlag) }
            if cancelled { throw TransferError.cancelled }
            if !paused { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: - Cheap filesystem probes
    //
    // `FileManager.attributesOfItem` builds an NSDictionary and resolves owner and group
    // *names*, which on an ExFAT volume measured 231 µs — to answer questions `lstat`
    // answers in about 1 µs. None of these paths ever needed the dictionary.

    @inline(__always)
    private static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    @inline(__always)
    private static func size(ofDescriptor fd: Int32) -> Int64? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return Int64(info.st_size)
    }

    // MARK: - Main entry point

    public func run(plan: TransferPlan,
                    mode: TransferMode,
                    algorithm: HashAlgorithm,
                    destinationRoot: URL,
                    verification: VerificationPolicy = .perFile,
                    delegate: TransferEngineDelegate) async -> TransferSummary {
        // Progress leaves the copy loop through this pump, never by awaiting the delegate
        // directly — see ProgressPump for why.
        let pump = ProgressPump(delegate: delegate)
        pump.start()
        let summary = await execute(plan: plan, mode: mode, algorithm: algorithm,
                                    destinationRoot: destinationRoot, verification: verification,
                                    delegate: delegate, pump: pump)
        await pump.shutdown()
        return summary
    }

    // swiftlint:disable:next function_body_length
    private func execute(plan: TransferPlan,
                         mode: TransferMode,
                         algorithm: HashAlgorithm,
                         destinationRoot: URL,
                         verification: VerificationPolicy,
                         delegate: TransferEngineDelegate,
                         pump: ProgressPump) async -> TransferSummary {
        let fm = FileManager.default
        let start = Date()
        var summary = TransferSummary()
        var items = plan.items
        var stickyChoice: ConflictChoice?

        let capabilities = VolumeCapabilities.probe(at: destinationRoot)
        let carriesExtendedMetadata = metadataPolicy.carriesExtendedMetadata(to: capabilities)
        // Read file N back while file N+1 copies. The two touch different devices for their
        // reads, but both touch the destination — so this only pays where that destination can
        // service a mixed queue. See `overlapVerification`.
        let pipelineVerification = (overlapVerification ?? (capabilities.solidState == true))
            && verification == .perFile && mode != .verify
        var estimator = estimatorSeed.map(TransferEstimator.init(restoring:)) ?? TransferEstimator()

        // Items whose verification is deferred to the end-of-job pass.
        struct DeferredEntry {
            let index: Int
            let destination: URL
            let deleteSourceAfterVerify: Bool
        }
        var deferred: [DeferredEntry] = []

        // ── Work ledger ────────────────────────────────────────────────────
        // Progress runs on *work* — copy bytes plus the verification read-back that follows
        // them — so the bar and the estimate span the whole job and never restart when the
        // phase changes. `data` tracks bytes landed at the destination, for the "x of y" text.
        let verifies = verification != .off
        var plannedCopy = [Int64](repeating: 0, count: items.count)
        var plannedVerify = [Int64](repeating: 0, count: items.count)
        var copyWorkTotal: Int64 = 0, verifyWorkTotal: Int64 = 0
        var copyFilesTotal = 0, verifyFilesTotal = 0
        var bytesNeeded: Int64 = 0

        // Which files a move can satisfy with a rename, decided here once. The ledger below and
        // the copy loop both turn on this answer, and each used to ask for itself: two volume
        // lookups per file apiece, four in all, to learn the same thing twice — on a same-volume
        // move, where a file is otherwise one rename, a large share of what the file cost. Asking
        // once also means the work that was planned is the work that gets done.
        let mayRename = mode == .move && !forceCrossVolume
        let destinationVolume = mayRename ? Self.volumeIdentifier(of: destinationRoot) : nil
        var isRename = [Bool](repeating: false, count: items.count)
        let resuming = plan.isResume

        for index in items.indices {
            let item = items[index]
            if !item.isSymlink {
                if mode != .verify && mayRename && Self.isOnVolume(destinationVolume, item.sourceURL) {
                    // A same-volume move: a rename, so no data is streamed and there is nothing
                    // to read back.
                    isRename[index] = true
                }
                if resuming, let prior = plan.priorStates[index] {
                    // Settled by the resume pass before anything is copied. Up front it costs only
                    // reading back what is already there; a file that turns out to need copying
                    // again is re-planned at that point (see `replan`).
                    plannedVerify[index] = Self.recheckBytes(for: prior, size: item.size)
                } else if mode == .verify {
                    plannedVerify[index] = item.size
                } else if !isRename[index] {
                    bytesNeeded += item.size
                    plannedCopy[index] = item.size
                    if verifies { plannedVerify[index] = item.size }
                }
            }
            if plannedCopy[index] > 0 { copyWorkTotal += plannedCopy[index]; copyFilesTotal += 1 }
            if plannedVerify[index] > 0 { verifyWorkTotal += plannedVerify[index]; verifyFilesTotal += 1 }
        }

        var copySettled: Int64 = 0, verifySettled: Int64 = 0
        var copyFilesDone = 0, verifyFilesDone = 0
        var copyInFlight: Int64 = 0
        var dataSettled: Int64 = 0
        var inVerificationPhase = false
        var inRecheckPhase = false
        // Read-back bytes of the file currently being verified. A locked box rather than a
        // plain local because a pipelined verification reports from its own task while this
        // loop is still copying the next file.
        let verifyInFlight = ByteCounter()
        // When the copy and the read-back now running began, so the estimator can learn from a
        // file while it is still moving. Each is ended the moment its phase is over: a phase that
        // has finished must not keep testifying with a clock that is still running.
        let copyClock = RunClock()
        let verifyClock = RunClock()
        // Whether an estimate has been put on screen yet. The estimator decides when the first one
        // is worth showing; after that it stays, because a countdown that vanishes and comes back
        // is worse than one that is a little rough for a moment.
        var estimateShown = false

        func publish() {
            let verifying = verifyInFlight.bytes
            var progress = TransferProgress()
            progress.workTotal = copyWorkTotal + verifyWorkTotal
            progress.workDone = min(copySettled + copyInFlight + verifySettled + verifying,
                                    progress.workTotal)
            progress.dataTotal = plan.totalBytes
            progress.dataCopied = min(dataSettled + copyInFlight, plan.totalBytes)
            progress.isRechecking = inRecheckPhase
            progress.isVerifying = !inRecheckPhase && (inVerificationPhase || verifying > 0)

            let elapsed = Date().timeIntervalSince(start)
            let warm = estimator.observationCount >= Self.estimateGraceFiles
                || (progress.workTotal > 0
                    && Double(progress.workDone) / Double(progress.workTotal) >= Self.estimateGraceFraction)
            if warm, elapsed >= Self.estimateGraceSeconds {
                let forecast = estimator.forecast(
                    copyBytes: copyWorkTotal - copySettled - copyInFlight,
                    copyFiles: copyFilesTotal - copyFilesDone,
                    verifyBytes: verifyWorkTotal - verifySettled - verifying,
                    verifyFiles: verifyFilesTotal - verifyFilesDone,
                    copyInFlight: liveEvidence(copyClock, bytes: copyInFlight),
                    verifyInFlight: liveEvidence(verifyClock, bytes: verifying))
                if forecast.isGrounded || estimateShown {
                    estimateShown = true
                    progress.secondsRemaining = forecast.seconds
                }
            }
            pump.record(progress: progress)
        }

        /// Credits the copy half of an item: its bytes are on the destination.
        func creditCopy(_ index: Int) {
            if plannedCopy[index] > 0 { copySettled += plannedCopy[index]; copyFilesDone += 1 }
            dataSettled += items[index].size
            copyInFlight = 0
            publish()
        }

        /// Credits the read-back half. Separate from the copy half because with pipelining the
        /// two halves of one file are credited at different points, around another file's copy.
        func creditVerify(_ index: Int) {
            if plannedVerify[index] > 0 { verifySettled += plannedVerify[index]; verifyFilesDone += 1 }
            verifyInFlight.set(0)
            publish()
        }

        /// Credits an item's whole planned work, whatever its outcome, so the bar always
        /// reaches the end — a skipped or failed file still removes work from the job.
        func settle(_ index: Int) {
            creditCopy(index)
            creditVerify(index)
        }

        /// A file the resume pass is sending back through the copy loop. Its recheck is over, so
        /// that is credited; then what transferring it costs is planned, as the ledger above
        /// would have planned it for a new file.
        func replan(_ index: Int) {
            if plannedVerify[index] > 0 { verifySettled += plannedVerify[index]; verifyFilesDone += 1 }
            verifyInFlight.set(0)
            plannedCopy[index] = 0
            plannedVerify[index] = 0
            let item = items[index]
            if !item.isSymlink {
                if mode == .verify {
                    plannedVerify[index] = item.size
                } else if !isRename[index] {
                    plannedCopy[index] = item.size
                    if verifies { plannedVerify[index] = item.size }
                }
            }
            if plannedCopy[index] > 0 { copyWorkTotal += plannedCopy[index]; copyFilesTotal += 1 }
            if plannedVerify[index] > 0 { verifyWorkTotal += plannedVerify[index]; verifyFilesTotal += 1 }
            publish()
        }

        publish()

        // Pre-flight: enough free space for the data we will actually write?
        if mode != .verify {
            if bytesNeeded > 0,
               let capacity = capacityProvider(destinationRoot),
               capacity < bytesNeeded {
                let needed = ByteCountFormatter.string(fromByteCount: bytesNeeded, countStyle: .file)
                let free = ByteCountFormatter.string(fromByteCount: capacity, countStyle: .file)
                summary.fatalError = "Not enough free space on the destination volume: \(needed) needed, \(free) available."
                return summary
            }

            for relative in plan.directories {
                let dir = destinationRoot.appendingPathComponent(relative)
                do {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                } catch {
                    summary.fatalError = "Could not create folder \(relative): \(error.localizedDescription)"
                    return summary
                }
            }
        }

        // ── Drive loss ─────────────────────────────────────────────────────
        // An unplugged drive fails every file still to come. Marked failed one by one, they
        // would end the job "with errors", with nothing left to resume. So after a failure the
        // engine asks whether it was the drive rather than the file: whether the destination
        // folder, or the folder the file's source was picked from, has vanished. If so it stops
        // there, leaving that file and everything after it waiting, and reports `driveLost`: an
        // unfinished job, not a failed one.
        //
        // Only source folders that are there now are watched. One already gone (a resume after
        // a same-drive move took a whole folder) is not a drive this run can lose, and treating
        // it as one would stop every resume of that job at the same place.
        let watchedSources = Self.presentSourceFolders(in: plan)

        /// Why `item` failed, if it was the drive and not the file; nil while its folders are
        /// there. A yanked drive fails reads and writes with a device error a moment before
        /// macOS has finished unmounting it, so after one of those the folders get that moment.
        func driveLoss(of item: FileItem, after error: Error?) async -> String? {
            if let lost = Self.missingFolder(for: item, destinationRoot: destinationRoot,
                                             watchedSources: watchedSources) {
                return lost
            }
            guard let error, Self.isDeviceError(error) else { return nil }
            for _ in 0..<Self.unmountGraceChecks where !isCancelled {
                try? await Task.sleep(nanoseconds: Self.unmountGraceInterval)
                if let lost = Self.missingFolder(for: item, destinationRoot: destinationRoot,
                                                 watchedSources: watchedSources) {
                    return lost
                }
            }
            return nil
        }

        /// Ends the run at `index` for a lost drive. The file is put back to `status` (waiting,
        /// unless its copy had landed), which the saved record does not take as progress, so the
        /// record keeps the last durable point it reached and a resume carries on from there.
        func stopForLostDrive(_ index: Int, _ reason: String, status: ItemStatus = .pending) {
            if summary.driveLost == nil { summary.driveLost = reason }
            items[index].status = status
            items[index].message = status == .copied
                ? "Copied, not yet verified — stopped: a drive is no longer available"
                : "Stopped — a drive is no longer available"
            pump.record(item: items[index], at: index)
        }

        // ── Pipelined verification ─────────────────────────────────────────
        var pending: PipelinedVerification?

        /// Starts reading a freshly-copied file back, and returns immediately so the caller can
        /// get on with the next file's copy.
        func launchVerification(_ index: Int, destination: URL, deleteSource: Bool) -> PipelinedVerification? {
            guard let expected = items[index].checksum else { return nil }
            var snapshot = items[index]
            snapshot.status = .verifying
            snapshot.bytesCopied = 0
            items[index] = snapshot
            pump.record(item: snapshot, at: index)
            verifyInFlight.set(0)

            let counter = verifyInFlight
            let task = Task { [weak self] () throws -> ReadBack in
                guard let self else { throw TransferError.cancelled }
                // Timed from in here, from when the read-back starts running to when it ends.
                // Timed from the caller at collection it would also include however long the
                // copy running alongside it took: a sidecar read back during the copy of a 20 s
                // master was being recorded as a 20 s sidecar.
                let watch = self.startStopwatch()
                verifyClock.begin(watch)
                defer { verifyClock.end() }
                var live = snapshot
                let hex = try await self.hashFile(destination, algorithm: algorithm, bypassCache: true) { bytes in
                    counter.set(bytes)
                    live.bytesCopied = bytes
                    pump.record(item: live, at: index)
                }
                return ReadBack(hex: hex, seconds: self.activeSeconds(watch))
            }
            return PipelinedVerification(index: index, size: items[index].size,
                                         expectedHash: expected,
                                         deleteSourceAfterVerify: deleteSource,
                                         task: task)
        }

        /// Collects a read-back that has been running underneath the last copy, and settles the
        /// file's verdict.
        func collectVerification(_ entry: PipelinedVerification) async {
            var item = items[entry.index]
            // Whatever the copy above already covered cost the job nothing. Only the time spent
            // waiting here, for a read-back that outlasted it, is time the job paid for.
            let waiting = startStopwatch()
            do {
                let readBack = try await entry.task.value
                let exposed = activeSeconds(waiting)
                guard readBack.hex == entry.expectedHash else {
                    throw TransferError.checksumMismatch(expected: entry.expectedHash, actual: readBack.hex)
                }
                item.status = .done
                item.message = "\(algorithm.rawValue) verified"
                item.bytesCopied = item.size
                if entry.deleteSourceAfterVerify {
                    try FileManager.default.removeItem(at: item.sourceURL)
                }
                estimator.recordOverlappedVerify(bytes: entry.size, seconds: readBack.seconds,
                                                 exposedSeconds: exposed)
                summary.succeeded += 1
            } catch where Self.isCancellation(error) {
                item.status = .doneNoVerify
                item.message = "Copied (not verified — cancelled)"
                item.bytesCopied = item.size
                summary.succeeded += 1
            } catch {
                items[entry.index] = item
                if let lost = await driveLoss(of: item, after: error) {
                    // Its copy landed before the drive went; only the proof is missing.
                    stopForLostDrive(entry.index, lost, status: .copied)
                    return
                }
                item.status = .failed
                item.message = error.localizedDescription
                item.bytesCopied = item.size
                summary.failed += 1
            }
            items[entry.index] = item
            pump.record(item: item, at: entry.index)
            creditVerify(entry.index)
        }

        // ── Resume: settle what an interrupted run left behind ─────────────
        // Before anything is copied, every file the earlier run reached is checked against the
        // disk (see `ResumeRules`): a finished file is read back and kept only if it still
        // matches its checksum, a half-written partial is removed, and whatever needs doing
        // again is handed to the loop below. A file with nothing recorded runs as new.
        var resumeOutcomes: [Int: ResumeOutcome] = [:]

        /// Applies the resume pass's verdict on one file.
        func settleResumed(_ index: Int, _ outcome: ResumeOutcome) async {
            var item = items[index]
            switch outcome {
            case .keep(let status, let checksum, let message):
                item.status = status
                item.checksum = checksum
                item.message = message
                item.bytesCopied = item.size
                switch status {
                case .skipped: summary.skipped += 1
                case .failed: summary.failed += 1
                default: summary.succeeded += 1
                }
            case .keepAfterDeletingSource(let checksum, let message):
                item.checksum = checksum
                item.bytesCopied = item.size
                do {
                    // Both ends were just read and both matched: the condition the copy loop
                    // deletes a source on, met afresh rather than taken from the record.
                    try fm.removeItem(at: item.sourceURL)
                    item.status = .done
                    item.message = message
                    summary.succeeded += 1
                } catch {
                    if let lost = await driveLoss(of: item, after: error) {
                        // Both ends still match their record; the next resume checks them again.
                        stopForLostDrive(index, lost)
                        return
                    }
                    item.status = .failed
                    item.message = "Verified, but the source could not be deleted: \(error.localizedDescription)"
                    summary.failed += 1
                }
            case .redo(_, let note):
                item.status = .pending
                item.checksum = nil
                item.message = note
                item.bytesCopied = 0
                items[index] = item
                pump.record(item: item, at: index)
                replan(index)
                return
            case .fail(let message):
                item.status = .failed
                item.message = message
                item.bytesCopied = 0
                summary.failed += 1
            }
            items[index] = item
            pump.record(item: item, at: index)
            settle(index)
        }

        if resuming {
            inRecheckPhase = true
            publish()
            // Progress is coalesced to the newest value, so a recheck over before the pump next
            // delivers would never be seen to have happened. Hand the phase over now.
            await pump.flush()
            resumeLoop: for index in items.indices {
                if isCancelled { break }
                let destination = Self.destination(for: items[index], under: destinationRoot)
                // A partial is never a finished file, whatever is in it. Remove any the earlier
                // run left before anything looks at the destination — with the same lstat-first
                // removal `copyAndVerify` uses, which deletes a symlink rather than following it.
                if mode != .verify {
                    let partial = Self.partialURL(for: destination)
                    if Self.exists(partial.path) { try? fm.removeItem(at: partial) }
                }

                var outcome: ResumeOutcome
                var thrown: Error?
                if let prior = plan.priorStates[index] {
                    let io = ResumeIO(engine: self, algorithm: algorithm,
                                      budget: plannedVerify[index]) { fileBytes, jobBytes in
                        var live = items[index]
                        live.status = .verifying
                        // No checksum while rechecking, so the saved record never mistakes a
                        // recheck for a fresh landing (see `JournalEntry.durable`).
                        live.checksum = nil
                        live.bytesCopied = min(fileBytes, live.size)
                        items[index] = live
                        pump.record(item: live, at: index)
                        verifyInFlight.set(jobBytes)
                        publish()
                    }
                    let watch = startStopwatch()
                    verifyClock.begin(watch)
                    do {
                        outcome = try await ResumeRules.decide(
                            prior: prior, item: items[index], mode: mode,
                            source: items[index].sourceURL, destination: destination,
                            algorithmName: algorithm.rawValue, probe: io)
                    } catch where Self.isCancellation(error) {
                        verifyClock.end()
                        markCancelled(&items[index])
                        pump.record(item: items[index], at: index)
                        settle(index)
                        break resumeLoop
                    } catch {
                        thrown = error
                        outcome = .fail(error.localizedDescription)
                    }
                    verifyClock.end()
                    if io.bytesRead > 0 {
                        estimator.record(phase: .verify, bytes: io.bytesRead, seconds: activeSeconds(watch))
                    }
                } else if mode == .move,
                          let moved = ResumeRules.unrecordedMove(
                            mode: mode,
                            sourceExists: Self.exists(items[index].sourceURL.path),
                            destinationExists: Self.exists(destination.path)) {
                    outcome = moved
                } else {
                    continue
                }
                if case .fail = outcome, let lost = await driveLoss(of: items[index], after: thrown) {
                    // Missing or unreadable because its drive went, not because the file did. Left
                    // at what its record says, for the next resume to settle.
                    stopForLostDrive(index, lost)
                    break resumeLoop
                }
                resumeOutcomes[index] = outcome
                await settleResumed(index, outcome)
                if summary.driveLost != nil { break resumeLoop }
            }
            verifyInFlight.set(0)
            inRecheckPhase = false
            publish()
        }

        // Per-file loop. Errors are contained to the file; cancellation breaks out.
        itemLoop: for index in items.indices {
            if isCancelled || summary.driveLost != nil { break }
            // Already settled by the resume pass: kept, failed, or moved.
            if let outcome = resumeOutcomes[index], !outcome.needsTransfer { continue }

            var destination = Self.destination(for: items[index], under: destinationRoot)

            do {
                switch mode {
                case .verify:
                    // No in-flight evidence in this mode: each file is read twice, source then
                    // destination, but progress only follows the first read — so a file half way
                    // through would look twice as fast as it turns out to be.
                    let watch = startStopwatch()
                    try await verifyItem(&items[index], destination: destination, algorithm: algorithm,
                                         index: index, pump: pump,
                                         onProgress: { bytes in
                                             verifyInFlight.set(bytes)
                                             publish()
                                         })
                    estimator.record(phase: .verify, bytes: items[index].size,
                                     seconds: activeSeconds(watch))
                    // verifyItem sets the final status (.done/.doneNoVerify, or .failed for a
                    // symlink-target mismatch it handles without throwing). Push that final state
                    // to the UI and update the tallies — otherwise good files stay stuck showing
                    // "Verifying…" and the overall progress never completes.
                    if items[index].status == .failed {
                        summary.failed += 1
                    } else {
                        summary.succeeded += 1
                    }
                    pump.record(item: items[index], at: index)
                    settle(index)

                case .copy, .move:
                    // Conflict handling (lstat-style existence check so broken symlinks count too).
                    var overwriting = false
                    if Self.exists(destination.path),
                       resumeOutcomes[index]?.overwritesWithoutAsking == true {
                        // A resumed file whose destination path is already the job's own: its
                        // copy from before the interruption, or a file the user chose to
                        // overwrite then (see `ResumeOutcome.redo`). Asking again would be asking
                        // about a file this job wrote.
                        overwriting = true
                    } else if Self.exists(destination.path) {
                        let resolution: ConflictResolution
                        if let sticky = stickyChoice {
                            resolution = ConflictResolution(choice: sticky, applyToAll: true)
                        } else {
                            // The prompt is modal to the user — make sure everything already
                            // observed is on screen before it appears.
                            await pump.flush()
                            resolution = await delegate.engineResolveConflict(item: items[index], existingURL: destination)
                        }
                        if resolution.applyToAll { stickyChoice = resolution.choice }

                        switch resolution.choice {
                        case .skip:
                            items[index].status = .skipped
                            items[index].message = "Already exists in destination"
                            summary.skipped += 1
                            pump.record(item: items[index], at: index)
                            settle(index)
                            continue itemLoop
                        case .keepBoth:
                            destination = Self.availableURL(for: destination)
                            items[index].destinationName = destination.lastPathComponent
                        case .overwrite:
                            overwriting = true
                        }
                    }

                    var verdictPending = false
                    if items[index].isSymlink {
                        try copySymlink(items[index].sourceURL, to: destination,
                                        overwriting: overwriting, removeSource: mode == .move)
                        items[index].status = .doneNoVerify
                        items[index].message = mode == .move ? "Symlink moved" : "Symlink copied"
                    } else if isRename[index], Self.exists(items[index].sourceURL.path) {
                        // The `exists` is for a source that has disappeared since the job was
                        // planned. Its volume could no longer be looked up, so it always fell
                        // through to the copy below and failed there — before anything at the
                        // destination was touched, which matters when overwriting. It still does.
                        if overwriting { try fm.removeItem(at: destination) }
                        try fm.moveItem(at: items[index].sourceURL, to: destination)
                        items[index].status = .doneNoVerify
                        items[index].message = "Moved on same volume (rename, no data rewritten)"
                        items[index].bytesCopied = items[index].size
                    } else {
                        // While this copy runs, the previous file is being read back — so the
                        // copy itself must not also verify. `copyAndVerify` is told to defer.
                        let copyPolicy = pipelineVerification ? .afterAll : verification
                        let timings = try await copyAndVerify(
                            &items[index], destination: destination,
                            overwriting: overwriting, algorithm: algorithm,
                            policy: copyPolicy, index: index, pump: pump,
                            carriesExtendedMetadata: carriesExtendedMetadata,
                            copyClock: copyClock, verifyClock: verifyClock,
                            onCopyProgress: { bytes in
                                copyInFlight = bytes
                                publish()
                            },
                            onVerifyProgress: { bytes in
                                copyInFlight = plannedCopy[index]
                                verifyInFlight.set(bytes)
                                publish()
                            })
                        estimator.record(phase: .copy, bytes: items[index].size,
                                         seconds: timings.copySeconds)
                        if let verifySeconds = timings.verifySeconds {
                            estimator.record(phase: .verify, bytes: items[index].size,
                                             seconds: verifySeconds)
                        }

                        if pipelineVerification {
                            // The previous file's read-back ran underneath the copy above;
                            // take its verdict now, then start this file's.
                            if let entry = pending {
                                pending = nil
                                await collectVerification(entry)
                            }
                            creditCopy(index)
                            summary.bytesCopied += items[index].size
                            pending = launchVerification(index, destination: destination,
                                                         deleteSource: mode == .move)
                            if pending == nil {
                                // No checksum to compare against — nothing to verify.
                                items[index].status = .doneNoVerify
                                items[index].message = "Copied (no checksum captured)"
                                summary.succeeded += 1
                                pump.record(item: items[index], at: index)
                                creditVerify(index)
                            }
                            continue itemLoop
                        }

                        if verification == .afterAll {
                            // Verdict (and, for moves, source deletion) waits for the verification pass.
                            deferred.append(DeferredEntry(index: index, destination: destination,
                                                          deleteSourceAfterVerify: mode == .move))
                            verdictPending = true
                        } else if mode == .move {
                            // Source is deleted only after the copy completed (and verified, per policy).
                            try fm.removeItem(at: items[index].sourceURL)
                        }
                    }

                    if !verdictPending { summary.succeeded += 1 }
                    summary.bytesCopied += items[index].size
                    pump.record(item: items[index], at: index)
                    if verification == .afterAll && plannedVerify[index] > 0 {
                        // Only the copy half is finished; the read-back is still owed.
                        creditCopy(index)
                    } else {
                        settle(index)
                    }
                }
            } catch is CancellationError {
                markCancelled(&items[index]); pump.record(item: items[index], at: index); settle(index); break
            } catch TransferError.cancelled {
                markCancelled(&items[index]); pump.record(item: items[index], at: index); settle(index); break
            } catch {
                if let lost = await driveLoss(of: items[index], after: error) {
                    stopForLostDrive(index, lost)
                    break itemLoop
                }
                items[index].status = .failed
                items[index].message = error.localizedDescription
                summary.failed += 1
                pump.record(item: items[index], at: index)
                settle(index)
            }
        }

        // Whatever ended the loop — completion, cancellation, or a fatal error on the last
        // file — a read-back may still be running underneath it.
        if let entry = pending {
            pending = nil
            await collectVerification(entry)
        }

        func settleUnverifiedAfterCancel() {
            for entry in deferred where items[entry.index].status == .copied || items[entry.index].status == .verifying {
                items[entry.index].status = .doneNoVerify
                items[entry.index].message = "Copied (not verified — cancelled)"
                items[entry.index].bytesCopied = items[entry.index].size
                summary.succeeded += 1
                pump.record(item: items[entry.index], at: entry.index)
            }
        }

        if isCancelled {
            summary.cancelled = true
            for index in items.indices where items[index].status == .pending {
                markCancelled(&items[index])
                pump.record(item: items[index], at: index)
            }
            settleUnverifiedAfterCancel()
        } else if !deferred.isEmpty && summary.driveLost == nil {
            // ── Phase 2: end-of-job verification pass ──────────────────────────
            // Every copied file is read back from the destination disk and compared
            // against the checksum captured while copying. For moves, the source is
            // deleted only here, after its copy proves clean.
            inVerificationPhase = true
            let verifyTotal = deferred.reduce(Int64(0)) { $0 + items[$1.index].size }
            await pump.flush()
            await delegate.engineDidBeginVerificationPhase(fileCount: deferred.count, totalBytes: verifyTotal)

            verifyLoop: for entry in deferred {
                var item = items[entry.index]
                item.status = .verifying
                item.bytesCopied = 0
                items[entry.index] = item
                pump.record(item: item, at: entry.index)

                let watch = startStopwatch()
                verifyClock.begin(watch)
                do {
                    let destinationHex = try await hashFile(entry.destination, algorithm: algorithm,
                                                            bypassCache: true) { bytes in
                        item.bytesCopied = bytes
                        items[entry.index] = item
                        pump.record(item: item, at: entry.index)
                        verifyInFlight.set(bytes)
                        publish()
                    }
                    item.bytesCopied = item.size
                    guard destinationHex == item.checksum else {
                        throw TransferError.checksumMismatch(expected: item.checksum ?? "?", actual: destinationHex)
                    }
                    item.status = .done
                    item.message = "\(algorithm.rawValue) verified"
                    if entry.deleteSourceAfterVerify {
                        try fm.removeItem(at: item.sourceURL)
                    }
                    estimator.record(phase: .verify, bytes: item.size,
                                     seconds: activeSeconds(watch))
                    summary.succeeded += 1
                } catch where Self.isCancellation(error) {
                    summary.cancelled = true
                    items[entry.index] = item
                    settleUnverifiedAfterCancel()
                    break verifyLoop
                } catch {
                    items[entry.index] = item
                    if let lost = await driveLoss(of: item, after: error) {
                        stopForLostDrive(entry.index, lost, status: .copied)
                        break verifyLoop
                    }
                    item.status = .failed
                    item.message = error.localizedDescription
                    item.bytesCopied = item.size
                    summary.failed += 1
                }
                verifyClock.end()

                items[entry.index] = item
                pump.record(item: item, at: entry.index)
                verifySettled += plannedVerify[entry.index]
                if plannedVerify[entry.index] > 0 { verifyFilesDone += 1 }
                verifyInFlight.set(0)
                publish()
            }
            verifyClock.end()
            inVerificationPhase = false
        }

        // Copy folder metadata (dates, permissions, xattrs) deepest-first so parents are stamped last,
        // then — for moves — remove source folders that are now empty.
        if mode != .verify && !summary.cancelled && summary.driveLost == nil {
            // Depth is worked out once per folder and the sort compares the numbers. Splitting
            // both paths inside the comparison did it again for every pair the sort looked at,
            // thousands of folders deep into a large tree. The comparisons come out the same,
            // so the order does too.
            let byDepth = plan.directorySources
                .map { (depth: $0.relative.components(separatedBy: "/").count, entry: $0) }
                .sorted { $0.depth > $1.depth }
                .map { $0.entry }
            for entry in byDepth {
                let destDir = destinationRoot.appendingPathComponent(entry.relative)
                copyMetadata(from: entry.source, to: destDir, extended: carriesExtendedMetadata)
            }
            if mode == .move {
                for entry in byDepth {
                    removeDirectoryIfEmpty(entry.source)
                }
            }
        }

        summary.elapsed = Date().timeIntervalSince(start)
        summary.estimatorSnapshot = estimator.snapshot
        copyInFlight = 0
        verifyInFlight.set(0)
        copySettled = copyWorkTotal
        verifySettled = verifyWorkTotal
        dataSettled = plan.totalBytes
        publish()
        await pump.flush()
        return summary
    }

    private func markCancelled(_ item: inout FileItem) {
        item.status = .skipped
        item.message = "Cancelled"
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case TransferError.cancelled = error { return true }
        return false
    }

    // MARK: - Copy + verify

    /// How long each phase of one file took, so the caller can fold it into the estimator.
    /// Returned rather than recorded here: the progress closures read the estimator to publish
    /// an ETA, and holding it `inout` across this call would overlap that read.
    struct PhaseTimings {
        var copySeconds: TimeInterval = 0
        var verifySeconds: TimeInterval?
    }

    private func copyAndVerify(_ item: inout FileItem,
                               destination: URL,
                               overwriting: Bool,
                               algorithm: HashAlgorithm,
                               policy: VerificationPolicy,
                               index: Int,
                               pump: ProgressPump,
                               carriesExtendedMetadata: Bool,
                               copyClock: RunClock,
                               verifyClock: RunClock,
                               onCopyProgress: (Int64) -> Void,
                               onVerifyProgress: (Int64) -> Void) async throws -> PhaseTimings {
        let fm = FileManager.default
        item.status = .copying
        pump.record(item: item, at: index)

        // Write into a hidden partial file, then rename into place. The final path
        // never holds a half-written file, even if the app dies mid-copy.
        let partial = Self.partialURL(for: destination)
        // Clear out a partial left by a run that died. There almost never is one, and asking
        // FileManager to remove a file that is not there makes it build an error for us to
        // throw away — once per file. `lstat` answers first, for about a microsecond.
        if Self.exists(partial.path) {
            try? fm.removeItem(at: partial)
        }

        let copyWatch = startStopwatch()
        copyClock.begin(copyWatch)
        defer { copyClock.end() }   // also covers a copy that throws
        let sourceHex: String
        do {
            sourceHex = try await copyChunked(from: item.sourceURL, to: partial,
                                              expectedSize: item.size, algorithm: algorithm,
                                              stampMetadataOnDescriptor: !carriesExtendedMetadata,
                                              flushBeforeReadBack: policy != .off) { bytes in
                item.bytesCopied = bytes
                pump.record(item: item, at: index)
                onCopyProgress(bytes)
            }
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }

        // On a volume that stores xattrs and ACLs itself, carry them. On one that does not,
        // `copyChunked` already stamped permissions and timestamps onto the open descriptor —
        // going through copyfile here would make macOS write an AppleDouble "._" twin for
        // every file, which measured 5.5 ms each on ExFAT against 0.4 ms for the stamp.
        if carriesExtendedMetadata {
            copyMetadata(from: item.sourceURL, to: partial, extended: true)
        }

        do {
            if overwriting, Self.exists(destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: partial, to: destination)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }

        var timings = PhaseTimings(copySeconds: activeSeconds(copyWatch))
        // The copy is over, so it has nothing more to say about speed — the read-back below must
        // not be mistaken for a copy that has stopped moving.
        copyClock.end()

        item.bytesCopied = item.size
        item.checksum = sourceHex

        switch policy {
        case .off:
            item.status = .doneNoVerify
            item.message = "Copied (verification off)"
            return timings
        case .afterAll:
            item.status = .copied
            item.message = "Copied — verification queued"
            return timings
        case .perFile:
            break
        }

        item.status = .verifying
        item.bytesCopied = 0
        pump.record(item: item, at: index)

        // Independent read-back with the unified buffer cache bypassed, so we verify
        // what actually landed on disk rather than what the cache remembers.
        let verifyWatch = startStopwatch()
        verifyClock.begin(verifyWatch)
        defer { verifyClock.end() }
        let destinationHex = try await hashFile(destination, algorithm: algorithm, bypassCache: true) { bytes in
            item.bytesCopied = bytes
            pump.record(item: item, at: index)
            onVerifyProgress(bytes)
        }
        timings.verifySeconds = activeSeconds(verifyWatch)
        item.bytesCopied = item.size
        guard destinationHex == sourceHex else {
            throw TransferError.checksumMismatch(expected: sourceHex, actual: destinationHex)
        }

        item.status = .done
        item.message = "\(algorithm.rawValue) verified"
        return timings
    }

    /// Pipelined copy: while chunk N is being hashed and written, chunk N+1 is already
    /// being read on a child task into a second buffer. Two reusable page-aligned buffers,
    /// zero per-chunk allocations. Throws only after the in-flight read-ahead has landed,
    /// so a buffer is never freed while a read into it is still running.
    private func copyChunked(from source: URL,
                             to destination: URL,
                             expectedSize: Int64,
                             algorithm: HashAlgorithm,
                             stampMetadataOnDescriptor: Bool,
                             flushBeforeReadBack: Bool,
                             onProgress: (Int64) -> Void) async throws -> String {
        // Created before the source is opened, as it always was: when neither end can be
        // opened, the error reported is the destination's.
        let output = try Self.createPartial(atPath: destination.path)
        defer { try? output.close() }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        _ = fcntl(input.fileDescriptor, F_RDAHEAD, 1)
        // Preallocation only pays off for files big enough to fragment; on a folder of
        // small sidecars it's a wasted fcntl per file.
        let isLargeFile = expectedSize >= Int64(Self.smallFileThreshold)
        if isLargeFile {
            Self.preallocate(output.fileDescriptor, size: expectedSize)
        }

        // Write straight through to the device rather than through the unified buffer cache.
        //
        // Two reasons, and the second is the important one. A 1.5 TB copy that goes through the
        // cache evicts everything else the machine had resident. And a file that is still in the
        // cache when the verification pass reads it back is verified against memory, not against
        // the platter — F_NOCACHE on the *read* side cannot fix that, because it only stops that
        // descriptor from filling the cache; it does not evict pages the write already put there.
        // Bypassing on the way in is what makes the read-back a real check of what landed.
        //
        // Costs about 10% of write throughput (measured 174.5 vs 195 MB/s on ExFAT over USB).
        // Left off below the threshold: sidecars are cheap to re-read, and forcing every 4 KB
        // file to the device would be a poor trade on a folder of tens of thousands of them.
        let bypassWriteCache = isLargeFile
        if bypassWriteCache {
            _ = fcntl(output.fileDescriptor, F_NOCACHE, 1)
        }

        let inFD = input.fileDescriptor
        let outFD = output.fileDescriptor
        let hasher = algorithm.makeHasher()
        // Size the buffers to the file. Always allocating two 8 MiB blocks meant a 4 KB XMP
        // sidecar cost 16 MiB of page-aligned allocation to copy (and another 16 MiB to
        // verify) — pure overhead repeated tens of thousands of times on a photo ingest.
        let bufferSize = Self.bufferSize(for: expectedSize)
        var front = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16384)
        var back = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16384)
        defer { front.deallocate(); back.deallocate() }

        var total: Int64 = 0
        var sinceLastFlush: Int64 = 0
        var frontLength = try (await Self.readFull(inFD, into: front)).get()

        while frontLength > 0 {
            try await checkpoint()
            let readTarget = back
            async let pendingRead = Self.readFull(inFD, into: readTarget)
            // Hash and write the same chunk at the same time. Neither mutates the buffer, so
            // they can share it; previously the hash ran to completion before the write was
            // even issued, making the per-chunk cost read ∥ (hash + write) instead of
            // read ∥ hash ∥ write. Worth a few percent against a 195 MB/s USB disk and 30-40%
            // when both ends are fast local volumes.
            let hashTarget = front
            let hashLength = frontLength
            async let pendingHash: Void = Self.hashChunk(hasher, hashTarget, count: hashLength)

            let writeError = await Self.writeFull(outFD, from: front, count: frontLength)
            if writeError == nil {
                total += Int64(frontLength)
                sinceLastFlush += Int64(frontLength)
                onProgress(total)
            }

            // Land both children before any throw, so a buffer is never freed while a read or
            // a hash is still running in it.
            await pendingHash
            let readResult = await pendingRead
            if let writeError { throw writeError }

            // Periodic flush exists only to stop the OS write-behind cache from ballooning and
            // dumping the whole backlog at once near the end of a big copy. With F_NOCACHE there
            // is no backlog to dump, and the flush would be pure cost — on a drive doing internal
            // rewrites (SMR) an fsync can block for seconds, thousands of times over a large job.
            if !bypassWriteCache, sinceLastFlush >= Self.flushInterval {
                await Self.flush(outFD)
                sinceLastFlush = 0
            }

            swap(&front, &back)
            frontLength = try readResult.get()
        }

        // Stamp after the final write — writing bumps the modification time — and before the
        // flush, so the metadata lands with the data.
        if stampMetadataOnDescriptor {
            Self.stampBasicMetadata(from: inFD, onto: outFD)
        }

        // The flush exists so the verification pass reads the platter rather than a
        // write-behind buffer. With no verification to come it buys nothing, and on ExFAT it
        // is the single most expensive thing in a small-file copy — measured at roughly 9 ms
        // per file against 3.7 ms for the whole write. Let the OS write out on its own
        // schedule then, which is what cp and Finder do.
        if flushBeforeReadBack {
            try? output.synchronize()
        }
        return hasher.finalizedHex()
    }

    /// Pipelined hash: chunk N+1 is read while chunk N is hashed.
    private func hashFile(_ url: URL,
                          algorithm: HashAlgorithm,
                          bypassCache: Bool,
                          onProgress: (Int64) -> Void = { _ in }) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        // F_NOCACHE keeps this read from filling the page cache; F_RDAHEAD still lets the
        // kernel prefetch ahead of us. They are not alternatives — the read-back wants both.
        if bypassCache { _ = fcntl(fd, F_NOCACHE, 1) }
        _ = fcntl(fd, F_RDAHEAD, 1)

        let hasher = algorithm.makeHasher()
        // Right-size to the file, as in copyChunked — the verification pass would otherwise
        // allocate 16 MiB to read back a 4 KB sidecar. `fstat` on the descriptor we already
        // hold, rather than a path lookup that rebuilds the whole attribute dictionary.
        let fileSize = Self.size(ofDescriptor: fd)
        let bufferSize = Self.bufferSize(for: fileSize ?? Int64(Self.chunkSize))
        var front = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16384)
        var back = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16384)
        defer { front.deallocate(); back.deallocate() }

        var total: Int64 = 0
        var frontLength = try (await Self.readFull(fd, into: front)).get()

        while frontLength > 0 {
            try await checkpoint()
            let readTarget = back
            async let pendingRead = Self.readFull(fd, into: readTarget)
            let hashTarget = front
            let hashLength = frontLength
            async let pendingHash: Void = Self.hashChunk(hasher, hashTarget, count: hashLength)

            total += Int64(frontLength)
            onProgress(total)

            await pendingHash
            let readResult = await pendingRead
            swap(&front, &back)
            frontLength = try readResult.get()
        }
        return hasher.finalizedHex()
    }

    // MARK: - Raw I/O primitives

    /// Wraps a raw buffer pointer so it can cross the `@Sendable` boundary into `ioQueue`'s
    /// closure. Safe here: each read/write call owns its buffer exclusively for the call's
    /// duration — the two chunks in flight during pipelining are always distinct allocations,
    /// never aliased, so there is no real data race for the compiler to have caught.
    private struct UnsafeBufferBox: @unchecked Sendable {
        let buffer: UnsafeMutableRawBufferPointer
    }

    /// Reads until the buffer is full or EOF. The blocking syscall runs on `ioQueue`, never
    /// on Swift's cooperative pool. Never throws so it can run as a read-ahead child task
    /// whose failure is surfaced only when awaited.
    private static func readFull(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer) async -> Result<Int, Error> {
        let box = UnsafeBufferBox(buffer: buffer)
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                let buffer = box.buffer
                var offset = 0
                while offset < buffer.count {
                    let n = read(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if n == 0 { break }
                    if n < 0 {
                        if errno == EINTR { continue }
                        continuation.resume(returning: .failure(Self.posixError("Reading", errno)))
                        return
                    }
                    offset += n
                }
                continuation.resume(returning: .success(offset))
            }
        }
    }

    /// Writes the full buffer. The blocking syscall runs on `ioQueue`, never on Swift's
    /// cooperative pool — see `readFull`.
    private static func writeFull(_ fd: Int32, from buffer: UnsafeMutableRawBufferPointer, count: Int) async -> Error? {
        let box = UnsafeBufferBox(buffer: buffer)
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                let buffer = box.buffer
                var offset = 0
                while offset < count {
                    let n = write(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        continuation.resume(returning: Self.posixError("Writing", errno))
                        return
                    }
                    offset += n
                }
                continuation.resume(returning: nil)
            }
        }
    }

    /// A byte count written by one task and read by another. Used for the read-back progress
    /// of a pipelined verification, which runs while the copy loop is on the next file.
    final class ByteCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int64 = 0
        var bytes: Int64 { lock.withLock { count } }
        func set(_ value: Int64) { lock.withLock { count = value } }
    }

    /// One file's read-back running alongside the next file's copy.
    private struct PipelinedVerification {
        let index: Int
        let size: Int64
        let expectedHash: String
        let deleteSourceAfterVerify: Bool
        let task: Task<ReadBack, Error>
    }

    /// What a finished read-back hands back: the hash, and how long the reading itself took.
    private struct ReadBack: Sendable {
        let hex: String
        let seconds: TimeInterval
    }

    /// Carries a hasher into `ioQueue`'s closure. Safe: exactly one hash runs at a time — the
    /// caller awaits each chunk's hash before starting the next — so the hasher is never
    /// touched concurrently, only from a different thread than the one that made it.
    private struct HasherBox: @unchecked Sendable {
        let hasher: StreamingHasher
    }

    /// Hashes one chunk off the cooperative pool, so it can run alongside the write of the
    /// same buffer instead of in front of it.
    private static func hashChunk(_ hasher: StreamingHasher,
                                  _ buffer: UnsafeMutableRawBufferPointer,
                                  count: Int) async {
        let hasherBox = HasherBox(hasher: hasher)
        let bufferBox = UnsafeBufferBox(buffer: buffer)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                hasherBox.hasher.update(buffer: UnsafeRawBufferPointer(
                    start: bufferBox.buffer.baseAddress, count: count))
                continuation.resume()
            }
        }
    }

    /// Cheap durability flush (not the heavier F_FULLFSYNC used once at the end of a copy) —
    /// just enough to keep the OS write-behind cache from ballooning during a large write.
    private static func flush(_ fd: Int32) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                _ = fsync(fd)
                continuation.resume()
            }
        }
    }

    private static func posixError(_ verb: String, _ code: Int32) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "\(verb) failed: \(String(cString: strerror(code)))"])
    }

    /// Creates the partial file and opens it for writing, in one `open(2)`.
    ///
    /// This was `FileManager.createFile` followed by `FileHandle(forWritingTo:)`: one call to
    /// make an empty file and a second path lookup to open it. `createFile` is also far from a
    /// bare create — Foundation writes the (empty) contents atomically, to a temporary file it
    /// then renames into place. So every file copied cost an extra create and an extra rename
    /// on the destination, on top of the rename that moves the finished partial into place, and
    /// on ExFAT directory work like that is the dominant cost of a small file. Do not put
    /// `createFile` back.
    ///
    /// `O_EXCL` keeps the result the same. The caller has just removed any stale partial, so
    /// normally nothing is there. If something still is, it is something that could not be
    /// removed, and the old rename-over-it would have failed for the same reason the removal
    /// did; this fails too, with the same error. It also means a symlink squatting on the
    /// partial's name is never followed — the write can only ever land in a file made here.
    ///
    /// The mode is what Foundation asks for as well; the real permissions are stamped from
    /// the source once the data is written.
    private static func createPartial(atPath path: String) throws -> FileHandle {
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw TransferError.cannotCreateFile(path) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Best-effort contiguous preallocation of the destination — reduces fragmentation and
    /// allocation-table churn, which matters on ExFAT/FAT32. Ignored where unsupported.
    private static func preallocate(_ fd: Int32, size: Int64) {
        guard size > 0 else { return }
        var store = fstore_t(fst_flags: UInt32(F_ALLOCATECONTIG),
                             fst_posmode: F_PEOFPOSMODE,
                             fst_offset: 0,
                             fst_length: off_t(size),
                             fst_bytesalloc: 0)
        if fcntl(fd, F_PREALLOCATE, &store) == -1 {
            store.fst_flags = UInt32(F_ALLOCATEALL)
            _ = fcntl(fd, F_PREALLOCATE, &store)
        }
    }

    // MARK: - Verify-only mode

    private func verifyItem(_ item: inout FileItem,
                            destination: URL,
                            algorithm: HashAlgorithm,
                            index: Int,
                            pump: ProgressPump,
                            onProgress: (Int64) -> Void) async throws {
        let fm = FileManager.default
        guard Self.exists(destination.path) else {
            throw TransferError.destinationMissing
        }

        if item.isSymlink {
            let sourceTarget = try fm.destinationOfSymbolicLink(atPath: item.sourceURL.path)
            let destTarget = try? fm.destinationOfSymbolicLink(atPath: destination.path)
            guard destTarget == sourceTarget else {
                item.message = "Symlink targets differ"
                item.status = .failed
                return
            }
            item.status = .doneNoVerify
            item.message = "Symlink target matches"
            return
        }

        item.status = .verifying
        pump.record(item: item, at: index)

        var localItem = item
        let sourceHex = try await hashFile(item.sourceURL, algorithm: algorithm, bypassCache: false) { bytes in
            localItem.bytesCopied = bytes
            pump.record(item: localItem, at: index)
            onProgress(bytes)
        }
        let destinationHex = try await hashFile(destination, algorithm: algorithm, bypassCache: true)

        item.checksum = sourceHex
        item.bytesCopied = item.size
        guard sourceHex == destinationHex else {
            throw TransferError.checksumMismatch(expected: sourceHex, actual: destinationHex)
        }
        item.status = .done
        item.message = "\(algorithm.rawValue) match"
    }

    // MARK: - Helpers

    private func copySymlink(_ source: URL, to destination: URL, overwriting: Bool, removeSource: Bool) throws {
        let fm = FileManager.default
        let target = try fm.destinationOfSymbolicLink(atPath: source.path)
        if overwriting {
            try? fm.removeItem(at: destination)
        }
        try fm.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
        if removeSource {
            try fm.removeItem(at: source)
        }
    }

    /// Copies permissions, timestamps and — when `extended` — extended attributes and ACLs,
    /// without touching file data. Used for directories, and for files on volumes that carry
    /// extended metadata natively; everything else is stamped on the open descriptor instead.
    private func copyMetadata(from source: URL, to destination: URL, extended: Bool) {
        // COPYFILE_ACL | COPYFILE_STAT | COPYFILE_XATTR
        let flags = copyfile_flags_t(extended ? ((1 << 0) | (1 << 1) | (1 << 2)) : (1 << 1))
        if copyfile(source.path, destination.path, nil, flags) != 0 {
            // Fallback: at least preserve dates and permissions.
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: source.path) {
                var preserved: [FileAttributeKey: Any] = [:]
                for key: FileAttributeKey in [.creationDate, .modificationDate, .posixPermissions] {
                    if let value = attrs[key] { preserved[key] = value }
                }
                try? fm.setAttributes(preserved, ofItemAtPath: destination.path)
            }
        }
    }

    /// Carries permissions and all three timestamps straight between open descriptors.
    /// Measured at roughly 15× the speed of the `copyfile` path on an ExFAT destination,
    /// and it never creates an AppleDouble side file.
    private static func stampBasicMetadata(from source: Int32, onto destination: Int32) {
        var info = stat()
        guard fstat(source, &info) == 0 else { return }

        // Creation time needs setattrlist; futimens only carries access and modification.
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var created = info.st_birthtimespec
        _ = fsetattrlist(destination, &request, &created, MemoryLayout<timespec>.size, 0)

        var times = [info.st_atimespec, info.st_mtimespec]
        _ = futimens(destination, &times)
        _ = fchmod(destination, info.st_mode & 0o7777)
    }

    private func removeDirectoryIfEmpty(_ url: URL) {
        let fm = FileManager.default
        guard var contents = try? fm.contentsOfDirectory(atPath: url.path) else { return }
        if contents == [".DS_Store"] {
            try? fm.removeItem(at: url.appendingPathComponent(".DS_Store"))
            contents = (try? fm.contentsOfDirectory(atPath: url.path)) ?? ["?"]
        }
        if contents.isEmpty {
            try? fm.removeItem(at: url)
        }
    }

    /// The identity of the volume holding `url`, or nil when the system will not say.
    private static func volumeIdentifier(of url: URL) -> NSObjectProtocol? {
        let values = try? url.resourceValues(forKeys: [.volumeIdentifierKey])
        return values?.volumeIdentifier
    }

    /// Whether `url` is on the volume `volume` identifies. False when either is unknown, which
    /// sends a move down the copy, verify, then delete path — the one that is safe wherever the
    /// file really is.
    private static func isOnVolume(_ volume: NSObjectProtocol?, _ url: URL) -> Bool {
        guard let volume, let other = volumeIdentifier(of: url) else { return false }
        return other.isEqual(volume)
    }

    // MARK: - Drive loss

    /// After a device error, how many times — `unmountGraceInterval` apart — to look again for
    /// the folders going, before calling the file bad: two seconds in all.
    private static let unmountGraceChecks = 20
    private static let unmountGraceInterval: UInt64 = 100_000_000

    /// The folders a plan's files come from that are there now (see `sourceFolder(of:)`).
    /// Worked out from the files themselves, so that this set and the lookups made in it later
    /// are spelled alike: the folders the plan lists can be spelled differently from the files
    /// found in them (on macOS, `/var/…` against the `/private/var/…` a folder listing gives).
    static func presentSourceFolders(in plan: TransferPlan) -> Set<String> {
        Set(plan.items.map(sourceFolder(of:))).filter(folderIsThere)
    }

    /// The folder an item's source was picked from: the folder the user added that holds it,
    /// or, for a file added on its own, the folder it sits in. Spelled by `PathText`, from the
    /// path's text: asking the disk would spell it differently once the folder has gone.
    static func sourceFolder(of item: FileItem) -> String {
        let depth = item.relativePath.split(separator: "/").count
        let parts = PathText.components(item.sourceURL.path)
        return "/" + parts.dropLast(max(depth - 1, 1)).joined(separator: "/")
    }

    /// Why a run cannot go on with `item`, if a folder it needs has vanished: the destination
    /// folder, or the watched folder its source is in. Nil while both are there.
    static func missingFolder(for item: FileItem, destinationRoot: URL,
                              watchedSources: Set<String>) -> String? {
        if !folderIsThere(destinationRoot.path) {
            return "The destination folder “\(destinationRoot.lastPathComponent)” is no longer "
                + "available (\(destinationRoot.path)). Its drive may have been disconnected."
        }
        let source = sourceFolder(of: item)
        if watchedSources.contains(source), !folderIsThere(source) {
            return "The source folder “\((source as NSString).lastPathComponent)” is no longer "
                + "available (\(source)). Its drive may have been disconnected."
        }
        return nil
    }

    /// Whether a folder is reachable. Follows a symlink: one pointing at an unplugged drive is
    /// itself still there, and what it leads to is not.
    private static func folderIsThere(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0
    }

    /// Errors a drive gives as it goes away, as opposed to those a bad or missing file gives.
    static func isDeviceError(_ error: Error) -> Bool {
        let deviceCodes: Set<Int32> = [EIO, ENXIO, ENODEV, ENOTCONN, ESTALE]
        var next: NSError? = error as NSError
        for _ in 0..<4 {
            guard let current = next else { return false }
            if current.domain == NSPOSIXErrorDomain,
               deviceCodes.contains(Int32(truncatingIfNeeded: current.code)) {
                return true
            }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Where an item lands: its path under the root or, once a Keep Both rename has been chosen
    /// for it (earlier in this run, or before an interruption), that name in the same folder.
    static func destination(for item: FileItem, under root: URL) -> URL {
        let natural = root.appendingPathComponent(item.relativePath)
        guard let renamed = item.destinationName else { return natural }
        return natural.deletingLastPathComponent().appendingPathComponent(renamed)
    }

    /// The hidden file a copy is written into before it is renamed into place.
    static func partialURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).vcpart")
    }

    /// Read-back bytes a resume plans to spend on a file before it knows what the disk holds:
    /// reading the destination back, wherever there is a checksum to compare it to (or, for a
    /// file caught mid-copy, a source to compare it with).
    private static func recheckBytes(for prior: PriorState, size: Int64) -> Int64 {
        switch prior {
        case .completed(_, let checksum, _), .failed(let checksum, _):
            return checksum == nil ? 0 : size
        case .landed, .started:
            return size
        case .skipped:
            return 0
        }
    }

    /// The engine's side of `ResumeProbe`: real `lstat`s and real read-backs, shown as the
    /// file's progress while they run.
    private final class ResumeIO: ResumeProbe {
        private let engine: TransferEngine
        private let algorithm: HashAlgorithm
        /// What the ledger planned for this file's recheck; job progress never runs past it.
        private let budget: Int64
        /// (bytes into the file being read, bytes this file's recheck has read in all).
        private let report: (Int64, Int64) -> Void
        private(set) var bytesRead: Int64 = 0

        init(engine: TransferEngine, algorithm: HashAlgorithm, budget: Int64,
             report: @escaping (Int64, Int64) -> Void) {
            self.engine = engine
            self.algorithm = algorithm
            self.budget = budget
            self.report = report
        }

        func exists(_ url: URL) -> Bool { TransferEngine.exists(url.path) }

        func isSymlink(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
        }

        func fileSize(_ url: URL) -> Int64? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            return Int64(info.st_size)
        }

        /// From the disk, not the cache — the same read-back a verification does.
        func hashDestination(_ url: URL) async throws -> String {
            try await hash(url, bypassCache: true)
        }

        func hashSource(_ url: URL) async throws -> String {
            try await hash(url, bypassCache: false)
        }

        private func hash(_ url: URL, bypassCache: Bool) async throws -> String {
            let base = bytesRead
            report(0, min(base, budget))
            return try await engine.hashFile(url, algorithm: algorithm, bypassCache: bypassCache) { bytes in
                self.bytesRead = base + bytes
                self.report(bytes, min(base + bytes, self.budget))
            }
        }
    }

    /// Finds a non-conflicting sibling name: "file 2.txt", "file 3.txt", …
    public static func availableURL(for url: URL) -> URL {
        let directory = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !exists(candidate.path) {
                return candidate
            }
            counter += 1
        }
    }
}
