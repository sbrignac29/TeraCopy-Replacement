// Headless test of Visual Ingest's ProjectCoordinator, compiled against the real app sources
// (QueueViewModel, TransferJob, the Ingest model and coordinator) by Scripts/run_ingest_test.sh.
// Temporary folders stand in for camera cards and drives; a drive is "unplugged" until its
// folder exists. Every copy goes through the real queue and the real TransferEngine.

import AVFoundation
import Foundation
import VeriCopyCore

/// ContentView.swift (not compiled here) defines this for the app; IngestStatus.swift uses it.
func byteText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

@main
struct IngestTest {
    static var failures = 0

    static func check(_ condition: Bool, _ name: String, detail: String = "") {
        if condition {
            print("  PASS  \(name)")
        } else {
            failures += 1
            print("  FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    // Sampled on every wait: never more than one job running, and the order jobs start in.
    @MainActor static var sawConcurrent = false
    @MainActor static var activationOrder: [UUID] = []
    /// A project copy asked what to do about a file already on a drive. It never should:
    /// nobody is there to answer, and Skip or Keep Both would break the hash chain.
    @MainActor static var sawConflict = false

    @MainActor static func sample() {
        let running = QueueViewModel.shared.jobs.filter(\.isActive)
        if running.count > 1 { sawConcurrent = true }
        if let current = running.first, activationOrder.last != current.id {
            activationOrder.append(current.id)
        }
        // Answered so the run can't hang on it; the checks below fail on `sawConflict`.
        if QueueViewModel.shared.conflict != nil {
            sawConflict = true
            QueueViewModel.shared.answerConflict(.skip, applyToAll: true)
        }
    }

    /// Polls until `condition` holds or `seconds` pass. Returns whether it held.
    static func waitUntil(_ seconds: Double = 60, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let done = await MainActor.run { () -> Bool in
                sample()
                return condition()
            }
            if done { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    static func randomData(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
        return data
    }

    static func write(_ data: Data, to url: URL) {
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! data.write(to: url)
    }

    /// Runs `shasum -c` on a manifest from inside the folder it sits in.
    static func shasumCheck(_ manifest: URL) -> (ok: Bool, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256", "-c", manifest.lastPathComponent]
        process.currentDirectoryURL = manifest.deletingLastPathComponent()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try? process.run()
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus == 0, output)
    }

    static func detected(_ url: URL, name: String) -> DetectedCard {
        DetectedCard(url: url, volumeUUID: nil, name: name, totalBytes: 64_000_000_000,
                     availableBytes: 63_990_000_000,
                     topLevelNames: CardDetection.visibleTopLevelEntries(of: url).map(\.lastPathComponent))
    }

    static func main() async {
        print("== Visual Ingest test ==")
        print("-- card detection rules")
        check(["DCIM", "PRIVATE", "CLIPS001", "XDROOT", "AVCHD", "dcim"].allSatisfy(CardDetection.isCameraFolder),
              "camera folders are recognised")
        check(!["Movies", "MISC", "CLIP"].contains(where: CardDetection.isCameraFolder), "other folders are not")
        check(CardDetection.signature(of: ["CLIPS001", "CLIPS002", "MISC", "PRIVATE"]) == ["CLIPS*", "PRIVATE"],
              "signature collapses numbered folders and ignores non-camera ones")
        check(![".fseventsd", "._x", ".Trashes", "System Volume Information"].contains(where: CardDetection.isCopyable),
              "system entries are never copied")
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("vericopy-ingesttest-\(UUID().uuidString)")
        try! fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // Fake cards. card1 carries the system clutter a real card has, which must not be copied.
        let card1 = base.appendingPathComponent("cards/EOS_DIGITAL")
        write(randomData(3 * 1024 * 1024), to: card1.appendingPathComponent("DCIM/100CANON/IMG_0001.CR3"))
        write(randomData(1024 * 1024), to: card1.appendingPathComponent("DCIM/100CANON/IMG_0002.CR3"))
        write(Data("<clip/>".utf8), to: card1.appendingPathComponent("MISC/info.xml"))
        write(Data("index".utf8), to: card1.appendingPathComponent(".Spotlight-V100/store.db"))
        write(Data("junk".utf8), to: card1.appendingPathComponent("._IMG_0001.CR3"))
        write(Data("x".utf8), to: card1.appendingPathComponent("System Volume Information/IndexerVolumeGuid"))

        let card2 = base.appendingPathComponent("cards/EOS_DIGITAL_2")
        write(randomData(2 * 1024 * 1024), to: card2.appendingPathComponent("DCIM/100CANON/IMG_0101.CR3"))
        let unreadable = card2.appendingPathComponent("DCIM/100CANON/IMG_0102.CR3")
        write(randomData(1024 * 1024), to: unreadable)

        let card3 = base.appendingPathComponent("cards/B_CARD")
        write(randomData(256 * 1024), to: card3.appendingPathComponent("DCIM/100MSDCF/DSC0001.ARW"))

        // Fake drives. Only the primary is plugged in at first.
        let drives = base.appendingPathComponent("drives")
        let primaryRoot = drives.appendingPathComponent("Working SSD")
        let backup1Root = drives.appendingPathComponent("Archive 28TB")
        let backup2Root = drives.appendingPathComponent("Projects HDD")
        try! fm.createDirectory(at: primaryRoot, withIntermediateDirectories: true)
        let storeURL = base.appendingPathComponent("support/projects.json")

        // The user's saved defaults, set to values no project here uses.
        let defaults = UserDefaults.standard
        let savedAlgorithm = defaults.string(forKey: "hashAlgorithm")
        let savedPolicy = defaults.string(forKey: "verificationPolicy")
        defaults.set(HashAlgorithm.sha1.rawValue, forKey: "hashAlgorithm")
        defaults.set(VerificationPolicy.afterAll.rawValue, forKey: "verificationPolicy")
        defer {
            defaults.set(savedAlgorithm, forKey: "hashAlgorithm")
            defaults.set(savedPolicy, forKey: "verificationPolicy")
        }

        // Project: one camera with two cards, a primary and two backups.
        let (coordinator, projectID, a001, a002, legIDs) = await MainActor.run { () -> (ProjectCoordinator, UUID, UUID, UUID, [UUID: [UUID]]) in
            let queue = QueueViewModel.shared
            if let auto = queue.jobs.first, auto.items.isEmpty { queue.removeJob(auto) }
            let coordinator = ProjectCoordinator(queue: queue, storeURL: storeURL)
            coordinator.start()

            var shoot = DateComponents()
            shoot.year = 2026; shoot.month = 12; shoot.day = 6; shoot.hour = 12
            var project = IngestProject(name: "Riverwalk Brand Film", shootDate: Calendar.current.date(from: shoot)!,
                                        algorithm: .sha256, verification: .perFile)
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addDestination(IngestDestination(role: .backup(1), name: "Archive 28TB", rootPath: backup1Root.path))
            project.addDestination(IngestDestination(role: .backup(2), name: "Projects HDD", rootPath: backup2Root.path))
            project.addCamera(label: "A-cam", model: "Canon R5C", prefix: "A", cards: 2)
            coordinator.addProject(project)
            let slots = project.cameras[0].slots
            var legs: [UUID: [UUID]] = [:]
            for slot in slots { legs[slot.id] = slot.legs.map(\.id) }
            return (coordinator, project.id, slots[0].id, slots[1].id, legs)
        }

        @MainActor func leg(_ slot: UUID, _ index: Int) -> Leg {
            coordinator.context(ofSlot: slot)!.slot.legs[index]
        }
        @MainActor func job(_ slot: UUID, _ index: Int) -> TransferJob? {
            coordinator.latestJob(forLeg: legIDs[slot]![index])
        }
        let folder1 = primaryRoot.appendingPathComponent("Riverwalk Brand Film/2026-12-06/A-cam/A001")
        let folder2 = primaryRoot.appendingPathComponent("Riverwalk Brand Film/2026-12-06/A-cam/A002")

        // 1. Assigning a card creates the primary job, with the card's visible folders as sources.
        print("-- assign A001")
        let card1Detected = detected(card1, name: "EOS_DIGITAL")
        await MainActor.run {
            let project = coordinator.project(projectID)!
            check(coordinator.suggestedSlot(for: card1Detected, in: project)?.id == a001,
                  "first card is suggested for the first empty slot (never assigned on its own)")
            check(coordinator.liveJob(forLeg: legIDs[a001]![0]) == nil, "nothing is copied before the card is assigned")
            coordinator.assign(card1Detected, toSlot: a001)

            let primaryJob = job(a001, 0)
            check(primaryJob != nil, "assigning the card created the primary job")
            if let primaryJob {
                check(primaryJob.name == "Riverwalk Brand Film · A001 → Working SSD", "job has a readable name",
                      detail: primaryJob.name)
                check(primaryJob.persistsSettings == false, "job does not persist settings")
                check(primaryJob.destination?.standardizedFileURL.path == folder1.standardizedFileURL.path,
                      "destination is the template folder on the primary",
                      detail: primaryJob.destination?.path ?? "nil")
                let sources = primaryJob.sourceRoots.map(\.lastPathComponent).sorted()
                check(sources == ["DCIM", "MISC"], "sources are the card's visible top-level folders",
                      detail: "\(sources)")
                check(primaryJob.algorithm == .sha256 && primaryJob.verification == .perFile,
                      "job uses the project's checksum and verification")
            }
            check(defaults.string(forKey: "hashAlgorithm") == HashAlgorithm.sha1.rawValue
                  && defaults.string(forKey: "verificationPolicy") == VerificationPolicy.afterAll.rawValue,
                  "persistsSettings = false left the user's saved defaults alone")
            check(QueueViewModel.shared.queueActive, "start on assign started the queue")
        }

        let primary1Done = await waitUntil { leg(a001, 0).state == .verified || leg(a001, 0).state.isFailed }
        await MainActor.run {
            check(primary1Done && leg(a001, 0).state == .verified, "A001 primary leg verified",
                  detail: "\(leg(a001, 0).state) \(leg(a001, 0).failures)")
            check(QueueViewModel.shared.alertMessage == nil, "no scan-error alert (hidden system folders skipped)",
                  detail: QueueViewModel.shared.alertMessage ?? "")
            check(leg(a001, 1).state == .waitingForDrive && leg(a001, 2).state == .waitingForDrive,
                  "unplugged backups wait for their drives",
                  detail: "\(leg(a001, 1).state), \(leg(a001, 2).state)")
            check(job(a001, 1) == nil && job(a001, 2) == nil, "no backup job exists while its drive is unplugged")
            check(coordinator.isDoneReading(slotID: a001), "with backups reading the primary copy, the card is done reading")
            check(coordinator.canEject(slotID: a001), "eject is allowed once nothing reads the card")
            check(!coordinator.isSafeToFormat(slotID: a001), "not safe to format before the backups verify")
        }
        check(fm.contentsEqual(atPath: card1.appendingPathComponent("DCIM/100CANON/IMG_0001.CR3").path,
                               andPath: folder1.appendingPathComponent("DCIM/100CANON/IMG_0001.CR3").path),
              "files land at …/A001/DCIM/… as the camera wrote them")
        check(fm.fileExists(atPath: folder1.appendingPathComponent("MISC/info.xml").path), "every visible folder copied")
        let copied = (try? fm.contentsOfDirectory(atPath: folder1.path)) ?? []
        check(!copied.contains(".Spotlight-V100") && !copied.contains("System Volume Information")
              && !copied.contains("._IMG_0001.CR3"),
              "system folders and AppleDouble files were not copied", detail: "\(copied)")
        let manifest1 = folder1.appendingPathComponent("VeriCopy-A001.sha256")
        check(fm.fileExists(atPath: manifest1.path), "manifest written beside the primary copy")
        let shasum1 = shasumCheck(manifest1)
        check(shasum1.ok, "shasum -c passes from inside the card folder", detail: shasum1.output)

        // 2. Corrupt the primary copy, then plug in Backup 1. The engine passes the backup (it
        //    equals the primary copy), but the hash chain catches that it doesn't equal the card.
        print("-- corrupt the primary copy, plug in Backup 1")
        let victim = folder1.appendingPathComponent("DCIM/100CANON/IMG_0001.CR3")
        let handle = try! FileHandle(forWritingTo: victim)
        try! handle.seek(toOffset: 1024)
        try! handle.write(contentsOf: Data(repeating: 0xAB, count: 64))
        try! handle.close()
        try! fm.createDirectory(at: backup1Root, withIntermediateDirectories: true)
        await MainActor.run {
            coordinator.volumesChanged()
            let backupJob = job(a001, 1)
            check(backupJob != nil, "plugging in Backup 1 created its job")
            let roots = backupJob?.sourceRoots.map(\.path) ?? []
            check(!roots.isEmpty && roots.allSatisfy { $0.hasPrefix(folder1.path) },
                  "the backup reads from the verified primary copy, not the card", detail: "\(roots)")
            check(!roots.contains { $0.hasSuffix(".sha256") }, "the manifest is not copied as footage")
            check(leg(a001, 2).state == .waitingForDrive, "Backup 2 still waits; nothing else is held up")
        }
        let backup1Done = await waitUntil { leg(a001, 1).state == .verified || leg(a001, 1).state.isFailed }
        await MainActor.run {
            let b1 = leg(a001, 1)
            check(backup1Done && b1.state.isFailed, "hash chain failed the backup of a changed primary copy",
                  detail: "\(b1.state)")
            check(job(a001, 1)?.summary?.failed == 0, "(the engine alone passed it: backup equals the primary copy)")
            check(b1.failures.contains { $0.kind == .hashMismatch && $0.relativePath == "DCIM/100CANON/IMG_0001.CR3" },
                  "the mismatched file is named", detail: "\(b1.failures)")
            check(b1.hashCheck?.mismatched == 1, "hash check counts one mismatch", detail: "\(String(describing: b1.hashCheck))")
            check(!coordinator.isSafeToFormat(slotID: a001), "A001 is not safe to format")
        }

        // 3. A primary with a failed file holds its backups. Retry fixes it; backups follow.
        print("-- A002 with an unreadable file")
        chmod(unreadable.path, 0o000)
        let card2Detected = detected(card2, name: "EOS_DIGITAL")
        await MainActor.run {
            let project = coordinator.project(projectID)!
            check(coordinator.suggestedSlot(for: card2Detected, in: project)?.id == a002,
                  "a second card with the same folders is suggested for the same camera's next slot")
            check(coordinator.suggestedSlot(for: card1Detected, in: project)?.id == a001,
                  "a card already assigned goes back to its own slot")
            coordinator.assign(card2Detected, toSlot: a002)
        }
        let primary2Done = await waitUntil { leg(a002, 0).state == .verified || leg(a002, 0).state.isFailed }
        await MainActor.run {
            let p = leg(a002, 0)
            check(primary2Done && p.state == .failed(1), "A002 primary failed on the unreadable file", detail: "\(p.state)")
            check(p.failures.first?.relativePath == "DCIM/100CANON/IMG_0102.CR3" && p.failures.first?.kind == .copy,
                  "failure lists the file's card-relative path", detail: "\(p.failures)")
            check(leg(a002, 1).state == .held && leg(a002, 2).state == .held, "both backups are held",
                  detail: "\(leg(a002, 1).state), \(leg(a002, 2).state)")
            check(job(a002, 1) == nil && job(a002, 2) == nil, "a failed primary never spreads to a backup")
            check(!coordinator.isDoneReading(slotID: a002), "the card is still needed for a retry")
        }

        print("-- retry the failed file")
        chmod(unreadable.path, 0o644)
        await MainActor.run {
            coordinator.retryFailedFiles(slotID: a002)
            let retry = coordinator.liveJob(forLeg: legIDs[a002]![0])
            check(retry?.name.hasSuffix("retry IMG_0102.CR3") == true, "retry created a one-file job",
                  detail: retry?.name ?? "nil")
            check(retry?.destination?.standardizedFileURL.path
                  == folder2.appendingPathComponent("DCIM/100CANON").standardizedFileURL.path,
                  "retry lands in the file's own folder", detail: retry?.destination?.path ?? "nil")
        }
        let backup2of2Done = await waitUntil { leg(a002, 1).state == .verified || leg(a002, 1).state.isFailed }
        await MainActor.run {
            check(leg(a002, 0).state == .verified, "retry verified the primary", detail: "\(leg(a002, 0).state)")
            check(backup2of2Done && leg(a002, 1).state == .verified, "Backup 1 followed and verified",
                  detail: "\(leg(a002, 1).state) \(leg(a002, 1).failures)")
            check(leg(a002, 1).hashCheck?.isComplete == true, "Backup 1 matches the card file for file",
                  detail: "\(String(describing: leg(a002, 1).hashCheck))")
            check(leg(a002, 2).state == .waitingForDrive, "Backup 2 waits for its drive", detail: "\(leg(a002, 2).state)")
        }
        let shasum2 = shasumCheck(folder2.appendingPathComponent("VeriCopy-A002.sha256"))
        check(shasum2.ok && shasum2.output.contains("IMG_0102.CR3: OK"), "manifest includes the retried file",
              detail: shasum2.output)

        print("-- plug in Backup 2")
        try! fm.createDirectory(at: backup2Root, withIntermediateDirectories: true)
        await MainActor.run { coordinator.volumesChanged() }
        let allDone = await waitUntil {
            let a = leg(a001, 2).state, b = leg(a002, 2).state
            return (a == .verified || a.isFailed) && (b == .verified || b.isFailed)
        }
        await MainActor.run {
            check(allDone, "Backup 2 legs finished")
            check(leg(a002, 2).state == .verified, "A002 Backup 2 verified", detail: "\(leg(a002, 2).state)")
            check(coordinator.isSafeToFormat(slotID: a002), "A002 is safe to format")
            check(leg(a001, 2).state.isFailed, "A001 Backup 2 also caught by the hash chain")
            check(!coordinator.isSafeToFormat(slotID: a001), "A001 is still not safe to format")
        }
        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }

        await MainActor.run {
            let queue = QueueViewModel.shared
            let projectJobs = queue.jobs.filter { $0.name.hasPrefix("Riverwalk Brand Film · ") }
            check(projectJobs.count == 7, "7 ordinary jobs in the classic list (6 legs + 1 retry)",
                  detail: projectJobs.map(\.name).joined(separator: " | "))
            check(!sawConcurrent, "never more than one job running at a time")
            let indexes = activationOrder.compactMap { id in queue.jobs.firstIndex { $0.id == id } }
            check(indexes.count == activationOrder.count && indexes == indexes.sorted() && indexes.count >= 7,
                  "jobs ran one at a time, in list order", detail: "\(indexes)")
        }

        // 4. A leg queued when VeriCopy quits comes back interrupted.
        print("-- relaunch")
        let (pendingJob, project2ID) = await MainActor.run { () -> (TransferJob?, UUID) in
            var project = IngestProject(name: "Second Unit", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            project.startOnAssign = false
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addCamera(label: "B-cam", model: "Sony FX3", prefix: "B", cards: 1)
            coordinator.addProject(project)
            let slot = project.cameras[0].slots[0]
            coordinator.assign(detected(card3, name: "B_CARD"), toSlot: slot.id)
            check(coordinator.context(ofSlot: slot.id)?.slot.legs[0].state == .queued, "leg is queued, not started")
            check(!QueueViewModel.shared.queueActive, "start on assign off leaves the queue alone")
            coordinator.saveNow()
            return (coordinator.liveJob(forLeg: slot.legs[0].id), project.id)
        }
        await MainActor.run {
            let relaunched = ProjectCoordinator(queue: QueueViewModel.shared, storeURL: storeURL)
            relaunched.start()
            let project2 = relaunched.project(project2ID)
            check(project2?.allSlots.first?.legs.first?.state == .interrupted, "queued leg is interrupted after a reload",
                  detail: "\(String(describing: project2?.allSlots.first?.legs.first?.state))")
            check(relaunched.isSafeToFormat(slotID: a002), "A002 is still safe to format after a reload (hash chain re-read)")
            check(!relaunched.isSafeToFormat(slotID: a001), "A001 is still not safe to format after a reload")
            let reloadedA001 = relaunched.context(ofSlot: a001)?.slot
            check(reloadedA001?.legs[1].failures.contains { $0.kind == .hashMismatch } == true,
                  "leg outcomes survive a reload")
            check(reloadedA001?.card?.volumeName == "EOS_DIGITAL", "card assignments survive a reload")
            if let pendingJob { QueueViewModel.shared.cancelJob(pendingJob) }
        }

        // 4b. A001's backups don't match the card because the primary copy changed after it
        //     verified. Retry Failed Files copies the file again from the card, to the backups
        //     and to the primary, replacing what is there without asking.
        print("-- retry A001's mismatched file from the card")
        let a001Path = "DCIM/100CANON/IMG_0001.CR3"
        let cardFolderPath = "Riverwalk Brand Film/2026-12-06/A-cam/A001"
        await MainActor.run {
            check(leg(a001, 1).retryablePaths == [a001Path] && leg(a001, 2).retryablePaths == [a001Path],
                  "a file that doesn't match the card can be retried",
                  detail: "\(leg(a001, 1).retryablePaths) \(leg(a001, 2).retryablePaths)")
            coordinator.retryFailedFiles(slotID: a001)
            let primaryRetry = coordinator.liveJob(forLeg: legIDs[a001]![0])
            check(primaryRetry?.name.hasSuffix("re-copy IMG_0001.CR3") == true,
                  "the primary's copy of the file is copied again too", detail: primaryRetry?.name ?? "nil")
            for index in 0...2 {
                let roots = coordinator.liveJob(forLeg: legIDs[a001]![index])?.sourceRoots.map(\.path) ?? []
                check(roots.count == 1 && roots.allSatisfy { $0.hasPrefix(card1.path) },
                      "leg \(index) copies the file again from the card, not the changed primary copy",
                      detail: "\(roots)")
            }
        }
        let mended = await waitUntil {
            (0...2).allSatisfy { coordinator.liveJob(forLeg: legIDs[a001]![$0]) == nil && !leg(a001, $0).state.isInFlight }
        }
        await MainActor.run {
            check(mended && (0...2).allSatisfy { leg(a001, $0).state == .verified }, "every A001 copy verified again",
                  detail: (0...2).map { "\(leg(a001, $0).state) \(leg(a001, $0).failures.map(\.message))" }.joined(separator: " | "))
            check(leg(a001, 1).hashCheck?.isComplete == true && leg(a001, 2).hashCheck?.isComplete == true,
                  "both backups match the card file for file")
            check(coordinator.isSafeToFormat(slotID: a001), "A001 is safe to format now")
            check(!sawConflict, "the files already on the drives were replaced without asking")
        }
        let cardFile1 = card1.appendingPathComponent(a001Path).path
        for root in [primaryRoot, backup1Root, backup2Root] {
            check(fm.contentsEqual(atPath: cardFile1, andPath: root.appendingPathComponent(cardFolderPath + "/" + a001Path).path),
                  "\(root.lastPathComponent) now holds exactly what the card holds")
        }
        let shasumMended = shasumCheck(manifest1)
        check(shasumMended.ok, "the primary's manifest matches its files again", detail: shasumMended.output)

        // 4c. "Back Up the N Verified Files" backs up only those. A file that failed on the
        //     primary may still sit in its folder (a file that fails verification is left
        //     where it landed); a backup copying the folder would spread it.
        print("-- back up a failed card's verified files")
        let card4 = base.appendingPathComponent("cards/RELEASED")
        write(randomData(1024 * 1024), to: card4.appendingPathComponent("DCIM/100CANON/IMG_0301.CR3"))
        let stuck = card4.appendingPathComponent("DCIM/100CANON/IMG_0302.CR3")
        write(randomData(1024 * 1024), to: stuck)
        chmod(stuck.path, 0o000)
        let (releasedSlot, releasedPrimary, releasedBackup) = await MainActor.run { () -> (UUID, URL, URL) in
            var project = IngestProject(name: "Released Hold", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addDestination(IngestDestination(role: .backup(1), name: "Archive 28TB", rootPath: backup1Root.path))
            project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
            coordinator.addProject(project)
            let camera = project.cameras[0], slot = camera.slots[0]
            coordinator.assign(detected(card4, name: "RELEASED"), toSlot: slot.id)
            return (slot.id, project.cardFolder(on: project.destinations[0], camera: camera, slot: slot),
                    project.cardFolder(on: project.destinations[1], camera: camera, slot: slot))
        }
        @MainActor func releasedLeg(_ index: Int) -> Leg { coordinator.context(ofSlot: releasedSlot)!.slot.legs[index] }
        _ = await waitUntil { releasedLeg(0).state == .verified || releasedLeg(0).state.isFailed }
        let stuckPath = "DCIM/100CANON/IMG_0302.CR3"
        write(Data("not what the card holds".utf8), to: releasedPrimary.appendingPathComponent(stuckPath))
        await MainActor.run {
            check(releasedLeg(0).state == .failed(1) && releasedLeg(1).state == .held,
                  "a primary with a failed file holds its backup", detail: "\(releasedLeg(0).state), \(releasedLeg(1).state)")
            coordinator.releaseHeldBackups(slotID: releasedSlot)
        }
        _ = await waitUntil { releasedLeg(1).state == .verified || releasedLeg(1).state.isFailed }
        await MainActor.run {
            let backupJob = coordinator.latestJob(forLeg: releasedLeg(1).id)
            check(backupJob?.items.map(\.relativePath) == ["DCIM/100CANON/IMG_0301.CR3"],
                  "the released backup copied only the file the primary verified",
                  detail: "\(backupJob?.items.map(\.relativePath) ?? [])")
            check(releasedLeg(1).state == .verified, "and verified it", detail: "\(releasedLeg(1).state)")
            check(!coordinator.isSafeToFormat(slotID: releasedSlot), "the card is still not safe to format")
        }
        check(!fm.fileExists(atPath: releasedBackup.appendingPathComponent(stuckPath).path),
              "the file left behind on the primary was not backed up")

        chmod(stuck.path, 0o644)
        await MainActor.run { coordinator.retryFailedFiles(slotID: releasedSlot) }
        let releasedDone = await waitUntil {
            (0...1).allSatisfy { coordinator.liveJob(forLeg: releasedLeg($0).id) == nil && !releasedLeg($0).state.isInFlight }
                && releasedLeg(0).state != .failed(1)
        }
        await MainActor.run {
            check(releasedDone && releasedLeg(0).state == .verified, "the retry replaced the bad file and verified the primary",
                  detail: "\(releasedLeg(0).state) \(releasedLeg(0).failures.map(\.message))")
            check(releasedLeg(1).state == .verified && releasedLeg(1).hashCheck?.isComplete == true,
                  "the backup was topped up with the fixed file", detail: "\(releasedLeg(1).state)")
            check(coordinator.isSafeToFormat(slotID: releasedSlot), "the card is safe to format now")
            check(!sawConflict, "the retry replaced the file without asking")
        }
        for folder in [releasedPrimary, releasedBackup] {
            check(fm.contentsEqual(atPath: stuck.path, andPath: folder.appendingPathComponent(stuckPath).path),
                  "\(folder.path.contains("Archive") ? "the backup" : "the primary") holds what the card holds")
        }

        // 4d. Copies replace what is in a card's folder, so a folder that holds someone else's
        //     files (another project with the same name and date) is never written to.
        print("-- a card folder that already holds another project's files")
        let card5 = base.appendingPathComponent("cards/SAME_NAMES")
        write(randomData(64 * 1024), to: card5.appendingPathComponent("DCIM/100CANON/IMG_0501.CR3"))
        await MainActor.run {
            let original = coordinator.project(projectID)!
            var project = IngestProject(name: original.name, shootDate: original.shootDate,
                                        algorithm: .sha256, verification: .perFile)
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
            coordinator.addProject(project)
            let slot = project.cameras[0].slots[0]
            coordinator.assign(detected(card5, name: "SAME_NAMES"), toSlot: slot.id)
            let refused = coordinator.context(ofSlot: slot.id)!.slot.legs[0]
            check(refused.state == .failed(0) && refused.note?.contains("already holds files") == true,
                  "the copy is refused, with the reason", detail: "\(refused.state) \(refused.note ?? "")")
            check(coordinator.liveJob(forLeg: refused.id) == nil, "no job was made")
            check(refused.canRequeue, "it can be re-queued once the files are moved")
        }
        check(fm.contentsEqual(atPath: cardFile1, andPath: folder1.appendingPathComponent(a001Path).path)
              && !fm.fileExists(atPath: folder1.appendingPathComponent("DCIM/100CANON/IMG_0501.CR3").path),
              "the other project's A001 folder is untouched")

        // 4e. A card-reading backup that finds files the primary never read (the card had more
        //     on it by then) doesn't pass: the primary copies those files from the card first,
        //     then the backup is checked again, and only then is the card safe to format.
        print("-- a backup that finds files the primary never read")
        let card6 = base.appendingPathComponent("cards/LATE_FILES")
        write(randomData(64 * 1024), to: card6.appendingPathComponent("DCIM/100CANON/IMG_0601.CR3"))
        let lateBackupRoot = drives.appendingPathComponent("Late Backup")
        let (lateSlot, latePrimaryFolder) = await MainActor.run { () -> (UUID, URL) in
            var project = IngestProject(name: "Late Files", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            project.backupSource = .card
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addDestination(IngestDestination(role: .backup(1), name: "Late Backup", rootPath: lateBackupRoot.path))
            project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
            coordinator.addProject(project)
            let camera = project.cameras[0], slot = camera.slots[0]
            coordinator.assign(detected(card6, name: "LATE_FILES"), toSlot: slot.id)
            return (slot.id, project.cardFolder(on: project.destinations[0], camera: camera, slot: slot))
        }
        @MainActor func lateLeg(_ index: Int) -> Leg { coordinator.context(ofSlot: lateSlot)!.slot.legs[index] }
        _ = await waitUntil(20) { lateLeg(0).state == .verified || lateLeg(0).state.isFailed }
        await MainActor.run {
            check(lateLeg(0).state == .verified && lateLeg(1).state == .waitingForDrive,
                  "the primary verified; the backup waits for its drive", detail: "\(lateLeg(0).state), \(lateLeg(1).state)")
        }
        let lateFile = "DCIM/100CANON/IMG_0602.CR3"
        write(randomData(64 * 1024), to: card6.appendingPathComponent(lateFile))
        try! fm.createDirectory(at: lateBackupRoot, withIntermediateDirectories: true)
        await MainActor.run { coordinator.volumesChanged() }
        let lateDone = await waitUntil(30) {
            (0...1).allSatisfy { coordinator.liveJob(forLeg: lateLeg($0).id) == nil && !lateLeg($0).state.isInFlight }
                && lateLeg(1).state != .waitingForDrive
        }
        await MainActor.run {
            check(lateDone && lateLeg(0).state == .verified && lateLeg(0).fileCount == 2,
                  "the primary copied the file it never read", detail: "\(lateLeg(0).state) \(lateLeg(0).fileCount) files")
            check(lateLeg(1).state == .verified && lateLeg(1).hashCheck?.isComplete == true,
                  "then the backup verified against it", detail: "\(lateLeg(1).state) \(lateLeg(1).note ?? "")")
            check(coordinator.isSafeToFormat(slotID: lateSlot), "and the card is safe to format")
        }
        check(fm.contentsEqual(atPath: card6.appendingPathComponent(lateFile).path,
                               andPath: latePrimaryFolder.appendingPathComponent(lateFile).path),
              "the primary holds the late file")

        // 4f. Assigning: a drive a project copies to is never taken as a card, a card already in
        //     a slot isn't put in a second, and a card formatted or shot on again after its slot
        //     copied it is a new card rather than the old slot's.
        print("-- which mounted volume is which slot's card")
        await MainActor.run {
            var project = IngestProject(name: "Assign Guards", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
            coordinator.addProject(project)
            let slotID = project.cameras[0].slots[0].id
            let driveAsCard = DetectedCard(url: primaryRoot, volumeUUID: nil, name: "Working SSD",
                                           totalBytes: 1_000_000_000_000, availableBytes: 900_000_000_000,
                                           topLevelNames: ["DCIM"])
            check(coordinator.isDestination(driveAsCard), "a destination drive is recognised as one")
            check(!coordinator.assign(driveAsCard, toSlot: slotID), "and is refused as a card")
            check(!coordinator.assign(card1Detected, toSlot: slotID), "a card already in a slot isn't assigned to a second")
            check(coordinator.context(ofSlot: slotID)?.slot.card == nil, "the slot is still empty")

            // A folder added by hand, for a card the readers list doesn't show.
            let inDrive = primaryRoot.appendingPathComponent("Riverwalk Brand Film")
            check(coordinator.assignFolder(DetectedCard.chosenFolder(inDrive), toSlot: slotID) != nil,
                  "a folder on a destination drive is refused as a card")
            check(coordinator.assignFolder(DetectedCard.chosenFolder(card1), toSlot: slotID) != nil,
                  "a folder already on a slot isn't added to a second")
            let offloaded = base.appendingPathComponent("offloads/C001")
            write(randomData(256 * 1024), to: offloaded.appendingPathComponent("DCIM/100MSDCF/DSC0001.ARW"))
            let chosen = DetectedCard.chosenFolder(offloaded)
            check(chosen.volumeUUID == nil && chosen.name == "C001" && chosen.topLevelNames == ["DCIM"]
                  && chosen.usedBytes == 256 * 1024,
                  "a chosen folder is named after itself and sized by what is in it",
                  detail: "\(chosen.name) \(chosen.topLevelNames) \(chosen.usedBytes)")
            check(coordinator.assignFolder(chosen, toSlot: slotID) == nil
                  && coordinator.context(ofSlot: slotID)?.slot.card?.mountPath == offloaded.standardizedFileURL.path,
                  "a chosen folder goes on an empty slot")
            check(coordinator.assignFolder(DetectedCard.chosenFolder(base.appendingPathComponent("offloads")), toSlot: slotID) != nil,
                  "but not on one that already has a card")
            coordinator.removeProject(project.id)

            let identity = card1Detected.identity
            func remounted(used: Int64, names: [String]) -> DetectedCard {
                DetectedCard(url: card1, volumeUUID: nil, name: "EOS_DIGITAL", totalBytes: 64_000_000_000,
                             availableBytes: 64_000_000_000 - used, topLevelNames: names)
            }
            check(card1Detected.looksUnchanged(since: identity), "a card mounted again looks unchanged")
            check(remounted(used: identity.usedBytes + 2_000_000, names: identity.topLevelNames).looksUnchanged(since: identity),
                  "a few MB macOS wrote on mount don't count")
            let reshot = remounted(used: 4_000_000_000, names: identity.topLevelNames)
            let formatted = remounted(used: 1_000_000, names: ["DCIM"])
            check(!reshot.looksUnchanged(since: identity) && !formatted.looksUnchanged(since: identity),
                  "a card shot on again, or formatted, doesn't")
            let main = coordinator.project(projectID)!
            check(coordinator.isSafeToFormat(slotID: a001) && coordinator.assignedSlot(for: card1Detected)?.slot.id == a001,
                  "the card A001 copied is still A001's")
            check(coordinator.assignedSlot(for: reshot) == nil && coordinator.assignedSlot(for: formatted) == nil,
                  "the same card after a reshoot is no longer A001's")
            check(coordinator.suggestedSlot(for: reshot, in: main)?.id != a001, "and A001 isn't suggested for it")
        }

        // 5. A card whose folders hold no files: the scan finds nothing. The copy must not sit
        //    in the queue as "Ready" for good: it is taken off, and the leg fails as "No files
        //    found", ready to re-queue once the card has something on it.
        print("-- a card with nothing to copy")
        let emptyCard = base.appendingPathComponent("cards/EMPTY_CARD")
        try! fm.createDirectory(at: emptyCard.appendingPathComponent("PRIVATE/M4ROOT/CLIP"), withIntermediateDirectories: true)
        try! fm.createDirectory(at: emptyCard.appendingPathComponent("AVF_INFO"), withIntermediateDirectories: true)
        let emptySlotID = await MainActor.run { () -> UUID in
            QueueViewModel.shared.alertMessage = nil
            var project = IngestProject(name: "Empty Card", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            project.startOnAssign = false
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addCamera(label: "A-cam", model: "Sony FX3", prefix: "A", cards: 1)
            coordinator.addProject(project)
            let slot = project.cameras[0].slots[0]
            coordinator.assign(detected(emptyCard, name: "EMPTY_CARD"), toSlot: slot.id)
            return slot.id
        }
        @MainActor func emptyLeg() -> Leg { coordinator.context(ofSlot: emptySlotID)!.slot.legs[0] }
        let emptySettled = await waitUntil(10) { emptyLeg().state.isFailed || emptyLeg().state == .verified }
        await MainActor.run {
            let queue = QueueViewModel.shared
            guard let (project, _, slot) = coordinator.context(ofSlot: emptySlotID) else { return }
            let leg = emptyLeg()
            check(emptySettled && leg.state == .failed(0) && leg.nothingToCopy == true,
                  "the leg fails as nothing to copy instead of waiting in the queue", detail: "\(leg.state)")
            check(leg.note?.contains("no files were found on EMPTY_CARD") == true, "its note says so", detail: leg.note ?? "")
            check(leg.canRequeue, "it can be re-queued")
            check(coordinator.liveJob(forLeg: leg.id) == nil && coordinator.latestJob(forLeg: leg.id)?.state == .finished,
                  "its job was taken off the queue")
            check(queue.alertMessage?.contains("no files were found to copy") == true,
                  "an alert says no files were found", detail: queue.alertMessage ?? "no alert")
            let chip = coordinator.chipStatus(project: project, slot: slot, live: LiveLegs())
            check(chip.text == "No files found" && chip.isWarning, "the card chip says No files found, with a warning symbol",
                  detail: chip.text)
            check(!coordinator.isWaitingToStart(slotID: emptySlotID), "Start Copying is not offered")
            coordinator.startCard(slotID: emptySlotID)
            check(!queue.queueActive, "Start Copying does not start an empty run")
        }
        // Footage arrives on the card: Re-queue copies it.
        write(randomData(4096), to: emptyCard.appendingPathComponent("PRIVATE/M4ROOT/CLIP/C0001.MP4"))
        await MainActor.run { coordinator.requeue(legID: emptyLeg().id) }
        let refilled = await waitUntil(20) { emptyLeg().state.isFailed || emptyLeg().state == .verified }
        await MainActor.run {
            check(refilled && emptyLeg().state == .verified && emptyLeg().nothingToCopy == nil,
                  "re-queued once the card has a file, it verifies", detail: "\(emptyLeg().state) \(emptyLeg().note ?? "")")
            check(coordinator.isSafeToFormat(slotID: emptySlotID), "and is safe to format")
        }

        // 5b. A project that doesn't start on assign keeps its cards waiting for Start Copying,
        //     even when another card starts the queue or the queue is already running.
        print("-- cards that wait for Start Copying")
        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }
        let waitCards = (1...2).map { index -> URL in
            let card = base.appendingPathComponent("cards/WAIT_\(index)")
            write(randomData(256 * 1024), to: card.appendingPathComponent("DCIM/100CANON/IMG_070\(index).CR3"))
            return card
        }
        let runCard = base.appendingPathComponent("cards/RUN")
        write(randomData(4 * 1024 * 1024), to: runCard.appendingPathComponent("DCIM/100CANON/IMG_0801.CR3"))
        @MainActor func firstLeg(_ slot: UUID) -> Leg { coordinator.context(ofSlot: slot)!.slot.legs[0] }
        let (waitSlots, runSlot, waitJob1) = await MainActor.run { () -> ([UUID], UUID, TransferJob?) in
            let queue = QueueViewModel.shared
            var waiting = IngestProject(name: "Waits For Start", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            waiting.startOnAssign = false
            waiting.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            waiting.addCamera(label: "A-cam", model: "", prefix: "A", cards: 2)
            coordinator.addProject(waiting)
            var starting = IngestProject(name: "Starts On Assign", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            starting.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            starting.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
            coordinator.addProject(starting)
            let w = waiting.cameras[0].slots.map(\.id)
            let r = starting.cameras[0].slots[0].id

            coordinator.assign(detected(waitCards[0], name: "WAIT_1"), toSlot: w[0])
            check(!queue.queueActive && coordinator.isWaitingToStart(slotID: w[0]),
                  "a card that waits for Start Copying leaves the idle queue alone")
            let job1 = coordinator.liveJob(forLeg: firstLeg(w[0]).id)

            coordinator.assign(detected(runCard, name: "RUN"), toSlot: r)
            check(queue.queueActive, "another project's card starts the queue")
            check(job1.map(queue.isHeldBack) == true && coordinator.isWaitingToStart(slotID: w[0]),
                  "and doesn't take the waiting card along")

            coordinator.assign(detected(waitCards[1], name: "WAIT_2"), toSlot: w[1])
            let job2 = coordinator.liveJob(forLeg: firstLeg(w[1]).id)
            check(job2.map(queue.isHeldBack) == true && coordinator.isWaitingToStart(slotID: w[1]),
                  "a card assigned while the queue runs is held back from the run")

            coordinator.startCard(slotID: w[1])
            check(job2.map(queue.isHeldBack) == false && !coordinator.isWaitingToStart(slotID: w[1]),
                  "Start Copying lets it into the running queue")
            return (w, r, job1)
        }
        let firstRunDone = await waitUntil(30) {
            !QueueViewModel.shared.queueActive
                && [runSlot, waitSlots[1]].allSatisfy { firstLeg($0).state == .verified || firstLeg($0).state.isFailed }
        }
        await MainActor.run {
            check(firstRunDone && firstLeg(runSlot).state == .verified && firstLeg(waitSlots[1]).state == .verified,
                  "the started cards copied", detail: "\(firstLeg(runSlot).state), \(firstLeg(waitSlots[1]).state)")
            check(firstLeg(waitSlots[0]).state == .queued && waitJob1?.state == .draft && waitJob1?.startedAt == nil,
                  "the card nobody started never ran", detail: "\(firstLeg(waitSlots[0]).state)")
            check(coordinator.isWaitingToStart(slotID: waitSlots[0]), "it still offers Start Copying")
            let project = coordinator.project(coordinator.projectID(forJob: waitJob1?.id ?? UUID()))
            let slot = coordinator.context(ofSlot: waitSlots[0])?.slot
            if let project, let slot {
                let chip = coordinator.chipStatus(project: project, slot: slot, live: LiveLegs())
                check(chip.text == "Ready to start", "its chip says Ready to start", detail: chip.text)
            }
            coordinator.startCard(slotID: waitSlots[0])
        }
        let startedLast = await waitUntil(20) { firstLeg(waitSlots[0]).state == .verified || firstLeg(waitSlots[0]).state.isFailed }
        await MainActor.run {
            check(startedLast && firstLeg(waitSlots[0]).state == .verified, "Start Copying copied it",
                  detail: "\(firstLeg(waitSlots[0]).state)")
        }

        // 6. Every camera brand's card layout.
        for (card, drive) in [("ExFAT", "ExFAT"), ("MS-DOS FAT32", "Case-sensitive APFS"), ("UDF", "HFS+")] {
            await runBrandMatrix(coordinator, base: base, cardFormat: card, driveFormat: drive)
        }
        check(!CardDetection.looksLikeCard(["Movies", "Documents", "notes.txt", "Final Export.mov"]),
              "an ordinary drive doesn't look like a card")
        check(!CardDetection.offersAsCard(names: ["Some.app", "Applications"], removable: true, diskImage: true),
              "a mounted app installer isn't offered as a card")
        check(!CardDetection.offersAsCard(names: ["Movies"], removable: false, diskImage: false),
              "an ordinary external drive isn't offered as a card")

        // 7. Files the scan can't read or doesn't see must never end in "safe to format".
        print("-- a card that can't be read completely")
        let partial = base.appendingPathComponent("cards/PARTIAL")
        write(randomData(5000), to: partial.appendingPathComponent("DCIM/100A/A.MP4"))
        write(randomData(5000), to: partial.appendingPathComponent("DCIM/101LOCKED/B.MP4"))
        write(randomData(5000), to: partial.appendingPathComponent("HIDDEN_BY_CAMERA/C.MP4"))
        chflags(partial.appendingPathComponent("HIDDEN_BY_CAMERA").path, UInt32(UF_HIDDEN))
        let lockedFolder = partial.appendingPathComponent("DCIM/101LOCKED").path
        chmod(lockedFolder, 0)
        let partialSlot = await MainActor.run { () -> UUID in
            var project = IngestProject(name: "Partial", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            project.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primaryRoot.path))
            project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
            coordinator.addProject(project)
            let slot = project.cameras[0].slots[0]
            coordinator.assign(detected(partial, name: "PARTIAL"), toSlot: slot.id)
            return slot.id
        }
        @MainActor func partialLeg() -> Leg { coordinator.context(ofSlot: partialSlot)!.slot.legs[0] }
        _ = await waitUntil(20) { partialLeg().state.isFailed || partialLeg().state == .verified }
        await MainActor.run {
            check(partialLeg().state.isFailed, "an unreadable folder fails the card", detail: "\(partialLeg().state)")
            check(!coordinator.isSafeToFormat(slotID: partialSlot), "and it is not safe to format")
            check(partialLeg().failures.contains { $0.relativePath.contains("101LOCKED") }, "the unreadable folder is named")
            check(partialLeg().fileCount == 2, "a folder the camera marked hidden is still copied", detail: "\(partialLeg().fileCount) files")
            check(partialLeg().canRequeue, "the card can be re-queued once it reads")
        }
        chmod(lockedFolder, 0o755)

        // Re-queue copies the whole card again into a folder that already holds what the first
        // attempt copied. Those files are replaced without asking, and the card verifies.
        print("-- re-queue over a partly copied card")
        await MainActor.run { coordinator.requeue(legID: partialLeg().id) }
        let requeued = await waitUntil(20) { partialLeg().state == .verified || partialLeg().state.isFailed }
        await MainActor.run {
            check(requeued && partialLeg().state == .verified, "the re-queued card verified",
                  detail: "\(partialLeg().state) \(partialLeg().failures.map(\.message)) \(partialLeg().note ?? "")")
            check(partialLeg().fileCount == 3, "with all three files", detail: "\(partialLeg().fileCount) files")
            if let (project, camera, slot) = coordinator.context(ofSlot: partialSlot), let primary = project.primary {
                let copied = project.cardFolder(on: primary, camera: camera, slot: slot).appendingPathComponent("DCIM/101LOCKED")
                check(FileManager.default.isWritableFile(atPath: copied.path),
                      "the folder that couldn't be read the first time can be written into on the copy")
            }
            check(coordinator.isSafeToFormat(slotID: partialSlot), "and it is safe to format")
            check(!sawConflict, "the files from the first attempt were replaced without asking")
        }

        // The independent check on the scan itself: hand it a plan with one file missing.
        var plan = SourceScanner.scan(sources: CardDetection.visibleTopLevelEntries(of: partial))
        check(plan.items.count == 3 && CardCensus.problems(root: partial, excluding: [], plan: plan).isEmpty,
              "a complete scan passes the card check")
        plan.items.removeAll { $0.relativePath.hasSuffix("A.MP4") }
        check(CardCensus.problems(root: partial, excluding: [], plan: plan).contains { $0.contains("DCIM/100A/A.MP4") },
              "a file the scan missed is caught")

        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }

        // Projects whose cards would land in the same folders, caught in the project sheet.
        do {
            let ssd = IngestDestination(role: .primary, name: "SSD", rootPath: "/Volumes/SSD", volumeUUID: "UUID-1")
            func dated(_ day: Int) -> Date {
                Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 12))!
            }
            func project(_ name: String, day: Int = 6, folders: [FolderToken] = FolderToken.defaultTemplate,
                         prefix: String = "A", drive: IngestDestination = ssd) -> IngestProject {
                var p = IngestProject(name: name, shootDate: dated(day), algorithm: .sha256, verification: .perFile)
                p.folderTemplate = folders
                p.addDestination(drive)
                p.addCamera(label: "A-cam", model: "", prefix: prefix, cards: 2)
                return p
            }
            check(project("Film").sharedCardFolder(with: project("Film")) != nil, "the same name and date share card folders")
            check(project("Film").sharedCardFolder(with: project("FILM")) != nil,
                  "so do names that differ only in case (Mac drives ignore case)")
            check(project("Film").sharedCardFolder(with: project("Film", day: 7)) == nil, "a different shoot date doesn't")
            check(project("Film").sharedCardFolder(with: project("Film", prefix: "B")) == nil, "nor a different card prefix")
            check(project("Film", folders: [.camera, .card]).sharedCardFolder(with: project("Promo", day: 9, folders: [.camera, .card])) != nil,
                  "without project and date folders, two projects' A-cam cards meet")
            check(project("Film", folders: [.project, .reel]).sharedCardFolder(with: project("Film", folders: [.project, .reel], prefix: "B")) != nil,
                  "reel folders can meet whatever the card prefixes")
            let otherDrive = IngestDestination(role: .primary, name: "SSD", rootPath: "/Volumes/SSD", volumeUUID: "UUID-2")
            check(project("Film").sharedCardFolder(with: project("Film", drive: otherDrive)) == nil,
                  "the same path on a different drive is a different folder")
        }

        // 8. Taking a card off its slot.
        print("-- remove a card from its slot")
        let removable = base.appendingPathComponent("cards/REMOVABLE")
        let removableFile = removable.appendingPathComponent("DCIM/100A/A.MP4")
        write(randomData(200_000), to: removableFile)
        let other = base.appendingPathComponent("cards/OTHER")
        write(randomData(5000), to: other.appendingPathComponent("DCIM/100A/A.MP4"))
        let (removeSlot, secondSlot) = await MainActor.run { () -> (UUID, UUID) in
            var p = IngestProject(name: "Remove", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            p.startOnAssign = false
            p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: primaryRoot.path))
            p.addDestination(IngestDestination(role: .backup(1), name: "B", rootPath: backup1Root.path))
            p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 2)
            coordinator.addProject(p)
            return (p.cameras[0].slots[0].id, p.cameras[0].slots[1].id)
        }
        @MainActor func removeCtx() -> (project: IngestProject, camera: Camera, slot: CardSlot) { coordinator.context(ofSlot: removeSlot)! }
        // Waiting to start: the job is cancelled, and the card can go straight to another slot.
        await MainActor.run {
            let card = detected(removable, name: "REMOVABLE")
            coordinator.assign(card, toSlot: removeSlot)
            let job = coordinator.liveJob(forLeg: removeCtx().slot.legs[0].id)
            check(coordinator.hasUnfinishedCopies(slotID: removeSlot), "the card has an unfinished copy")
            coordinator.removeCard(fromSlot: removeSlot)
            check(removeCtx().slot.isUnused, "the slot is empty again")
            check(removeCtx().camera.signature == nil, "the camera forgets the removed card's look")
            check(job?.state == .finished && job?.summary?.cancelled == true, "its waiting job is cancelled")
            check(job.map { coordinator.slotID(forJob: $0.id) == nil } == true, "and no longer belongs to the slot")
            check(coordinator.assign(card, toSlot: secondSlot), "the card can be assigned to another slot")
            coordinator.removeCard(fromSlot: secondSlot)
            // Copied, verified, backed up, then removed.
            coordinator.assign(card, toSlot: removeSlot)
            coordinator.startCard(slotID: removeSlot)
        }
        check(await waitUntil(30) { coordinator.isSafeToFormat(slotID: removeSlot) }, "the card copies and verifies")
        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }
        let landed = await MainActor.run { () -> URL in
            let c = removeCtx()
            let oldJob = coordinator.latestJob(forLeg: c.slot.legs[0].id)
            coordinator.removeCard(fromSlot: removeSlot)
            check(!coordinator.isSafeToFormat(slotID: removeSlot), "a removed card is not called safe to format")
            check(coordinator.checksums(forLeg: removeCtx().slot.legs[0].id) == nil, "its checksums don't carry over")
            check(oldJob?.replacesExisting == false, "its finished job asks before replacing files if run again")
            return c.project.cardFolder(on: c.project.primary!, camera: c.camera, slot: c.slot).appendingPathComponent("DCIM/100A/A.MP4")
        }
        let original = try! Data(contentsOf: removableFile)
        check((try? Data(contentsOf: landed)) == original, "copied files stay on the drive")
        check(fm.fileExists(atPath: removableFile.path), "the card's files are untouched")
        // A different card there must not replace them.
        await MainActor.run {
            coordinator.assign(detected(other, name: "OTHER"), toSlot: removeSlot)
            coordinator.startCard(slotID: removeSlot)
            check(removeCtx().slot.legs[0].state.isFailed, "a different card in that slot is refused the folder")
            coordinator.removeCard(fromSlot: removeSlot)
        }
        check((try? Data(contentsOf: landed)) == original, "and replaces nothing")
        // The same card put straight back carries on, even after a save and reload.
        await MainActor.run {
            try? fm.removeItem(at: landed.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
            for destination in removeCtx().project.backups {
                try? fm.removeItem(at: removeCtx().project.cardFolder(on: destination, camera: removeCtx().camera, slot: removeCtx().slot))
            }
            let card = detected(removable, name: "REMOVABLE")
            coordinator.assign(card, toSlot: removeSlot)
            coordinator.startCard(slotID: removeSlot)
        }
        _ = await waitUntil(30) { coordinator.isSafeToFormat(slotID: removeSlot) }
        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }
        await MainActor.run {
            coordinator.removeCard(fromSlot: removeSlot)
            coordinator.saveNow()
            let saved = ProjectStore(url: storeURL).load().flatMap(\.allSlots).first { $0.id == removeSlot }
            check(saved?.card == nil && saved?.removedCard?.folders.count == 2, "the removal is saved")
            coordinator.assign(detected(removable, name: "REMOVABLE"), toSlot: removeSlot)
            coordinator.startCard(slotID: removeSlot)
        }
        check(await waitUntil(30) { coordinator.isSafeToFormat(slotID: removeSlot) }, "the same card put back copies again")
        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }
        // Removed while it is copying.
        write(randomData(150_000_000), to: removable.appendingPathComponent("DCIM/100A/BIG.MP4"))
        await MainActor.run {
            coordinator.removeCard(fromSlot: removeSlot)
            coordinator.assign(detected(removable, name: "REMOVABLE"), toSlot: secondSlot)
            coordinator.startCard(slotID: secondSlot)
        }
        let wasCopying = await waitUntil(20) { QueueViewModel.shared.currentJob?.isActive == true }
        let running = await MainActor.run { () -> TransferJob? in
            let job = QueueViewModel.shared.currentJob
            coordinator.removeCard(fromSlot: secondSlot)
            return job
        }
        check(wasCopying, "a copy is running")
        check(await waitUntil(20) { !QueueViewModel.shared.queueActive }, "removing the card stops the running copy")
        await MainActor.run {
            check(running?.summary?.cancelled == true, "the running job ends as cancelled")
            check(coordinator.context(ofSlot: secondSlot)?.slot.isUnused == true, "and leaves the slot empty")
            check(running?.replacesExisting == false, "and asks before replacing files if run again")
        }

        // Slots that can be removed when the card count goes down in Project Settings.
        do {
            var p = IngestProject(name: "Count", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: "/tmp"))
            p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 4)
            check(p.cameras[0].slotsInUse == 0, "an untouched camera has no slots in use")
            p.cameras[0].slots[1].card = CardIdentity(volumeName: "X", mountPath: "/Volumes/X", usedBytes: 1,
                                                      totalBytes: 2, topLevelNames: ["DCIM"])
            check(p.cameras[0].slotsInUse == 2, "slots up to the last assigned card stay (A001, A002)")
            p.cameras[0].slots[2].legs[0].state = .interrupted
            check(p.cameras[0].slotsInUse == 3, "a slot whose copy started stays too")
        }

        // Settings ▸ Cameras: defaults round-trip, and a fresh install gets A, B, C and Drone.
        do {
            let suite = "vericopy.ingest-test.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            let starters = DefaultCamera.load(from: defaults)
            check(starters.map(\.label) == ["A-cam", "B-cam", "C-cam", "Drone"], "starter cameras are A, B, C and Drone")
            check(starters.filter(\.isIncluded).map(\.label) == ["A-cam"], "only A-cam is in new projects by default")
            check(starters.allSatisfy { $0.model.isEmpty }, "no camera model is filled in by default")
            var mine = starters
            mine[1].model = "Sony FX6"
            mine[1].isIncluded = true
            DefaultCamera.save(mine, to: defaults)
            check(DefaultCamera.load(from: defaults) == mine, "default cameras survive a save and load")
            defaults.removePersistentDomain(forName: suite)
        }

        // Which volumes can be cards, from the flags macOS reports.
        check(CardDetection.isCardVolume(removable: true, ejectable: true, isInternal: true, local: true),
              "a card in the Mac's built-in SD slot (internal but removable) counts")
        check(CardDetection.isCardVolume(removable: true, ejectable: true, isInternal: false, local: true),
              "a card in a USB reader counts")
        check(CardDetection.isCardVolume(removable: false, ejectable: true, isInternal: false, local: true),
              "an ejectable external disk counts")
        check(!CardDetection.isCardVolume(removable: false, ejectable: false, isInternal: true, local: true),
              "the internal SSD never counts")
        check(!CardDetection.isCardVolume(removable: true, ejectable: true, isInternal: false, local: false),
              "a network volume never counts")

        // 8. Relaunch: a backup that copies the primary copy and was waiting for the primary
        //    drive keeps waiting, even with its own drive plugged in: there is nothing to copy
        //    from yet. With both drives here, it comes back interrupted, ready to re-queue.
        print("-- relaunch with a backup waiting for the primary drive")
        _ = await waitUntil(10) { !QueueViewModel.shared.queueActive }
        let (awayID, presentID) = await MainActor.run { () -> (UUID, UUID) in
            func parked(_ name: String, primaryPath: String) -> IngestProject {
                var p = IngestProject(name: name, shootDate: Date(), algorithm: .sha256, verification: .perFile)
                p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: primaryPath))
                p.addDestination(IngestDestination(role: .backup(1), name: "Archive 28TB", rootPath: backup1Root.path))
                p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
                p.cameras[0].slots[0].card = CardIdentity(volumeName: "PARKED", mountPath: "/Volumes/PARKED-not-here",
                                                          usedBytes: 1, totalBytes: 2, topLevelNames: ["DCIM"])
                p.cameras[0].slots[0].legs[0].state = .verified
                p.cameras[0].slots[0].legs[1].state = .waitingForDrive
                return p
            }
            let away = parked("Primary Away", primaryPath: drives.appendingPathComponent("Unplugged SSD").path)
            let present = parked("Primary Here", primaryPath: primaryRoot.path)
            coordinator.addProject(away)
            coordinator.addProject(present)
            coordinator.saveNow()
            return (away.id, present.id)
        }
        await MainActor.run {
            let relaunched = ProjectCoordinator(queue: QueueViewModel.shared, storeURL: storeURL)
            relaunched.start()
            let awayBackup = relaunched.project(awayID)?.allSlots.first?.legs[1]
            let presentBackup = relaunched.project(presentID)?.allSlots.first?.legs[1]
            check(awayBackup?.state == .waitingForDrive, "a backup waiting for the primary drive still waits",
                  detail: "\(String(describing: awayBackup?.state))")
            check(presentBackup?.state == .interrupted, "with the primary drive here, it is interrupted",
                  detail: "\(String(describing: presentBackup?.state))")
            coordinator.removeProject(awayID)
            coordinator.removeProject(presentID)
        }

        // Removing a project removes the checksum lists VeriCopy kept for its copies. The
        // manifests beside the copies are the user's, and stay.
        print("-- remove a project")
        await MainActor.run {
            guard let (project, _, slot) = coordinator.context(ofSlot: lateSlot) else {
                check(false, "the Late Files project is still there")
                return
            }
            let hashDirectory = coordinator.store.hashDirectory
            func kept() -> [String] {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: hashDirectory.path)) ?? []
                return names.filter { name in slot.legs.contains { name.hasPrefix($0.id.uuidString) } }
            }
            let manifests = slot.legs.compactMap(\.manifestPath)
            check(kept().count == slot.legs.count, "each copy has a private checksum list", detail: "\(kept())")
            coordinator.removeProject(project.id)
            check(kept().isEmpty, "they go with the project", detail: "\(kept())")
            check(!manifests.isEmpty && manifests.allSatisfy { FileManager.default.fileExists(atPath: $0) },
                  "the manifests beside the copies stay", detail: "\(manifests)")
        }

        await checkCardsFirst(base: base.appendingPathComponent("cards-first"))
        await checkConcurrency(base: base.appendingPathComponent("concurrency"))
        await checkCardReread(base: base.appendingPathComponent("reread"))
        await checkReports(base: base.appendingPathComponent("reports"))
        await checkShootingDays(base: base.appendingPathComponent("days"))
        checkReelNames()
        await checkReelFolders(base: base.appendingPathComponent("reels"))
        await checkResume(base: base.appendingPathComponent("resume"))
        await checkASCMHL(base: base.appendingPathComponent("mhl"))

        await MainActor.run {
            check(!sawConflict, "no project copy ever asked about a file already on a drive")
        }
        print(failures == 0 ? "== ALL PASSED ==" : "== \(failures) FAILURE(S) ==")
        removeTestFolder(base)
        exit(failures == 0 ? 0 : 1)
    }
}

// MARK: - Copy cards before backups

extension IngestTest {
    /// A card's copy to the primary goes ahead of backups that are waiting. Each case uses its
    /// own queue and project: card 1 copies, then an ordinary job stops at a question about a
    /// file already there, which holds card 1's two backups in line while card 2 is assigned.
    static func checkCardsFirst(base: URL) async {
        print("-- copy cards before backups")
        await MainActor.run { checkPlacement() }
        await checkCardOrder("on by default", base: base.appendingPathComponent("on"),
                             expected: ["A002 → P", "A001 → B1", "A001 → B2", "A002 → B1", "A002 → B2"])
        await checkCardOrder("off: first in, first out", base: base.appendingPathComponent("off"), cardsFirst: false,
                             expected: ["A001 → B1", "A001 → B2", "A002 → P", "A002 → B1", "A002 → B2"])
        await checkCardOrder("a Classic job in between", base: base.appendingPathComponent("classic"), classicJob: true,
                             expected: ["A001 → B1", "A001 → B2", "Classic", "A002 → P", "A002 → B1", "A002 → B2"])
        await checkCardOrder("a card moved to the end by hand", base: base.appendingPathComponent("moved"), moveByHand: true,
                             expected: ["A001 → B1", "A001 → B2", "A002 → P", "A003 → P",
                                        "A002 → B1", "A002 → B2", "A003 → B1", "A003 → B2"])

        var old = IngestProject(name: "Old", shootDate: Date(), algorithm: .sha256, verification: .perFile)
        check(old.copiesCardsFirst, "a project saved before the setting existed copies cards first")
        old.copyCardsFirst = false
        let saved = try? JSONDecoder().decode(IngestProject.self, from: JSONEncoder().encode(old))
        check(saved?.copiesCardsFirst == false, "turning it off is saved")
    }

    /// The placing rule alone, on jobs that never run. Names starting "b" are backups.
    @MainActor private static func checkPlacement() {
        func order(_ names: [String], place name: String) -> [String] {
            let queue = QueueViewModel()
            queue.jobs = []
            for name in names {
                let job = queue.newJob(select: false)
                job.persistsSettings = false
                job.name = name
                guard name != "blank" else { continue }
                job.destination = URL(fileURLWithPath: "/tmp")
                job.items = [FileItem(sourceURL: URL(fileURLWithPath: "/x"), relativePath: "x", size: 1, isSymlink: false)]
                if name.hasPrefix("done") { job.state = .finished }
            }
            queue.placeQueuedJob(queue.jobs.first { $0.name == name }!) { $0.name.hasPrefix("b") }
            return queue.jobs.map(\.name)
        }
        check(order(["b1", "classic", "b2", "card"], place: "card") == ["b1", "classic", "card", "b2"],
              "a card passes the backups below a Classic job, but not the Classic job")
        check(order(["b1", "cardA", "cardB"], place: "cardB") == ["b1", "cardA", "cardB"],
              "a card never passes an earlier card")
        check(order(["b1", "blank", "card"], place: "card") == ["card", "b1", "blank"],
              "an empty job doesn't hold a card back")
        check(order(["b1", "done", "b2", "card"], place: "card") == ["b1", "done", "card", "b2"],
              "a card never goes above a job that has started")
    }

    private static func checkCardOrder(_ name: String, base: URL, cardsFirst: Bool? = nil, classicJob: Bool = false,
                                       moveByHand: Bool = false, expected: [String]) async {
        let cards = (1...3).map { base.appendingPathComponent("cards/CARD_\($0)") }
        for card in cards { write(randomData(64 * 1024), to: card.appendingPathComponent("DCIM/IMG.CR3")) }
        for drive in ["P", "B1", "B2", "gate", "classic"] {
            try! FileManager.default.createDirectory(at: base.appendingPathComponent(drive), withIntermediateDirectories: true)
        }
        let file = base.appendingPathComponent("ordinary.txt")
        write(Data("new".utf8), to: file)
        write(Data("already here".utf8), to: base.appendingPathComponent("gate/ordinary.txt"))

        let (queue, coordinator, slots) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator, [CardSlot]) in
            let queue = QueueViewModel()
            let coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("projects.json"))
            coordinator.start()
            var project = IngestProject(name: "Order", shootDate: Date(), algorithm: .xxh64, verification: .perFile)
            project.copyCardsFirst = cardsFirst
            for (index, drive) in ["P", "B1", "B2"].enumerated() {
                project.addDestination(IngestDestination(role: index == 0 ? .primary : .backup(index), name: drive,
                                                         rootPath: base.appendingPathComponent(drive).path))
            }
            project.addCamera(label: "A-cam", model: "", prefix: "A", cards: 3)
            coordinator.addProject(project)
            coordinator.assign(detected(cards[0], name: "CARD_1"), toSlot: project.allSlots[0].id)
            ordinaryJob("Gate", file: file, to: base.appendingPathComponent("gate"), in: queue)
            return (queue, coordinator, project.allSlots)
        }
        @MainActor func waiting() -> [TransferJob] { queue.jobs.filter { $0.isReady } }
        let held = await waitUntil(20) { queue.conflict != nil && waiting().count == 2 }
        check(held, "\(name): card 1 copied, and its two backups are waiting")
        guard held else { return }

        await MainActor.run {
            if classicJob { ordinaryJob("Classic", file: file, to: base.appendingPathComponent("classic"), in: queue) }
            coordinator.assign(detected(cards[1], name: "CARD_2"), toSlot: slots[1].id)
            if moveByHand {
                let index = queue.jobs.firstIndex { $0.name.contains("A002") }!
                check(index < queue.jobs.firstIndex { $0.name.contains("→ B1") }!, "\(name): it was placed first")
                queue.moveQueuedJobs(fromOffsets: IndexSet(integer: index), toOffset: queue.jobs.count)
                coordinator.assign(detected(cards[2], name: "CARD_3"), toSlot: slots[2].id)
            }
        }
        // Every job scanned, so only their order in the list decides which runs first.
        _ = await waitUntil(20) { queue.jobs.allSatisfy { $0.scansInFlight == 0 } }
        let before = await MainActor.run { Set(queue.jobs.filter { $0.startedAt != nil }.map(\.id)) }
        await MainActor.run { queue.answerConflict(.skip, applyToAll: true) }
        let finished = await waitUntil(30) { !queue.queueActive }
        await MainActor.run {
            let ran = queue.jobs.filter { $0.startedAt != nil && !before.contains($0.id) }
                .sorted { $0.startedAt! < $1.startedAt! }
                .map { $0.name.replacingOccurrences(of: "Order · ", with: "") }
            check(finished && ran == expected, "\(name): jobs ran in the right order", detail: "\(ran)")
            let safe = slots.filter { coordinator.isSafeToFormat(slotID: $0.id) }.count
            check(safe == (moveByHand ? 3 : 2), "\(name): every card is safe to format")
        }
    }

    @MainActor private static func ordinaryJob(_ name: String, file: URL, to folder: URL, in queue: QueueViewModel) {
        let job = queue.newJob(select: false)
        job.persistsSettings = false
        job.name = name
        job.destination = folder
        job.addSources([file])
    }
}

// MARK: - Reel names

extension IngestTest {
    static func checkReelNames() {
        print("-- reel names")
        func reel(_ names: [String], _ volume: String = "Untitled") -> String? {
            CardDetection.reelName(topLevelNames: names, volumeName: volume)
        }
        let named: [(String, [String], String, String)] = [
            ("ARRI ALEXA Mini", ["A001R2AB"], "Untitled", "A001R2AB"),
            ("ARRI, read in lowercase", ["b004r1xy"], "Untitled", "B004R1XY"),
            ("ARRI ALEXA 35", ["A_0001_12NR"], "A_0001_12NR", "A_0001_12NR"),
            ("ARRI, from the volume name", ["SETUPS"], "A001R2AB", "A001R2AB"),
            ("RED", ["A001_1208AB.RDM", "digital_magazine.bin"], "A001_1208AB", "A001_1208AB"),
            ("Blackmagic, several clips", ["A001_08151230_C001.braw", "A001_08151230_C001.sidecar", "A001_08151245_C002.braw"], "BMD", "A001"),
            ("Blackmagic ProRes", ["B012_12080930_C001.mov"], "Untitled", "B012"),
            ("Kinefinity", ["KINE-A001-C001-261208", "KINE-A001-C002-261208"], "KINEMAG", "A001"),
        ]
        for (brand, names, volume, expected) in named {
            check(reel(names, volume) == expected, "\(brand) is reel \(expected)", detail: reel(names, volume) ?? "nil")
        }
        let unsure: [(String, [String], String)] = [
            ("a DCIM card", ["DCIM", "MISC"], "EOS_DIGITAL"),
            ("a DCIM card named like a reel", ["DCIM"], "A001R2AB"),
            ("a folder called A001_backup", ["A001_backup"], "Untitled"),
            ("a folder called A001", ["A001"], "A001"),
            ("two ARRI reels on one card", ["A001R2AB", "A002R2AB"], "Untitled"),
            ("two Blackmagic reels on one card", ["A001_08151230_C001.braw", "A002_08151230_C001.braw"], "Untitled"),
            ("a volume name that disagrees", ["A001R2AB"], "B001R2AB"),
            ("an ARRI clip rather than a reel", ["A001C001_261208_R1AB"], "Untitled"),
            ("a RED clip rather than a magazine", ["A001_C001_1208AB.RDC"], "Untitled"),
            ("a name with something after it", ["A001R2AB copy", "A001R2ABC"], "Untitled"),
            ("a Sony card", ["PRIVATE", "XDROOT"], "Untitled"),
            ("BMPCC CinemaDNG", ["BMPCC_1_2026-12-08_C0000"], "BMPCC"),
            ("an empty card", [], "Untitled"),
        ]
        for (what, names, volume) in unsure {
            check(reel(names, volume) == nil, "no reel name from \(what)", detail: reel(names, volume) ?? "")
        }
        check(CardDetection.reelCameraLetter(topLevelNames: ["KINE-B001-C001-261208"], volumeName: "") == nil,
              "a Kinefinity reel doesn't say which camera shot it")
        check(FolderToken.defaultTemplate == [.project, .date, .camera, .card], "the default folders are unchanged")
    }

    @MainActor private static func reelProject(_ name: String, drive: URL, backup: URL? = nil,
                                               template: [FolderToken] = [.project, .camera, .reel]) -> IngestProject {
        var p = IngestProject(name: name, shootDate: Date(), algorithm: .xxh64, verification: .perFile)
        p.folderTemplate = template
        p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: drive.path))
        if let backup { p.addDestination(IngestDestination(role: .backup(1), name: "B", rootPath: backup.path)) }
        p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 4)
        p.addCamera(label: "B-cam", model: "", prefix: "b", cards: 1)
        return p
    }

    static func checkReelFolders(base: URL) async {
        print("-- folders named after the reel")
        let fm = FileManager.default
        let drive = base.appendingPathComponent("P"), backup = base.appendingPathComponent("B")
        for folder in [drive, backup] { try! fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        func card(_ name: String, _ file: String) -> DetectedCard {
            let root = base.appendingPathComponent("cards/\(name)")
            write(randomData(20_000), to: root.appendingPathComponent(file))
            return detected(root, name: name)
        }
        let arri = card("ONE", "A001R2AB/A001C001_261208_R2AB.mov")
        let plain = card("TWO", "DCIM/100CANON/IMG.CR3")
        // Two Blackmagic cards nobody advanced the reel on.
        let first = card("THREE", "A001_08151230_C001.braw"), second = card("FOUR", "A001_08151230_C002.braw")
        let store = base.appendingPathComponent("projects.json")

        let (queue, coordinator, project) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator, IngestProject) in
            let queue = QueueViewModel()
            let coordinator = ProjectCoordinator(queue: queue, storeURL: store)
            coordinator.start()
            let project = reelProject("Reels", drive: drive, backup: backup)
            coordinator.addProject(project)
            for (slot, card) in zip(project.cameras[0].slots, [arri, plain, first, second]) {
                coordinator.assign(card, toSlot: slot.id)
            }
            return (queue, coordinator, project)
        }
        let slots = project.cameras[0].slots
        let done = await waitUntil(30) { !queue.queueActive && slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0.id) } }
        check(done, "every card is copied and safe to format")
        for root in [drive, backup] {
            let acam = root.appendingPathComponent("Reels/A-cam")
            let found = ((try? fm.contentsOfDirectory(atPath: acam.path)) ?? []).sorted()
            check(found == ["A001", "A001-A004", "A001R2AB", "A002"],
                  "\(root.lastPathComponent): reel folders, the slot where there is no reel, and no two cards in one",
                  detail: "\(found)")
            check(fm.fileExists(atPath: acam.appendingPathComponent("A001R2AB/A001R2AB/A001C001_261208_R2AB.mov").path),
                  "\(root.lastPathComponent): the card's files are inside, as the camera wrote them")
        }
        await MainActor.run {
            let slot = coordinator.context(ofSlot: slots[0].id)!.slot
            check(slot.card?.reelName == "A001R2AB", "the reel name is kept with the card")
            @MainActor func folders(_ coordinator: ProjectCoordinator) -> [String] {
                let p = coordinator.project(project.id)!
                return p.cameras[0].slots.map { p.cardFolder(on: p.primary!, camera: p.cameras[0], slot: $0).path }
            }
            let before = folders(coordinator)
            coordinator.saveNow()
            let again = ProjectCoordinator(queue: QueueViewModel(), storeURL: store)
            again.start()
            check(folders(again) == before, "folders stay the same after a relaunch")
            // Off its slot and back on again: its folder is still its own.
            coordinator.removeCard(fromSlot: slots[0].id)
            coordinator.assign(arri, toSlot: slots[0].id)
            check(coordinator.context(ofSlot: slots[0].id)!.slot.legs[0].state == .queued && folders(coordinator) == before,
                  "a card put back in its slot gets its folder back")
        }
        _ = await waitUntil(20) { !queue.queueActive }

        // The template can hold both: the slot's folder, with the reel's inside it.
        await MainActor.run {
            var both = reelProject("Both", drive: drive, template: [.card, .reel])
            both.cameras[0].slots[0].card = arri.identity
            both.cameras[0].slots[0].reelFolder = "A001R2AB"
            check(both.folderComponents(camera: both.cameras[0], slot: both.cameras[0].slots[0]) == ["A001", "A001R2AB"],
                  "Card and Reel together")
        }

        print("-- a card in the wrong camera's slot")
        await MainActor.run {
            let project = reelProject("Mismatch", drive: drive, template: FolderToken.defaultTemplate)
            coordinator.addProject(project)
            func arriCard(_ reel: String) -> DetectedCard {
                DetectedCard(url: URL(fileURLWithPath: "/Volumes/\(reel)"), volumeUUID: reel, name: reel,
                             totalBytes: nil, availableBytes: nil, topLevelNames: [reel])
            }
            let wrong = coordinator.cameraMismatch(for: arriCard("B004R1XY"), in: project)
            check(wrong?.message == "This card's reel is B004R1XY, but A001 is an A-cam slot.", "a B-cam reel is flagged",
                  detail: wrong?.message ?? "nil")
            let bSlot = project.cameras[1].slots[0]
            check(wrong?.betterSlot?.id == bSlot.id && coordinator.offeredSlot(for: arriCard("B004R1XY"), in: project)?.id == bSlot.id,
                  "and B-cam's empty slot is offered first")
            check(project.allSlots.allSatisfy { $0.card == nil }, "but nothing is assigned")
            check(coordinator.cameraMismatch(for: arriCard("A004R1XY"), in: project) == nil, "an A-cam reel is not flagged")
            check(coordinator.cameraMismatch(for: plain, in: project) == nil, "nor a card with no reel name")
            let other = coordinator.cameraMismatch(for: arriCard("C001R1XY"), in: project)
            check(other != nil && other?.betterSlot == nil
                  && coordinator.offeredSlot(for: arriCard("C001R1XY"), in: project)?.id == project.allSlots[0].id,
                  "a reel from a camera the project doesn't have is flagged, with the usual slot offered")

            var assigned = project.cameras[0].slots[0]
            assigned.card = arriCard("B004R1XY").identity
            check(coordinator.cameraMismatch(of: assigned, in: project) != nil, "a card already in the wrong slot is flagged too")
            check(ProjectCoordinator.CameraMismatch.article("B-cam") == "a"
                  && ProjectCoordinator.CameraMismatch.article("Drone") == "a"
                  && ProjectCoordinator.CameraMismatch.article("Action") == "an", "the sentence reads right")
        }

        print("-- a project saved before reel names")
        await MainActor.run {
            var old = reelProject("Old", drive: drive, template: FolderToken.defaultTemplate)
            old.cameras[0].slots[0].card = arri.identity
            let path = old.cardFolder(on: old.primary!, camera: old.cameras[0], slot: old.cameras[0].slots[0]).path
            let url = base.appendingPathComponent("old/projects.json")
            try! ProjectStore(url: url).save([old])
            // As an older build wrote it: the new fields missing altogether.
            let text = try! String(contentsOf: url, encoding: .utf8)
            let lines = text.split(separator: "\n").filter { !$0.contains("\"reelName\"") && !$0.contains("\"reelFolder\"") }
            var older = lines.joined(separator: "\n")
            for end in ["}", "]"] {
                older = older.replacingOccurrences(of: ",(\\s*)\\\(end)", with: "$1\(end)", options: .regularExpression)
            }
            check(older.count < text.count, "(the new field was there to take out)")
            try! older.write(to: url, atomically: true, encoding: .utf8)
            let loaded = ProjectStore(url: url).load().first
            check(loaded?.cameras[0].slots[0].card?.volumeName == "ONE" && loaded?.cameras[0].slots[0].card?.reelName == nil,
                  "it loads")
            check(loaded.map { $0.cardFolder(on: $0.primary!, camera: $0.cameras[0], slot: $0.cameras[0].slots[0]).path } == path,
                  "and keeps its folders")
        }
    }
}

// MARK: - Shooting days

extension IngestTest {
    static func checkShootingDays(base: URL) async {
        print("-- shooting days")
        let fm = FileManager.default
        let drive = base.appendingPathComponent("P")
        try! fm.createDirectory(at: drive, withIntermediateDirectories: true)
        @Sendable func card(_ name: String) -> DetectedCard {
            let root = base.appendingPathComponent("cards/\(name)")
            write(randomData(20_000), to: root.appendingPathComponent("DCIM/100A/\(name).MP4"))
            return detected(root, name: name)
        }
        @Sendable func dated(_ day: Int) -> Date {
            Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 12))!
        }
        let store = base.appendingPathComponent("projects.json")

        // A project saved before shooting days: one date, cards with no day.
        await MainActor.run {
            var old = IngestProject(name: "Old", shootDate: dated(6), algorithm: .xxh64, verification: .perFile)
            old.folderTemplate = [.project, .date, .camera, .card]
            old.addDestination(IngestDestination(role: .primary, name: "P", rootPath: drive.path))
            old.addCamera(label: "A-cam", model: "", prefix: "A", cards: 2)
            old.cameras[0].slots[0].card = card("OLD").identity
            old.cameras[0].slots[0].legs[0].state = .verified
            let path = old.cardFolder(on: old.primary!, camera: old.cameras[0], slot: old.cameras[0].slots[0]).path
            let url = base.appendingPathComponent("old/projects.json")
            try! ProjectStore(url: url).save([old])
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            check(!text.contains("shootingDays") && !text.contains("dayID") && !text.contains("currentDayID"),
                  "(a one-day project saves just as an older build wrote it)")
            guard var loaded = ProjectStore(url: url).load().first else { return check(false, "an old project loads") }
            check(loaded.days.count == 1 && loaded.days[0].label == "Day 01" && loaded.days[0].date == dated(6)
                    && loaded.days.map(\.id) == ProjectStore(url: url).load().first?.days.map(\.id),
                  "an old project loads as one day, the same one every time")
            func path0(_ p: IngestProject) -> String { p.cardFolder(on: p.primary!, camera: p.cameras[0], slot: p.cameras[0].slots[0]).path }
            check(path0(loaded) == path, "and keeps its paths")
            loaded.addDay()
            check(path0(loaded) == path && loaded.day(of: loaded.cameras[0].slots[0]).label == "Day 01",
                  "a new day doesn't move the first day's card")
            check(loaded.shootDate == dated(6), "the shoot date an older build reads is still the first day's")
            check(!loaded.updateDay(loaded.days[0].id, date: dated(9), label: "X"), "a day with a card on it can't be re-dated")
            loaded.addDay()
            check(loaded.days.count == 3 && loaded.currentDay.label == "Day 03", "(a third day, empty)")
            check(!loaded.canRemoveDay(loaded.days[0].id) && !loaded.canRemoveDay(loaded.days[1].id),
                  "a day with a card on it, or one before the last, can't be removed")
            check(loaded.removeDay(loaded.days[2].id) && loaded.days.map(\.label) == ["Day 01", "Day 02"]
                    && loaded.currentDay.label == "Day 02",
                  "an empty last day can, and the day before it becomes current")
            check(path0(loaded) == path, "the first day's card keeps its folder")
            check(loaded.removeDay(loaded.days[1].id) && loaded.days.count == 1 && !loaded.canRemoveDay(loaded.days[0].id),
                  "back to one day, which can't be removed")
        }

        // Cards on two days, copied for real.
        let (queue, coordinator, projectID) = await MainActor.run { () -> (QueueViewModel, ProjectCoordinator, UUID) in
            let queue = QueueViewModel()
            let coordinator = ProjectCoordinator(queue: queue, storeURL: store)
            coordinator.start()
            var p = IngestProject(name: "Days", shootDate: dated(6), algorithm: .xxh64, verification: .perFile)
            p.folderTemplate = [.project, .date, .day, .camera, .card]
            p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: drive.path))
            p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 2)
            coordinator.addProject(p)
            coordinator.assign(card("ONE"), toSlot: p.cameras[0].slots[0].id)
            coordinator.assign(card("TWO"), toSlot: p.cameras[0].slots[1].id)
            return (queue, coordinator, p.id)
        }
        _ = await waitUntil(30) { !queue.queueActive }
        let day2Slot = await MainActor.run { () -> UUID? in
            coordinator.addDay(toProject: projectID)
            let p = coordinator.project(projectID)!
            check(p.days.map(\.label) == ["Day 01", "Day 02"] && p.currentDay.date == dated(7),
                  "New Day adds Day 02, the next date, and makes it current")
            check(p.cameras[0].slots.map(\.label) == ["A001", "A002", "A003"],
                  "card numbers carry on: day 2's first card is A003")
            guard let slot = p.cameras[0].slots.last else { return nil }
            coordinator.assign(card("THREE"), toSlot: slot.id)
            return slot.id
        }
        _ = await waitUntil(30) { !queue.queueActive }
        await MainActor.run {
            let p = coordinator.project(projectID)!
            let folders = p.cameras[0].slots.map {
                p.cardFolder(on: p.primary!, camera: p.cameras[0], slot: $0).path.replacingOccurrences(of: drive.path + "/", with: "")
            }
            check(folders == ["Days/2026-12-06/Day 01/A-cam/A001", "Days/2026-12-06/Day 01/A-cam/A002",
                              "Days/2026-12-07/Day 02/A-cam/A003"],
                  "each card lands under its own day's date and label", detail: "\(folders)")
            check(p.cameras[0].slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0.id) }
                    && folders.allSatisfy { FileManager.default.fileExists(atPath: drive.appendingPathComponent($0).path) },
                  "and is copied there")
            // Day 1 can be made current again; its cards stay where they are.
            coordinator.setCurrentDay(p.days[0].id, inProject: projectID)
            let back = coordinator.project(projectID)!
            check(back.currentDay.label == "Day 01" && back.day(of: back.cameras[0].slots[2]).label == "Day 02",
                  "switching back to Day 01 leaves Day 02's card on Day 02")
            check(day2Slot.map { !coordinator.canChangeDay(ofSlot: $0) && !coordinator.setDay(p.days[0].id, ofSlot: $0) } == true,
                  "a card whose copy has started can't change day")
            coordinator.setCurrentDay(p.days[1].id, inProject: projectID)

            // Saved and loaded again, everything is where it was.
            coordinator.saveNow()
            let again = ProjectCoordinator(queue: QueueViewModel(), storeURL: store)
            again.start()
            let reloaded = again.project(projectID)!
            check(reloaded.days == p.days && reloaded.currentDay.id == p.days[1].id
                    && reloaded.cameras[0].slots.map { reloaded.cardFolder(on: reloaded.primary!, camera: reloaded.cameras[0], slot: $0).path }
                        == p.cameras[0].slots.map { p.cardFolder(on: p.primary!, camera: p.cameras[0], slot: $0).path },
                  "days, the current day and every folder survive a relaunch")
        }

        print("-- a card's day before its copy starts")
        await MainActor.run {
            // The drive isn't plugged in, so nothing is made on it yet.
            var p = IngestProject(name: "Later", shootDate: dated(6), algorithm: .xxh64, verification: .perFile)
            p.folderTemplate = [.project, .day, .card]
            p.addDestination(IngestDestination(role: .primary, name: "Away", rootPath: base.appendingPathComponent("away").path))
            p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 1)
            p.addDay()
            coordinator.addProject(p)
            let slot = coordinator.project(p.id)!.cameras[0].slots[0]
            coordinator.assign(card("FOUR"), toSlot: slot.id)
            @MainActor func folder() -> String {
                let q = coordinator.context(ofSlot: slot.id)!
                return q.project.cardFolder(on: q.project.primary!, camera: q.camera, slot: q.slot).lastPathComponent
            }
            let before = coordinator.context(ofSlot: slot.id)!
            check(before.project.day(of: before.slot).label == "Day 02", "a new card goes to the current day")
            check(coordinator.canChangeDay(ofSlot: slot.id) && coordinator.setDay(p.days[0].id, ofSlot: slot.id),
                  "while its copy waits for the drive, its day can change")
            let after = coordinator.context(ofSlot: slot.id)!
            check(after.project.day(of: after.slot).label == "Day 01"
                    && after.project.folderComponents(camera: after.camera, slot: after.slot) == ["Later", "Day 01", "A001"],
                  "and its folder follows", detail: folder())
            coordinator.removeProject(p.id)
        }
        _ = await waitUntil(10) { !queue.queueActive }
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

// MARK: - Re-reading the card

extension IngestTest {
    /// Every file under a folder with its modification date, to show nothing on a card changed.
    static func listing(_ root: URL) -> [String: Date] {
        var found: [String: Date] = [:]
        let fm = FileManager.default
        for path in (fm.enumerator(atPath: root.path)?.allObjects as? [String]) ?? [] {
            found[path] = (try? fm.attributesOfItem(atPath: root.appendingPathComponent(path).path))?[.modificationDate] as? Date
        }
        return found
    }

    @MainActor static func rereadProject(_ name: String, reread: Bool, coordinator: ProjectCoordinator,
                                         primary: URL, backup: URL) -> IngestProject {
        var p = IngestProject(name: name, shootDate: Date(), algorithm: .xxh128, verification: .perFile)
        p.rereadCard = reread
        p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: primary.path))
        p.addDestination(IngestDestination(role: .backup(1), name: "B", rootPath: backup.path))
        p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 2)
        coordinator.addProject(p)
        return p
    }

    static func checkCardReread(base: URL) async {
        print("-- reading the card a second time")
        let fm = FileManager.default
        let primary = base.appendingPathComponent("P"), backup = base.appendingPathComponent("B")
        for folder in [primary, backup] { try! fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let files = ["DCIM/100A/A.MP4", "DCIM/100A/B.MP4", "DCIM/100A/C.MP4", "MISC/info.xml"]
        @Sendable func card(_ name: String) -> (DetectedCard, URL) {
            let root = base.appendingPathComponent("cards/\(name)")
            for file in files { write(randomData(file.hasSuffix("xml") ? 300 : 400_000), to: root.appendingPathComponent(file)) }
            return (detected(root, name: name), root)
        }
        let queue = await MainActor.run { QueueViewModel() }
        let coordinator = await MainActor.run { () -> ProjectCoordinator in
            let coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("projects.json"))
            coordinator.start()
            return coordinator
        }
        func settled(_ slot: UUID) async -> Bool {
            await waitUntil(30) {
                !queue.queueActive && coordinator.context(ofSlot: slot).map { context in
                    context.slot.legs.allSatisfy { !$0.state.isInFlight } && coordinator.cardCheckJob(of: context.slot) == nil
                } == true
            }
        }

        // Off: nothing changes.
        let (offCard, _) = card("OFF")
        let off = await MainActor.run { () -> UUID in
            let slot = rereadProject("Off", reread: false, coordinator: coordinator, primary: primary, backup: backup).cameras[0].slots[0].id
            coordinator.assign(offCard, toSlot: slot)
            return slot
        }
        _ = await settled(off)
        await MainActor.run {
            let slot = coordinator.context(ofSlot: off)!.slot
            check(coordinator.isSafeToFormat(slotID: off) && slot.cardCheck == nil
                    && !queue.jobs.contains { $0.name.contains("read the card again") },
                  "with the option off, no re-read runs and the card is safe to format as before")
        }

        // On, with a card that reads the same: safe to format once the re-read agrees.
        let (goodCard, goodRoot) = card("GOOD")
        let before = listing(goodRoot)
        final class Flag: @unchecked Sendable { var value = false }
        let sawDoneReadingEarly = Flag()
        let good = await MainActor.run { () -> UUID in
            let slot = rereadProject("Good", reread: true, coordinator: coordinator, primary: primary, backup: backup).cameras[0].slots[0].id
            coordinator.beforeCardCheck = { id in
                if id == slot, coordinator.isDoneReading(slotID: id) || coordinator.isSafeToFormat(slotID: id) {
                    sawDoneReadingEarly.value = true
                }
            }
            coordinator.assign(goodCard, toSlot: slot)
            return slot
        }
        _ = await settled(good)
        await MainActor.run {
            let slot = coordinator.context(ofSlot: good)!.slot
            check(slot.cardCheck?.state == .verified && slot.cardCheck?.matched == files.count
                    && slot.cardCheck?.total == files.count,
                  "the re-read reads every file and they all match", detail: "\(String(describing: slot.cardCheck))")
            check(coordinator.isSafeToFormat(slotID: good) && coordinator.isDoneReading(slotID: good),
                  "then the card is done reading and safe to format")
            check(!sawDoneReadingEarly.value, "neither is said before the re-read")
            check(queue.jobs.contains { $0.name.contains("read the card again") && $0.mode == .verify },
                  "it ran as an ordinary queue job")
        }
        check(listing(goodRoot) == before, "nothing on the card changed: same files, same modification dates")
        check(listing(primary).keys.allSatisfy { !$0.contains("read the card again") }, "and nothing extra on the drives")

        // On, with a file that changes between the copy and the re-read.
        print("-- a card that reads differently the second time")
        let (badCard, badRoot) = card("BAD")
        let target = badRoot.appendingPathComponent("DCIM/100A/B.MP4")
        let bad = await MainActor.run { () -> UUID in
            let slot = rereadProject("Bad", reread: true, coordinator: coordinator, primary: primary, backup: backup).cameras[0].slots[0].id
            coordinator.beforeCardCheck = { id in
                guard id == slot, var data = try? Data(contentsOf: target) else { return }
                data[1000] ^= 0xFF
                try? data.write(to: target)
            }
            coordinator.assign(badCard, toSlot: slot)
            return slot
        }
        _ = await settled(bad)
        await MainActor.run {
            let context = coordinator.context(ofSlot: bad)!
            let failures = context.slot.cardCheck?.failures ?? []
            check(failures.map(\.relativePath) == ["DCIM/100A/B.MP4"] && failures[0].message.contains("Read differently"),
                  "the changed file is caught", detail: "\(failures)")
            check(context.slot.cardCheck?.matched == files.count - 1, "the others match")
            check(!coordinator.isSafeToFormat(slotID: bad) && !coordinator.isDoneReading(slotID: bad),
                  "the card isn't safe to format, nor done reading")
            let backupLeg = context.slot.legs[1]
            check(backupLeg.state == .held, "the backup that hadn't copied it is held", detail: "\(backupLeg.state)")
            check(!FileManager.default.fileExists(atPath: context.project.cardFolder(on: context.project.backups[0], camera: context.camera,
                                                                    slot: context.slot).appendingPathComponent("DCIM/100A/B.MP4").path),
                  "and hasn't copied it")
        }

        // The card keeps reading differently: each read disagrees with the last.
        await MainActor.run { coordinator.copyAgainFromCard(slotID: bad) }
        _ = await settled(bad)
        await MainActor.run {
            let failures = coordinator.context(ofSlot: bad)!.slot.cardCheck?.failures ?? []
            check(failures.count == 1 && failures[0].message.contains("card reader"),
                  "copied again and still different: the card or reader is blamed", detail: "\(failures)")
            check(!coordinator.isSafeToFormat(slotID: bad), "still not safe to format")
        }

        // Then it settles down: the copy again and the next read agree.
        await MainActor.run {
            coordinator.beforeCardCheck = nil
            coordinator.copyAgainFromCard(slotID: bad)
        }
        _ = await settled(bad)
        _ = await waitUntil(30) { coordinator.isSafeToFormat(slotID: bad) }
        await MainActor.run {
            let context = coordinator.context(ofSlot: bad)!
            check(context.slot.cardCheck?.failures.isEmpty == true && context.slot.cardCheck?.state == .verified,
                  "two reads that agree settle it", detail: "\(String(describing: context.slot.cardCheck))")
            check(context.slot.legs.allSatisfy { $0.state == .verified } && coordinator.isSafeToFormat(slotID: bad),
                  "the held backup runs and the card is safe to format")
            let copied = try? Data(contentsOf: context.project.cardFolder(on: context.project.backups[0], camera: context.camera,
                                                                          slot: context.slot).appendingPathComponent("DCIM/100A/B.MP4"))
            check(copied == (try? Data(contentsOf: target)), "with what the card now reads")
            coordinator.beforeCardCheck = nil
        }
        _ = await waitUntil(10) { !queue.queueActive }
    }
}

// MARK: - Offload reports

extension IngestTest {
    static func checkReports(base: URL) async {
        print("-- offload reports")
        let fm = FileManager.default
        let primary = base.appendingPathComponent("P"), backup = base.appendingPathComponent("B")
        for folder in [primary, backup] { try! fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let odd = "A&B <1>.mov"

        // The model, from legs set up by hand: it must say exactly what they say.
        await MainActor.run {
            let coordinator = ProjectCoordinator(queue: QueueViewModel(), storeURL: base.appendingPathComponent("model.json"))
            coordinator.start()
            coordinator.writesReports = false
            var p = IngestProject(name: "Model", shootDate: Date(), algorithm: .xxh64, verification: .perFile)
            p.addDestination(IngestDestination(role: .primary, name: "Working SSD", rootPath: primary.path))
            p.addDestination(IngestDestination(role: .backup(1), name: "Shuttle", rootPath: backup.path))
            p.addCamera(label: "A-cam", model: "FX6", prefix: "A", cards: 1)
            p.cameras[0].slots[0].card = CardIdentity(volumeName: "CARD", mountPath: "/Volumes/CARD", usedBytes: 9000,
                                                      totalBytes: 64_000_000_000, topLevelNames: ["XDROOT"])
            var good = p.cameras[0].slots[0].legs[0]
            good.state = .verified; good.fileCount = 12; good.verifiedCount = 12; good.totalBytes = 9000
            good.startedAt = Date(timeIntervalSinceNow: -100); good.finishedAt = Date(); good.elapsed = 90
            good.hashCheck = HashCheck(total: 12, matched: 12, mismatched: 0, missing: 0, extra: 0)
            var bad = p.cameras[0].slots[0].legs[1]
            bad.state = .failed(1); bad.fileCount = 12; bad.verifiedCount = 11; bad.totalBytes = 8000
            bad.hashCheck = HashCheck(total: 12, matched: 11, mismatched: 1, missing: 0, extra: 0)
            bad.failures = [LegFailure(relativePath: "XDROOT/Clip/\(odd)", size: 1000, message: "Checksum <differs> & more", kind: .hashMismatch)]
            p.cameras[0].slots[0].legs = [good, bad]
            coordinator.addProject(p)
            guard let report = coordinator.makeReport(projectID: p.id, slotIDs: [p.cameras[0].slots[0].id], title: "T") else {
                return check(false, "a report is made")
            }
            let card = report.cards.first
            let copies = card?.copies ?? []
            check(report.cards.count == 1 && card?.slot == "A001" && card?.cameraModel == "FX6" && card?.capacityBytes == 64_000_000_000,
                  "the report has the card, its camera and capacity")
            check(copies.count == 2 && copies[0].fileCount == 12 && copies[0].verifiedCount == 12 && copies[0].totalBytes == 9000
                    && copies[0].hashCheck == good.hashCheck && copies[0].durationSeconds == 90
                    && copies[0].averageBytesPerSecond == 100,
                  "the primary copy's counts, bytes, hash check, time and speed are the leg's")
            check(copies[1].verifiedCount == 11 && copies[1].totalBytes == 8000 && copies[1].hashCheck == bad.hashCheck
                    && copies[1].failures == bad.failures && copies[1].drive == "Shuttle",
                  "the backup's are too, with its failure")
            check(card?.status == "1 file failed on Shuttle" && card?.safeToFormat == false,
                  "the status names the drive, in the app's words", detail: card?.status ?? "")
            let html = ReportHTML.render(report, thumbnails: [:], logo: nil)
            check(html.contains("A001") && html.contains("XDROOT/Clip/A&amp;B &lt;1&gt;.mov")
                    && html.contains("Checksum &lt;differs&gt; &amp; more") && html.contains("1 file failed on Shuttle"),
                  "the HTML has the card, its status and its failure")
            check(!html.contains(odd) && html.range(of: #"&(?!amp;|lt;|gt;|quot;|#39;)"#, options: .regularExpression) == nil,
                  "and no unescaped & or < from a file name")
            check(html.contains("color-scheme: light") && !html.contains("http://") && !html.contains("https://"),
                  "it is light, and loads nothing from elsewhere")

            // Where reports go: never where a card folder could be.
            var named = p
            named.name = "A001"
            named.folderTemplate = [.card]
            let place = ReportWriter.reportsFolder(for: named, on: p.destinations[0])
            check(place?.path == primary.appendingPathComponent("_Reports/A001").path,
                  "a project whose name could be a card's folder puts its reports elsewhere", detail: place?.path ?? "nil")
            check(ReportWriter.reportsFolder(for: p, on: p.destinations[0])?.path == primary.appendingPathComponent("Model/_Reports").path,
                  "otherwise they go in the project's folder")
        }

        // A clip AVFoundation can read: its details come from the file.
        let movie = base.appendingPathComponent("movie/A001C001.mov")
        if await makeMovie(movie) {
            let clip = await ClipReader.read(OffloadReport.Clip(name: "A001C001.mov", path: "A001C001.mov", sizeBytes: 0), at: movie)
            check(clip.codec == "H.264" && clip.width == 320 && clip.height == 180 && clip.frameRate.map { abs($0 - 25) < 0.01 } == true
                    && clip.durationSeconds.map { abs($0 - 1) < 0.05 } == true && clip.sizeBytes > 0,
                  "a readable clip's codec, resolution, frame rate and duration are read", detail: "\(clip)")
            check(clip.startTimecode == "01:00:00:00", "and its start timecode", detail: clip.startTimecode ?? "nil")
            let thumb = await ClipReader.thumbnail(movie)
            check(thumb?.hasPrefix("data:image/jpeg;base64,") == true, "Quick Look makes it a thumbnail")
        } else {
            check(false, "a test movie could be made")
        }

        // A real offload: a card with clips AVFoundation and Quick Look can't read.
        let queue = await MainActor.run { QueueViewModel() }
        let coordinator = await MainActor.run { () -> ProjectCoordinator in
            let coordinator = ProjectCoordinator(queue: queue, storeURL: base.appendingPathComponent("projects.json"))
            coordinator.start()
            return coordinator
        }
        func card(_ name: String) -> DetectedCard {
            let root = base.appendingPathComponent("cards/\(name)")
            write(randomData(300_000), to: root.appendingPathComponent("PRIVATE/M4ROOT/CLIP/\(odd)"))
            write(randomData(200_000), to: root.appendingPathComponent("PRIVATE/M4ROOT/CLIP/C0002.MP4"))
            write(randomData(500), to: root.appendingPathComponent("PRIVATE/M4ROOT/MEDIAPRO.XML"))
            return detected(root, name: name)
        }
        let first = card("REPORT1"), second = card("REPORT2")
        let (projectID, slots) = await MainActor.run { () -> (UUID, [UUID]) in
            var p = IngestProject(name: "Reports", shootDate: Date(), algorithm: .sha256, verification: .perFile)
            p.addDestination(IngestDestination(role: .primary, name: "P", rootPath: primary.path))
            p.addDestination(IngestDestination(role: .backup(1), name: "B", rootPath: backup.path))
            p.addCamera(label: "A-cam", model: "", prefix: "A", cards: 2)
            coordinator.addProject(p)
            coordinator.assign(first, toSlot: p.cameras[0].slots[0].id)
            return (p.id, p.cameras[0].slots.map(\.id))
        }
        let wrote = await waitUntil(60) { coordinator.context(ofSlot: slots[0])?.slot.report != nil }
        check(wrote, "a card's report is written once it is safe to format")
        // Then a second card, whose backup runs after the first card's report exists.
        await MainActor.run { _ = coordinator.assign(second, toSlot: slots[1]) }
        _ = await waitUntil(60) { coordinator.context(ofSlot: slots[1])?.slot.report != nil }
        await MainActor.run {
            let (project, camera, slot) = coordinator.context(ofSlot: slots[0])!
            let path = slot.report?.path ?? ""
            check(path.hasSuffix("Reports/_Reports/\(ReportWriter.dayFolderName(project.days[0]))/A001.pdf"),
                  "it is a PDF in the project's _Reports, in a folder for the day", detail: path)
            for destination in project.destinations {
                let folder = ReportWriter.reportsFolder(for: project, on: destination)!
                    .appendingPathComponent(ReportWriter.dayFolderName(project.days[0]))
                let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                check(["A001.json", "A001.html", "A001.pdf", "A002.json", "A002.html", "A002.pdf"].allSatisfy(names.contains),
                      "\(destination.name): JSON, HTML and PDF for both cards", detail: "\(names.sorted())")
                for s in camera.slots {
                    let cardFolder = project.cardFolder(on: destination, camera: camera, slot: s)
                    let inside = (FileManager.default.enumerator(atPath: cardFolder.path)?.allObjects as? [String]) ?? []
                    check(!inside.contains { $0.contains("_Reports") || $0.hasSuffix(".pdf") || $0.hasSuffix(".html") },
                          "\(destination.name) \(s.label): no report inside the card folder")
                }
            }
            check(slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0) },
                  "and a backup made after a report exists still matches the card exactly")
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
            let pdf = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
            check(pdf.starts(with: Data("%PDF".utf8)), "the PDF is a PDF")
            let json = try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("A001.json"))) as? [String: Any]
            let clips = ((json?["cards"] as? [[String: Any]])?.first?["clips"] as? [[String: Any]]) ?? []
            check(clips.count == 2 && clips.contains { $0["name"] as? String == odd && ($0["sizeBytes"] as? Int) == 300_000 && $0["codec"] == nil },
                  "clips AVFoundation can't read are listed with their size and blank details", detail: "\(clips)")
            let html = (try? String(contentsOf: folder.appendingPathComponent("A001.html"), encoding: .utf8)) ?? ""
            check(html.contains("A&amp;B &lt;1&gt;.mov") && !html.contains(odd), "the odd name is escaped in the real report")
            check(slot.report?.outcome == "Safe to format", "the slot remembers the report and what it said")
        }

        // A day report.
        let url = await coordinator.exportDayReport(projectID: projectID)
        check(url?.lastPathComponent == "Day 01 report.pdf" && url.map { fm.fileExists(atPath: $0.path) } == true,
              "File ▸ Export Day Report writes the day's report", detail: url?.path ?? "nil")
        let dayHTML = url.flatMap { try? String(contentsOf: $0.deletingPathExtension().appendingPathExtension("html"), encoding: .utf8) } ?? ""
        check(dayHTML.contains(">A001<") && dayHTML.contains(">A002<"), "with every card of the day")
        // VERICOPY_KEEP_REPORTS=<folder> keeps a copy of the day's reports to look at.
        if let keep = ProcessInfo.processInfo.environment["VERICOPY_KEEP_REPORTS"], let url {
            try? fm.removeItem(atPath: keep)
            try? fm.copyItem(at: url.deletingLastPathComponent(), to: URL(fileURLWithPath: keep))
        }
        _ = await waitUntil(10) { !queue.queueActive }
    }
}

// MARK: - A test movie

extension IngestTest {
    /// One second of 320 × 180 H.264 at 25 fps, with a timecode track starting at 01:00:00:00.
    static func makeMovie(_ url: URL) async -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        var format: CMTimeCodeFormatDescription?
        CMTimeCodeFormatDescriptionCreate(allocator: nil, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                                          frameDuration: CMTime(value: 1, timescale: 25), frameQuanta: 25,
                                          flags: 0, extensions: nil, formatDescriptionOut: &format)
        guard let format else { return false }
        let timecode = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: format)
        guard writer.canAdd(video), writer.canAdd(timecode) else { return false }
        writer.add(video)
        writer.add(timecode)
        video.addTrackAssociation(withTrackOf: timecode, type: AVAssetTrack.AssociationType.timecode.rawValue)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<25 {
            while !video.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { return false }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(frame * 10), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 25))
        }
        // One timecode sample for the whole second: frame 90,000 is 01:00:00:00 at 25 fps.
        var frameNumber = UInt32(90_000).bigEndian
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 4, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: 4, flags: 0, blockBufferOut: &block)
        guard let block else { return false }
        CMBlockBufferReplaceDataBytes(with: &frameNumber, blockBuffer: block, offsetIntoDestination: 0, dataLength: 4)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 25, timescale: 25), presentationTimeStamp: .zero,
                                        decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample else { return false }
        while !timecode.isReadyForMoreMediaData { try? await Task.sleep(nanoseconds: 5_000_000) }
        timecode.append(sample)
        video.markAsFinished()
        timecode.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }
}
