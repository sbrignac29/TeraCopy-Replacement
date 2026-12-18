import AppKit
import SwiftUI
import VeriCopyCore

/// Owns the job list and runs queued jobs in list order.
///
/// Usually one job runs at a time. Visual Ingest jobs of projects with "Copy to several drives
/// at once" on may run side by side, up to `maxConcurrentJobs`, when they share no drive or
/// card (see `JobResources` and `startAllowedJobs`). Any other job runs alone. Each running
/// job has a `JobRun`, which is its engine's delegate.
@MainActor
final class QueueViewModel: ObservableObject {

    static let shared = QueueViewModel()

    @Published var jobs: [TransferJob] = []
    @Published var selectedJobID: UUID?
    @Published var queueActive = false
    @Published var conflict: ConflictPrompt?
    @Published var alertMessage: String?
    /// The job whose name is being edited in the sidebar. Lives here so the Job menu's
    /// Rename can start the same inline edit the context menu does.
    @Published var renamingJobID: UUID?

    private var jobCounter = 0
    /// The job currently executing. Published so surfaces like the menu-bar indicator can
    /// observe which job (and thus which job's live progress) to display.
    @Published private(set) var currentJob: TransferJob?
    /// Every running job, in the order they started. `currentJob` is the latest of them, and
    /// stays set after the last one ends until the run is over, as it always has.
    @Published private(set) var runningJobs: [TransferJob] = [] {
        didSet { if let last = runningJobs.last, last !== currentJob { currentJob = last } }
    }
    /// The jobs started and not yet wound down, including ones still getting going.
    private var runs: [UUID: JobRun] = [:]
    /// Set by Visual Ingest: what a job reads and writes, so it can run beside others. Nil,
    /// or nil for a job, means the job runs alone.
    var concurrencyResources: ((TransferJob) -> JobResources?)?
    /// Conflict questions waiting their turn behind the one being shown.
    private var waitingConflicts: [ConflictPrompt] = []
    /// Wakes the run loop when a job ends.
    private var wakeUp: CheckedContinuation<Void, Never>?
    private var stopRequested = false
    private var activityToken: NSObjectProtocol?

    // Completion notifications. Both default to inert so this type compiles and runs in the
    // headless queue test without the concrete channel classes; the app installs the real ones.
    var notificationChannels: [NotificationChannel] = []
    var notificationSettings = NotificationSettings()
    /// Summaries of jobs finished during the current queue run, for the end-of-queue rollup.
    private var completedThisRun: [TransferSummary] = []

    // Power management. Same inert-by-default convention: the headless test injects a
    // recorder, so it exercises the full end-of-run state machine without ever sleeping
    // the test machine.
    var powerController: PowerController = InertPowerController()
    var powerSettings = PowerSettings()
    /// Whether a job set up in the window (not one posted to the local API) ran this run.
    /// The queue's When Done choice applies only to such a run: a run made up entirely of API
    /// jobs never sleeps the Mac or quits, so a dashboard request cannot do either.
    private var runIncludedUserJob = false
    /// Summaries for everything the current run has executed, across any resumes. Cleared only
    /// by a fresh Start, so the end-of-run decision covers every job the user queued in that run.
    private var runSummaries: [TransferSummary] = []
    /// Drafts the current run leaves alone. Pressing one job's Copy button runs that job, not
    /// every other job the user had already set up, so those are held back. Anything set up
    /// after the run starts is not in here, so it joins the run. Reset by every fresh Start
    /// and kept across a resume, since a resume continues the same run.
    @Published private(set) var heldBackJobIDs: Set<UUID> = []
    /// The armed completion action, if any. Drives the floating countdown panel.
    @Published private(set) var pendingCompletion: PendingCompletion?
    private var completionTask: Task<Void, Never>?

    /// Where running jobs are saved so a quit or restart does not lose them. Nil until the app
    /// attaches one, so the headless tests save nothing unless they attach their own.
    private(set) var jobStore: JobStore?
    /// The lasting record of finished jobs, served by `GET /api/history`. Nil until the app
    /// attaches one, so the headless tests record nothing unless they attach their own.
    private(set) var historyLog: HistoryLog?
    struct ConflictPrompt: Identifiable {
        let id = UUID()
        let jobID: UUID
        let jobName: String
        let item: FileItem
        let existingURL: URL
        let continuation: CheckedContinuation<ConflictResolution, Never>
    }

    init() {
        newJob()
    }

    var selectedJob: TransferJob? {
        jobs.first { $0.id == selectedJobID }
    }

    var hasReadyJobs: Bool {
        jobs.contains { $0.isReady }
    }

    var hasFinishedJobs: Bool {
        jobs.contains { $0.state == .finished }
    }

    // MARK: - Job management

    @discardableResult
    func newJob(select: Bool = true) -> TransferJob {
        jobCounter += 1
        let job = TransferJob(number: jobCounter)
        jobs.append(job)
        if select { selectedJobID = job.id }
        return job
    }

    /// Removes a job from the list. For an interrupted job that also forgets its saved state,
    /// so it will not come back at the next launch; nothing at the destination is touched.
    func removeJob(_ job: TransferJob) {
        guard !job.isActive else { return }
        if job.resumeInfo != nil {
            jobStore?.remove(job.id)
            job.resumeInfo = nil
        }
        jobs.removeAll { $0.id == job.id }
        if selectedJobID == job.id { selectedJobID = jobs.last?.id }
    }

    func removeFinishedJobs() {
        let keepSelection = selectedJob?.state != .finished
        jobs.removeAll { $0.state == .finished }
        if !keepSelection { selectedJobID = jobs.last?.id }
    }

    // MARK: - Queue order

    /// The earliest list position a queued job may occupy: just below the last job that has
    /// started (running, paused or finished). Queued jobs never sit above a started job, so the
    /// list reads top to bottom in the order the queue will run.
    private var queueFloor: Int {
        (jobs.lastIndex { $0.state != .draft } ?? -1) + 1
    }

    /// Moves queued jobs. Uses SwiftUI's `onMove` convention: `destination` is the insertion
    /// point in the current list. Only queued (draft) jobs can move, and nothing can be dropped
    /// above a job that has started. Running and finished jobs keep their places, so a reorder
    /// is safe while another job is transferring.
    func moveQueuedJobs(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty,
              source.allSatisfy({ jobs.indices.contains($0) && jobs[$0].state == .draft }) else { return }
        jobs.move(fromOffsets: source, toOffset: max(destination, queueFloor))
    }

    /// Whether a queued job can move one place up (`-1`) or down (`+1`) among the queued jobs.
    func canMoveQueuedJob(_ job: TransferJob, by step: Int) -> Bool {
        queueMoveTarget(for: job, by: step) != nil
    }

    /// Moves a queued job one place up or down among the queued jobs. A no-op when it is
    /// already at the edge the queue allows.
    func moveQueuedJob(_ job: TransferJob, by step: Int) {
        guard let target = queueMoveTarget(for: job, by: step),
              let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs.move(fromOffsets: IndexSet(integer: index), toOffset: target)
    }

    /// The insertion point that moves `job` one queued place in `step`'s direction, or nil if
    /// the move would change nothing (no queued neighbour, or the started-job floor is in the way).
    private func queueMoveTarget(for job: TransferJob, by step: Int) -> Int? {
        guard job.state == .draft, let index = jobs.firstIndex(where: { $0.id == job.id }) else { return nil }
        let target: Int
        if step < 0 {
            guard let neighbour = jobs[..<index].lastIndex(where: { $0.state == .draft }) else { return nil }
            target = neighbour
        } else {
            guard let neighbour = jobs[(index + 1)...].firstIndex(where: { $0.state == .draft }) else { return nil }
            target = neighbour + 1
        }
        let clamped = max(target, queueFloor)
        // Inserting at `index` or `index + 1` leaves the list as it is.
        return (clamped == index || clamped == index + 1) ? nil : clamped
    }

    /// Moves a newly created job up the queue, ahead of waiting jobs it is allowed to pass.
    /// Visual Ingest uses it to copy a new card before waiting backups. Meant to be called
    /// once, when the job is made: nothing re-sorts the queue later, so a job dragged by hand
    /// stays where it was put.
    ///
    /// `mayPass` says which waiting jobs it can go ahead of. It goes as high as it can without
    /// passing any other waiting job, and, like `moveQueuedJobs`, never above a started one.
    /// An empty job passed on the way doesn't count: it isn't waiting for anything.
    func placeQueuedJob(_ job: TransferJob, aheadOf mayPass: (TransferJob) -> Bool) {
        guard job.state == .draft, let index = jobs.firstIndex(where: { $0 === job }) else { return }
        let lastInTheWay = jobs[..<index].lastIndex { Self.hasWorkSetUp($0) && !mayPass($0) } ?? -1
        let top = max(queueFloor, lastInTheWay + 1)
        guard top < index,
              let target = jobs[top..<index].firstIndex(where: { $0.state == .draft && mayPass($0) }) else { return }
        jobs.move(fromOffsets: IndexSet(integer: index), toOffset: target)
    }

    /// A draft with work set up: ready to go, or still scanning its folders on the way.
    private static func hasWorkSetUp(_ job: TransferJob) -> Bool {
        job.state == .draft && (job.isReady || job.scansInFlight > 0)
    }

    /// A job the current run still owes: work set up, and not held back from the run.
    private func owesWork(_ job: TransferJob) -> Bool {
        Self.hasWorkSetUp(job) && !heldBackJobIDs.contains(job.id)
    }

    private var hasPendingWork: Bool {
        jobs.contains(where: owesWork)
    }

    /// The job the run takes next: the first ready one in list order that is not held back.
    private var nextQueuedJob: TransferJob? {
        jobs.first { $0.isReady && !heldBackJobIDs.contains($0.id) }
    }

    /// Whether the running queue will take this job once the jobs above it finish.
    func isQueued(_ job: TransferJob) -> Bool {
        queueActive && job.isReady && !heldBackJobIDs.contains(job.id)
    }

    /// Whether a job set up before this run started was left out of it. Such a job can join
    /// with `addToQueue`.
    func isHeldBack(_ job: TransferJob) -> Bool {
        queueActive && job.state == .draft && heldBackJobIDs.contains(job.id)
    }

    /// Puts a held-back job into the running queue, at its place in the list.
    func addToQueue(_ job: TransferJob) {
        heldBackJobIDs.remove(job.id)
    }

    /// Keeps a draft out of the running queue, as if it had been set up before this run
    /// started. A job created mid-run otherwise joins it; Visual Ingest uses this for a card
    /// whose project waits for Start Copying. `addToQueue` lets it in again.
    func holdBack(_ job: TransferJob) {
        guard queueActive, job.state == .draft else { return }
        heldBackJobIDs.insert(job.id)
    }

    /// Where a queued job stands in line: 1 for the job that starts next. Nil if not queued.
    func queuePosition(of job: TransferJob) -> Int? {
        guard isQueued(job) else { return nil }
        let queued = jobs.filter(isQueued)
        return queued.firstIndex { $0 === job }.map { $0 + 1 }
    }

    /// Files dropped anywhere land in the selected draft job, or start a fresh one.
    func handleDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let job = selectedJob, job.isEditable {
            job.addSources(urls)
        } else {
            newJob().addSources(urls)
        }
    }

    // MARK: - Queue execution

    /// Runs every ready job in list order. Pass a specific job (with `only: true`) to run that
    /// one: the other jobs already set up are held back, but a job set up while it runs still
    /// queues behind it.
    func startQueue(startingWith first: TransferJob? = nil, only: Bool = false) {
        guard !queueActive else { return }
        // A countdown from a previous run must never survive into a new one — otherwise a
        // stale "quit" could fire in the middle of this transfer.
        cancelPendingCompletion()
        stopRequested = false
        completedThisRun = []
        runSummaries = []
        runIncludedUserJob = false
        // A job posted to the local API is never held back: the API promises it starts as
        // soon as the queue reaches it.
        heldBackJobIDs = only
            ? Set(jobs.filter { $0 !== first && !$0.createdViaAPI && Self.hasWorkSetUp($0) }.map(\.id))
            : []
        launchRun(startingWith: first)
    }

    /// Raises `queueActive` and starts the run loop. Shared by a fresh Start and by a run that
    /// resumes because work joined while the previous pass was winding down. The resume path
    /// must not touch the run's accounting, which is why it does not live in `startQueue`.
    private func launchRun(startingWith first: TransferJob?) {
        queueActive = true
        // NOTE: `.userInitiated` already contains `idleSystemSleepDisabled`, so using it
        // here would silently keep the Mac awake even with the keep-awake setting off.
        // Use the "allowing idle system sleep" variant and let the IOPM assertion below be
        // the single, user-controlled authority. We still want beginActivity for what the
        // assertion does NOT provide: App Nap suppression (a long transfer with the window
        // hidden could otherwise be throttled) and sudden-termination suppression.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: PowerSettings.assertionName
        )
        reconcileKeepAwake()

        Task {
            if let first, first.isReady, runs[first.id] == nil {
                start(first, resources: concurrencyResources?(first))
            }
            await drainQueuedJobs()
            await endQueueRun()
        }
    }

    /// Runs queued jobs until none is left. The next job is looked up after each one finishes,
    /// so jobs added or reordered while one copies run in the order the list shows by then.
    /// A queued job still scanning its folders is about to become ready, so the run waits for
    /// it instead of ending early and stranding it.
    private func drainQueuedJobs() async {
        while true {
            if !stopRequested { startAllowedJobs() }
            if runs.isEmpty && (stopRequested || !hasPendingWork) { return }
            await waitForQueueChange()
        }
    }

    /// How many jobs may run at once, from Settings: 3 unless set, between 1 and 4.
    static let maxConcurrentKey = "maxConcurrentCopies"
    var maxConcurrentJobs: Int {
        let value = UserDefaults.standard.integer(forKey: Self.maxConcurrentKey)
        return value == 0 ? 3 : min(max(value, 1), 4)
    }

    /// Starts every ready job the rules allow, walking the list from the top:
    /// - a job that runs alone starts only when nothing runs, and nothing below it starts
    ///   while it waits or runs;
    /// - one that may share (see `JobResources`) starts when it gets in nobody's way, nor in
    ///   the way of a waiting job above it, which keeps its claim to what it needs;
    /// - never more than `maxConcurrentJobs`, and nothing new while a job is paused.
    /// With no job that may share, that is exactly one job at a time, in list order.
    private func startAllowedJobs() {
        guard !runningJobs.contains(where: { $0.state == .paused }) else { return }
        var claimed: [JobResources] = []
        var missingDrive: TransferJob?
        defer {
            // Only jobs whose drive or card is missing are left: start one, as a queue of one
            // job at a time always has, so it stops as interrupted instead of waiting forever.
            if runs.isEmpty, let missingDrive { start(missingDrive, resources: nil) }
        }
        for job in jobs where job.isReady && !heldBackJobIDs.contains(job.id) && runs[job.id] == nil {
            guard runs.count < maxConcurrentJobs else { return }
            let running = runs.values.map(\.resources)
            if running.contains(where: { $0 == nil }) { return }
            guard let resources = concurrencyResources?(job) else {
                if runs.isEmpty { start(job, resources: nil) }
                return
            }
            if resources.unavailable {
                if missingDrive == nil { missingDrive = job }
                continue
            }
            let blocked = running.contains { $0?.conflicts(with: resources) == true }
                || claimed.contains { $0.conflicts(with: resources) }
            if blocked {
                claimed.append(resources)
                continue
            }
            start(job, resources: resources)
        }
    }

    /// Starts one job in its own task. A job starting beside others moves up to just below
    /// the jobs already started, so the list still reads in the order things ran.
    private func start(_ job: TransferJob, resources: JobResources?) {
        if !runs.isEmpty, let index = jobs.firstIndex(where: { $0 === job }), index > queueFloor {
            jobs.move(fromOffsets: IndexSet(integer: index), toOffset: queueFloor)
        }
        let jobRun = JobRun(job: job, resources: resources, queue: self)
        runs[job.id] = jobRun
        Task { @MainActor in
            await self.run(job, as: jobRun)
            self.runs[job.id] = nil
            self.runningJobs.removeAll { $0 === job }
            self.signalQueueChange()
        }
    }

    /// Waits until a job ends, or a tenth of a second, whichever is first.
    private func waitForQueueChange() async {
        await withCheckedContinuation { continuation in
            wakeUp = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                self?.signalQueueChange()
            }
        }
    }

    private func signalQueueChange() {
        let waiting = wakeUp
        wakeUp = nil
        waiting?.resume()
    }

    private func markRunning(_ job: TransferJob) {
        if !runningJobs.contains(where: { $0 === job }) { runningJobs.append(job) }
        // Follow the running job, unless others are running too: the selection would jump.
        if runningJobs.count == 1 { selectedJobID = job.id }
    }

    /// The single teardown point every queue exit path converges on — normal drain,
    /// Stop Queue, per-job cancel, and fatal errors all land here.
    private func endQueueRun() async {
        let wasStopped = stopRequested

        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        currentJob = nil
        queueActive = false
        reconcileKeepAwake() // queue no longer active ⇒ drops the hold

        // Notifications first: `deliver` is awaited, so the banner is posted and any
        // iMessage has actually been handed to Messages before we could sleep or quit.
        await notifyQueueComplete()

        // Delivery suspends, and during that window the Start button is live and a job can be
        // added or finish scanning. Such a job must not be stranded, and the run is not over
        // while it waits, so the run resumes instead of arming a sleep or quit under it. A Start
        // pressed in that window already owns the teardown. Held-back jobs are not owed, so
        // they never keep a run going.
        guard !queueActive else { return }
        if !wasStopped && hasPendingWork {
            launchRun(startingWith: nil)
            return
        }

        armCompletion(summaries: runSummaries, userJobRan: runIncludedUserJob, stopRequested: wasStopped)
    }

    /// Cancels one job by identity, whether it is running or still waiting in the queue.
    /// Returns false when there was nothing to cancel because the job already finished.
    @discardableResult
    func cancelJob(_ job: TransferJob) -> Bool {
        switch job.state {
        case .finished:
            return false
        case .running, .paused:
            guard runs[job.id] != nil else { return false }
            cancelRunning([job])
            return true
        case .draft, .interrupted:
            // Never started, or interrupted and not resumed. Mark it cancelled rather than
            // removing it: `isReady` then skips it, and the API can still report a terminal
            // status for the id it handed out. An interrupted job's saved state goes with it.
            if job.resumeInfo != nil {
                jobStore?.remove(job.id)
                job.resumeInfo = nil
                job.resumeIssue = nil
            }
            var summary = TransferSummary()
            summary.cancelled = true
            job.summary = summary
            job.finishedAt = Date()
            job.state = .finished
            recordHistory(job)
            return true
        }
    }

    func runAgain(_ job: TransferJob) {
        guard job.state == .finished, !queueActive else { return }
        job.resetForRun()
        job.state = .draft
        startQueue(startingWith: job, only: true)
    }

    private func run(_ job: TransferJob, as jobRun: JobRun) async {
        if let work = job.cardReread {
            await runCardReread(job, work)
            return
        }
        guard let destination = job.destination else {
            if job.resumeInfo != nil { job.showInterruptedState() }
            return
        }

        let plan: TransferPlan
        let policy: MetadataPolicy
        if let info = job.resumeInfo {
            // Checked again here, not only when Resume was pressed: the job may have waited
            // behind others, and a drive can be unplugged in the meantime.
            job.isCheckingResume = true
            let report = await Self.resumePreflight(info.record)
            job.isCheckingResume = false
            guard !report.isBlocked, let resumePlan = job.prepareResumePlan() else {
                job.resumeIssue = report.problems.joined(separator: "\n\n")
                job.showInterruptedState()
                alertMessage = "\(job.name) cannot resume yet.\n\n" + (job.resumeIssue ?? "")
                return
            }
            plan = resumePlan
            policy = info.metadataPolicy
        } else {
            job.resetForRun()
            var fresh = TransferPlan()
            fresh.items = job.items
            fresh.directories = job.directories
            fresh.directorySources = job.directorySources
            fresh.totalBytes = job.totalBytes
            plan = fresh
            policy = metadataPolicy
            job.startedAt = Date()
        }
        let resuming = plan.isResume

        let engine = TransferEngine(metadataPolicy: policy,
                                    estimatorSeed: Self.estimatorSeed(for: destination))
        job.engine = engine
        job.state = .running
        job.speedSamples = []
        job.progressDone = 0
        job.progressTotal = job.totalBytes
        job.isVerificationPhase = false
        markRunning(job)
        if job.startedAt == nil { job.startedAt = Date() }

        // Saved from the first moment, so a quit or a restart from here on can be resumed. A
        // resume carries on the record it was restored from.
        if let store = jobStore {
            let record = job.resumeInfo?.record
                ?? job.startingRecord(plan: plan, destination: destination, metadataPolicy: policy)
            jobRun.recorder = JobRecorder(record: record, store: store)
        }

        var summary = await engine.run(plan: plan, mode: job.mode, algorithm: job.algorithm,
                                       destinationRoot: destination, verification: job.verification,
                                       delegate: jobRun)
        let recorded = jobRun.recorder
        jobRun.recorder = nil
        job.engine = nil

        if resuming, let fatal = summary.fatalError, !summary.cancelled {
            // The resume could not get going — no room on the drive, a folder that cannot be
            // made. The job is as unfinished as it was, so it stays interrupted, with its saved
            // state, rather than being reported as a finished failure.
            if let recorded, !recorded.isFrozen {
                recorded.snapshot()
                job.resumeInfo?.record = recorded.record
            }
            job.resumeIssue = fatal
            job.speedBytesPerSecond = 0
            job.settleSpeeds()
            job.showInterruptedState()
            runningJobs.removeAll { $0 === job }
            alertMessage = "\(job.name) could not resume: \(fatal)"
            return
        }

        if let lost = summary.driveLost, !summary.cancelled {
            if let recorded, !recorded.isFrozen {
                await interruptForLostDrive(job, reason: lost, record: recorded, metadataPolicy: policy,
                                            runsAlone: jobRun.resources == nil)
                return
            }
            // Nothing saved, so nothing to resume from: report it as the failure it then is,
            // never as a run that finished.
            summary.fatalError = lost
        }

        // Finished, failed or cancelled: either way the job is over and nothing is left to resume.
        // (A quit keeps the record: `suspendForTermination` stops the store first.)
        recorded?.discard()
        job.resumeInfo = nil
        job.resumeIssue = nil

        job.summary = summary
        job.finishedAt = Date()
        job.state = .finished
        job.speedBytesPerSecond = 0
        job.isVerificationPhase = false
        job.currentItemID = nil
        job.settleSpeeds()
        job.flushUIRefresh() // show the final per-file results immediately
        if let fatal = summary.fatalError {
            alertMessage = "\(job.name): \(fatal)"
        }

        if let snapshot = summary.estimatorSnapshot, !summary.cancelled {
            Self.storeEstimatorSeed(snapshot, for: destination)
        }

        // Before the next job starts and before the completion notification, so "done" means
        // the history is written too. Not after a cancel or a job that never started: the
        // folder is not what the job set out to make, and a generation would say it was.
        if job.writesASCMHLNow, !summary.cancelled, summary.fatalError == nil {
            await job.writeASCMHL(automatic: true)
        }
        recordHistory(job)

        completedThisRun.append(summary)
        runSummaries.append(summary)
        if !job.createdViaAPI { runIncludedUserJob = true }
        await notifyJobComplete(job, summary: summary)
    }

    /// A Visual Ingest card re-read: reads each file on the card again and compares its
    /// checksum with the one recorded when it was copied. Nothing is copied or written, so the
    /// copy engine isn't involved and there is nothing to save for a resume.
    private func runCardReread(_ job: TransferJob, _ work: CardRereadWork) async {
        job.resetForRun()
        work.resume()
        job.state = .running
        job.isVerificationPhase = true
        job.progressTotal = job.totalBytes
        job.workTotal = job.totalBytes
        markRunning(job)
        job.startedAt = Date()
        let started = Date()
        var summary = TransferSummary()
        var done: Int64 = 0

        for index in job.items.indices {
            if work.isCancelled {
                summary.cancelled = true
                break
            }
            var item = job.items[index]
            item.status = .verifying
            job.updateItem(item, at: index)
            let base = done
            let progress = Task { @MainActor [weak job] in
                while !Task.isCancelled, let job {
                    job.workDone = base + work.currentFileBytes
                    job.progressDone = job.workDone
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            let url = item.sourceURL, path = item.relativePath
            let result = await Task.detached(priority: .userInitiated) { work.check(url, relativePath: path) }.value
            progress.cancel()
            switch result {
            case .cancelled:
                item.status = .pending
                job.updateItem(item, at: index)
                summary.cancelled = true
            case .matched(let hex):
                item.checksum = hex
                item.status = .done
                item.message = "\(work.algorithm.rawValue) match"
                summary.succeeded += 1
            case .mismatched(let hex):
                item.checksum = hex
                item.status = .failed
                item.message = CardRereadWork.mismatchMessage
                summary.failed += 1
            case .unreadable(let message):
                item.status = .failed
                item.message = message
                summary.failed += 1
            }
            if summary.cancelled { break }
            item.bytesCopied = item.size
            job.updateItem(item, at: index)
            done += item.size
            job.workDone = done
            job.progressDone = done
            job.speedBytesPerSecond = Double(done) / max(Date().timeIntervalSince(started), 0.001)
        }

        summary.elapsed = Date().timeIntervalSince(started)
        job.summary = summary
        job.finishedAt = Date()
        job.state = .finished
        job.speedBytesPerSecond = 0
        job.isVerificationPhase = false
        job.currentItemID = nil
        job.settleSpeeds()
        job.flushUIRefresh()
        recordHistory(job)
        completedThisRun.append(summary)
        runSummaries.append(summary)
        if !job.createdViaAPI { runIncludedUserJob = true }
        await notifyJobComplete(job, summary: summary)
    }

    // MARK: - Interrupted jobs

    /// A drive went away mid-job (see `TransferSummary.driveLost`). The job stops as
    /// interrupted, with its saved state, so that once the drive is back Resume carries on from
    /// where it stopped. The queue stops with it: the jobs behind it may well need that drive
    /// too, and started now they would only fail.
    private func interruptForLostDrive(_ job: TransferJob, reason: String, record: JobRecorder,
                                       metadataPolicy: MetadataPolicy, runsAlone: Bool) async {
        record.snapshot()
        if job.resumeInfo == nil {
            job.resumeInfo = TransferJob.ResumeInfo(record: record.record, interruptedAt: Date(),
                                                    metadataPolicy: metadataPolicy)
        } else {
            job.resumeInfo?.record = record.record
            job.resumeInfo?.interruptedAt = Date()
        }
        job.resumeIssue = reason + " Reconnect it, then press Resume."
        job.speedBytesPerSecond = 0
        job.settleSpeeds()
        job.showInterruptedState()
        runningJobs.removeAll { $0 === job }
        // A job running beside others stops alone: the others don't use that drive, and
        // waiting jobs that need it are held by Visual Ingest until it is back.
        if runsAlone { stopRequested = true }

        let waiting = jobs.contains { $0 !== job && isQueued($0) }
        let message = "\(job.name) stopped: \(reason)\n\n"
            + "Reconnect the drive, then press Resume to carry on from where it stopped. "
            + "Files already finished are kept, and checked again before being skipped."
            + (runsAlone
               ? (waiting ? " The queue has stopped: jobs still waiting in it have not been started." : "")
               : (runs.count > 1 ? " Copies that don't use that drive are still running." : ""))
        // Several copies can lose one drive together: say so in one alert.
        if let shown = alertMessage, shown.contains("press Resume to carry on") {
            alertMessage = shown + "\n\n" + message
        } else {
            alertMessage = message
        }

        let content = NotificationContent.forInterruptedJob(name: job.name, reason: reason)
        var chosen: [NotificationChannel] = []
        // Whatever the notification trigger, this run is over and the user may be away from
        // the Mac expecting it to finish, so it goes out as the queue's end, and as a failure.
        if notificationSettings.shouldNotifyDesktop(isFailure: true, phase: .queue) {
            chosen += notificationChannels.filter { $0.kind == .desktop }
        }
        if notificationSettings.shouldNotifySMS(isFailure: true, phase: .queue) {
            chosen += notificationChannels.filter { $0.kind == .sms }
        }
        await deliver(content, to: chosen)
    }

    /// Starts recording every job that ends in `log` (`GET /api/history`).
    func attachHistoryLog(_ log: HistoryLog) {
        historyLog = log
    }

    /// Adds a job that just reached a final status to the history. Does nothing for a job that
    /// isn't over (see `TransferJob.historyEntry`). Never holds up or fails the queue: the
    /// write happens off the main thread, and a failure only shows in `historyLog.lastError`.
    private func recordHistory(_ job: TransferJob) {
        guard let historyLog, let entry = job.historyEntry() else { return }
        historyLog.append(entry)
    }

    /// Starts saving running jobs in `store`, and brings back any job a previous launch left
    /// unfinished — marked interrupted, at the top of the list, waiting for the user to resume
    /// it. Nothing is started.
    func attachJobStore(_ store: JobStore) {
        jobStore = store
        restoreInterruptedJobs(from: store.load())
    }

    private func restoreInterruptedJobs(from result: JobStore.LoadResult) {
        let restored = result.jobs.compactMap { loaded -> TransferJob? in
            guard !jobs.contains(where: { $0.id == loaded.record.id }) else { return nil }
            return TransferJob.restored(from: loaded.record, interruptedAt: loaded.lastWritten)
        }
        if !restored.isEmpty {
            // The empty job a new window starts with holds nothing worth keeping.
            if jobs.count == 1, let placeholder = jobs.first, placeholder.state == .draft,
               placeholder.items.isEmpty, placeholder.destination == nil, placeholder.scansInFlight == 0 {
                jobs.removeAll()
            }
            jobs.insert(contentsOf: restored, at: 0)
            jobCounter = max(jobCounter, restored.map(\.number).max() ?? 0)
            selectedJobID = restored.first?.id
        }
        if !result.unreadable.isEmpty {
            // Left exactly where they are: a newer VeriCopy may read them, and nothing here
            // should destroy what it cannot understand.
            let lines = result.unreadable.prefix(5).map { "• \($0.folder.path): \($0.reason)" }
            alertMessage = "VeriCopy found \(result.unreadable.count) saved job"
                + "\(result.unreadable.count == 1 ? "" : "s") it could not restore. "
                + "\(result.unreadable.count == 1 ? "It has" : "They have") been left untouched.\n\n"
                + lines.joined(separator: "\n")
        }
    }

    /// Resumes an interrupted job: checks its drives and folders are still there, then queues
    /// it at the front of the queued jobs. It runs at once if nothing else is running.
    func resume(_ job: TransferJob) {
        guard job.state == .interrupted, let info = job.resumeInfo, !job.isCheckingResume else { return }
        job.isCheckingResume = true
        job.resumeIssue = nil
        Task {
            let report = await Self.resumePreflight(info.record)
            job.isCheckingResume = false
            // Removed or cancelled while the check ran.
            guard job.state == .interrupted, job.resumeInfo != nil,
                  jobs.contains(where: { $0 === job }) else { return }
            guard !report.isBlocked else {
                job.resumeIssue = report.problems.joined(separator: "\n\n")
                return
            }
            job.state = .draft
            // Below every started job, above every other queued one: it was started before them.
            if let index = jobs.firstIndex(where: { $0 === job }) {
                jobs.remove(at: index)
                jobs.insert(job, at: min(queueFloor, jobs.count))
            }
            if queueActive {
                heldBackJobIDs.remove(job.id)
            } else {
                startQueue(startingWith: job, only: true)
            }
        }
    }

    /// The checks a resume makes before touching anything, run off the main thread: looking
    /// for a drive that is not there can take a while.
    private nonisolated static func resumePreflight(_ record: JobRecord) async -> ResumePreflight.Report {
        await Task.detached(priority: .userInitiated) { ResumePreflight.check(record) }.value
    }

    /// The app is quitting with a job running. What is saved at this moment is what the next
    /// launch resumes from, so recording stops before the job is wound down — cancelling it is
    /// not progress — and the store makes sure everything recorded so far is on disk.
    func suspendForTermination() {
        for jobRun in runs.values { jobRun.recorder?.freeze() }
        jobStore?.suspend()
        // Winding the running job down is not the job ending: it comes back as interrupted at
        // the next launch and gets its history entry when it really ends.
        historyLog?.suspend()
    }

    // MARK: - Remembering how fast a destination is

    /// How much per-file metadata to carry. Shared across jobs; see `MetadataPolicy`.
    var metadataPolicy: MetadataPolicy {
        UserDefaults.standard.string(forKey: "metadataPolicy")
            .flatMap(MetadataPolicy.init(rawValue:)) ?? .native
    }

    /// A drive's measured speed is a property of the drive, not of one job, so it is kept per
    /// destination volume. The next ingest onto the same drive starts with a calibrated
    /// estimate instead of the generic prior.
    private static func estimatorKey(for destination: URL) -> String? {
        guard let id = try? destination.resourceValues(forKeys: [.volumeIdentifierKey])
            .volumeIdentifier else { return nil }
        return "estimator.\(String(describing: id).hashValue)"
    }

    private static func estimatorSeed(for destination: URL) -> TransferEstimator.Snapshot? {
        guard let key = estimatorKey(for: destination),
              let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(TransferEstimator.Snapshot.self, from: data)
    }

    private static func storeEstimatorSeed(_ snapshot: TransferEstimator.Snapshot, for destination: URL) {
        guard let key = estimatorKey(for: destination),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    // MARK: - Keep awake / end-of-run action

    /// Brings the keep-awake hold in line with the current setting and queue state.
    /// Called on queue start, on teardown, and whenever Settings change — so toggling
    /// the preference mid-transfer takes effect immediately.
    func reconcileKeepAwake() {
        if powerSettings.shouldHoldAwake(queueActive: queueActive) {
            powerController.beginKeepAwake(reason: PowerSettings.assertionName)
        } else {
            powerController.endKeepAwake()
        }
    }

    private func armCompletion(summaries: [TransferSummary], userJobRan: Bool, stopRequested: Bool) {
        let outcome = RunOutcome.summarize(summaries, stopRequested: stopRequested)
        // One When Done choice for the whole queue, read when the run ends so a change made
        // mid-run counts. With no per-job actions the policy uses that choice; `.nothing`
        // keeps a run of only API jobs from sleeping or quitting.
        let actions: [CompletionAction] = userJobRan ? [] : [.nothing]
        switch powerSettings.decideCompletion(jobActions: actions, outcome: outcome) {
        case .doNothing:
            break
        case .blocked(_, .nothingRan), .blocked(_, .runWasCancelled):
            // Silent: the user pressed Stop/Cancel themselves, so they're already here.
            break
        case .blocked(let action, .runHadFailures):
            // Worth interrupting for — they walked away expecting this to happen.
            alertMessage = "VeriCopy didn't \(action.verbPhrase) — the run finished with errors."
        case .armCountdown(let action, let seconds):
            startCountdown(action: action, seconds: seconds, outcome: outcome, watchesForNewWork: true)
        }
    }

    /// `watchesForNewWork` is true for an end-of-run countdown: if work joins the queue while it
    /// runs, the countdown is cancelled and the queue carries on. The test countdown passes
    /// false, since it must never start a transfer.
    private func startCountdown(action: CompletionAction, seconds: Int, outcome: RunOutcome,
                                watchesForNewWork: Bool) {
        completionTask?.cancel()
        // The display is allowed to sleep during a transfer, so wake it — otherwise the
        // countdown would tick away on a dark screen with no chance to cancel.
        powerController.declareUserActivity()

        pendingCompletion = PendingCompletion(
            action: action,
            totalSeconds: seconds,
            secondsRemaining: seconds,
            detail: outcome.detailLine,
            removableVolumeName: removableDestinationName()
        )

        // Deadline-based rather than N× sleep(1s): a stalled main actor (e.g. the user has
        // a modal save panel open) can't stretch the window beyond the wall-clock deadline.
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        // Work already owed when the countdown is armed is not new. Only work that joins
        // afterwards cancels it. (Held-back drafts are never owed, so they cannot cancel it.)
        let knownWork = Set(jobs.filter(owesWork).map(\.id))
        completionTask = Task { [weak self] in
            while !Task.isCancelled {
                // The queue is not finished while new work waits in it. Sleeping now would strand
                // that work, so cancel the countdown and carry on with the queue instead.
                if watchesForNewWork, let self,
                   self.jobs.contains(where: { self.owesWork($0) && !knownWork.contains($0.id) }) {
                    self.cancelPendingCompletion()
                    self.launchRun(startingWith: nil)
                    return
                }
                let remaining = Int(ceil(deadline.timeIntervalSinceNow))
                guard remaining > 0 else { break }
                self?.pendingCompletion?.secondsRemaining = remaining
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingCompletion = nil
            self.completionTask = nil
            self.perform(action)
        }
    }

    private func perform(_ action: CompletionAction) {
        switch action {
        case .sleep: powerController.sleepSystem()
        case .quit: powerController.quitApp()
        case .nothing: break
        }
    }

    /// Name of the destination volume if it's removable — so the panel can warn the user
    /// not to unplug the drive until the Mac is actually asleep.
    private func removableDestinationName() -> String? {
        // The job that finished last, by time: the queue can be reordered, so list position
        // no longer says which job ran last.
        let lastFinished = jobs.filter { $0.state == .finished }
            .max { ($0.finishedAt ?? .distantPast) < ($1.finishedAt ?? .distantPast) }
        guard let destination = lastFinished?.destination else { return nil }
        let keys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeNameKey]
        guard let values = try? destination.resourceValues(forKeys: keys) else { return nil }
        let removable = (values.volumeIsRemovable ?? false) || (values.volumeIsEjectable ?? false)
        return removable ? values.volumeName : nil
    }

    /// Cancel an armed action. Safe to call when nothing is pending.
    func cancelPendingCompletion() {
        completionTask?.cancel()
        completionTask = nil
        pendingCompletion = nil
    }

    /// Arms a harmless countdown so the user can confirm the panel actually reaches them
    /// before trusting it with an overnight transfer. Uses `.nothing`, so when it elapses
    /// the Mac does not sleep and the app does not quit.
    func startTestCountdown(seconds: Int = 10) {
        guard !queueActive else { return }
        var outcome = RunOutcome()
        outcome.jobCount = 0
        startCountdown(action: .nothing, seconds: seconds, outcome: outcome, watchesForNewWork: false)
    }

    /// Skip the remaining countdown and act immediately ("Sleep Now" on the panel).
    func performPendingCompletionNow() {
        guard let pending = pendingCompletion else { return }
        completionTask?.cancel()
        completionTask = nil
        pendingCompletion = nil
        perform(pending.action)
    }

    // MARK: - Completion notifications

    private func notifyJobComplete(_ job: TransferJob, summary: TransferSummary) async {
        let isFailure = summary.failed > 0 || summary.fatalError != nil
        let content = NotificationContent.forJob(name: job.name, destination: job.destination, summary: summary)

        var chosen: [NotificationChannel] = []
        if notificationSettings.shouldNotifyDesktop(isFailure: isFailure, phase: .job) {
            chosen += notificationChannels.filter { $0.kind == .desktop }
        }
        if notificationSettings.shouldNotifySMS(isFailure: isFailure, phase: .job) {
            chosen += notificationChannels.filter { $0.kind == .sms }
        }
        await deliver(content, to: chosen)
    }

    private func notifyQueueComplete() async {
        // A single-job run is already covered by the per-job notification; only roll up when
        // more than one job ran, or when the user asked for queue-only notifications.
        let summaries = completedThisRun
        completedThisRun = []
        guard summaries.count > 1 || notificationSettings.trigger == .queueComplete else { return }
        guard !summaries.isEmpty else { return }

        var combined = TransferSummary()
        for s in summaries {
            combined.succeeded += s.succeeded
            combined.skipped += s.skipped
            combined.failed += s.failed
            combined.bytesCopied += s.bytesCopied
            combined.elapsed += s.elapsed
            combined.cancelled = combined.cancelled || s.cancelled
        }
        let isFailure = combined.failed > 0
        let content = NotificationContent.forQueue(jobCount: summaries.count, combined: combined)

        var chosen: [NotificationChannel] = []
        if notificationSettings.shouldNotifyDesktop(isFailure: isFailure, phase: .queue) {
            chosen += notificationChannels.filter { $0.kind == .desktop }
        }
        if notificationSettings.shouldNotifySMS(isFailure: isFailure, phase: .queue) {
            chosen += notificationChannels.filter { $0.kind == .sms }
        }
        await deliver(content, to: chosen)
    }

    private func deliver(_ content: NotificationContent, to channels: [NotificationChannel]) async {
        for channel in channels {
            await channel.deliver(content)
        }
    }

    // MARK: - Controls for the running jobs

    /// Pauses every running job. Nothing new starts while one is paused.
    func pauseCurrent() {
        for job in runningJobs where job.state == .running {
            job.engine?.pause()
            job.cardReread?.pause()
            job.state = .paused
        }
    }

    func resumeCurrent() {
        for job in runningJobs where job.state == .paused {
            job.engine?.resume()
            job.cardReread?.resume()
            job.state = .running
        }
        signalQueueChange()
    }

    /// Cancels the selected job if it is running, otherwise every running job; the queue
    /// moves on to the next ready job. A cancelled job is over, so its saved state is not kept
    /// up to date with the cancellation, and is forgotten once it winds down.
    func cancelCurrentJob() {
        if let selected = selectedJob, runs[selected.id] != nil {
            cancelRunning([selected])
        } else {
            cancelRunning(runs.values.map(\.job))
        }
    }

    private func cancelRunning(_ targets: [TransferJob]) {
        for job in targets {
            runs[job.id]?.recorder?.freeze()
            job.engine?.cancel()
            job.cardReread?.cancel()
            answerConflicts(of: job, with: ConflictResolution(choice: .skip, applyToAll: true))
        }
    }

    /// Cancels every running job and stops processing further jobs.
    func stopQueue() {
        stopRequested = true
        cancelRunning(runs.values.map(\.job))
    }

    func answerConflict(_ choice: ConflictChoice, applyToAll: Bool) {
        guard let prompt = conflict else { return }
        conflict = waitingConflicts.isEmpty ? nil : waitingConflicts.removeFirst()
        prompt.continuation.resume(returning: ConflictResolution(choice: choice, applyToAll: applyToAll))
    }

    private func answerConflicts(of job: TransferJob, with resolution: ConflictResolution) {
        for prompt in waitingConflicts where prompt.jobID == job.id {
            prompt.continuation.resume(returning: resolution)
        }
        waitingConflicts.removeAll { $0.jobID == job.id }
        if let shown = conflict, shown.jobID == job.id {
            conflict = waitingConflicts.isEmpty ? nil : waitingConflicts.removeFirst()
            shown.continuation.resume(returning: resolution)
        }
    }

    /// A running job's question about a file already at the destination. Shown one at a
    /// time: a second job's question waits until the first is answered.
    func askAboutConflict(job: TransferJob, item: FileItem, existingURL: URL) async -> ConflictResolution {
        await withCheckedContinuation { continuation in
            let prompt = ConflictPrompt(jobID: job.id, jobName: job.name, item: item,
                                        existingURL: existingURL, continuation: continuation)
            if conflict == nil {
                conflict = prompt
            } else {
                waitingConflicts.append(prompt)
            }
        }
    }
}
