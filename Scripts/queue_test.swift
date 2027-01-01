// Headless test of the job-queue layer (QueueViewModel + TransferJob), compiled
// against the real app sources by Scripts/run_queue_test.sh. Verifies that queued
// jobs run strictly one at a time in list order, finish with retained per-file
// verified results, and that the queue terminates cleanly.

import Foundation
import VeriCopyCore

/// Captures every notification the queue dispatches, so the test can assert the
/// completion hooks fire at the right moments with the right content.
final class MockChannel: NotificationChannel, @unchecked Sendable {
    let kind: NotificationChannelKind
    private let lock = NSLock()
    private var _received: [NotificationContent] = []
    var received: [NotificationContent] { lock.withLock { _received } }
    init(kind: NotificationChannelKind) { self.kind = kind }
    func deliver(_ content: NotificationContent) async {
        lock.withLock { _received.append(content) }
    }
}

/// Adds a job at the moment the end-of-queue notification is delivered. That is the window in
/// which a queue that has already drained could strand a newly added job if it did not re-check.
final class JoinAtQueueEndChannel: NotificationChannel, @unchecked Sendable {
    let kind: NotificationChannelKind = .desktop
    let onQueueComplete: @MainActor () -> Void
    private var fired = false
    init(onQueueComplete: @escaping @MainActor () -> Void) { self.onQueueComplete = onQueueComplete }
    func deliver(_ content: NotificationContent) async {
        guard content.title == "Queue complete", !fired else { return }
        fired = true
        await MainActor.run { onQueueComplete() }
    }
}

/// Records power effects instead of performing them. This is what makes it safe to test the
/// end-of-run state machine: `sleepSystem()` and `quitApp()` only set flags, so even a
/// regression in the policy logic cannot sleep the test machine or kill the test process.
@MainActor
final class RecordingPowerController: PowerController {
    var events: [String] = []
    var keepAwakeDepth = 0
    var slept = false
    var quit = false

    func beginKeepAwake(reason: String) {
        guard keepAwakeDepth == 0 else { return } // real controller is idempotent too
        keepAwakeDepth += 1
        events.append("awake+")
    }
    func endKeepAwake() {
        guard keepAwakeDepth > 0 else { return }
        keepAwakeDepth -= 1
        events.append("awake-")
    }
    func declareUserActivity() { events.append("activity") }
    func sleepSystem() { slept = true; events.append("sleep") }
    func quitApp() { quit = true; events.append("quit") }
}

@main
struct QueueTest {
    static var failures = 0

    static func check(_ condition: Bool, _ name: String, detail: String = "") {
        if condition {
            print("  PASS  \(name)")
        } else {
            failures += 1
            print("  FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    static func main() async {
        print("== Queue sequencing test ==")
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("vericopy-queuetest-\(UUID().uuidString)")
        try! fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        func randomData(_ count: Int) -> Data {
            var data = Data(count: count)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
            return data
        }

        // Build three jobs, each copying one 48 MB file to its own destination.
        var jobIDs: [UUID] = []
        var destinations: [URL] = []
        var sources: [URL] = []

        await MainActor.run {
            let queue = QueueViewModel.shared
            if let auto = queue.jobs.first, auto.items.isEmpty {
                queue.removeJob(auto) // discard the auto-created empty draft
            }
            for index in 1...3 {
                let sourceDir = base.appendingPathComponent("src\(index)")
                let destDir = base.appendingPathComponent("dst\(index)")
                try! fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
                try! fm.createDirectory(at: destDir, withIntermediateDirectories: true)
                let file = sourceDir.appendingPathComponent("payload\(index).bin")
                try! randomData(48 * 1024 * 1024).write(to: file)

                let job = queue.newJob()
                job.destination = destDir
                job.verification = .perFile // pin: the I/O-counter checks below assume a verify pass
                job.addSources([file])
                jobIDs.append(job.id)
                destinations.append(destDir)
                sources.append(file)
            }
        }

        // Wait for the async source scans.
        var ticks = 0
        while ticks < 500 {
            let ready = await MainActor.run { QueueViewModel.shared.jobs.allSatisfy(\.isReady) }
            if ready { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
            ticks += 1
        }
        let allReady = await MainActor.run { QueueViewModel.shared.jobs.allSatisfy(\.isReady) }
        check(allReady, "all three jobs became ready after scanning")

        // Inject a mock notification channel + default settings (desktop on, per-job trigger).
        let mock = MockChannel(kind: .desktop)
        let power = RecordingPowerController()
        await MainActor.run {
            let queue = QueueViewModel.shared
            queue.notificationChannels = [mock]
            queue.notificationSettings = NotificationSettings(desktopEnabled: true, trigger: .eachJob)
            // Arm "sleep when finished" with a 1-second countdown so the test exercises the
            // whole path quickly. RecordingPowerController only sets a flag.
            queue.powerController = power
            queue.powerSettings = PowerSettings(defaultCompletionAction: .sleep, countdownSeconds: 1)
        }

        // Start the queue and watch it: never more than one job running,
        // and observed activations must respect list order.
        await MainActor.run { QueueViewModel.shared.startQueue() }

        var observedOrder: [UUID] = []
        var sawConcurrent = false
        // Track, per job, whether its "copied" count ever DROPPED between samples. With verify-at-end,
        // a file moving copied→verifying must not un-count it — the copied number should be monotonic.
        var maxCopiedSeen: [UUID: Int] = [:]
        var sawCopiedRegression = false
        var sawVerifyingActivity = false
        // Sampled together with `queueActive`, so it says whether the Mac slept while the run
        // was still going. Reading it after the checks below would race the 1 s countdown.
        var sleptDuringRun = false
        var waited = 0
        while waited < 6000 { // 60 s ceiling
            let snapshot = await MainActor.run { () -> (Bool, [UUID], [(UUID, Int, Bool)], Bool) in
                let queue = QueueViewModel.shared
                let perJob = queue.jobs.map { job -> (UUID, Int, Bool) in
                    let counts = job.statusCounts
                    let verifying = job.items.contains { $0.status == .verifying }
                    return (job.id, counts.copied, verifying)
                }
                return (queue.queueActive, queue.jobs.filter(\.isActive).map(\.id), perJob, power.slept)
            }
            let (active, running, perJob, sleptNow) = snapshot
            if sleptNow { sleptDuringRun = true }
            if running.count > 1 { sawConcurrent = true }
            if let current = running.first, observedOrder.last != current {
                observedOrder.append(current)
            }
            for (id, copied, verifying) in perJob {
                if verifying { sawVerifyingActivity = true }
                let prevMax = maxCopiedSeen[id] ?? 0
                if copied < prevMax { sawCopiedRegression = true } // the reported glitch
                maxCopiedSeen[id] = max(prevMax, copied)
            }
            if !active { break }
            try? await Task.sleep(nanoseconds: 8_000_000)
            waited += 1
        }

        check(waited < 6000, "queue finished within the time limit")
        check(!sawConcurrent, "never more than one job running at a time")
        check(sawVerifyingActivity, "observed the verification phase while sampling (guards the check below)")
        check(!sawCopiedRegression, "copied count never drops during verification (no glitch)")

        let orderIndexes = observedOrder.compactMap { jobIDs.firstIndex(of: $0) }
        check(orderIndexes == orderIndexes.sorted() && !orderIndexes.isEmpty,
              "jobs started in queue order", detail: "\(orderIndexes)")

        // Every job finished, kept its summary, and kept per-file verified results.
        let states = await MainActor.run { QueueViewModel.shared.jobs.map(\.state) }
        check(states.allSatisfy { $0 == .finished }, "all jobs marked finished", detail: "\(states)")

        let results = await MainActor.run { () -> [(ok: Int, failed: Int, statuses: [ItemStatus], messages: [String]) ] in
            QueueViewModel.shared.jobs.map { job in
                (job.summary?.succeeded ?? -1,
                 job.summary?.failed ?? -1,
                 job.items.map(\.status),
                 job.items.compactMap(\.message))
            }
        }
        check(results.allSatisfy { $0.ok == 1 && $0.failed == 0 },
              "each job reports 1 succeeded, 0 failed",
              detail: "\(results.map { ($0.ok, $0.failed) })")
        check(results.allSatisfy { $0.statuses.allSatisfy { $0 == .done } },
              "finished jobs still show every file in verified state")
        check(results.allSatisfy { $0.messages.allSatisfy { $0.contains("verified") } },
              "per-file 'verified' labels retained after completion")

        for (index, file) in sources.enumerated() {
            let copied = destinations[index].appendingPathComponent(file.lastPathComponent)
            check(fm.contentsEqual(atPath: file.path, andPath: copied.path),
                  "job \(index + 1) output byte-identical")
        }

        // Read/write accounting for the stats view: each job copies 48 MB (read+write)
        // then verifies it (read-back), so read = 2×48 MB and write = 48 MB, exactly.
        let fileBytes: Int64 = 48 * 1024 * 1024
        let ioTotals = await MainActor.run {
            QueueViewModel.shared.jobs.map { ($0.readBytesTotal, $0.writeBytesTotal) }
        }
        check(ioTotals.allSatisfy { $0.0 == 2 * fileBytes },
              "read counter = copy read + verify read-back (2× file size)",
              detail: "\(ioTotals.map(\.0)) expected \(2 * fileBytes)")
        check(ioTotals.allSatisfy { $0.1 == fileBytes },
              "write counter = exactly the file size",
              detail: "\(ioTotals.map(\.1)) expected \(fileBytes)")

        let countsOK = await MainActor.run {
            QueueViewModel.shared.jobs.allSatisfy { job in
                let counts = job.statusCounts
                return counts.copied == 1 && counts.verified == 1 && counts.failed == 0
                    && counts.waiting == 0 && counts.total == 1
            }
        }
        check(countsOK, "status counts report 1 copied + 1 verified, none waiting/failed")

        // Notification wiring: 3 per-job notifications + 1 queue rollup (fires because >1 job ran).
        let notes = mock.received
        let jobNotes = notes.filter { $0.title.hasPrefix("Job") && $0.title.contains("complete") }
        let queueNotes = notes.filter { $0.title == "Queue complete" }
        check(jobNotes.count == 3, "one desktop notification fired per finished job",
              detail: "got \(jobNotes.count) of \(notes.map(\.title))")
        check(queueNotes.count == 1, "one queue-complete rollup notification fired",
              detail: "got \(queueNotes.count) of \(notes.map(\.title))")
        check(queueNotes.first?.body.contains("3 jobs") == true, "queue rollup counts all jobs",
              detail: queueNotes.first?.body ?? "nil")
        check(notes.allSatisfy { !$0.isFailure }, "clean run produced no failure-flagged notifications")

        // Power wiring. The keep-awake hold must be balanced across the whole run: an
        // unbalanced depth means a leaked system-wide assertion.
        let (depth, events) = await MainActor.run {
            (power.keepAwakeDepth, power.events)
        }
        check(events.contains("awake+"), "keep-awake was taken when the queue started",
              detail: "\(events)")
        check(depth == 0, "keep-awake released — balanced across the run", detail: "depth=\(depth)")
        check(!sleptDuringRun, "did not sleep before the countdown elapsed")

        // The countdown was armed; wait for it to elapse (1 s) and confirm it fired.
        var countdownWaits = 0
        while countdownWaits < 500 {
            let pending = await MainActor.run { QueueViewModel.shared.pendingCompletion != nil }
            if !pending, await MainActor.run(body: { power.slept }) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
            countdownWaits += 1
        }
        let (slept, quit) = await MainActor.run { (power.slept, power.quit) }
        check(slept, "clean run slept the Mac after the countdown elapsed")
        check(!quit, "sleep action did not quit the app")

        // Second scenario: a stopped queue must never sleep.
        let power2 = RecordingPowerController()
        await MainActor.run {
            let queue = QueueViewModel.shared
            queue.powerController = power2
            queue.powerSettings = PowerSettings(defaultCompletionAction: .sleep, countdownSeconds: 1)
            for job in queue.jobs {
                job.resetForRun()
                job.state = .draft
            }
            queue.startQueue()
        }
        try? await Task.sleep(nanoseconds: 120_000_000) // let the first job get going
        await MainActor.run { QueueViewModel.shared.stopQueue() }

        var stopWaits = 0
        while stopWaits < 600 {
            if await MainActor.run(body: { !QueueViewModel.shared.queueActive }) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
            stopWaits += 1
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000) // longer than the countdown would be
        let (slept2, pending2, depth2) = await MainActor.run {
            (power2.slept, QueueViewModel.shared.pendingCompletion != nil, power2.keepAwakeDepth)
        }
        check(!slept2, "STOPPED queue never sleeps the Mac")
        check(!pending2, "stopped queue arms no countdown")
        check(depth2 == 0, "keep-awake released after a stopped queue too", detail: "depth=\(depth2)")

        // Batched delivery must be indistinguishable from one-at-a-time delivery.
        //
        // The engine's pump hands a whole pass to `applyUpdates(_:)` in one call, because
        // delivering per file cost a display frame apiece in the app. That is only a safe
        // trade if the model cannot tell the difference: the per-file statuses, the live
        // counts, and the read/write byte totals the stats graph is drawn from all have to
        // come out identical. Those totals are derived from the SEQUENCE of phase
        // transitions, so this is the assertion that actually protects the graph.
        func buildJob(_ count: Int) async -> TransferJob {
            await MainActor.run {
                let job = TransferJob(number: 998)
                job.items = (0..<count).map { i in
                    FileItem(sourceURL: URL(fileURLWithPath: "/tmp/eq\(i)"),
                             relativePath: "eq\(i).bin", size: 4096, isSymlink: false)
                }
                return job
            }
        }

        // The update sequence the engine really produces per file: partial copy, full copy,
        // read-back, then the finished state.
        func updateSequence(for job: TransferJob, count: Int) async -> [ItemUpdate] {
            await MainActor.run {
                var sequence: [ItemUpdate] = []
                for index in 0..<count {
                    let base = job.items[index]
                    for (status, bytes) in [(ItemStatus.copying, Int64(2048)),
                                            (.copying, 4096),
                                            (.verifying, 4096),
                                            (.done, 4096)] {
                        var item = base
                        item.status = status
                        item.bytesCopied = bytes
                        item.checksum = "deadbeef"
                        sequence.append(ItemUpdate(index: index, item: item))
                    }
                }
                return sequence
            }
        }

        let eqCount = 300
        let oneAtATime = await buildJob(eqCount)
        let asBatch = await buildJob(eqCount)
        let sequence = await updateSequence(for: oneAtATime, count: eqCount)
        // Same positions, same statuses — only the shape of the hand-off differs.
        let batchSequence = await updateSequence(for: asBatch, count: eqCount)

        await MainActor.run {
            for update in sequence { oneAtATime.updateItem(update.item, at: update.index) }
            asBatch.applyUpdates(batchSequence)
        }

        let (a, b) = await MainActor.run {
            (( counts: oneAtATime.statusCounts, read: oneAtATime.readBytesTotal,
               write: oneAtATime.writeBytesTotal, statuses: oneAtATime.items.map(\.status),
               bytes: oneAtATime.items.map(\.bytesCopied), current: oneAtATime.currentItemID,
               tally: oneAtATime.apiTally ),
             ( counts: asBatch.statusCounts, read: asBatch.readBytesTotal,
               write: asBatch.writeBytesTotal, statuses: asBatch.items.map(\.status),
               bytes: asBatch.items.map(\.bytesCopied), current: asBatch.currentItemID,
               tally: asBatch.apiTally ))
        }

        check(a.statuses == b.statuses && a.bytes == b.bytes,
              "batched delivery leaves the same per-file state as one-at-a-time")
        check(a.counts.copied == b.counts.copied && a.counts.verified == b.counts.verified
              && a.counts.failed == b.counts.failed && a.counts.waiting == b.counts.waiting
              && a.counts.active == b.counts.active && a.counts.skipped == b.counts.skipped,
              "batched delivery leaves the same live counters",
              detail: "one-at-a-time copied/verified/active \(a.counts.copied)/\(a.counts.verified)/"
                    + "\(a.counts.active) vs batched \(b.counts.copied)/\(b.counts.verified)/\(b.counts.active)")
        check(a.read == b.read && a.write == b.write,
              "batched delivery credits the same read/write bytes (stats graph)",
              detail: "one-at-a-time r/w \(a.read)/\(a.write) vs batched \(b.read)/\(b.write)")
        check(a.read == Int64(eqCount) * 4096 * 2 && a.write == Int64(eqCount) * 4096,
              "read/write totals match the work actually described",
              detail: "read \(a.read) (expected \(Int64(eqCount) * 4096 * 2)), "
                    + "write \(a.write) (expected \(Int64(eqCount) * 4096))")
        check(a.tally.unverified == b.tally.unverified && a.tally.verifying == b.tally.verifying,
              "batched delivery leaves the same API tally")
        check(b.current == batchSequence.last?.item.id,
              "a batch leaves `currentItemID` on the last file it touched (auto-scroll target)")

        await checkSpeedGraphKeepsDrawing()

        // Performance regression guard.
        //
        // Per-file update cost must NOT grow with the number of files in the job. It used to:
        // `items` was a @Published array, so every element write copied the whole thing, making
        // a big job of small files O(n²) and collapsing throughput to a few KB/s. This asserts
        // the cost stays flat between a small and a large job.
        func measureUpdateCost(itemCount: Int, updates: Int) async -> Double {
            let job = await MainActor.run { () -> TransferJob in
                let job = TransferJob(number: 999)
                job.items = (0..<itemCount).map { i in
                    FileItem(sourceURL: URL(fileURLWithPath: "/tmp/p\(i)"),
                             relativePath: "p\(i).xmp", size: 8192, isSymlink: false)
                }
                return job
            }
            return await MainActor.run { () -> Double in
                let start = Date()
                for i in 0..<updates {
                    var item = job.items[i % itemCount]
                    item.status = .done
                    item.bytesCopied = 8192
                    job.updateItem(item, at: i % itemCount)
                }
                return Date().timeIntervalSince(start) / Double(updates) * 1000 // ms per update
            }
        }

        let smallJobCost = await measureUpdateCost(itemCount: 500, updates: 20_000)
        let largeJobCost = await measureUpdateCost(itemCount: 20_000, updates: 20_000)
        let ratio = largeJobCost / max(smallJobCost, 0.0000001)
        check(ratio < 8,
              "per-file update cost does not scale with job size (no O(n²) regression)",
              detail: String(format: "500 items: %.5f ms, 20000 items: %.5f ms, ratio %.1fx",
                             smallJobCost, largeJobCost, ratio))
        check(largeJobCost < 0.05,
              "per-file update stays fast on a 20,000-file job",
              detail: String(format: "%.5f ms/update", largeJobCost))

        // Queue order, and jobs joining a run. These run last, on the shared queue, which is
        // idle by now.
        await checkQueueOrderRules()
        await checkReorderChangesRunOrder(base: base)
        await checkJoinAndReorderWhileRunning(base: base)
        await checkJobJoiningAtQueueEnd(base: base)
        await checkJobJoiningDuringCountdown(base: base)
        await checkSingleJobRunTakesLaterJobs(base: base)
        await checkAPIOnlyRunNeverSleeps(base: base)
        await checkASCMHLFollowsChecksum()
        await MainActor.run { clearQueue() }
        await checkInterruptedJobResumesAfterRelaunch(base: base)
        await checkRemovingInterruptedJobs(base: base)
        await checkDriveUnpluggedMidJob(base: base)
        await checkRestoredJobKeepsASCMHLChoice(base: base)
        // Last: it attaches a history log to the shared queue, which then stays attached.
        await checkHistoryRecordsFinishedJobs(base: base)

        print("")
        print(failures == 0 ? "ALL QUEUE TESTS PASSED" : "\(failures) QUEUE TEST(S) FAILED")
        removeTestFolder(base)
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - Queue order and jobs joining a run

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
        return data
    }

    /// Adds a queued job with one source file and its own destination. The scan runs in the
    /// background, so the job becomes ready a moment later; wait for it with `waitFor`.
    @MainActor
    static func makeJob(named name: String, bytes: Int, in base: URL) -> TransferJob {
        let fm = FileManager.default
        let sourceDir = base.appendingPathComponent("src-\(name)")
        let destDir = base.appendingPathComponent("dst-\(name)")
        try! fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try! fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let file = sourceDir.appendingPathComponent("\(name).bin")
        try! randomBytes(bytes).write(to: file)

        let job = QueueViewModel.shared.newJob()
        job.name = name
        job.destination = destDir
        job.verification = .perFile
        job.addSources([file])
        return job
    }

    /// Polls on the main actor until `condition` holds, for up to `ms` milliseconds.
    static func waitFor(ms: Int, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        var waited = 0
        while waited < ms {
            if await MainActor.run(body: condition) { return true }
            try? await Task.sleep(nanoseconds: 2_000_000)
            waited += 2
        }
        return await MainActor.run(body: condition)
    }

    /// Follows a run to its end and reports the order its jobs started in. The run counts as
    /// over only once nothing is active, nothing is ready and nothing is scanning, and that holds
    /// for 200 ms. A run that resumes can briefly report inactive in between, and that gap must
    /// not end the observation.
    static func followRun(maxMs: Int = 60_000) async -> (order: [UUID], concurrent: Bool) {
        var order: [UUID] = []
        var concurrent = false
        var idleStreak = 0
        var waited = 0
        while waited < maxMs {
            let (idle, running) = await MainActor.run { () -> (Bool, [UUID]) in
                let queue = QueueViewModel.shared
                let pending = queue.jobs.contains {
                    $0.state == .draft && ($0.isReady || $0.scansInFlight > 0)
                        && !queue.heldBackJobIDs.contains($0.id)
                }
                return (!queue.queueActive && !pending, queue.jobs.filter(\.isActive).map(\.id))
            }
            if running.count > 1 { concurrent = true }
            if let current = running.first, order.last != current { order.append(current) }
            idleStreak = idle ? idleStreak + 1 : 0
            if idleStreak >= 25 { break }
            try? await Task.sleep(nanoseconds: 8_000_000)
            waited += 8
        }
        return (order, concurrent)
    }

    /// Empties the shared queue. A fake state set by an earlier check would block removal, so
    /// every job is returned to draft first. Also resets When Done to "do nothing", which is
    /// one setting for the whole queue: a check that needs a sleep sets it after this.
    @MainActor
    static func clearQueue() {
        let queue = QueueViewModel.shared
        queue.cancelPendingCompletion()
        queue.powerSettings = PowerSettings()
        for job in queue.jobs { job.state = .draft }
        for job in queue.jobs { queue.removeJob(job) }
    }

    /// The stats view's speed graph keeps drawing through a job of short files, and on a stall.
    ///
    /// It used to restart its measurement at every file and phase change, and plot a point only
    /// once one phase of one file had run for half a second. A job of ~30 MB files to a USB
    /// drive copies and verifies each in about half a second all told, so no phase got there:
    /// the graph and the Read/Write speeds froze for the rest of the job while the copy ran on.
    static func checkSpeedGraphKeepsDrawing() async {
        // 40 files of 1 MB, each copied and verified in 0.25 s: 4 files a second, so 4 MB/s
        // written and 8 MB/s read (the copy reads the source, the verify reads it back). The
        // clock is driven by hand, a tick every 0.5 s, so this takes no real time.
        let fileSize: Int64 = 1_000_000
        let shortFiles = await MainActor.run { () -> (points: Int, read: Double, write: Double) in
            let job = TransferJob(number: 997)
            job.items = (0..<40).map { i in
                FileItem(sourceURL: URL(fileURLWithPath: "/tmp/sp\(i)"),
                         relativePath: "sp\(i).mov", size: fileSize, isSymlink: false)
            }
            let start = Date()
            job.sampleSpeeds(at: start)
            for index in 0..<40 {
                for (status, bytes) in [(ItemStatus.copying, fileSize / 2), (.copying, fileSize),
                                        (.verifying, fileSize), (.done, fileSize)] {
                    var item = job.items[index]
                    item.status = status
                    item.bytesCopied = bytes
                    job.updateItem(item, at: index)
                }
                if index % 2 == 1 {
                    job.sampleSpeeds(at: start.addingTimeInterval(Double(index + 1) * 0.25))
                }
            }
            return (job.speedHistory.count, job.readSpeedNow, job.writeSpeedNow)
        }
        func near(_ value: Double, _ expected: Double) -> Bool { abs(value - expected) <= expected * 0.01 }
        check(shortFiles.points == 20,
              "speed graph gets a point every tick through a job of short files",
              detail: "\(shortFiles.points) points over 20 ticks")
        check(near(shortFiles.read, 8_000_000) && near(shortFiles.write, 4_000_000),
              "speed graph reads the true rate across file and phase changes",
              detail: String(format: "read %.0f B/s (expected 8000000), write %.0f B/s (expected 4000000)",
                             shortFiles.read, shortFiles.write))

        // On its own clock: a running job whose drive has stalled (no updates at all) still gets
        // points, at zero, and the clock stops when the job does.
        let job = await MainActor.run { () -> TransferJob in
            let job = TransferJob(number: 996)
            job.state = .running
            return job
        }
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        let stalled = await MainActor.run { () -> (points: Int, peak: Double) in
            (job.speedHistory.count, job.speedHistory.map { max($0.readBps, $0.writeBps) }.max() ?? -1)
        }
        check(stalled.points >= 2 && stalled.peak == 0,
              "speed graph keeps drawing (at zero) while a running job's drive is stalled",
              detail: "\(stalled.points) points, peak \(stalled.peak) B/s")
        let stoppedAt = await MainActor.run { () -> Int in
            job.state = .finished
            job.settleSpeeds()
            return job.speedHistory.count
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        let afterStop = await MainActor.run { job.speedHistory.count }
        check(afterStop == stoppedAt, "speed clock stops when the job stops",
              detail: "\(stoppedAt) points at stop, \(afterStop) after")
    }

    static func checkQueueOrderRules() async {
        print("== Queue order rules ==")
        await MainActor.run {
            clearQueue()
            let queue = QueueViewModel.shared
            let done = queue.newJob(); done.state = .finished
            let live = queue.newJob(); live.state = .running
            let a = queue.newJob()
            let b = queue.newJob()
            let c = queue.newJob()
            let numbers = { queue.jobs.map(\.number) }

            queue.moveQueuedJobs(fromOffsets: [4], toOffset: 0)
            check(numbers() == [done.number, live.number, c.number, a.number, b.number],
                  "a queued job dropped to the top lands just below the running job",
                  detail: "\(numbers())")

            let before = numbers()
            queue.moveQueuedJobs(fromOffsets: [1], toOffset: 5)
            queue.moveQueuedJobs(fromOffsets: [0], toOffset: 5)
            check(numbers() == before, "running and finished jobs cannot be moved")

            check(!queue.canMoveQueuedJob(c, by: -1), "the first queued job cannot move above the running job")
            check(queue.canMoveQueuedJob(c, by: 1), "the first queued job can move down")
            queue.moveQueuedJob(c, by: 1)   // [done, live, a, c, b]
            queue.moveQueuedJob(b, by: -1)  // [done, live, a, b, c]
            check(numbers() == [done.number, live.number, a.number, b.number, c.number],
                  "move up and down step through the queued jobs", detail: "\(numbers())")
            check(!queue.canMoveQueuedJob(a, by: -1), "a queued job right under the running job cannot move up")
            check(!queue.canMoveQueuedJob(live, by: 1), "the running job cannot move down")

            // A queued job that sits above a started job cannot be dragged back above it.
            let last = queue.jobs.removeLast()
            queue.jobs.insert(last, at: 0)  // [c, done, live, a, b]
            queue.moveQueuedJobs(fromOffsets: [0], toOffset: 1)
            check(numbers() == [done.number, live.number, c.number, a.number, b.number],
                  "a queued job dropped above a started job lands below it", detail: "\(numbers())")
            clearQueue()
        }
    }

    static func checkASCMHLFollowsChecksum() async {
        print("== Write ASC MHL and the checksum stay in step ==")
        await MainActor.run {
            let job = TransferJob(number: 997)
            job.persistsSettings = false  // a test must not rewrite the app's defaults
            job.writesASCMHL = false
            job.algorithm = .sha256

            job.writesASCMHL = true
            check(job.algorithm == .xxh64 && job.writesASCMHLNow,
                  "ticking Write ASC MHL on a SHA-256 job switches it to xxHash64",
                  detail: job.algorithm.rawValue)

            job.algorithm = .md5
            check(job.writesASCMHL, "MD5 keeps Write ASC MHL on, since ASC MHL records it")

            job.algorithm = .xxh128
            check(job.writesASCMHL, "XXH128 keeps it on too")
            job.algorithm = .xxh3
            check(job.writesASCMHL, "and XXH3-64")

            job.algorithm = .sha512
            check(!job.writesASCMHL && !job.writesASCMHLNow,
                  "picking SHA-512 afterwards turns Write ASC MHL off")

            job.algorithm = .sha1
            job.writesASCMHL = true
            check(job.algorithm == .sha1, "ticking it on a SHA-1 job leaves SHA-1 alone")

            job.writesASCMHL = false
            check(job.algorithm == .sha1, "unticking it leaves the checksum alone")
        }
    }

    static func checkReorderChangesRunOrder(base: URL) async {
        print("== A reordered queue runs in its new order ==")
        await MainActor.run { clearQueue() }
        let jobs = await MainActor.run { () -> [TransferJob] in
            ["alpha", "bravo", "charlie"].map {
                makeJob(named: $0, bytes: 4 * 1024 * 1024, in: base)
            }
        }
        let ids = await MainActor.run { jobs.map(\.id) }
        let ready = await waitFor(ms: 10_000) { jobs.allSatisfy(\.isReady) }
        check(ready, "reorder scenario: all three jobs became ready")

        await MainActor.run {
            QueueViewModel.shared.moveQueuedJobs(fromOffsets: [2], toOffset: 0)  // charlie to the top
            QueueViewModel.shared.startQueue()
        }
        let run = await followRun()
        check(run.order == [ids[2], ids[0], ids[1]], "reordered jobs run in the new order",
              detail: "order \(run.order.map { id in ids.firstIndex(of: id) ?? -1 })")
        check(!run.concurrent, "reordered run still never overlaps two jobs")
        let finished = await MainActor.run { jobs.allSatisfy { $0.state == .finished } }
        check(finished, "every reordered job finished")
        await MainActor.run { clearQueue() }
    }

    static func checkJoinAndReorderWhileRunning(base: URL) async {
        print("== Jobs added and reordered while a job copies ==")
        await MainActor.run { clearQueue() }
        let first = await MainActor.run { makeJob(named: "first", bytes: 64 * 1024 * 1024, in: base) }
        let second = await MainActor.run { makeJob(named: "second", bytes: 4 * 1024 * 1024, in: base) }
        let third = await MainActor.run { makeJob(named: "third", bytes: 4 * 1024 * 1024, in: base) }
        let ready = await waitFor(ms: 10_000) { first.isReady && second.isReady && third.isReady }
        check(ready, "mid-run scenario: starting jobs became ready")

        await MainActor.run { QueueViewModel.shared.startQueue() }
        let firstRunning = await waitFor(ms: 20_000) { first.state == .running && first.progressDone > 0 }
        check(firstRunning, "the first job is copying before anything is added")

        // Added while `first` is still copying: it must join the queue, not wait for a new Start.
        let fourth = await MainActor.run { () -> TransferJob in
            let job = makeJob(named: "fourth", bytes: 4 * 1024 * 1024, in: base)
            check(first.state == .running, "the fourth job was added while the first was still running")
            return job
        }
        let fourthReady = await waitFor(ms: 10_000) { fourth.isReady }
        check(fourthReady, "a job added mid-run becomes ready on its own")

        await MainActor.run {
            let queue = QueueViewModel.shared
            let from = queue.jobs.firstIndex { $0 === fourth } ?? -1
            let to = queue.jobs.firstIndex { $0 === second } ?? -1
            queue.moveQueuedJobs(fromOffsets: IndexSet(integer: from), toOffset: to)  // fourth before second
            let beforeRunningMove = queue.jobs.map(\.number)
            queue.moveQueuedJobs(fromOffsets: IndexSet(integer: 0), toOffset: queue.jobs.count)
            check(queue.jobs.map(\.number) == beforeRunningMove, "the copying job cannot be dragged")
        }

        let run = await followRun()
        let ids = await MainActor.run { [first, fourth, second, third].map(\.id) }
        check(run.order == ids, "queue runs first, then fourth (moved up), second, third",
              detail: "order \(run.order.map { id in ids.firstIndex(of: id) ?? -1 })")
        check(!run.concurrent, "never more than one job copying at a time")
        let finished = await MainActor.run { [first, second, third, fourth].allSatisfy { $0.state == .finished } }
        check(finished, "every job finished, including the one added mid-run")
        await MainActor.run { clearQueue() }
    }

    static func checkJobJoiningAtQueueEnd(base: URL) async {
        print("== A job added as the queue winds down is not stranded ==")
        let power = await MainActor.run { RecordingPowerController() }
        let hook = JoinAtQueueEndChannel {
            _ = makeJob(named: "late", bytes: 4 * 1024 * 1024, in: base)
        }
        await MainActor.run {
            clearQueue()
            let queue = QueueViewModel.shared
            queue.powerController = power
            queue.powerSettings = PowerSettings(defaultCompletionAction: .sleep, countdownSeconds: 1)
            queue.notificationChannels = [hook]
            queue.notificationSettings = NotificationSettings(desktopEnabled: true, trigger: .eachJob)
        }
        let early = await MainActor.run { () -> [TransferJob] in
            [makeJob(named: "early-a", bytes: 4 * 1024 * 1024, in: base),
             makeJob(named: "early-b", bytes: 4 * 1024 * 1024, in: base)]
        }
        let earlyIDs = await MainActor.run { early.map(\.id) }
        _ = await waitFor(ms: 10_000) { early.allSatisfy(\.isReady) }
        await MainActor.run { QueueViewModel.shared.startQueue() }

        let run = await followRun()
        let late = await MainActor.run { QueueViewModel.shared.jobs.first { $0.name == "late" } }
        check(late != nil, "a job was added during the queue-complete notification")
        let lateID = await MainActor.run { late?.id }
        check(run.order == earlyIDs + (lateID.map { [$0] } ?? []),
              "the job added during notification ran after the queue's other jobs")
        let lateOK = await MainActor.run { late?.state == .finished && late?.summary?.succeeded == 1 }
        check(lateOK, "the late job finished with its file copied")

        let slept = await waitFor(ms: 15_000) { power.slept }
        let sleeps = await MainActor.run { power.events.filter { $0 == "sleep" }.count }
        check(slept, "the Mac slept once the queue, including the late job, was done")
        check(sleeps == 1, "sleep ran exactly once, not under the late job", detail: "\(sleeps) sleeps")
        await MainActor.run { clearQueue() }
    }

    static func checkJobJoiningDuringCountdown(base: URL) async {
        print("== A job added during the sleep countdown cancels it and runs ==")
        let power = await MainActor.run { RecordingPowerController() }
        await MainActor.run {
            clearQueue()
            let queue = QueueViewModel.shared
            queue.powerController = power
            queue.powerSettings = PowerSettings(defaultCompletionAction: .sleep, countdownSeconds: 3)
            queue.notificationChannels = []
        }
        let solo = await MainActor.run { makeJob(named: "solo", bytes: 4 * 1024 * 1024, in: base) }
        _ = await waitFor(ms: 10_000) { solo.isReady }
        await MainActor.run { QueueViewModel.shared.startQueue() }
        let armed = await waitFor(ms: 20_000) { QueueViewModel.shared.pendingCompletion != nil }
        check(armed, "the sleep countdown was armed after the solo job")

        let joiner = await MainActor.run { makeJob(named: "joiner", bytes: 4 * 1024 * 1024, in: base) }
        let cancelled = await waitFor(ms: 5_000) {
            QueueViewModel.shared.queueActive && QueueViewModel.shared.pendingCompletion == nil
        }
        check(cancelled, "the countdown was cancelled when a job joined the queue")

        let joinerDone = await waitFor(ms: 20_000) { joiner.state == .finished }
        let (joinerOK, sleptEarly) = await MainActor.run {
            (joiner.summary?.succeeded == 1, power.slept)
        }
        check(joinerDone && joinerOK, "the joined job ran and copied its file")
        check(!sleptEarly, "the Mac did not sleep while the joined job was running")

        let slept = await waitFor(ms: 15_000) { power.slept }
        let sleeps = await MainActor.run { power.events.filter { $0 == "sleep" }.count }
        check(slept && sleeps == 1, "the Mac slept exactly once, after the joined job",
              detail: "slept=\(slept) sleeps=\(sleeps)")
        await MainActor.run { clearQueue() }
    }

    /// Pressing one job's Copy button runs that job. Jobs already waiting stay out of the run,
    /// but a job set up while it copies queues behind it, as does one the user adds to the queue.
    static func checkSingleJobRunTakesLaterJobs(base: URL) async {
        print("== A single-job run takes jobs set up after it started ==")
        let power = await MainActor.run { RecordingPowerController() }
        await MainActor.run {
            clearQueue()
            let queue = QueueViewModel.shared
            queue.powerController = power
            queue.powerSettings = PowerSettings(defaultCompletionAction: .sleep, countdownSeconds: 1)
            queue.notificationChannels = []
        }
        let (solo, held, api, invited) = await MainActor.run { () -> (TransferJob, TransferJob, TransferJob, TransferJob) in
            let solo = makeJob(named: "copy-one", bytes: 64 * 1024 * 1024, in: base)
            let held = makeJob(named: "held", bytes: 4 * 1024 * 1024, in: base)
            let api = makeJob(named: "api", bytes: 4 * 1024 * 1024, in: base)
            api.createdViaAPI = true
            let invited = makeJob(named: "invited", bytes: 4 * 1024 * 1024, in: base)
            return (solo, held, api, invited)
        }
        let ready = await waitFor(ms: 10_000) { [solo, held, api, invited].allSatisfy(\.isReady) }
        check(ready, "single-job scenario: starting jobs became ready")

        await MainActor.run { QueueViewModel.shared.startQueue(startingWith: solo, only: true) }
        let soloRunning = await waitFor(ms: 20_000) { solo.state == .running && solo.progressDone > 0 }
        check(soloRunning, "the one job is copying")

        await MainActor.run {
            let queue = QueueViewModel.shared
            check(!queue.isQueued(held) && queue.isHeldBack(held),
                  "a job already waiting when Copy was pressed is held back, not shown as queued")
            check(queue.isQueued(api) && !queue.isHeldBack(api), "a job posted to the API is never held back")
            check(queue.isHeldBack(invited), "every job already waiting is held back")
        }

        let late = await MainActor.run { () -> TransferJob in
            let job = makeJob(named: "set-up-later", bytes: 4 * 1024 * 1024, in: base)
            check(solo.state == .running, "the later job was set up while the one job was still copying")
            return job
        }
        let lateReady = await waitFor(ms: 10_000) { late.isReady }
        let lateQueued = await MainActor.run {
            QueueViewModel.shared.isQueued(late) && !QueueViewModel.shared.isHeldBack(late)
        }
        check(lateReady && lateQueued, "a job set up during a single-job run is queued behind it")

        let invitedQueued = await MainActor.run { () -> Bool in
            QueueViewModel.shared.addToQueue(invited)
            return QueueViewModel.shared.isQueued(invited)
        }
        check(invitedQueued, "Add to Queue puts a held-back job into the running queue")
        let positions = await MainActor.run { [api, invited, late].map { QueueViewModel.shared.queuePosition(of: $0) } }
        check(positions == [1, 2, 3], "queue positions follow list order", detail: "\(positions)")

        let run = await followRun()
        let ids = await MainActor.run { [solo, api, invited, late].map(\.id) }
        check(run.order == ids, "runs the one job, then the API job, the added job, and the later job",
              detail: "order \(run.order.map { id in ids.firstIndex(of: id) ?? -1 })")
        check(!run.concurrent, "single-job run never overlaps two jobs")
        let allOK = await MainActor.run {
            [solo, api, invited, late].allSatisfy { $0.state == .finished && $0.summary?.succeeded == 1 }
        }
        check(allOK, "every job in the run copied its file")

        let slept = await waitFor(ms: 15_000) { power.slept }
        let (heldStayed, sleeps) = await MainActor.run {
            (held.state == .draft && held.isReady, power.events.filter { $0 == "sleep" }.count)
        }
        check(slept && sleeps == 1, "the sleep countdown ran once; the held-back job did not cancel it",
              detail: "slept=\(slept) sleeps=\(sleeps)")
        check(heldStayed, "the held-back job stayed out of the run, still ready")
        await MainActor.run { clearQueue() }
    }

    /// When Done is one choice for the whole queue. A run made up only of jobs posted to the
    /// local API must never act on it: a dashboard request cannot sleep the Mac or quit.
    static func checkAPIOnlyRunNeverSleeps(base: URL) async {
        print("== A run of only API jobs never sleeps the Mac ==")
        let power = await MainActor.run { RecordingPowerController() }
        await MainActor.run {
            clearQueue()
            let queue = QueueViewModel.shared
            queue.powerController = power
            queue.powerSettings = PowerSettings(defaultCompletionAction: .sleep, countdownSeconds: 1)
            queue.notificationChannels = []
        }
        let api = await MainActor.run { () -> TransferJob in
            let job = makeJob(named: "api-only", bytes: 4 * 1024 * 1024, in: base)
            job.createdViaAPI = true
            return job
        }
        _ = await waitFor(ms: 10_000) { api.isReady }
        await MainActor.run { QueueViewModel.shared.startQueue() }
        let run = await followRun()
        let apiID = await MainActor.run { api.id }
        check(run.order == [apiID], "the API job ran on its own")

        try? await Task.sleep(nanoseconds: 1_500_000_000) // longer than the countdown would be
        let (slept, pending) = await MainActor.run {
            (power.slept, QueueViewModel.shared.pendingCompletion != nil)
        }
        check(!slept && !pending, "an API-only run arms no countdown, though When Done is set to sleep",
              detail: "slept=\(slept) pending=\(pending)")
        await MainActor.run { clearQueue() }
    }

    // MARK: - Interrupted jobs

    static func inode(_ url: URL) -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return UInt64(info.st_ino)
    }

    /// Quits mid-job, "relaunches" with a second queue on the same saved state, and resumes.
    /// Uses its own queues rather than the shared one, so each launch starts from nothing.
    static func checkInterruptedJobResumesAfterRelaunch(base: URL) async {
        print("== A job interrupted by quitting resumes after relaunch ==")
        let fm = FileManager.default
        let root = base.appendingPathComponent("relaunch")
        let source = root.appendingPathComponent("src/shoot")
        let destination = root.appendingPathComponent("dst")
        let storeDir = root.appendingPathComponent("jobs")
        try! fm.createDirectory(at: source, withIntermediateDirectories: true)
        try! fm.createDirectory(at: destination.appendingPathComponent("shoot"), withIntermediateDirectories: true)
        let names = (0..<8).map { "clip\($0).bin" }
        for name in names { try! randomBytes(2 * 1024 * 1024).write(to: source.appendingPathComponent(name)) }
        // A file already at the destination: the run asks about it, which is a known point to
        // quit at, with the files before it finished and recorded.
        let blockerPath = destination.appendingPathComponent("shoot/clip5.bin")
        try! Data("already here".utf8).write(to: blockerPath)

        // First launch.
        let first = await MainActor.run { () -> QueueViewModel in
            let queue = QueueViewModel()
            queue.attachJobStore(JobStore(directory: storeDir))
            return queue
        }
        let job = await MainActor.run { () -> TransferJob in
            let job = first.jobs[0]
            job.name = "Shoot"
            job.destination = destination
            job.verification = .perFile
            job.addSources([source])
            return job
        }
        _ = await waitFor(ms: 10_000) { job.isReady }
        let (jobID, jobNumber) = await MainActor.run { (job.id, job.number) }
        await MainActor.run { first.startQueue(startingWith: job, only: true) }
        let asked = await waitFor(ms: 30_000) { first.conflict != nil }
        check(asked, "relaunch: the first run reached the conflict")
        let blockerIndex = await MainActor.run { job.items.firstIndex { $0.relativePath == "shoot/clip5.bin" } ?? -1 }

        // Quit Anyway, as the app delegate does it.
        await MainActor.run {
            first.suspendForTermination()
            first.stopQueue()
        }
        _ = await waitFor(ms: 10_000) { !first.queueActive }
        let finishedBefore = await MainActor.run { (0..<blockerIndex).map { job.items[$0].relativePath } }
        let inodes = finishedBefore.map { inode(destination.appendingPathComponent($0)) }
        check(fm.fileExists(atPath: storeDir.appendingPathComponent(jobID.uuidString).path),
              "relaunch: quitting keeps the job's saved state")

        // Something the store cannot read is reported and left alone.
        let unreadable = storeDir.appendingPathComponent(UUID().uuidString)
        try! fm.createDirectory(at: unreadable, withIntermediateDirectories: true)
        try! Data("not json".utf8).write(to: unreadable.appendingPathComponent("job.json"))

        // Second launch.
        let second = await MainActor.run { () -> QueueViewModel in
            let queue = QueueViewModel()
            queue.attachJobStore(JobStore(directory: storeDir))
            return queue
        }
        let restored = await MainActor.run { () -> TransferJob? in second.jobs.first { $0.id == jobID } }
        guard let restored else {
            check(false, "relaunch: the interrupted job is restored")
            return
        }
        let facts = await MainActor.run { () -> (JobState, Int, Bool, Bool, Int, Int, String?) in
            (restored.state, second.jobs.count, second.selectedJobID == jobID, second.queueActive,
             restored.number, restored.resumeInfo?.summary.toRecheck ?? -1, second.alertMessage)
        }
        check(facts.0 == .interrupted, "relaunch: the job comes back marked interrupted", detail: "\(facts.0)")
        check(facts.1 == 1 && facts.2, "relaunch: it replaces the empty starting job and is selected",
              detail: "\(facts.1) jobs")
        check(facts.4 == jobNumber, "relaunch: it keeps its id and number")
        check(facts.5 == blockerIndex, "relaunch: the files finished before the quit are marked to be rechecked",
              detail: "\(facts.5) vs \(blockerIndex)")
        check(facts.6?.contains("could not restore") == true, "relaunch: an unreadable saved job is reported",
              detail: facts.6 ?? "no alert")
        try? await Task.sleep(nanoseconds: 500_000_000)
        let stillWaiting = await MainActor.run { restored.state == .interrupted && !second.queueActive }
        check(stillWaiting, "relaunch: nothing starts until Resume is pressed")
        let notEditable = await MainActor.run { !restored.isEditable && !restored.isReady }
        check(notEditable, "relaunch: an interrupted job's files and settings cannot be changed")

        // Resume refuses, with a reason, while the destination is missing.
        let away = root.appendingPathComponent("dst-unplugged")
        try! fm.moveItem(at: destination, to: away)
        await MainActor.run { second.resume(restored) }
        _ = await waitFor(ms: 10_000) { !restored.isCheckingResume }
        let blocked = await MainActor.run { (restored.state, restored.resumeIssue, second.queueActive) }
        check(blocked.0 == .interrupted && !blocked.2 && blocked.1?.contains("not available") == true,
              "relaunch: Resume with the destination missing says why and stays interrupted",
              detail: blocked.1 ?? "no issue")
        try! fm.moveItem(at: away, to: destination)

        // Resume for real. The conflict the first run stopped at is asked again.
        await MainActor.run { second.resume(restored) }
        let askedAgain = await waitFor(ms: 30_000) { second.conflict != nil }
        check(askedAgain, "relaunch: the resumed run asks about the existing file again")
        await MainActor.run { second.answerConflict(.skip, applyToAll: false) }
        let done = await waitFor(ms: 60_000) { restored.state == .finished && !second.queueActive }
        check(done, "relaunch: the resumed job finishes")
        let outcome = await MainActor.run { () -> (TransferSummary?, [ItemStatus]) in
            (restored.summary, restored.items.map(\.status))
        }
        check(outcome.0?.failed == 0 && outcome.0?.skipped == 1 && outcome.0?.succeeded == names.count - 1,
              "relaunch: every file is accounted for", detail: "\(String(describing: outcome.0))")
        check(zip(finishedBefore, inodes).allSatisfy { inode(destination.appendingPathComponent($0.0)) == $0.1 },
              "relaunch: files finished before the quit were rechecked, not copied again")
        check(names.filter { $0 != "clip5.bin" }.allSatisfy {
            fm.contentsEqual(atPath: source.appendingPathComponent($0).path,
                             andPath: destination.appendingPathComponent("shoot/\($0)").path)
        }, "relaunch: every other file is at the destination, intact")
        check((try? String(contentsOf: blockerPath, encoding: .utf8)) == "already here",
              "relaunch: the existing file was left alone, as the conflict answer said")
        let partials = (fm.enumerator(atPath: destination.path)?.allObjects as? [String] ?? [])
            .filter { $0.hasSuffix(".vcpart") }
        check(partials.isEmpty, "relaunch: no partial files are left", detail: "\(partials)")
        _ = await waitFor(ms: 2_000) { !fm.fileExists(atPath: storeDir.appendingPathComponent(jobID.uuidString).path) }
        check(!fm.fileExists(atPath: storeDir.appendingPathComponent(jobID.uuidString).path),
              "relaunch: a finished job's saved state is removed")
        check(fm.fileExists(atPath: unreadable.appendingPathComponent("job.json").path),
              "relaunch: the unreadable saved job was left untouched")
    }

    /// Removing an interrupted job, or cancelling it (as the API does), forgets its saved state.
    static func checkRemovingInterruptedJobs(base: URL) async {
        print("== Removing or cancelling an interrupted job forgets it ==")
        let fm = FileManager.default
        let storeDir = base.appendingPathComponent("forget-jobs")
        func record(_ number: Int) -> JobRecord {
            var plan = TransferPlan()
            plan.items = [FileItem(sourceURL: base.appendingPathComponent("gone/a\(number).bin"),
                                   relativePath: "a\(number).bin", size: 4, isSymlink: false)]
            plan.totalBytes = 4
            return JobRecord.starting(id: UUID(), number: number, name: "Saved \(number)", mode: .copy,
                                      algorithm: .sha256, verification: .perFile, metadataPolicy: .native,
                                      createdViaAPI: number == 2, destination: base.appendingPathComponent("nowhere"),
                                      sources: [base.appendingPathComponent("gone")], plan: plan)
        }
        let saved = [record(1), record(2)]
        let store = JobStore(directory: storeDir)
        for item in saved { store.save(item) }
        store.flush()

        let queue = await MainActor.run { () -> QueueViewModel in
            let queue = QueueViewModel()
            queue.attachJobStore(JobStore(directory: storeDir))
            return queue
        }
        let (states, names) = await MainActor.run { (queue.jobs.map(\.state), queue.jobs.map(\.name)) }
        check(states == [.interrupted, .interrupted] && names == ["Saved 1", "Saved 2"],
              "forget: both saved jobs come back, in their original order", detail: "\(names) \(states)")
        let folder = { (record: JobRecord) in storeDir.appendingPathComponent(record.id.uuidString).path }

        await MainActor.run { queue.removeJob(queue.jobs[0]) }
        _ = await waitFor(ms: 2_000) { !fm.fileExists(atPath: folder(saved[0])) }
        check(!fm.fileExists(atPath: folder(saved[0])) && fm.fileExists(atPath: folder(saved[1])),
              "forget: removing an interrupted job deletes its saved state, and only its own")

        let (cancelled, summary) = await MainActor.run { () -> (Bool, TransferSummary?) in
            let job = queue.jobs[0]
            return (queue.cancelJob(job), job.summary)
        }
        _ = await waitFor(ms: 2_000) { !fm.fileExists(atPath: folder(saved[1])) }
        check(cancelled && summary?.cancelled == true && !fm.fileExists(atPath: folder(saved[1])),
              "forget: cancelling an interrupted job finishes it as cancelled and deletes its saved state")
        let gone = await MainActor.run { queue.jobs.allSatisfy { $0.resumeInfo == nil } }
        check(gone, "forget: no job is left waiting to resume")
    }

    /// A drive unplugged mid-job stops the job as interrupted, with its saved state, instead of
    /// failing every file left. The queue stops with it, and nothing is armed to run after.
    static func checkDriveUnpluggedMidJob(base: URL) async {
        print("== A drive unplugged mid-job leaves the job resumable ==")
        let fm = FileManager.default
        let root = base.appendingPathComponent("unplug")
        let source = root.appendingPathComponent("src/card")
        let otherSource = root.appendingPathComponent("src/later")
        let destination = root.appendingPathComponent("dst")
        let storeDir = root.appendingPathComponent("jobs")
        try! fm.createDirectory(at: source, withIntermediateDirectories: true)
        try! fm.createDirectory(at: otherSource, withIntermediateDirectories: true)
        try! fm.createDirectory(at: destination.appendingPathComponent("card"), withIntermediateDirectories: true)
        let names = (0..<8).map { "clip\($0).bin" }
        for name in names { try! randomBytes(1024 * 1024).write(to: source.appendingPathComponent(name)) }
        try! randomBytes(64 * 1024).write(to: otherSource.appendingPathComponent("next.bin"))
        // The run asks about this file: the moment to pull the drive, with the files before it done.
        let blockerPath = destination.appendingPathComponent("card/clip5.bin")
        try! Data("already here".utf8).write(to: blockerPath)

        let mock = MockChannel(kind: .desktop)
        let power = await MainActor.run { RecordingPowerController() }
        let queue = await MainActor.run { () -> QueueViewModel in
            let queue = QueueViewModel()
            queue.attachJobStore(JobStore(directory: storeDir))
            queue.notificationChannels = [mock]
            queue.notificationSettings = NotificationSettings(desktopEnabled: true, trigger: .eachJob)
            queue.powerController = power
            queue.powerSettings = PowerSettings(defaultCompletionAction: .sleep, countdownSeconds: 1)
            return queue
        }
        let (job, later) = await MainActor.run { () -> (TransferJob, TransferJob) in
            let job = queue.jobs[0]
            job.name = "Card"
            job.destination = destination
            job.verification = .perFile
            job.addSources([source])
            let later = queue.newJob()
            later.name = "Later"
            later.destination = destination
            later.addSources([otherSource])
            return (job, later)
        }
        _ = await waitFor(ms: 10_000) { job.isReady && later.isReady }
        let jobID = await MainActor.run { job.id }
        await MainActor.run { queue.startQueue() }
        let asked = await waitFor(ms: 30_000) { queue.conflict != nil }
        check(asked, "unplug: the run reached the conflict")
        let blockerIndex = await MainActor.run { job.items.firstIndex { $0.relativePath == "card/clip5.bin" } ?? -1 }

        // Pull the drive, then answer: the copy it was about to make has nowhere to go.
        let away = root.appendingPathComponent("dst-unplugged")
        try! fm.moveItem(at: destination, to: away)
        await MainActor.run { queue.answerConflict(.overwrite, applyToAll: false) }
        _ = await waitFor(ms: 30_000) { !queue.queueActive }
        try? await Task.sleep(nanoseconds: 1_500_000_000) // longer than the sleep countdown

        let after = await MainActor.run {
            (job.state, job.resumeInfo != nil, job.resumeIssue, job.items.contains { $0.status == .failed },
             later.state, later.summary == nil, queue.alertMessage, queue.pendingCompletion == nil)
        }
        check(after.0 == .interrupted && after.1, "unplug: the job stops as interrupted, not finished",
              detail: "\(after.0)")
        check(after.2?.contains("destination folder") == true && after.2?.contains("Resume") == true,
              "unplug: it says which folder went and what to do", detail: after.2 ?? "no issue")
        check(!after.3, "unplug: no file is shown as failed")
        check(fm.fileExists(atPath: storeDir.appendingPathComponent(jobID.uuidString).path),
              "unplug: the job's saved state is kept")
        check(after.4 == .draft && after.5, "unplug: the queue stops, and the job behind it is not started",
              detail: "\(after.4)")
        check(after.6?.contains("stopped") == true && after.6?.contains("not been started") == true,
              "unplug: the alert says the job stopped and the queue with it", detail: after.6 ?? "no alert")
        let titles = mock.received.map(\.title)
        check(titles.count == 1 && titles[0].contains("stopped"),
              "unplug: one notification goes out, saying the job stopped", detail: "\(titles)")
        let slept = await MainActor.run { power.slept }
        check(after.7 && !slept, "unplug: the when-done action is not armed")

        // Plug it back in and resume.
        let finishedBefore = await MainActor.run { (0..<blockerIndex).map { job.items[$0].relativePath } }
        // Something written to the destination's path while it was "unplugged" (a job that
        // should not have started) would make this fail.
        guard (try? fm.moveItem(at: away, to: destination)) != nil else {
            check(false, "unplug: nothing was written where the unplugged destination was")
            return
        }
        let inodes = finishedBefore.map { inode(destination.appendingPathComponent($0)) }
        await MainActor.run { queue.resume(job) }
        let done = await waitFor(ms: 60_000) { job.state == .finished && !queue.queueActive }
        check(done, "unplug: the resumed job finishes")
        let outcome = await MainActor.run { (job.summary, later.state) }
        check(outcome.0?.failed == 0 && outcome.0?.succeeded == names.count,
              "unplug: every file is accounted for, the overwrite chosen before included",
              detail: "\(String(describing: outcome.0))")
        check(zip(finishedBefore, inodes).allSatisfy { inode(destination.appendingPathComponent($0.0)) == $0.1 },
              "unplug: files finished before the drive went are rechecked, not copied again")
        check(names.allSatisfy {
            fm.contentsEqual(atPath: source.appendingPathComponent($0).path,
                             andPath: destination.appendingPathComponent("card/\($0)").path)
        }, "unplug: every file is at the destination, intact")
        check(outcome.1 == .draft, "unplug: resuming one job does not start the rest of the queue")
        _ = await waitFor(ms: 2_000) { !fm.fileExists(atPath: storeDir.appendingPathComponent(jobID.uuidString).path) }
        check(!fm.fileExists(atPath: storeDir.appendingPathComponent(jobID.uuidString).path),
              "unplug: the finished job's saved state is removed")

        // With nowhere to save a job, it cannot be resumed: then it must read as failed.
        let bare = root.appendingPathComponent("bare")
        let bareSource = bare.appendingPathComponent("src/card")
        let bareDestination = bare.appendingPathComponent("dst")
        try! fm.createDirectory(at: bareSource, withIntermediateDirectories: true)
        try! fm.createDirectory(at: bareDestination.appendingPathComponent("card"), withIntermediateDirectories: true)
        for name in names.prefix(4) { try! randomBytes(64 * 1024).write(to: bareSource.appendingPathComponent(name)) }
        try! Data("already here".utf8).write(to: bareDestination.appendingPathComponent("card/clip2.bin"))
        let unsaved = await MainActor.run { () -> QueueViewModel in
            let queue = QueueViewModel()
            queue.notificationChannels = []
            return queue
        }
        let bareJob = await MainActor.run { () -> TransferJob in
            let job = unsaved.jobs[0]
            job.destination = bareDestination
            job.addSources([bareSource])
            return job
        }
        _ = await waitFor(ms: 10_000) { bareJob.isReady }
        await MainActor.run { unsaved.startQueue(startingWith: bareJob, only: true) }
        _ = await waitFor(ms: 30_000) { unsaved.conflict != nil }
        try! fm.moveItem(at: bareDestination, to: bare.appendingPathComponent("dst-unplugged"))
        await MainActor.run { unsaved.answerConflict(.overwrite, applyToAll: false) }
        _ = await waitFor(ms: 30_000) { !unsaved.queueActive }
        let bareOutcome = await MainActor.run { (bareJob.state, bareJob.summary?.fatalError) }
        check(bareOutcome.0 == .finished && bareOutcome.1?.contains("destination folder") == true,
              "unplug: with no saved state, the job finishes as failed and says why",
              detail: "\(bareOutcome.0) \(bareOutcome.1 ?? "nil")")
    }

    /// A restored job writes an ASC MHL exactly when it set out to, whatever the setting is now,
    /// and never has its checksum changed by restoring that choice.
    static func checkRestoredJobKeepsASCMHLChoice(base: URL) async {
        print("== A restored job keeps its own Write ASC MHL choice ==")
        let storeDir = base.appendingPathComponent("mhl-jobs")
        func record(_ number: Int, _ algorithm: HashAlgorithm, mhl: Bool) -> JobRecord {
            var plan = TransferPlan()
            plan.items = [FileItem(sourceURL: base.appendingPathComponent("mhl-src/a\(number).bin"),
                                   relativePath: "a\(number).bin", size: 4, isSymlink: false)]
            plan.totalBytes = 4
            return JobRecord.starting(id: UUID(), number: number, name: "MHL \(number)", mode: .copy,
                                      algorithm: algorithm, verification: .perFile, metadataPolicy: .native,
                                      createdViaAPI: true, writesASCMHL: mhl,
                                      destination: base.appendingPathComponent("mhl-dst"),
                                      sources: [base.appendingPathComponent("mhl-src")], plan: plan)
        }
        let store = JobStore(directory: storeDir)
        // The third could only come from a damaged or hand-edited record: SHA-256 cannot go
        // into ASC MHL, and turning the option on would switch the checksum away from the one
        // every saved hash is in.
        for saved in [record(1, .xxh64, mhl: true), record(2, .md5, mhl: false), record(3, .sha256, mhl: true)] {
            store.save(saved)
        }
        store.flush()
        let queue = await MainActor.run { () -> QueueViewModel in
            let queue = QueueViewModel()
            queue.attachJobStore(JobStore(directory: storeDir))
            return queue
        }
        let restored = await MainActor.run {
            queue.jobs.sorted { $0.number < $1.number }.map { ($0.writesASCMHL, $0.algorithm) }
        }
        check(restored.count == 3, "mhl: all three saved jobs come back", detail: "\(restored.count)")
        guard restored.count == 3 else { return }
        check(restored[0] == (true, .xxh64) && restored[1] == (false, .md5),
              "mhl: each restored job keeps the choice it started with", detail: "\(restored)")
        check(restored[2] == (false, .sha256),
              "mhl: restoring never changes a job's checksum to fit the option", detail: "\(restored[2])")
    }
    /// Every job that ends gets a line in the history log (`GET /api/history`), with each source
    /// counted the way the SSD Offload Dashboard counts a folder. A job that was set up and then
    /// cancelled before it ran ends too, so it gets one as well; the empty draft never does.
    static func checkHistoryRecordsFinishedJobs(base: URL) async {
        print("== The history log records every job that ends ==")
        let fm = FileManager.default
        let folder = base.appendingPathComponent("hist-src/Week 1")
        let destination = base.appendingPathComponent("hist-dst")
        try! fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try! fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try! randomBytes(3000).write(to: folder.appendingPathComponent("a.bin"))
        try! randomBytes(500).write(to: folder.appendingPathComponent("sub/b.bin"))
        try! Data("finder".utf8).write(to: folder.appendingPathComponent(".DS_Store"))
        let log = HistoryLog(directory: base.appendingPathComponent("hist-log"))

        let job = await MainActor.run { () -> TransferJob in
            clearQueue()
            let queue = QueueViewModel.shared
            queue.notificationChannels = []
            queue.attachHistoryLog(log)
            let job = queue.newJob()
            job.name = "Week 1"
            job.destination = destination
            job.verification = .perFile
            job.addSources([folder])
            return job
        }
        let ready = await waitFor(ms: 10_000) { job.isReady }
        check(ready, "history: the folder job became ready")
        await MainActor.run { QueueViewModel.shared.startQueue(startingWith: job, only: true) }
        _ = await followRun()
        let finished = await MainActor.run { job.state == .finished }
        check(finished, "history: the folder job finished")

        let never = await MainActor.run { makeJob(named: "never-run", bytes: 1024, in: base) }
        _ = await waitFor(ms: 10_000) { never.isReady }
        let cancelled = await MainActor.run { QueueViewModel.shared.cancelJob(never) }
        check(cancelled, "history: a job that never ran can be cancelled")

        log.flush()
        let entries = (try? log.page(after: 0, limit: 10))?.entries ?? []
        check(entries.count == 2, "history: one entry per job that ended, none for the empty draft",
              detail: "\(entries.count) entries")
        guard entries.count == 2 else {
            await MainActor.run { clearQueue() }
            return
        }
        let copied = entries[0]
        let jobID = await MainActor.run { job.id.uuidString }
        check(copied.jobId == jobID && copied.seq == 1 && copied.run == 1 && copied.origin == "ui"
              && copied.mode == "copy" && copied.status == "verified",
              "history: the copy is recorded as a verified copy built in the window",
              detail: "\(copied.status) \(copied.mode) \(copied.origin)")
        let source = copied.sources.first
        check(copied.sources.count == 1 && source?.path == folder.standardizedFileURL.path
              && source?.kind == "folder" && source?.landedAt == destination.appendingPathComponent("Week 1").path,
              "history: the folder and where it landed are recorded", detail: "\(String(describing: source))")
        check(source?.files == 2 && source?.bytes == 3500 && source?.housekeepingFiles == 1
              && source?.housekeepingBytes == 6 && source?.symlinks == 0,
              "history: the folder is counted like the dashboard counts it (.DS_Store apart)",
              detail: "\(String(describing: source))")
        check(copied.filesTotal == 3 && copied.filesVerified == 3 && copied.filesFailed == 0
              && copied.startedAt != nil && copied.finishedAt != nil,
              "history: the job's own totals and times are kept too")
        let never2 = entries[1]
        check(never2.status == "cancelled" && never2.bytesCopied == 0 && never2.seq == 2,
              "history: a job cancelled before it ran is recorded as cancelled",
              detail: "\(never2.status), \(never2.bytesCopied) bytes")
        await MainActor.run { clearQueue() }
    }
}

/// Deletes a test's scratch folder. Some tests lock files and folders, so they are unlocked
/// first. Called before `exit`, which would skip a `defer`.
func removeTestFolder(_ url: URL) {
    for (tool, arguments) in [("/usr/bin/chflags", ["-R", "nouchg", url.path]), ("/bin/chmod", ["-R", "u+w", url.path])] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
    try? FileManager.default.removeItem(at: url)
}
