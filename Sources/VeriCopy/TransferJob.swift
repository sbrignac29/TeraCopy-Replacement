import AppKit
import SwiftUI
import VeriCopyCore

enum JobState: Equatable {
    case draft      // being configured; editable
    case running
    case paused
    case finished   // summary + per-file results retained
    /// Restored from a previous launch, during which it was running when VeriCopy quit or the
    /// Mac restarted. It waits for the user to resume or remove it, and never starts on its own.
    case interrupted
}

/// One copy/move/verify task in the queue: its own sources, destination,
/// settings, file list, live progress, and — once finished — its results.
@MainActor
final class TransferJob: ObservableObject, Identifiable {
    /// Kept across launches for a job restored from its saved record, so the API reports the
    /// same id it handed out before the restart.
    let id: UUID
    /// Creation order, counted from 1. The queue can be reordered, so anything that means
    /// "newest" (the API listing) must use this rather than position in the list.
    let number: Int

    @Published var name: String
    @Published var mode: TransferMode = .copy
    @Published var algorithm: HashAlgorithm = .sha256 {
        didSet {
            if persistsSettings { UserDefaults.standard.set(algorithm.rawValue, forKey: "hashAlgorithm") }
            // ASC MHL can't record this one, so the option goes off rather than staying on unseen.
            if writesASCMHL, algorithm.ascMHLFormat == nil { writesASCMHL = false }
        }
    }
    @Published var verification: VerificationPolicy = .perFile {
        didSet { if persistsSettings { UserDefaults.standard.set(verification.rawValue, forKey: "verificationPolicy") } }
    }
    /// Whether to add an ASC MHL generation to each copied folder when the job finishes.
    ///
    /// Tied to `algorithm` both ways, so the two never disagree: turning this on while the job
    /// uses a checksum ASC MHL can't record (SHA-256, SHA-512, CRC-32) switches the job to
    /// xxHash64, the format used on set, and picking one of those checksums afterwards turns
    /// this off.
    @Published var writesASCMHL = false {
        didSet {
            if writesASCMHL, algorithm.ascMHLFormat == nil { algorithm = .xxh64 }
            if persistsSettings { UserDefaults.standard.set(writesASCMHL, forKey: "writeASCMHL") }
        }
    }
    /// Whether to write a report (JSON, HTML and PDF) into `_Reports` in the destination when
    /// the job finishes. See JobReport.swift.
    @Published var writesReport = false {
        didSet { if persistsSettings { UserDefaults.standard.set(writesReport, forKey: "writeJobReport") } }
    }
    /// Whether changing this job's settings also updates the app-wide defaults.
    ///
    /// True for jobs the user builds in the window — picking SHA-512 there should stick for
    /// next time. False for jobs created over the API, which set their own mode and
    /// verification policy and must not quietly rewrite the user's preferences.
    ///
    /// What happens when the queue finishes is not a job setting: it is one choice for the
    /// whole queue (`PowerSettings.defaultCompletionAction`), and a run of only API jobs
    /// never acts on it (see `QueueViewModel.runIncludedUserJob`).
    var persistsSettings = true
    /// Replace a file already at the destination instead of asking. Visual Ingest sets this:
    /// each card's folder belongs to that card, so a file already there is an earlier attempt
    /// at the same copy (a Re-queue, a retry, a file that failed verification), never
    /// something to keep. Asking would let Skip leave it unverified and Keep Both put the good
    /// copy under another name.
    var replacesExisting = false
    @Published var destination: URL?
    /// The file list.
    ///
    /// Deliberately NOT `@Published`. A `@Published` array hands its old value to
    /// subscribers on every mutation, which forces a copy-on-write of the whole array —
    /// measured at ~0.5 ms per element write with 20,000 items. The engine reports roughly
    /// six updates per file, so on a big job of small files that alone made the transfer
    /// O(n²) and collapsed throughput to a few KB/s.
    ///
    /// Instead the storage is plain (element writes are O(1)) and the UI is refreshed by a
    /// coalesced `objectWillChange` at `uiRefreshInterval`. Use `updateItem(_:at:)` for
    /// per-file updates; assigning to `items[i]` directly would reintroduce a full copy.
    var items: [FileItem] = [] {
        didSet {
            guard !suppressCountRebuild else { return }
            rebuildStatusCounts()
            notifyUISoon()
        }
    }
    @Published var state: JobState = .draft {
        didSet { if state != oldValue { updateSpeedClock() } }
    }
    @Published var totalBytes: Int64 = 0
    @Published var progressDone: Int64 = 0
    @Published var progressTotal: Int64 = 0
    /// Copy + verification bytes, which is what the bar and the estimate run on.
    @Published var workDone: Int64 = 0
    @Published var workTotal: Int64 = 0
    @Published var isVerificationPhase = false
    @Published var speedBytesPerSecond: Double = 0
    /// Smoothed, rounded time remaining. Nil while the estimate is still warming up.
    @Published var etaText: String?
    @Published var summary: TransferSummary?
    @Published var scansInFlight = 0
    /// What the scans couldn't read. Visual Ingest won't call a copy verified while any remain.
    private(set) var scanErrors: [String] = []
    /// The file most recently touched by the engine — what auto-scroll follows.
    @Published var currentItemID: UUID?

    /// When the engine actually began and finished this job. Not used by the UI, which shows
    /// elapsed time from the summary; the API reports them as ISO-8601 timestamps.
    var startedAt: Date?
    var finishedAt: Date?
    /// True for jobs created over the local API rather than built in the window.
    var createdViaAPI = false
    /// The same smoothed countdown as `etaText`, but to the second instead of rounded for
    /// display, for the API. Nil while the estimate is still warming up.
    private(set) var secondsRemaining: Int?

    // Stats view: read/write throughput series and live values.
    @Published var speedHistory: [SpeedSample] = []
    @Published var readSpeedNow: Double = 0   // bytes/sec
    @Published var writeSpeedNow: Double = 0  // bytes/sec
    private(set) var readBytesTotal: Int64 = 0
    private(set) var writeBytesTotal: Int64 = 0

    var sourceRoots = Set<URL>()
    var directories: [String] = []
    var directorySources: [(source: URL, relative: String)] = []
    var engine: TransferEngine?
    /// Set on a Visual Ingest card re-read, which the queue runs instead of a copy.
    var cardReread: CardRereadWork?
    var speedSamples: [(time: Date, bytes: Int64)] = []

    struct SpeedSample: Identifiable {
        let id = UUID()
        let time: Date
        let readBps: Double
        let writeBps: Double
    }

    /// Which kind of streaming I/O an in-flight item is doing.
    private enum IOKind: Equatable {
        case copy    // reading the source AND writing the destination
        case verify  // reading the destination (or source, in verify mode) back
    }

    /// Baseline for the phase currently streaming: last seen byte count + the item's size,
    /// so the un-reported tail of a completed phase can be credited on transition.
    private var ioBaseline: (itemID: UUID, kind: IOKind, bytes: Int64, size: Int64)?
    /// The job's read/write byte totals as they stood at recent ticks of the speed clock,
    /// oldest first. Each point on the graph is the change across them.
    private var ioMarks: [(time: Date, read: Int64, write: Int64)] = []
    /// Ticks while the job is running. See `updateSpeedClock()`.
    private var speedClock: Task<Void, Never>?
    /// The graph gets a point this often, and each point averages over about `speedWindow`.
    /// The window is what keeps a job of many small files from reading as a row of spikes.
    private static let speedSampleInterval: TimeInterval = 0.5
    private static let speedWindow: TimeInterval = 2

    init(number: Int, id: UUID = UUID()) {
        self.id = id
        self.number = number
        name = "Job \(number)"
        if let raw = UserDefaults.standard.string(forKey: "hashAlgorithm"),
           let saved = HashAlgorithm(rawValue: raw) {
            algorithm = saved
        }
        if let raw = UserDefaults.standard.string(forKey: "verificationPolicy"),
           let saved = VerificationPolicy(rawValue: raw) {
            verification = saved
        }
        // Observers don't run in init. A saved "on" beside a checksum ASC MHL can't record
        // (left by a build before the two were tied) reads as off, as picking it would now make it.
        writesASCMHL = UserDefaults.standard.bool(forKey: "writeASCMHL") && algorithm.ascMHLFormat != nil
        writesReport = UserDefaults.standard.bool(forKey: "writeJobReport")
    }

    /// A job being resumed keeps the files and settings it was interrupted with: the saved
    /// record describes exactly those, and is what the resume checks the disk against.
    var isEditable: Bool { state == .draft && resumeInfo == nil }
    var isActive: Bool { state == .running || state == .paused }

    // MARK: - Resuming after an interruption

    /// What was saved about a job restored from a previous launch. Nil for every job made in
    /// this launch. It stays while the resume runs, so a resume that cannot get going — the
    /// drive unplugged again — leaves the job interrupted rather than losing its record.
    struct ResumeInfo {
        var record: JobRecord
        /// When its state was last saved: about when it was interrupted.
        var interruptedAt: Date?
        /// The metadata setting it started with. A resume keeps it even if Settings changed
        /// since, so one job never carries metadata two different ways.
        var metadataPolicy: MetadataPolicy

        /// What resuming will do, counted from the record.
        var summary: ResumeSummary { record.resumeSummary }
    }

    @Published var resumeInfo: ResumeInfo?
    /// Why the job could not resume when last asked, each reason saying what to do about it.
    @Published var resumeIssue: String?
    /// True while drives and folders are being checked before a resume.
    @Published var isCheckingResume = false
    /// True while a resumed run reads back the files the interrupted run had finished.
    @Published var isRecheckPhase = false

    /// Pressed Resume, waiting for the queue to reach it.
    var isResumeQueued: Bool { state == .draft && resumeInfo != nil }

    // MARK: - Live status counts (stats view)

    struct StatusCounts {
        var copied = 0     // data landed at the destination (.copied, .done, .doneNoVerify)
        var verified = 0   // read back and checksum-matched (.done)
        var failed = 0
        var waiting = 0    // .pending
        var skipped = 0
        var active = 0     // currently copying/verifying
        var total = 0
    }

    /// Live counts, maintained incrementally.
    ///
    /// Previously a full scan of `items` — O(n) — and it is read from the stats view body
    /// on every render, so on a large job it was a second quadratic term. Now it is a
    /// stored value updated by delta as statuses change, so reading it is O(1).
    private(set) var statusCounts = StatusCounts()

    /// Applies one item's status transition to the running totals.
    private func applyCountDelta(from old: ItemStatus?, to new: ItemStatus?) {
        func adjust(_ status: ItemStatus, _ delta: Int) {
            switch status {
            case .pending: statusCounts.waiting += delta
            case .copying: statusCounts.active += delta
            case .verifying:
                // Data is already on disk — keep it counted as copied so the number doesn't
                // drop while the read-back runs; it's just also currently active.
                statusCounts.copied += delta
                statusCounts.active += delta
            case .copied: statusCounts.copied += delta
            case .done:
                statusCounts.copied += delta
                statusCounts.verified += delta
            case .doneNoVerify: statusCounts.copied += delta
            case .skipped: statusCounts.skipped += delta
            case .failed: statusCounts.failed += delta
            }
        }
        if let old { adjust(old, -1) }
        if let new { adjust(new, +1) }
    }

    /// Files that completed without their data ever being checksum-compared.
    ///
    /// Symlinks are excluded: a symlink carries a target path, not content, so there is
    /// nothing for a read-back to compare and its absence says nothing about integrity.
    /// What this does catch is a same-volume move (a rename — no bytes rewritten) and a
    /// copy run with verification off. The API reports it, and uses it to decide whether a
    /// finished job can honestly be called "verified".
    var unverifiedFileCount: Int { apiTally.unverified }

    /// Both per-file figures the API needs, in a single pass over `items`.
    struct APITally {
        var unverified = 0   // finished, but never checksum-compared
        var verifying = 0    // reading back right now
    }

    var apiTally: APITally {
        var tally = APITally()
        for item in items {
            if item.status == .doneNoVerify && !item.isSymlink { tally.unverified += 1 }
            if item.status == .verifying { tally.verifying += 1 }
        }
        return tally
    }

    /// Full recount — only for bulk changes (adding files, resetting), never per file.
    private func rebuildStatusCounts() {
        var counts = StatusCounts()
        for item in items {
            counts.total += 1
            switch item.status {
            case .pending: counts.waiting += 1
            case .copying: counts.active += 1
            case .verifying:
                counts.copied += 1
                counts.active += 1
            case .copied: counts.copied += 1
            case .done:
                counts.copied += 1
                counts.verified += 1
            case .doneNoVerify: counts.copied += 1
            case .skipped: counts.skipped += 1
            case .failed: counts.failed += 1
            }
        }
        statusCounts = counts
    }

    /// Folds one item's new state into the model: O(1) element write, O(1) count delta, and
    /// the throughput accounting the stats view reads.
    ///
    /// Deliberately does *not* touch `currentItemID` or ask for a refresh. Those are once-per-
    /// delivery concerns, not once-per-file ones, and `currentItemID` is `@Published` — so
    /// setting it here would put an un-coalesced `objectWillChange` on a path that runs
    /// thousands of times per job. The two entry points below do each exactly once.
    ///
    /// Returns false for an index outside `items`, so a caller can tell nothing was applied.
    @discardableResult
    private func applyItem(_ item: FileItem, at index: Int) -> Bool {
        guard items.indices.contains(index) else { return false }
        let previous = items[index].status
        // Bypass the `items` didSet (which would trigger a full recount) — the delta below
        // keeps the totals correct in O(1).
        withoutCountRebuild {
            items[index] = item
        }
        applyCountDelta(from: previous, to: item.status)
        recordItemActivity(item)
        return true
    }

    /// The engine's per-file update path: one item, then a coalesced UI refresh.
    func updateItem(_ item: FileItem, at index: Int) {
        guard applyItem(item, at: index) else { return }
        currentItemID = item.id
        notifyUISoon()
    }

    /// A whole delivery pass at once. This is the hot path for a job of many small files.
    ///
    /// The engine's pump hands over everything it has accumulated in one call, and the point
    /// of taking it in one call is that this method runs once per pass rather than once per
    /// file: one hop onto the main actor, one `currentItemID` publish, one refresh request.
    /// Delivering the same updates one at a time cost a display frame apiece — 16 ms, for
    /// 0.056 ms of actual work — because the main queue drains between awaits and lets the
    /// run loop get in front of the next one.
    ///
    /// Items are applied in order, so the per-file statuses, the counts and the read/write
    /// series all see exactly the sequence they saw before.
    func applyUpdates(_ updates: [ItemUpdate]) {
        var lastTouched: UUID?
        for update in updates {
            if applyItem(update.item, at: update.index) {
                lastTouched = update.item.id
            }
        }
        // The most recently touched file — what auto-scroll follows and the row highlight
        // marks. Intermediate values within one pass were never on screen for a frame.
        guard let lastTouched else { return }
        currentItemID = lastTouched
        notifyUISoon()
    }

    private var suppressCountRebuild = false
    private func withoutCountRebuild(_ body: () -> Void) {
        suppressCountRebuild = true
        body()
        suppressCountRebuild = false
    }

    // MARK: - Coalesced UI refresh

    /// ~15 Hz. Fast enough to look live, slow enough that a thousand small files don't
    /// each trigger a full SwiftUI diff of the file list.
    private static let uiRefreshInterval: TimeInterval = 1.0 / 15.0
    private var lastUIRefresh = Date.distantPast
    private var uiRefreshPending = false

    /// Requests a UI refresh, at most `uiRefreshInterval` apart. A trailing refresh is
    /// always scheduled so the final state is never left stale on screen.
    private func notifyUISoon() {
        let now = Date()
        if now.timeIntervalSince(lastUIRefresh) >= Self.uiRefreshInterval {
            lastUIRefresh = now
            objectWillChange.send()
            return
        }
        guard !uiRefreshPending else { return }
        uiRefreshPending = true
        let delay = Self.uiRefreshInterval - now.timeIntervalSince(lastUIRefresh)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard let self else { return }
            self.uiRefreshPending = false
            self.lastUIRefresh = Date()
            self.objectWillChange.send()
        }
    }

    /// Forces an immediate refresh — used at job boundaries so the final result is shown
    /// without waiting for the next coalescing window.
    func flushUIRefresh() {
        lastUIRefresh = Date()
        objectWillChange.send()
    }

    // MARK: - Read/write throughput tracking (stats view)

    /// Derives read/write byte counters from per-item engine updates. The engine streams one
    /// item, one phase at a time: `.copying` progress means the source is being read AND the
    /// destination written; `.verifying` progress is a pure read-back. A phase's final bytes may
    /// never be reported directly (updates are throttled), so on a phase/item transition the
    /// remainder up to the item's size is credited; a terminal update on the same item credits
    /// exactly the bytes it reports (correct for failures/cancellations mid-file).
    ///
    /// Only the totals are kept here. The speeds are measured from them on the job's own clock
    /// (`sampleSpeeds`), so nothing about a file or phase boundary touches the graph.
    func recordItemActivity(_ item: FileItem) {
        let kind: IOKind?
        switch item.status {
        case .copying: kind = .copy
        case .verifying: kind = .verify
        default: kind = nil
        }

        if let base = ioBaseline {
            if item.id == base.itemID, kind == base.kind {
                accumulate(base.kind, item.bytesCopied - base.bytes)
                ioBaseline?.bytes = item.bytesCopied
            } else if item.id == base.itemID, kind == nil {
                // Terminal update for the streaming item: credit exactly what it reports.
                accumulate(base.kind, item.bytesCopied - base.bytes)
                ioBaseline = nil
            } else {
                // Switched phase (copy→verify) or item: the previous phase completed fully —
                // credit its tail, then track the new phase.
                accumulate(base.kind, base.size - base.bytes)
                if let kind {
                    ioBaseline = (item.id, kind, item.bytesCopied, item.size)
                    accumulate(kind, item.bytesCopied)
                } else {
                    ioBaseline = nil
                }
            }
        } else if let kind {
            ioBaseline = (item.id, kind, item.bytesCopied, item.size)
            accumulate(kind, item.bytesCopied)
        }
    }

    private func accumulate(_ kind: IOKind, _ delta: Int64) {
        guard delta > 0 else { return }
        readBytesTotal += delta          // both phases read
        if kind == .copy {
            writeBytesTotal += delta     // only the copy phase writes
        }
    }

    /// Adds one point to the speed graph: the read and write rates over the last couple of
    /// seconds, from the job's running byte totals.
    ///
    /// This used to run from the per-file updates and start its measurement over at every
    /// file and phase change, plotting a point only once one phase of one file had lasted half
    /// a second. On a job of ~30 MB files to a USB drive no phase ever did, so the graph and the
    /// Read/Write speeds froze for the rest of the job while the copy carried on. Measured from
    /// the totals on a clock, the rate is the same whatever the files are like.
    ///
    /// The time is a parameter so the queue test can drive it without waiting.
    func sampleSpeeds(at now: Date = Date()) {
        ioMarks.append((now, readBytesTotal, writeBytesTotal))
        // Measure from the newest mark that is at least a window old, so once the job has run
        // that long every point averages over about `speedWindow`.
        while ioMarks.count > 2, now.timeIntervalSince(ioMarks[1].time) >= Self.speedWindow {
            ioMarks.removeFirst()
        }
        guard ioMarks.count >= 2, let first = ioMarks.first else { return }
        let dt = now.timeIntervalSince(first.time)
        guard dt > 0 else { return }
        let read = max(0, Double(readBytesTotal - first.read) / dt)
        let write = max(0, Double(writeBytesTotal - first.write) / dt)

        speedHistory.append(SpeedSample(time: now, readBps: read, writeBps: write))
        if speedHistory.count > 240 { // 2 minutes of history at one point every 0.5 s
            speedHistory.removeFirst(speedHistory.count - 240)
        }
        readSpeedNow = read
        writeSpeedNow = write
    }

    /// Runs the speed graph's clock while the job is running, and stops it otherwise.
    ///
    /// Ticking on its own rather than on the engine's updates also means a drive that stalls
    /// shows as the speed falling to zero, rather than the graph stopping on the last speed
    /// it saw — which is exactly when someone looks at it to ask whether the copy is stuck.
    /// Paused, the clock stops; the graph carries on from where it was on resume.
    private func updateSpeedClock() {
        guard state == .running else {
            speedClock?.cancel()
            speedClock = nil
            return
        }
        guard speedClock == nil else { return }
        // A mark from before a pause would average the pause into the first point after it.
        ioMarks = []
        sampleSpeeds()
        let interval = UInt64(Self.speedSampleInterval * 1_000_000_000)
        speedClock = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled, let self else { return }
                self.sampleSpeeds()
            }
        }
    }

    /// Called when the job stops running so the live numbers don't freeze on a stale value.
    func settleSpeeds() {
        speedClock?.cancel()
        speedClock = nil
        readSpeedNow = 0
        writeSpeedNow = 0
        ioBaseline = nil
        ioMarks = []
    }

    /// Ready to be picked up by the queue.
    var isReady: Bool {
        state == .draft && !items.isEmpty && destination != nil && scansInFlight == 0
    }

    /// A draft that is ready or still scanning its folders: Start will copy something.
    var hasWorkSetUp: Bool {
        state == .draft && (isReady || scansInFlight > 0)
    }

    /// A draft whose scans are done and found nothing: Start would do nothing.
    var foundNothingToCopy: Bool {
        state == .draft && scansInFlight == 0 && items.isEmpty
    }

    var readinessNote: String? {
        if items.isEmpty && scansInFlight == 0 { return "Add files or folders first" }
        if destination == nil { return "Choose a destination folder" }
        if scansInFlight > 0 { return "Still scanning added folders…" }
        return nil
    }

    var progressFraction: Double {
        // Work fraction spans copy *and* verification, so the bar does not restart when the
        // end-of-job verification pass begins.
        if workTotal > 0 {
            return min(1, max(0, Double(workDone) / Double(workTotal)))
        }
        guard !items.isEmpty else { return 0 }
        let settled = items.filter { $0.status != .pending && $0.status != .copying && $0.status != .verifying }
        return Double(settled.count) / Double(items.count)
    }

    // MARK: - Time remaining
    //
    // The engine supplies a raw estimate roughly fifteen times a second from a fitted cost
    // model. Everything here is presentation: a raw number redrawn at 15 Hz is unreadable
    // however good the model is. `ETASmoother` holds the predicted finish time steady and
    // turns it into a countdown.

    private var etaSmoother = ETASmoother()

    /// Applies one progress reading from the engine.
    func applyProgress(_ progress: TransferProgress) {
        progressDone = progress.dataCopied
        progressTotal = progress.dataTotal
        workDone = progress.workDone
        workTotal = progress.workTotal
        isVerificationPhase = progress.isVerifying
        if isRecheckPhase != progress.isRechecking { isRecheckPhase = progress.isRechecking }
        sampleOverallSpeed(workDone: progress.workDone)
        updateETA(raw: progress.secondsRemaining)
    }

    /// Job-wide throughput, measured over a fixed window of work bytes. Progress now arrives
    /// on a steady cadence, so the window is a real duration rather than however long it took
    /// whatever was being copied to produce the last few callbacks.
    private func sampleOverallSpeed(workDone: Int64) {
        let now = Date()
        speedSamples.append((now, workDone))
        speedSamples.removeAll { now.timeIntervalSince($0.time) > 3 }
        guard let first = speedSamples.first, now.timeIntervalSince(first.time) >= 1 else { return }
        let dt = now.timeIntervalSince(first.time)
        speedBytesPerSecond = max(0, Double(workDone - first.bytes) / dt)
    }

    private func updateETA(raw: TimeInterval?) {
        guard isActive else {
            resetETA()
            return
        }
        etaSmoother.update(raw: raw)
        // The API reports the same countdown the window shows, to the second. It used to get the
        // raw model output, which moves whenever the model learns something — a dashboard
        // polling every few seconds saw that as the job lurching.
        secondsRemaining = etaSmoother.seconds.map { Int($0.rounded()) }
        if etaSmoother.text != etaText { etaText = etaSmoother.text }
    }


    var canExportChecksums: Bool {
        items.contains { $0.checksum != nil && $0.status != .failed }
    }

    // MARK: - ASC MHL

    /// The ASC MHL option as it applies to this job: on, and with an algorithm ASC MHL can
    /// record. `writesASCMHL` keeps the two in step; this is the check that relies on nothing.
    /// Never for a card project's job: the project writes one per card (see ProjectCoordinator).
    var writesASCMHLNow: Bool { writesASCMHL && !replacesExisting && algorithm.ascMHLFormat != nil }

    /// What the last ASC MHL write for this job did, for the footer.
    @Published var mhlReport: ASCMHL.Report?
    @Published var isWritingMHL = false

    /// The report written for this job, and whether one is being written. Not `@Published`: see
    /// `JobReportStatus`.
    let reportStatus = JobReportStatus()
    /// The report option as it applies to this job. Never for a card project's job: the
    /// project writes an offload report per card (see ProjectCoordinator).
    var writesReportNow: Bool { writesReport && !replacesExisting }

    /// A finished job can have an ASC MHL written afterwards, with the hashes it already has —
    /// once. A second write from the same in-memory hashes would add a generation that reads
    /// as a fresh check without reading anything; running the job again is what does that.
    var canWriteASCMHL: Bool {
        state == .finished && !isWritingMHL && destination != nil && !items.isEmpty
            && !replacesExisting && algorithm.ascMHLFormat != nil && (mhlReport?.writtenCount ?? 0) == 0
    }

    /// Adds an ASC MHL generation to every folder this job copied (or, in Verify mode, checked).
    ///
    /// `automatic` is the end-of-job write: it speaks up only when something needs attention.
    /// Asked for from the menu, it always reports what it did.
    func writeASCMHL(automatic: Bool) async {
        guard let destination, !isWritingMHL else { return }
        isWritingMHL = true
        defer { isWritingMHL = false }

        let items = self.items
        let algorithm = self.algorithm
        let options = ASCMHL.Options(toolVersion: AppVersion.mhlToolVersion,
                                     process: mode == .verify ? .inPlace : .transfer)
        // Off the main actor: a file the job did not copy is read from the destination to hash it.
        let outcome = await Task.detached(priority: .userInitiated) {
            Result { try ASCMHL.write(items: items, algorithm: algorithm,
                                      destinationRoot: destination, options: options) }
        }.value

        switch outcome {
        case .success(let report):
            mhlReport = report
            if !automatic || report.hasProblems {
                let heading = report.hasProblems ? "\(name): ASC MHL needs attention" : "\(name): ASC MHL written"
                QueueViewModel.shared.alertMessage = ([heading] + report.summaryLines).joined(separator: "\n\n")
            }
        case .failure(let error):
            QueueViewModel.shared.alertMessage = "\(name): no ASC MHL written — \(error.localizedDescription)"
        }
    }

    // MARK: - Building the file list

    func promptAddSources() {
        guard isEditable else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose files or folders for \(name)"
        if panel.runModal() == .OK {
            addSources(panel.urls)
        }
    }

    func promptChooseDestination() {
        guard isEditable else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the destination folder for \(name)"
        if panel.runModal() == .OK, let url = panel.urls.first {
            destination = url.standardizedFileURL
        }
    }

    /// `keeping`, when given, limits the job to the scanned files with these relative paths.
    /// `audit` checks a finished scan and returns anything wrong with it (Visual Ingest's CardCensus).
    func addSources(_ urls: [URL], keeping: Set<String>? = nil,
                    audit: (@Sendable (TransferPlan) -> [String])? = nil) {
        guard isEditable else { return }
        let fresh = urls.map(\.standardizedFileURL).filter { !sourceRoots.contains($0) }
        guard !fresh.isEmpty else { return }
        sourceRoots.formUnion(fresh)
        scansInFlight += 1

        Task.detached(priority: .userInitiated) {
            var scanned = SourceScanner.scan(sources: fresh)
            if let keeping {
                scanned.items.removeAll { !keeping.contains($0.relativePath) }
                scanned.totalBytes = scanned.items.reduce(0) { $0 + $1.size }
            }
            if let audit { scanned.scanErrors += audit(scanned) }
            let plan = scanned
            await MainActor.run {
                self.merge(plan)
                self.scansInFlight -= 1
            }
        }
    }

    private func merge(_ plan: TransferPlan) {
        items.append(contentsOf: plan.items)
        totalBytes += plan.totalBytes
        let knownDirs = Set(directories)
        for dir in plan.directories where !knownDirs.contains(dir) {
            directories.append(dir)
        }
        let knownSources = Set(directorySources.map(\.relative))
        for entry in plan.directorySources where !knownSources.contains(entry.relative) {
            directorySources.append(entry)
        }
        scanErrors += plan.scanErrors
        if !plan.scanErrors.isEmpty {
            QueueViewModel.shared.alertMessage = "\(name): some items could not be scanned:\n"
                + plan.scanErrors.prefix(8).joined(separator: "\n")
        }
    }

    func clearItems() {
        guard isEditable else { return }
        items = []
        scanErrors = []
        sourceRoots = []
        directories = []
        directorySources = []
        totalBytes = 0
        progressDone = 0
        progressTotal = 0
        workDone = 0
        workTotal = 0
        summary = nil
        mhlReport = nil
        reportStatus.url = nil
        resetETA()
        resetIOTracking()
    }

    /// Re-arm for a (re-)run: statuses back to pending, progress zeroed.
    func resetForRun() {
        // Mutate under the rebuild guard so this is one pass, not one recount per element.
        withoutCountRebuild {
            for index in items.indices {
                items[index].status = .pending
                items[index].bytesCopied = 0
                items[index].checksum = nil
                items[index].message = nil
                items[index].destinationName = nil
            }
        }
        rebuildStatusCounts()
        resetProgressForRun()
    }

    /// The run-level half of `resetForRun`: progress, speed and estimate back to zero, with the
    /// file list left as it is. A resume sets its own file list (see `prepareResumePlan`).
    func resetProgressForRun() {
        flushUIRefresh()
        summary = nil
        mhlReport = nil
        reportStatus.url = nil
        progressDone = 0
        progressTotal = totalBytes
        workDone = 0
        workTotal = 0
        isVerificationPhase = false
        isRecheckPhase = false
        speedBytesPerSecond = 0
        speedSamples = []
        currentItemID = nil
        resetETA()
        resetIOTracking()
    }

    /// Drops the estimate so a re-run doesn't inherit the previous run's countdown.
    private func resetETA() {
        etaSmoother.reset()
        if etaText != nil { etaText = nil }
        secondsRemaining = nil
    }

    private func resetIOTracking() {
        speedHistory = []
        readSpeedNow = 0
        writeSpeedNow = 0
        readBytesTotal = 0
        writeBytesTotal = 0
        ioBaseline = nil
        ioMarks = []
    }

    func exportChecksums() {
        let manifest = ChecksumManifest.build(from: items, algorithm: algorithm)
        guard manifest.includedCount > 0 else {
            if manifest.excludedFailedCount > 0 {
                QueueViewModel.shared.alertMessage = "Nothing to save — all "
                    + "\(manifest.excludedFailedCount) hashed file(s) failed verification, "
                    + "so none can be listed as good."
            }
            return
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "checksums.\(algorithm.manifestExtension)"
        panel.title = "Save Checksum Manifest"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try manifest.text.write(to: url, atomically: true, encoding: .utf8)
            if manifest.excludedFailedCount > 0 || manifest.unverifiedCount > 0 {
                var notes: [String] = ["Saved \(manifest.includedCount) checksum(s) to \(url.lastPathComponent)."]
                if manifest.excludedFailedCount > 0 {
                    notes.append("⚠️ \(manifest.excludedFailedCount) file(s) that FAILED verification were "
                        + "left out — their destination copy does not match the source, so they were not "
                        + "recorded as good.")
                }
                if manifest.unverifiedCount > 0 {
                    notes.append("\(manifest.unverifiedCount) file(s) were copied with verification off; "
                        + "their hashes come from the source and the destination was not read back.")
                }
                QueueViewModel.shared.alertMessage = notes.joined(separator: "\n\n")
            }
        } catch {
            QueueViewModel.shared.alertMessage = "Could not save manifest: \(error.localizedDescription)"
        }
    }
}

/// The report written for a job (its PDF, else its HTML) and whether one is being written.
///
/// Kept apart from `TransferJob`'s own published state on purpose. A change there re-renders the
/// whole job view and refreshes the file list, and arriving right after the job's last file-list
/// refresh, that dropped the list's final update: on the first job after launch the rows stayed at
/// "Pending" until the job was selected again. Only the footer watches this.
@MainActor
final class JobReportStatus: ObservableObject {
    @Published var url: URL?
    @Published var isWriting = false
}
