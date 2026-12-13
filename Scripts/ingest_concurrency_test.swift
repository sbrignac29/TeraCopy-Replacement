// Copying to several drives at once (DIT_PARITY_PHASE7.md), through the real queue,
// coordinator and engine. The drives are disk images, so each has a volume of its own.
// Part of Scripts/run_ingest_test.sh.

import Foundation
import VeriCopyCore

/// When something ran, and what it wrote and read.
private final class Counter: @unchecked Sendable {
    private var value = 0
    func next() -> Int { value += 1; return value }
}

private struct Span {
    let name: String
    let start: Date
    let end: Date
    let writes: String
    let card: String?

    func overlaps(_ other: Span) -> Bool { start < other.end && other.start < end }
}

extension IngestTest {
    static func checkConcurrency(base: URL) async {
        print("-- copying to several drives at once: the rule")
        checkConcurrencyRule()

        let fm = FileManager.default
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        let names = ["P", "B1", "B2"]
        let mounts = names.map { base.appendingPathComponent("vol-\($0)") }
        func attach(_ i: Int) -> Bool {
            try? fm.createDirectory(at: mounts[i], withIntermediateDirectories: true)
            return hdiutil(["attach", base.appendingPathComponent("\(names[i]).sparseimage").path,
                            "-nobrowse", "-mountpoint", mounts[i].path])
        }
        let made = names.allSatisfy {
            hdiutil(["create", "-size", "8g", "-type", "SPARSE", "-fs", "APFS", "-volname", "C\($0)",
                     base.appendingPathComponent($0).path])
        }
        guard made, (0..<3).allSatisfy(attach) else {
            check(false, "test drives could be made")
            return
        }
        defer { for mount in mounts { hdiutil(["detach", mount.path, "-force"]) } }

        check(ProjectCoordinator.isSolidState(volumeAt: URL(fileURLWithPath: "/")),
              "the Mac's own disk is seen as solid-state")
        check(!ProjectCoordinator.isSolidState(volumeAt: mounts[0]), "a disk image is not, so it counts as spinning")

        let counter = Counter()
        @Sendable func card() -> DetectedCard {
            let number = counter.next()
            let root = base.appendingPathComponent("cards/CARD\(number)")
            for i in 0..<4 { write(randomData(150 * 1024 * 1024), to: root.appendingPathComponent("DCIM/100/C\(i).MP4")) }
            return detected(root, name: "CARD\(number)")
        }

        // Watches how many jobs run at once, for as long as a scenario lasts.
        final class Peak: @unchecked Sendable { var value = 0 }
        func watchPeak(_ queue: QueueViewModel, _ peak: Peak) -> Task<Void, Never> {
            Task { @MainActor in
                while !Task.isCancelled {
                    peak.value = max(peak.value, queue.runningJobs.count)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
        }

        print("-- a job waiting for a drive keeps its claim")
        do {
            let source = base.appendingPathComponent("order")
            for i in 0..<4 { write(randomData((i == 0 ? 400 : 120) * 1024 * 1024), to: source.appendingPathComponent("s\(i)/f.bin")) }
            let (queue, made) = await MainActor.run { () -> (QueueViewModel, [TransferJob]) in
                let queue = QueueViewModel()
                queue.jobs.removeAll()
                let made = (0..<4).map { i -> TransferJob in
                    let job = queue.newJob(select: false)
                    job.persistsSettings = false
                    job.name = "J\(i)"
                    job.addSources([source.appendingPathComponent("s\(i)")])
                    job.destination = base.appendingPathComponent("order-out/\(i)")
                    return job
                }
                // J0 writes A for a while. J1 needs A and B, so it waits. J2 needs only B,
                // which is free, but J1 above it is waiting for it. J3 needs C.
                let needs: [UUID: Set<String>] = [made[0].id: ["A"], made[1].id: ["A", "B"], made[2].id: ["B"], made[3].id: ["C"]]
                queue.concurrencyResources = { job in needs[job.id].map { JobResources(writes: $0) } }
                return (queue, made)
            }
            _ = await waitUntil(10) { made.allSatisfy(\.isReady) }
            await MainActor.run { queue.startQueue() }
            _ = await waitUntil(60) { !queue.queueActive }
            await MainActor.run {
                let (j0, j1, j2, j3) = (made[0], made[1], made[2], made[3])
                check(made.allSatisfy { $0.state == .finished && $0.summary?.failed == 0 }, "all four ran")
                check((j3.startedAt ?? .distantFuture) < (j0.finishedAt ?? .distantPast),
                      "a job needing a free drive started beside the first")
                check((j2.startedAt ?? .distantPast) >= (j1.startedAt ?? .distantFuture),
                      "a job that could have started didn't jump ahead of the one waiting for its drive")
                check((j1.startedAt ?? .distantPast) >= (j0.finishedAt ?? .distantFuture), "which started once that drive was free")
            }
        }

        print("-- a new card copies while the last one's backups run (solid-state primary)")
        do {
            let cards = [card(), card()]
            let (queue, coordinator) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator) in
                let queue = QueueViewModel()
                let coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("a/projects.json"))
                coordinator.start()
                return (queue, coordinator)
            }
            let peak = Peak()
            let watcher = watchPeak(queue, peak)
            let slots = await MainActor.run { offload("SSD", coordinator: coordinator, ssdPrimary: true, cards: cards, mounts: mounts) }
            let done = await waitUntil(120) { !queue.queueActive && slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0) } }
            watcher.cancel()
            await MainActor.run {
                check(done, "both cards are copied, backed up and safe to format")
                let all = spans(coordinator, slots)
                let card2 = all.first { $0.name == "A002→P" }
                let backups = all.filter { $0.name.hasPrefix("A001→B") }
                check(card2.map { c in backups.contains { $0.overlaps(c) } } == true,
                      "card 2's primary copy ran at the same time as card 1's backups",
                      detail: all.map { "\($0.name) \($0.start.timeIntervalSince1970) \($0.end.timeIntervalSince1970)" }.joined(separator: "; "))
                check(neverShared(all) == nil, "no drive was written, and no card read, by two jobs at once",
                      detail: neverShared(all) ?? "")
                check(peak.value >= 2 && peak.value <= 3, "between two and three jobs ran together", detail: "\(peak.value)")
            }
        }

        print("-- a spinning primary is never read and written at once")
        do {
            let cards = [card(), card()]
            let (queue, coordinator) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator) in
                let queue = QueueViewModel()
                let coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("b/projects.json"))
                coordinator.start()
                return (queue, coordinator)
            }
            let slots = await MainActor.run { offload("HDD", coordinator: coordinator, ssdPrimary: false, cards: cards, mounts: mounts) }
            let done = await waitUntil(120) { !queue.queueActive && slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0) } }
            await MainActor.run {
                check(done, "both cards are safe to format")
                let all = spans(coordinator, slots)
                let writesP = all.filter { $0.writes == "P" }
                let readsP = all.filter { $0.writes != "P" }
                check(!writesP.contains { w in readsP.contains { $0.overlaps(w) } },
                      "nothing read the primary while something wrote it")
                check(readsP.contains { a in readsP.contains { $0.name != a.name && $0.overlaps(a) } },
                      "the two backups, which only read it, still ran together")
                check(neverShared(all) == nil, "and no drive or card was shared", detail: neverShared(all) ?? "")
            }
        }

        print("-- a classic job runs alone")
        do {
            let cards = [card()]
            let source = base.appendingPathComponent("classic-source")
            write(randomData(300 * 1024 * 1024), to: source.appendingPathComponent("big.bin"))
            let (queue, coordinator, classic) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator, TransferJob) in
                let queue = QueueViewModel()
                let coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("c/projects.json"))
                coordinator.start()
                let job = queue.newJob(select: false)
                job.persistsSettings = false
                job.addSources([source])
                job.destination = mounts[2].appendingPathComponent("classic")
                return (queue, coordinator, job)
            }
            _ = await waitUntil(10) { classic.isReady }
            await MainActor.run { queue.startQueue() }
            _ = await waitUntil(10) { classic.state == .running }
            let slots = await MainActor.run { offload("Classic", coordinator: coordinator, ssdPrimary: true, cards: cards, mounts: mounts) }
            _ = await waitUntil(120) { !queue.queueActive && slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0) } }
            await MainActor.run {
                let all = spans(coordinator, slots)
                let alone = Span(name: "classic", start: classic.startedAt ?? .distantFuture,
                                 end: classic.finishedAt ?? .distantPast, writes: "B2", card: nil)
                check(classic.state == .finished && !all.isEmpty && !all.contains { $0.overlaps(alone) },
                      "the card's copies waited for the classic job, and ran after it")
            }
        }

        print("-- Pause, Cancel and quitting act on every running job")
        do {
            let store = base.appendingPathComponent("d")
            let cards = [card(), card()]
            let (queue, coordinator) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator) in
                let queue = QueueViewModel()
                let coordinator = ProjectCoordinator(queue: queue, storeURL: store.appendingPathComponent("projects.json"))
                coordinator.start()
                return (queue, coordinator)
            }
            let slots = await MainActor.run { offload("Pause", coordinator: coordinator, ssdPrimary: true, cards: cards, mounts: mounts) }
            let three = await waitUntil(60) { queue.runningJobs.count == 3 && queue.runningJobs.allSatisfy { $0.state == .running } }
            check(three, "three jobs run together", detail: "\(await MainActor.run { queue.runningJobs.count })")
            await MainActor.run {
                queue.pauseCurrent()
                check(queue.runningJobs.count == 3 && queue.runningJobs.allSatisfy { $0.state == .paused },
                      "Pause pauses all three")
                queue.resumeCurrent()
                check(queue.runningJobs.allSatisfy { $0.state == .running }, "and Resume carries all three on")
                queue.selectedJobID = nil
                queue.cancelCurrentJob()
            }
            _ = await waitUntil(30) { !queue.queueActive }
            await MainActor.run {
                let legs = slots.compactMap { coordinator.context(ofSlot: $0)?.slot }.flatMap(\.legs)
                let cancelled = legs.filter { $0.state == .cancelled }.count
                check(cancelled == 3 && !queue.jobs.contains { $0.state == .interrupted },
                      "Cancel ends all three as cancelled, with nothing left to resume",
                      detail: legs.map { "\($0.state)" }.joined(separator: ", "))
            }

            print("-- quitting with three running, then resuming")
            let jobs = store.appendingPathComponent("jobs")
            let quitStore = store.appendingPathComponent("quit")
            let (q2, c2) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator) in
                let queue = QueueViewModel()
                queue.attachJobStore(JobStore(directory: jobs))
                let coordinator = ProjectCoordinator(queue: queue, storeURL: quitStore.appendingPathComponent("projects.json"))
                coordinator.start()
                return (queue, coordinator)
            }
            let quitSlots = await MainActor.run { offload("Quit", coordinator: c2, ssdPrimary: true, cards: [card(), card()], mounts: mounts) }
            let running = await waitUntil(60) {
                q2.runningJobs.count == 3 && q2.runningJobs.allSatisfy { $0.state == .running && $0.progressDone > 0 }
            }
            check(running, "three jobs are copying when VeriCopy quits")
            await MainActor.run {
                q2.suspendForTermination()
                q2.stopQueue()
            }
            _ = await waitUntil(30) { !q2.queueActive }
            await MainActor.run { c2.saveNow() }
            let saved = ((try? fm.contentsOfDirectory(atPath: jobs.path)) ?? []).count
            check(saved == 3, "three jobs are saved to resume", detail: "\(saved)")

            let (q3, c3) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator) in
                let queue = QueueViewModel()
                queue.attachJobStore(JobStore(directory: jobs))
                let coordinator = ProjectCoordinator(queue: queue, storeURL: quitStore.appendingPathComponent("projects.json"))
                coordinator.start()
                coordinator.solidStateVolumes = c2.solidStateVolumes
                return (queue, coordinator)
            }
            await MainActor.run {
                let legs = quitSlots.compactMap { c3.context(ofSlot: $0)?.slot }.flatMap(\.legs)
                let interrupted = legs.filter { $0.state == .interrupted && c3.interruptedJob(forLeg: $0.id) != nil }
                check(interrupted.count == 3, "after relaunching, three copies are interrupted and can resume",
                      detail: legs.map { "\($0.state)" }.joined(separator: ", "))
                for leg in interrupted { c3.resume(legID: leg.id) }
            }
            let resumed = await waitUntil(120) { !q3.queueActive && quitSlots.allSatisfy { c3.isSafeToFormat(slotID: $0) } }
            check(resumed, "each resumes, and both cards end safe to format")
        }

        print("-- a drive unplugged under one of three running jobs")
        do {
            let (queue, coordinator) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator) in
                let queue = QueueViewModel()
                queue.attachJobStore(JobStore(directory: base.appendingPathComponent("e/jobs")))
                let coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("e/projects.json"))
                coordinator.start()
                return (queue, coordinator)
            }
            let slots = await MainActor.run { offload("Unplug", coordinator: coordinator, ssdPrimary: true, cards: [card(), card()], mounts: mounts) }
            let three = await waitUntil(60) {
                queue.runningJobs.count == 3 && queue.runningJobs.contains { $0.name.hasSuffix("→ B1") && $0.progressDone > 0 }
            }
            check(three, "three jobs are running, one of them to B1")
            hdiutil(["detach", mounts[1].path, "-force"])
            _ = await waitUntil(120) { !queue.queueActive }
            await MainActor.run {
                let legs = slots.compactMap { coordinator.context(ofSlot: $0)?.slot }
                let b1 = legs[0].legs[1], b2 = legs[0].legs[2], card2 = legs[1].legs[0]
                check(b1.state == .interrupted, "the copy to the unplugged drive stops, ready to resume", detail: "\(b1.state)")
                check(b2.state == .verified && card2.state == .verified, "the other two finish and verify",
                      detail: "\(b2.state) \(card2.state)")
            }
            check(attach(1), "the drive is plugged back in")
            await MainActor.run {
                coordinator.volumesChanged()
                for slot in slots {
                    for leg in coordinator.context(ofSlot: slot)!.slot.legs where leg.state == .interrupted {
                        coordinator.resume(legID: leg.id)
                    }
                }
            }
            let done = await waitUntil(120) { !queue.queueActive && slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0) } }
            check(done, "once it is back, the stopped copy resumes and both cards are safe to format")
        }
    }

    /// A project on the three drives, with the setting on, and two cards assigned at once.
    @MainActor static func offload(_ name: String, coordinator: ProjectCoordinator, ssdPrimary: Bool,
                                   cards: [DetectedCard], mounts: [URL]) -> [UUID] {
            var p = IngestProject(name: name, shootDate: Date(), algorithm: .xxh128, verification: .perFile)
            p.copyToSeveralDrives = true
            p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: mounts[0].path))
            p.addDestination(IngestDestination(role: .backup(1), name: "B1", rootPath: mounts[1].path))
            p.addDestination(IngestDestination(role: .backup(2), name: "B2", rootPath: mounts[2].path))
            p.addCamera(label: "A-cam", model: "", prefix: "A", cards: cards.count)
            coordinator.addProject(p)
            if ssdPrimary { coordinator.solidStateVolumes.insert(coordinator.volumeKey(p.destinations[0])) }
            for (slot, card) in zip(p.cameras[0].slots, cards) { coordinator.assign(card, toSlot: slot.id) }
            return p.cameras[0].slots.map(\.id)
        }

    @MainActor fileprivate static func spans(_ coordinator: ProjectCoordinator, _ slots: [UUID]) -> [Span] {
            slots.flatMap { id -> [Span] in
                guard let (project, _, slot) = coordinator.context(ofSlot: id) else { return [] }
                return slot.legs.compactMap { leg in
                    guard let start = leg.startedAt, let end = leg.finishedAt,
                          let destination = project.destination(leg.destinationID) else { return nil }
                    return Span(name: "\(slot.label)→\(destination.name)", start: start, end: end,
                                writes: destination.name,
                                card: coordinator.readsCard(leg, in: project) ? slot.card?.volumeName : nil)
                }
            }
        }

    fileprivate static func neverShared(_ spans: [Span]) -> String? {
            for (i, a) in spans.enumerated() {
                for b in spans[(i + 1)...] where a.overlaps(b) {
                    if a.writes == b.writes { return "\(a.name) and \(b.name) wrote one drive together" }
                    if let card = a.card, card == b.card { return "\(a.name) and \(b.name) read one card together" }
                }
            }
            return nil
        }

    /// The rule on its own (JobResources.conflicts), and the queue's starting order.
    static func checkConcurrencyRule() {
        let ssd = "ssd", hdd = "hdd"
        func job(reads: Set<String> = [], cards: Set<String> = [], writes: Set<String> = []) -> JobResources {
            JobResources(reads: reads, cards: cards, writes: writes, solidState: [ssd])
        }
        let cases: [(String, JobResources, JobResources, Bool)] = [
            ("two jobs writing one drive", job(writes: ["b1"]), job(writes: ["b1"]), true),
            ("two jobs reading one card", job(cards: ["c1"], writes: ["x"]), job(cards: ["c1"]), true),
            ("a card to an SSD while backups read it", job(cards: ["c2"], writes: [ssd]), job(reads: [ssd], writes: ["b1"]), false),
            ("a card to a spinning drive while backups read it", job(cards: ["c2"], writes: [hdd]), job(reads: [hdd], writes: ["b1"]), true),
            ("two backups reading one drive", job(reads: [hdd], writes: ["b1"]), job(reads: [hdd], writes: ["b2"]), false),
            ("different cards to different drives", job(cards: ["c1"], writes: ["b1"]), job(cards: ["c2"], writes: ["b2"]), false),
        ]
        for (what, a, b, expected) in cases {
            check(a.conflicts(with: b) == expected && b.conflicts(with: a) == expected,
                  "\(what): \(expected ? "one at a time" : "together")")
        }
    }
}
