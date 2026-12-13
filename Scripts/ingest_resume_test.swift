// Card projects with interrupted jobs and with ASC MHL: the two features that came from the
// classic job list and have to agree with the board.

import Foundation
import VeriCopyCore

/// One launch of the app: its own queue and coordinator, on the same saved files.
@MainActor
private final class Launch {
    let queue: QueueViewModel
    let coordinator: ProjectCoordinator

    init(_ base: URL) {
        queue = QueueViewModel()
        queue.attachJobStore(JobStore(directory: base.appendingPathComponent("jobs")))
        coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("support/projects.json"))
        coordinator.start()
    }

    func leg(_ slot: UUID, _ index: Int) -> Leg { coordinator.context(ofSlot: slot)!.slot.legs[index] }

    var settled: Bool { !queue.queueActive }

    func allSettled(_ slot: UUID) -> Bool {
        settled && coordinator.context(ofSlot: slot)!.slot.legs.allSatisfy { $0.state == .verified || $0.state.isFailed }
    }
}

extension IngestTest {
    private static func savedJobs(_ base: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("jobs").path)) ?? []
    }

    private static func makeCard(_ base: URL, files: Int = 60) -> URL {
        let card = base.appendingPathComponent("card")
        for i in 0..<files {
            write(randomData(4 * 1024 * 1024), to: card.appendingPathComponent("DCIM/100/C\(i).MP4"))
        }
        write(randomData(2000), to: card.appendingPathComponent("PRIVATE/M4ROOT/MEDIAPRO.XML"))
        for drive in ["p", "b"] {
            try! FileManager.default.createDirectory(at: base.appendingPathComponent(drive), withIntermediateDirectories: true)
        }
        return card
    }

    @MainActor private static func assign(_ launch: Launch, _ base: URL, card: URL,
                                          algorithm: HashAlgorithm = .sha256, mhl: Bool = false) -> UUID {
        var project = IngestProject(name: "Shoot", shootDate: Date(), algorithm: algorithm, verification: .perFile)
        project.ascMHL = mhl
        project.addDestination(IngestDestination(role: .primary, name: "P", rootPath: base.appendingPathComponent("p").path))
        project.addDestination(IngestDestination(role: .backup(1), name: "B", rootPath: base.appendingPathComponent("b").path))
        project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
        launch.coordinator.addProject(project)
        let slot = project.cameras[0].slots[0].id
        launch.coordinator.assign(detected(card, name: "CARD"), toSlot: slot)
        return slot
    }

    /// Runs a card until some files are done, then holds it there.
    private static func startAndPause(_ base: URL, card: URL) async -> (Launch, UUID, Bool) {
        let launch = await MainActor.run { Launch(base) }
        let slot = await MainActor.run { assign(launch, base, card: card) }
        let paused = await waitUntil(30) {
            guard let job = launch.coordinator.liveJob(forLeg: launch.leg(slot, 0).id), job.state == .running,
                  job.items.contains(where: { $0.status == .done }),
                  // Early enough that it can't finish before the pause takes hold.
                  job.items.filter({ $0.status == .pending }).count > 20 else { return false }
            launch.queue.pauseCurrent()
            return true
        }
        return (launch, slot, paused)
    }

    /// Quits part-way through a card's primary copy and launches again.
    private static func quitAndRelaunch(_ base: URL, card: URL) async -> (Launch, UUID, Bool) {
        let (first, slot, paused) = await startAndPause(base, card: card)
        await MainActor.run {
            first.queue.suspendForTermination()
            first.queue.stopQueue()
        }
        _ = await waitUntil(10) { first.settled }
        await MainActor.run { first.coordinator.saveNow() }
        return (await MainActor.run { Launch(base) }, slot, paused)
    }

    static func checkResume(base: URL) async {
        let fm = FileManager.default

        print("-- quit mid-copy, then Resume from the board")
        do {
            let root = base.appendingPathComponent("a")
            let card = makeCard(root)
            let (app, slot, paused) = await quitAndRelaunch(root, card: card)
            await MainActor.run {
                check(paused, "the copy was stopped part-way")
                check(app.leg(slot, 0).state == .interrupted, "the leg is interrupted", detail: "\(app.leg(slot, 0).state)")
                check(app.coordinator.interruptedJob(forLeg: app.leg(slot, 0).id) != nil, "the board offers Resume")
                check(app.leg(slot, 0).note?.contains("Resume") == true, "its note says so", detail: app.leg(slot, 0).note ?? "")
                check(app.leg(slot, 0).failures.isEmpty, "no file is shown as failed")
                check(!app.queue.queueActive, "nothing starts by itself")
                check(app.coordinator.canEject(slotID: slot), "the card can be ejected while nothing runs")
                check(!app.coordinator.isSafeToFormat(slotID: slot), "not safe to format")
                app.coordinator.resume(legID: app.leg(slot, 0).id)
            }
            let done = await waitUntil(60) { app.allSettled(slot) }
            await MainActor.run {
                check(done && app.coordinator.isSafeToFormat(slotID: slot), "resumed, backed up and safe to format",
                      detail: "\(app.leg(slot, 0).state) \(app.leg(slot, 1).state) \(app.leg(slot, 0).failures.prefix(2))")
                check(app.queue.jobs.filter { $0.name.hasSuffix("→ P") }.count == 1, "it was one job, not a second copy")
                check(app.queue.conflict == nil, "it asked nothing")
            }
            check(savedJobs(root).isEmpty, "nothing is left to resume")
        }

        print("-- a card shot on before it resumes, from the classic list")
        do {
            let root = base.appendingPathComponent("b")
            let card = makeCard(root)
            let (app, slot, _) = await quitAndRelaunch(root, card: card)
            write(randomData(1000), to: card.appendingPathComponent("DCIM/100/NEW.MP4"))
            await MainActor.run {
                if let job = app.coordinator.interruptedJob(forLeg: app.leg(slot, 0).id) { app.queue.resume(job) }
            }
            _ = await waitUntil(60) { app.settled && app.leg(slot, 0).state.isFailed }
            await MainActor.run {
                let leg = app.leg(slot, 0)
                check(leg.state.isFailed && leg.failures.contains { $0.relativePath.contains("NEW.MP4") },
                      "resuming in the classic list updates the board, and the uncopied file is caught",
                      detail: "\(leg.state) \(leg.failures)")
                check(!app.coordinator.isSafeToFormat(slotID: slot), "the card is not safe to format")
                check(leg.canRequeue, "Re-queue is offered")
                app.coordinator.requeue(legID: leg.id)
            }
            _ = await waitUntil(60) { app.allSettled(slot) && app.leg(slot, 0).state == .verified }
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "re-queued, it copies everything and is safe")
            }
        }

        print("-- Re-queue an interrupted copy instead")
        do {
            let root = base.appendingPathComponent("c")
            let card = makeCard(root)
            let (app, slot, _) = await quitAndRelaunch(root, card: card)
            await MainActor.run { app.coordinator.requeue(legID: app.leg(slot, 0).id) }
            _ = await waitUntil(60) { app.allSettled(slot) }
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "copied again and safe to format",
                      detail: "\(app.leg(slot, 0).state) \(app.leg(slot, 1).state)")
                check(!app.queue.jobs.contains { $0.state == .interrupted }, "the interrupted job is gone")
            }
            check(savedJobs(root).isEmpty, "and won't come back at the next launch")
        }

        print("-- remove a card with an interrupted copy")
        do {
            let root = base.appendingPathComponent("d")
            let card = makeCard(root)
            let (app, slot, _) = await quitAndRelaunch(root, card: card)
            await MainActor.run {
                app.coordinator.removeCard(fromSlot: slot)
                check(app.coordinator.context(ofSlot: slot)?.slot.card == nil, "the slot is empty")
                check(!app.queue.jobs.contains { $0.state == .interrupted }, "its copy can't be resumed")
            }
            _ = await waitUntil(3) { savedJobs(root).isEmpty }
            check(savedJobs(root).isEmpty, "and its saved job is gone")
            check(fm.fileExists(atPath: card.appendingPathComponent("DCIM/100/C0.MP4").path), "the card is untouched")
        }

        print("-- unplug the primary mid-copy")
        do {
            let root = base.appendingPathComponent("e")
            let card = makeCard(root)
            let (app, slot, _) = await startAndPause(root, card: card)
            let drive = root.appendingPathComponent("p"), away = root.appendingPathComponent("p-unplugged")
            try! fm.moveItem(at: drive, to: away)
            await MainActor.run { app.queue.resumeCurrent() }
            _ = await waitUntil(30) { app.settled }
            let legID = await MainActor.run { app.leg(slot, 0).id }
            await MainActor.run {
                check(app.leg(slot, 0).state == .interrupted, "the leg is interrupted", detail: "\(app.leg(slot, 0).state)")
                check(app.leg(slot, 0).note?.contains("Resume") == true, "its note says what to do", detail: app.leg(slot, 0).note ?? "")
                app.coordinator.resume(legID: legID)
            }
            _ = await waitUntil(10) { app.leg(slot, 0).note?.contains("not available") == true }
            await MainActor.run {
                check(app.leg(slot, 0).note?.contains("not available") == true && app.leg(slot, 0).state == .interrupted,
                      "Resume with the drive still out says why", detail: app.leg(slot, 0).note ?? "")
            }
            try! fm.moveItem(at: away, to: drive)
            await MainActor.run { app.coordinator.resume(legID: legID) }
            _ = await waitUntil(60) { app.allSettled(slot) }
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "plugged back in and resumed, it is safe to format",
                      detail: "\(app.leg(slot, 0).state) \(app.leg(slot, 1).state) \(app.leg(slot, 0).failures.prefix(2))")
            }
        }
    }

    static func checkASCMHL(base: URL) async {
        let fm = FileManager.default
        let defaults = UserDefaults.standard
        let saved = (defaults.object(forKey: "writeASCMHL"), defaults.object(forKey: "hashAlgorithm"))
        defer {
            defaults.set(saved.0, forKey: "writeASCMHL")
            defaults.set(saved.1, forKey: "hashAlgorithm")
        }
        // As a user of the classic list has them.
        defaults.set(true, forKey: "writeASCMHL")
        defaults.set(HashAlgorithm.xxh64.rawValue, forKey: "hashAlgorithm")

        func histories(_ root: URL) -> [String] {
            (fm.enumerator(atPath: root.path)?.allObjects as? [String] ?? [])
                .filter { $0.hasSuffix("/ascmhl") && !$0.hasPrefix("card/") }.sorted()
        }
        func run(_ name: String, algorithm: HashAlgorithm, mhl: Bool,
                 prepare: (URL) -> Void = { _ in }) async -> (Launch, UUID, URL) {
            let root = base.appendingPathComponent(name)
            let card = makeCard(root, files: 3)
            prepare(card)
            let app = await MainActor.run { Launch(root) }
            let slot = await MainActor.run { assign(app, root, card: card, algorithm: algorithm, mhl: mhl) }
            _ = await waitUntil(60) {
                app.allSettled(slot) && app.coordinator.context(ofSlot: slot)!.slot.legs.allSatisfy { $0.mhlPending != true }
            }
            return (app, slot, root)
        }

        print("-- ASC MHL on, ten cards")
        var safe = 0, right = 0
        for n in 0..<10 {
            let (app, slot, root) = await run("on\(n)", algorithm: .xxh64, mhl: true)
            if await MainActor.run(body: { app.coordinator.isSafeToFormat(slotID: slot) }) { safe += 1 }
            let found = histories(root)
            if found.count == 2, found.allSatisfy({ $0.hasSuffix("A001/ascmhl") }) { right += 1 }
            if n == 0 {
                let folder = root.appendingPathComponent((found.first ?? "x/ascmhl") as String)
                let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
                let text = names.first { $0.hasSuffix(".mhl") }
                    .flatMap { try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) } ?? ""
                check(text.contains("DCIM/100/C0.MP4") && text.contains("PRIVATE/M4ROOT/MEDIAPRO.XML"),
                      "one history lists the whole card", detail: "\(names)")
                check(!text.contains("VeriCopy-A001"), "and not VeriCopy's own manifest")
            }
        }
        check(safe == 10, "every card is safe to format", detail: "\(safe) of 10")
        check(right == 10, "each copy has one history, at the top of the card's folder", detail: "\(right) of 10")

        print("-- a card copied with XXH3-64 or XXH128")
        for (algorithm, mhl) in [(HashAlgorithm.xxh3, false), (.xxh128, false), (.xxh128, true)] {
            let (app, slot, root) = await run("\(algorithm)-\(mhl)", algorithm: algorithm, mhl: mhl)
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "\(algorithm.rawValue): safe to format")
                // Read back from disk, as after a relaunch.
                let saved = app.coordinator.context(ofSlot: slot)!.slot.legs.map { leg in
                    ManifestReader.read(app.coordinator.store.hashDirectory
                        .appendingPathComponent("\(leg.id.uuidString).\(algorithm.manifestExtension)"), algorithm: algorithm)
                }
                let live = app.coordinator.context(ofSlot: slot)!.slot.legs.map { app.coordinator.checksums(forLeg: $0.id) }
                check(saved == live && saved.allSatisfy { $0?.isEmpty == false },
                      "\(algorithm.rawValue): its checksums read back as they were saved")
            }
            check(histories(root).count == (mhl ? 2 : 0), "\(algorithm.rawValue): ASC MHL \(mhl ? "written" : "not asked for")")
        }

        print("-- a backup added after the primary has its ASC MHL")
        do {
            let (app, slot, root) = await run("later", algorithm: .xxh64, mhl: true)
            let third = root.appendingPathComponent("c")
            try! fm.createDirectory(at: third, withIntermediateDirectories: true)
            await MainActor.run {
                var project = app.coordinator.projects[0]
                project.addDestination(IngestDestination(role: .backup(2), name: "C", rootPath: third.path))
                app.coordinator.updateProject(project)
            }
            _ = await waitUntil(60) {
                app.allSettled(slot) && app.coordinator.context(ofSlot: slot)!.slot.legs.allSatisfy { $0.mhlPending != true }
            }
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "it verifies, and the card is safe to format",
                      detail: "\(app.leg(slot, 2).state) \(app.leg(slot, 2).failures)")
                check(app.coordinator.checksums(forLeg: app.leg(slot, 2).id)?.keys.contains { $0.hasPrefix("ascmhl/") } == false,
                      "the primary's history isn't copied as if it were footage")
            }
            check(histories(root).count == 3, "it gets its own history", detail: "\(histories(root))")
        }

        print("-- ASC MHL off for the project, on in the classic list")
        do {
            let (app, slot, root) = await run("off", algorithm: .xxh64, mhl: false)
            check(histories(root).isEmpty, "none is written", detail: "\(histories(root))")
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "the card is safe to format")
                check(app.queue.jobs.allSatisfy { !$0.canWriteASCMHL }, "a card's job doesn't offer one per folder")
            }
        }

        print("-- ASC MHL asked for with SHA-256")
        do {
            let (app, slot, root) = await run("sha256", algorithm: .sha256, mhl: true)
            check(histories(root).isEmpty, "none is written")
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "the card is safe to format")
                check(app.leg(slot, 0).manifestPath != nil, "the checksum manifest still is")
            }
        }

        print("-- a card that brings its own ASC MHL history")
        do {
            let chain = "<ascmhldirectory/>"
            let (app, slot, root) = await run("own", algorithm: .xxh64, mhl: true) {
                write(Data(chain.utf8), to: $0.appendingPathComponent("ascmhl/ascmhl_chain.xml"))
            }
            let found = histories(root)
            check(found.count == 2 && found.allSatisfy {
                (try? String(contentsOf: root.appendingPathComponent("\($0)/ascmhl_chain.xml"), encoding: .utf8)) == chain
            }, "it is copied to both drives, unchanged", detail: "\(found)")
            await MainActor.run {
                check(app.coordinator.isSafeToFormat(slotID: slot), "and the card is safe to format",
                      detail: "\(app.leg(slot, 1).state) \(app.leg(slot, 1).failures)")
            }
        }
    }
}
