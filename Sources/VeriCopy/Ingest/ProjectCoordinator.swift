import AppKit
import Combine
import DiskArbitration
import Foundation
import IOKit
import VeriCopyCore

/// Owns the Visual Ingest projects and turns their legs into ordinary queue jobs.
///
/// It never copies anything itself. Each leg (one card to one drive) becomes a `TransferJob`
/// made with `QueueViewModel.newJob`, so it gets the engine's verification, partial-file
/// safety, conflict prompts, free-space check, notifications, keep-awake and When Done exactly
/// like a job built by hand, and it shows in the classic job list. This class only decides
/// *when* a leg's job is created and reads the result once the job finishes.
@MainActor
final class ProjectCoordinator: ObservableObject {
    static let shared = ProjectCoordinator()

    /// Saved to projects.json after every change.
    @Published private(set) var projects: [IngestProject] = [] {
        didSet { scheduleSave() }
    }
    @Published var selectedProjectID: UUID?
    /// The job the Files view shows. Set by Show Jobs.
    @Published var filesJobID: UUID?
    /// The New Project or Project Settings sheet, when it is open.
    @Published var projectSheet: ProjectSheetMode?
    /// The slot whose card the user asked to remove, while that is being confirmed.
    @Published var slotToClear: UUID?

    let queue: QueueViewModel
    let store: ProjectStore
    private(set) var isStarted = false

    // MARK: Runtime bindings (not saved: a job lives only as long as the app does)

    private enum JobRole: Equatable {
        /// The leg's whole-card job.
        case main
        /// A one-file job (a retry or a top-up) for this card-relative path.
        case item(String)
    }

    private struct JobBinding {
        let projectID: UUID
        let slotID: UUID
        let legID: UUID
        let role: JobRole
        /// Whether the job reads the card itself, rather than the copy on the primary drive.
        let readsCard: Bool
    }

    private var bindings: [UUID: JobBinding] = [:]          // job id → leg
    private var legMainJobs: [UUID: UUID] = [:]             // leg id → its latest main job
    private var legItemJobs: [UUID: Set<UUID>] = [:]        // leg id → unfinished one-file jobs
    private var legChecksums: [UUID: [String: String]] = [:] // leg id → relative path → checksum
    /// Project jobs set up to wait for Start Copying (the project doesn't start on assign).
    /// Starting the queue for another card leaves them out.
    private var awaitingStart: Set<UUID> = []
    private var jobWatchers: [UUID: AnyCancellable] = [:]
    private var scanWatchers: [UUID: AnyCancellable] = [:]
    /// Why a job could not resume, for the board to show.
    private var resumeWatchers: [UUID: AnyCancellable] = [:]
    /// Jobs resumed from the board. Once one runs, the project jobs queued behind it may too.
    private var resumedFromBoard: Set<UUID> = []
    /// Job id → the second look at the card taken as that job resumed.
    private var resumeChecks: [UUID: ResumeCheck] = [:]
    private var writingMHL: Set<UUID> = []
    /// Card re-read job id → its slot. Kept apart from `bindings`: a re-read is no leg's job.
    private var cardCheckJobs: [UUID: UUID] = [:]
    /// For the ingest test: runs just before a card re-read job is set up, with the slot's id.
    var beforeCardCheck: ((UUID) -> Void)?
    /// Whether cards' offload reports are written as they settle.
    var writesReports = true
    /// Slots whose report is being written, and ones whose status changed meanwhile.
    private var reportsWriting: Set<UUID> = []
    private var reportsDue: Set<UUID> = []
    private var queueWatcher: AnyCancellable?
    private var saveScheduled = false

    init(queue: QueueViewModel? = nil, storeURL: URL? = nil) {
        self.queue = queue ?? QueueViewModel.shared
        self.store = ProjectStore(url: storeURL ?? ProjectStore.defaultURL)
    }

    /// Loads saved projects and starts following the queue. Called once at launch.
    func start() {
        guard !isStarted else { return }
        queue.concurrencyResources = { [weak self] job in self?.resources(for: job) }
        var loaded = store.load()
        for p in loaded.indices {
            let project = loaded[p]
            for c in project.cameras.indices {
                for s in project.cameras[c].slots.indices {
                    let slot = project.cameras[c].slots[s]
                    for l in slot.legs.indices {
                        loaded[p].cameras[c].slots[s].legs[l] = Self.afterRelaunch(
                            slot.legs[l], project: project, slot: slot, coordinator: self)
                    }
                    // A re-read's job died with the previous run, and nothing of it is saved.
                    if let state = slot.cardCheck?.state, state.isInFlight {
                        loaded[p].cameras[c].slots[s].cardCheck?.state = .interrupted
                        loaded[p].cameras[c].slots[s].cardCheck?.jobID = nil
                        loaded[p].cameras[c].slots[s].cardCheck?.note =
                            "VeriCopy quit before the card was read a second time. Re-read it to finish the check."
                    }
                }
            }
        }
        projects = loaded
        // Only now: loading is not a change, so it must not rewrite the file.
        isStarted = true
        if loaded.contains(where: { $0.allSlots.contains { $0.legs.contains { $0.state == .interrupted } } }) {
            scheduleSave()
        }
        selectedProjectID = selectedProjectID ?? projects.first?.id
        reconnectInterruptedJobs()
        writePendingMHLs()
        // Received a turn later, so `queue.jobs` already holds the new list when it runs.
        queueWatcher = queue.$jobs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcileWithQueue() }
    }

    /// A leg's state as found at launch. Its job died with the previous run, so a leg that
    /// was queued or running is interrupted. A leg waiting for a drive or card that is already
    /// here is interrupted too: there is no mount event coming to start it.
    private static func afterRelaunch(_ leg: Leg, project: IngestProject, slot: CardSlot,
                                      coordinator: ProjectCoordinator) -> Leg {
        var leg = leg
        switch leg.state {
        case .queued, .running:
            leg.state = .interrupted
            leg.note = Self.interruptedNote
        case .waitingForDrive:
            // A backup that copies the primary copy waits for both drives: its own, and the
            // primary it reads from.
            let ownDrive = project.destination(leg.destinationID).map { coordinator.isAvailable($0) } ?? false
            let sourceDrive = coordinator.readsCard(leg, in: project)
                || (project.primary.map { coordinator.isAvailable($0) } ?? false)
            if ownDrive && sourceDrive {
                leg.state = .interrupted
                leg.note = Self.interruptedNote
            }
        case .waitingForCard:
            if coordinator.cardRoot(of: slot, in: project) != nil {
                leg.state = .interrupted
                leg.note = Self.interruptedNote
            }
        default:
            break
        }
        return leg
    }

    static let interruptedNote = "VeriCopy quit before this copy finished. Re-queue to copy it again."

    /// Puts the interrupted jobs the queue restored back on their legs, so that resuming one,
    /// here or in the classic list, moves its card along. Nothing is started.
    private func reconnectInterruptedJobs() {
        for project in projects {
            for slot in project.allSlots where slot.card != nil {
                // Cancelled too: quitting winds the running job down as a cancel. A copy the
                // user cancelled has nothing saved, so it is never found here.
                for leg in slot.legs where leg.state == .interrupted || leg.state == .cancelled {
                    let job = { (id: UUID) in
                        self.queue.jobs.first { $0.id == id && $0.state == .interrupted }
                    }
                    var found = false
                    var wholeCard = false
                    if let id = leg.jobID, let job = job(id) {
                        legMainJobs[leg.id] = id
                        bind(job, JobBinding(projectID: project.id, slotID: slot.id, legID: leg.id, role: .main,
                                             readsCard: readsCard(leg, in: project)))
                        job.replacesExisting = true
                        found = true
                        wholeCard = true
                    }
                    var items: [String: String] = [:]
                    for (key, path) in leg.itemJobs ?? [:] {
                        guard let id = UUID(uuidString: key), let job = job(id) else { continue }
                        legItemJobs[leg.id, default: []].insert(id)
                        bind(job, JobBinding(projectID: project.id, slotID: slot.id, legID: leg.id, role: .item(path),
                                             readsCard: restoredJobReadsCard(job, leg: leg, in: project)))
                        job.replacesExisting = true
                        items[key] = path
                        found = true
                    }
                    guard found || leg.state == .interrupted else { continue }
                    let note = found
                        ? "VeriCopy quit before this copy finished. Resume carries on from where it stopped."
                        : Self.interruptedNote
                    let remaining = items.isEmpty ? nil : items
                    guard leg.state != .interrupted || leg.note != note || leg.itemJobs != remaining else { continue }
                    updateLeg(leg.id) {
                        // Files listed as failed only because quitting stopped them.
                        if wholeCard { $0.failures = [] }
                        $0.state = .interrupted
                        $0.note = note
                        $0.itemJobs = remaining
                    }
                }
            }
        }
    }

    // MARK: - Saving

    private func scheduleSave() {
        guard isStarted, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.saveNow()
        }
    }

    /// Writes projects.json now. Several changes in one turn share one write.
    func saveNow() {
        saveScheduled = false
        do {
            try store.save(projects)
        } catch {
            queue.alertMessage = "VeriCopy couldn't save your ingest projects: \(error.localizedDescription)"
        }
    }

    // MARK: - Finding things

    private struct SlotLocation {
        var p: Int
        var c: Int
        var s: Int
    }

    private func locate(slot id: UUID) -> SlotLocation? {
        for p in projects.indices {
            for c in projects[p].cameras.indices {
                if let s = projects[p].cameras[c].slots.firstIndex(where: { $0.id == id }) {
                    return SlotLocation(p: p, c: c, s: s)
                }
            }
        }
        return nil
    }

    private func locate(leg id: UUID) -> (SlotLocation, Int)? {
        for p in projects.indices {
            for c in projects[p].cameras.indices {
                for s in projects[p].cameras[c].slots.indices {
                    if let l = projects[p].cameras[c].slots[s].legs.firstIndex(where: { $0.id == id }) {
                        return (SlotLocation(p: p, c: c, s: s), l)
                    }
                }
            }
        }
        return nil
    }

    func project(_ id: UUID?) -> IngestProject? {
        projects.first { $0.id == id }
    }

    /// The project, camera and slot a slot id belongs to.
    func context(ofSlot id: UUID) -> (project: IngestProject, camera: Camera, slot: CardSlot)? {
        guard let loc = locate(slot: id) else { return nil }
        let project = projects[loc.p]
        return (project, project.cameras[loc.c], project.cameras[loc.c].slots[loc.s])
    }

    private func updateLeg(_ id: UUID, _ change: (inout Leg) -> Void) {
        guard let (loc, l) = locate(leg: id) else { return }
        change(&projects[loc.p].cameras[loc.c].slots[loc.s].legs[l])
    }

    private func isPrimary(_ leg: Leg, in project: IngestProject) -> Bool {
        leg.destinationID == project.primary?.id
    }

    // MARK: - Drives and cards

    nonisolated static func volumeUUID(of url: URL) -> String? {
        (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }

    /// The drive's folder exists, on the same volume it was chosen on.
    func isAvailable(_ destination: IngestDestination) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.rootPath, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        guard let expected = destination.volumeUUID else { return true }
        return Self.volumeUUID(of: destination.rootURL) == expected
    }

    /// Where the card is mounted right now, or nil if it isn't. Matched by volume UUID, so a
    /// card that remounts under another name ("EOS_DIGITAL 1") is still found.
    func cardRootURL(_ card: CardIdentity?) -> URL? {
        guard let card else { return nil }
        if let uuid = card.volumeUUID {
            let volumes = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? []
            return volumes.first { Self.volumeUUID(of: $0) == uuid }
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: card.mountPath, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: card.mountPath, isDirectory: true)
    }

    /// Whether a slot has copied its card: its primary leg verified it.
    private func hasCopiedCard(_ slot: CardSlot, in project: IngestProject) -> Bool {
        slot.legs.contains { isPrimary($0, in: project) && $0.state == .verified }
    }

    /// Whether this mounted card is the one in `slot`. Some cameras keep a card's volume UUID
    /// when they format it, so once a slot has copied its card it claims it only while the
    /// card still holds what it held then. A card formatted or shot on again is a new card,
    /// for a new slot, and is never copied into the old card's folders.
    func holds(_ card: DetectedCard, slot: CardSlot, in project: IngestProject) -> Bool {
        guard let identity = slot.card, card.matches(identity) else { return false }
        return !hasCopiedCard(slot, in: project) || card.looksUnchanged(since: identity)
    }

    /// Where the slot's card is mounted, if it is in a reader and is still the card this
    /// slot copied (see `holds(_:slot:in:)`).
    func cardRoot(of slot: CardSlot, in project: IngestProject) -> URL? {
        guard let identity = slot.card, let url = cardRootURL(identity) else { return nil }
        if hasCopiedCard(slot, in: project), let now = Self.mountedCard(at: url, identity: identity),
           !now.looksUnchanged(since: identity) {
            return nil
        }
        return url
    }

    /// The card at `url` as it is now, read the way CardWatcher reads it. Nil when `url` isn't
    /// a volume's root (a folder standing in for a card), so there is nothing to compare.
    nonisolated static func mountedCard(at url: URL, identity: CardIdentity) -> DetectedCard? {
        let keys: Set<URLResourceKey> = [.isVolumeKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys), values.isVolume == true else { return nil }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
            .filter(CardDetection.isCopyable)
        return DetectedCard(url: url, volumeUUID: identity.volumeUUID, name: identity.volumeName,
                            totalBytes: values.volumeTotalCapacity.map(Int64.init),
                            availableBytes: values.volumeAvailableCapacity.map(Int64.init),
                            topLevelNames: names)
    }

    /// Whether a leg reads the card (rather than the primary copy).
    func readsCard(_ leg: Leg, in project: IngestProject) -> Bool {
        isPrimary(leg, in: project) || project.backupSource == .card
    }

    /// Whether a restored one-file job reads the card. A backup's usually copies the primary
    /// copy, but a re-copy of a file that didn't match reads the card, so look at its source.
    private func restoredJobReadsCard(_ job: TransferJob, leg: Leg, in project: IngestProject) -> Bool {
        if readsCard(leg, in: project) { return true }
        guard let primary = project.primary else { return false }
        return !job.sourceRoots.allSatisfy { $0.path.hasPrefix(primary.rootURL.path + "/") }
    }

    /// What a leg copies from: the card, or the verified primary copy of it.
    private func sourceRoot(for leg: Leg, project: IngestProject, camera: Camera, slot: CardSlot) -> URL? {
        if readsCard(leg, in: project) { return cardRoot(of: slot, in: project) }
        guard let primary = project.primary, isAvailable(primary) else { return nil }
        return project.cardFolder(on: primary, camera: camera, slot: slot)
    }

    /// Something changed in /Volumes. Starts any leg that was waiting for that drive or card.
    func volumesChanged() {
        writePendingMHLs()
        for project in projects {
            for slot in project.allSlots where slot.card != nil {
                for leg in slot.legs where leg.state == .waitingForDrive || leg.state == .waitingForCard {
                    startLeg(leg.id, autoStart: isPrimary(leg, in: project) ? project.startOnAssign : true)
                }
                if slot.cardCheck?.state == .waitingForCard { startCardCheck(slotID: slot.id) }
            }
        }
    }

    // MARK: - Projects

    func addProject(_ project: IngestProject) {
        projects.append(project)
        selectedProjectID = project.id
    }

    /// Replaces a project's settings. New backups on cards whose primary already verified
    /// start right away; new cameras and slots wait for a card.
    func updateProject(_ project: IngestProject) {
        guard let p = projects.firstIndex(where: { $0.id == project.id }) else { return }
        // Legs of a removed drive, camera or slot.
        let kept = Set(project.allSlots.flatMap(\.legs).map(\.id))
        let old = projects[p]
        forgetLegs(old.allSlots.flatMap(\.legs).map(\.id).filter { !kept.contains($0) }, of: old)
        projects[p] = project
        for slot in project.allSlots where slot.card != nil {
            scheduleBackups(slotID: slot.id)
        }
    }

    /// Forgets a project after cancelling its unfinished jobs. Never deletes a file.
    func removeProject(_ id: UUID) {
        for (jobID, binding) in bindings where binding.projectID == id {
            unbind(jobID)
            if let job = queue.jobs.first(where: { $0.id == jobID }), job.state != .finished {
                queue.cancelJob(job)
            }
        }
        if let project = project(id) {
            forgetLegs(project.allSlots.flatMap(\.legs).map(\.id), of: project)
        }
        projects.removeAll { $0.id == id }
        if selectedProjectID == id { selectedProjectID = projects.first?.id }
    }

    /// Drops what VeriCopy keeps for legs that no longer exist, including their private
    /// checksum lists. Manifests written beside the copies are the user's, and stay.
    private func forgetLegs(_ legIDs: [UUID], of project: IngestProject) {
        for legID in legIDs {
            legMainJobs[legID] = nil
            legItemJobs[legID] = nil
            legChecksums[legID] = nil
            try? FileManager.default.removeItem(at: privateHashURL(legID: legID, project: project))
        }
    }

    // MARK: - Assigning a card

    /// Records the card on the slot and starts its primary leg. This is the only place a card
    /// starts being read, and it only ever runs because the user assigned the card.
    /// Refused for a drive a project copies to, and for a card already in another slot:
    /// a card is read by one slot, and a destination drive is never read as a card.
    @discardableResult
    func assign(_ card: DetectedCard, toSlot slotID: UUID) -> Bool {
        guard let loc = locate(slot: slotID), !isDestination(card), assignedSlot(for: card) == nil else { return false }
        guard projects[loc.p].cameras[loc.c].slots[loc.s].card == nil else { return false }
        projects[loc.p].cameras[loc.c].slots[loc.s].card = card.identity
        projects[loc.p].cameras[loc.c].slots[loc.s].assignedAt = Date()
        // The current day, unless this is the card taken off this slot coming back: then the
        // day it was on, so it finds its folders again.
        let removed = projects[loc.p].cameras[loc.c].slots[loc.s].removedCard
        let returning = removed.map { card.matches($0.card) && card.looksUnchanged(since: $0.card) } ?? false
        projects[loc.p].cameras[loc.c].slots[loc.s].dayID =
            (returning ? removed?.dayID : nil) ?? projects[loc.p].currentDay.id
        if projects[loc.p].cameras[loc.c].signature == nil {
            let signature = CardDetection.signature(of: card.topLevelNames)
            if !signature.isEmpty { projects[loc.p].cameras[loc.c].signature = signature }
        }
        projects[loc.p].cameras[loc.c].slots[loc.s].reelFolder = reelFolder(slot: loc)
        restoreFolders(for: card, slot: loc)
        let project = projects[loc.p]
        let slot = project.cameras[loc.c].slots[loc.s]
        if let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }) {
            startLeg(primaryLeg.id, autoStart: project.startOnAssign)
        }
        return true
    }

    /// Puts a folder chosen by hand on an empty slot, for a card that isn't in the readers
    /// list: one the watcher doesn't recognise, or files already copied off a card to some
    /// other drive. From here it is copied like any card. Returns why it was refused, or nil.
    @discardableResult
    func assignFolder(_ card: DetectedCard, toSlot slotID: UUID) -> String? {
        guard let (_, _, slot) = context(ofSlot: slotID) else { return "That slot no longer exists." }
        guard slot.card == nil else { return "\(slot.label) already has a card. Remove it first." }
        let path = card.url.standardizedFileURL.path
        // A folder inside a drive the projects copy to: copying it would copy a project's own
        // copies, possibly into themselves.
        let insideDestination = projects.contains { project in
            project.destinations.contains { path == $0.rootPath || path.hasPrefix($0.rootPath + "/") }
        }
        if isDestination(card) || insideDestination {
            return "\(card.name) is on a drive a project copies to, so it can't be used as a card."
        }
        if let (project, other) = assignedSlot(for: card) {
            return "\(card.name) is already on \(other.label) in \(project.name)."
        }
        guard !card.topLevelNames.isEmpty else { return "\(card.name) has nothing in it to copy." }
        return assign(card, toSlot: slotID) ? nil : "Couldn't put \(card.name) on \(slot.label)."
    }

    /// What `{Reel}` stands for in this slot's path: the card's reel name, else the slot
    /// label. Two cards can carry the same reel name (Blackmagic's A001, if nobody advances
    /// it), and each must have its own folder, so a taken name gets the slot label added.
    private func reelFolder(slot loc: SlotLocation) -> String? {
        let project = projects[loc.p]
        guard project.folderTemplate.contains(.reel), let primary = project.primary else { return nil }
        let camera = project.cameras[loc.c]
        let mine = camera.slots[loc.s]

        // Lowercased, because most drives a Mac uses ignore case.
        func path(_ camera: Camera, _ slot: CardSlot) -> String {
            project.cardFolder(on: primary, camera: camera, slot: slot).path.lowercased()
        }
        var taken = Set<String>()
        for camera in project.cameras {
            for slot in camera.slots where slot.id != mine.id {
                if slot.card != nil { taken.insert(path(camera, slot)) }
                taken.formUnion((slot.removedCard?.folders ?? []).map { $0.lowercased() })
            }
        }
        let name = mine.card?.reelName ?? mine.label
        var candidate = name
        var number = 1
        while true {
            var trial = mine
            trial.reelFolder = candidate
            if !taken.contains(path(camera, trial)) { return candidate }
            candidate = number == 1 ? "\(name)-\(mine.label)" : "\(name)-\(mine.label)-\(number)"
            number += 1
        }
    }

    // MARK: - Re-reading the card

    /// Whether the card's second read, if the project asks for one, agreed with the first.
    /// A card whose primary verified before the option was turned on has no check, and keeps
    /// whatever status it had.
    func cardCheckPassed(_ slot: CardSlot, in project: IngestProject) -> Bool {
        guard project.rereadsCard, let check = slot.cardCheck else { return true }
        return check.state == .verified && check.failures.isEmpty && pathsToReread(slot, in: project).isEmpty
    }

    /// The checksums the second read confirmed, card-relative path → checksum.
    private func confirmedChecksums(_ check: CardCheck, project: IngestProject) -> [String: String] {
        if let map = legChecksums[check.id] { return map }
        let map = ManifestReader.read(privateHashURL(legID: check.id, project: project), algorithm: project.algorithm) ?? [:]
        legChecksums[check.id] = map
        return map
    }

    private func saveConfirmed(_ map: [String: String], check: CardCheck, project: IngestProject) {
        legChecksums[check.id] = map
        let items = map.keys.sorted().map { path -> FileItem in
            var item = FileItem(sourceURL: URL(fileURLWithPath: path), relativePath: path, size: 0, isSymlink: false)
            item.status = .done
            item.checksum = map[path]
            return item
        }
        try? FileManager.default.createDirectory(at: store.hashDirectory, withIntermediateDirectories: true)
        try? ChecksumManifest.build(from: items, algorithm: project.algorithm).text
            .write(to: privateHashURL(legID: check.id, project: project), atomically: true, encoding: .utf8)
    }

    /// Files in the primary copy that no second read has confirmed yet: all of them at first,
    /// then any the primary gains or copies again later.
    private func pathsToReread(_ slot: CardSlot, in project: IngestProject) -> [String] {
        guard let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }),
              let map = checksums(forLeg: primaryLeg.id) else { return [] }
        let confirmed = slot.cardCheck.map { confirmedChecksums($0, project: project) } ?? [:]
        return map.keys.filter { path in
            confirmed[path].map { $0.caseInsensitiveCompare(map[path] ?? "") != .orderedSame } ?? true
        }.sorted()
    }

    /// The slot's unfinished re-read job, if any.
    func cardCheckJob(of slot: CardSlot) -> TransferJob? {
        guard let id = slot.cardCheck?.jobID else { return nil }
        return queue.jobs.first { $0.id == id && $0.state != .finished }
    }

    private func updateCardCheck(_ slotID: UUID, _ change: (inout CardCheck) -> Void) {
        guard let loc = locate(slot: slotID) else { return }
        var check = projects[loc.p].cameras[loc.c].slots[loc.s].cardCheck ?? CardCheck()
        change(&check)
        projects[loc.p].cameras[loc.c].slots[loc.s].cardCheck = check
    }

    /// Whether Re-read Card has something to do: the primary verified, and the check isn't
    /// running, waiting or already passed.
    func canStartCardCheck(slotID: UUID) -> Bool {
        guard let (project, _, slot) = context(ofSlot: slotID), project.rereadsCard, slot.card != nil,
              slot.legs.contains(where: { isPrimary($0, in: project) && $0.state == .verified }),
              cardCheckJob(of: slot) == nil else { return false }
        return !cardCheckPassed(slot, in: project) || slot.cardCheck == nil
    }

    /// Reads the card a second time, as an ordinary queue job, and compares every file the
    /// primary copy holds that no second read has confirmed yet. It writes nothing anywhere.
    func startCardCheck(slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID), project.rereadsCard, slot.card != nil,
              let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }), primaryLeg.state == .verified,
              let map = checksums(forLeg: primaryLeg.id), !map.isEmpty,
              cardCheckJob(of: slot) == nil else { return }
        let paths = pathsToReread(slot, in: project)
        updateCardCheck(slotID) {
            $0.total = map.count
            // A file the primary no longer lists has nothing to be compared with.
            $0.failures.removeAll { map[$0.relativePath] == nil }
        }
        guard !paths.isEmpty else {
            settleCardCheck(slotID)
            return
        }
        guard let root = cardRoot(of: slot, in: project) else {
            updateCardCheck(slotID) {
                $0.state = .waitingForCard
                $0.note = cardRootURL(slot.card) != nil
                    ? "\(slot.card?.volumeName ?? "The card") has changed since it was copied, so it can't be read again to compare."
                    : "Insert \(slot.card?.volumeName ?? "the card") to read it a second time."
            }
            return
        }
        beforeCardCheck?(slotID)
        let fm = FileManager.default
        let items = paths.map { path -> FileItem in
            let url = root.appendingPathComponent(path)
            // Only the size, from the file's metadata: the contents are read by the job.
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return FileItem(sourceURL: url, relativePath: path, size: size, isSymlink: false)
        }
        let job = queue.newJob(select: false)
        job.persistsSettings = false
        job.writesASCMHL = false
        job.name = "\(project.name) · \(slot.label) · read the card again"
        job.mode = .verify
        job.algorithm = project.algorithm
        job.verification = .perFile
        job.cardReread = CardRereadWork(expected: map.filter { paths.contains($0.key) }, algorithm: project.algorithm)
        job.items = items
        job.totalBytes = items.reduce(0) { $0 + $1.size }
        // Never written to: the queue runs this job by reading, and a ready job needs one.
        job.destination = root
        cardCheckJobs[job.id] = slotID
        jobWatchers[job.id] = job.$state
            .dropFirst()
            .sink { [weak self, weak job] state in
                guard let self, let job else { return }
                self.cardCheckJobChanged(job, to: state)
            }
        updateCardCheck(slotID) {
            $0.state = .queued
            $0.jobID = job.id
            $0.note = nil
        }
        // It reads the card, so it goes ahead of waiting backups like a card's copy does.
        if project.copiesCardsFirst {
            queue.placeQueuedJob(job) { bindings[$0.id]?.readsCard == false }
        }
        enqueue(job, autoStart: true)
    }

    private func cardCheckJobChanged(_ job: TransferJob, to state: JobState) {
        guard let slotID = cardCheckJobs[job.id] else { return }
        switch state {
        case .draft:
            updateCardCheck(slotID) { $0.state = .queued }
        case .running:
            updateCardCheck(slotID) { $0.state = .running }
        case .paused, .interrupted:
            break
        case .finished:
            cardCheckFinished(job, slotID: slotID)
        }
    }

    private func cardCheckFinished(_ job: TransferJob, slotID: UUID) {
        cardCheckJobs[job.id] = nil
        jobWatchers[job.id] = nil
        guard let (project, _, slot) = context(ofSlot: slotID), var check = slot.cardCheck,
              check.jobID == job.id else { return }
        let summary = job.summary ?? TransferSummary()
        var confirmed = confirmedChecksums(check, project: project)
        let copiedAgain = Set(check.copiedAgain ?? [])
        for item in job.items {
            let path = item.relativePath
            switch item.status {
            case .done:
                confirmed[path] = item.checksum
                check.failures.removeAll { $0.relativePath == path }
            case .failed:
                check.failures.removeAll { $0.relativePath == path }
                let mismatch = item.message == CardRereadWork.mismatchMessage
                let message: String
                if mismatch && copiedAgain.contains(path) {
                    message = "Read differently again after being copied again. The card or the card reader is "
                        + "giving different data each time: try another reader, and if it happens there too, "
                        + "the card is failing. Don't format it."
                } else if mismatch {
                    message = "Read differently the second time: the card gave different data than when it was copied."
                } else {
                    message = "Couldn't be read the second time: \(item.message ?? "unknown error")."
                }
                check.failures.append(LegFailure(relativePath: path, size: item.size, message: message,
                                                 kind: mismatch ? .hashMismatch : .copy))
            default:
                break
            }
        }
        check.copiedAgain = copiedAgain.filter { path in check.failures.contains { $0.relativePath == path } }.sorted()
        if check.copiedAgain?.isEmpty == true { check.copiedAgain = nil }
        check.jobID = nil
        check.finishedAt = Date()
        saveConfirmed(confirmed, check: check, project: project)
        check.matched = confirmed.count
        if summary.cancelled {
            check.state = .cancelled
            check.note = "Stopped before it finished. Re-read the card to finish the check."
        } else {
            check.note = nil
        }
        updateCardCheck(slotID) { $0 = check }
        guard !summary.cancelled else { return }
        settleCardCheck(slotID)
    }

    /// Passed when every file agrees, failed when any doesn't. Backups held for it are started
    /// once it passes, and held (where they haven't copied yet) when it fails.
    private func settleCardCheck(_ slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID), let check = slot.cardCheck else { return }
        defer { considerReport(slotID: slotID) }
        let remaining = pathsToReread(slot, in: project)
        let n = check.failures.count
        updateCardCheck(slotID) {
            $0.state = n == 0 && remaining.isEmpty ? .verified : .failed(n)
            if n > 0 {
                $0.note = "\(n) file\(n == 1 ? "" : "s") read differently, or couldn't be read, the second time. "
                    + "The card isn't safe to format."
            }
        }
        if n == 0 {
            scheduleBackups(slotID: slotID)
        } else {
            holdBackupsForCardCheck(slotID: slotID)
        }
    }

    /// Backups that haven't started copying wait: a file the card read two different ways
    /// must not spread. Ones already copying or done are compared with the primary as usual.
    private func holdBackupsForCardCheck(slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID), !slot.backupsReleased else { return }
        let note = "Held: the card read differently the second time. Backups wait until that is settled, "
            + "so a bad copy never spreads."
        for leg in slot.legs where !isPrimary(leg, in: project) {
            switch leg.state {
            case .notStarted, .waitingForDrive, .waitingForCard:
                updateLeg(leg.id) { $0.state = .held; $0.note = note }
            case .queued:
                // Set up but not started: take its job off the queue. The folder made for it
                // stays, empty, and is used again when the backup starts.
                guard let job = liveJob(forLeg: leg.id), job.state == .draft else { continue }
                unbind(job.id)
                legMainJobs[leg.id] = nil
                legItemJobs[leg.id] = nil
                queue.removeJob(job)
                updateLeg(leg.id) {
                    $0.state = .held
                    $0.jobID = nil
                    $0.itemJobs = nil
                    $0.note = note
                }
            default:
                break
            }
        }
    }

    /// Copies the files that read differently again from the card to the primary drive, then
    /// reads them off the card once more. Two reads that agree settle it.
    func copyAgainFromCard(slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID), let check = slot.cardCheck,
              !check.failures.isEmpty, cardCheckJob(of: slot) == nil,
              let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }),
              liveJob(forLeg: primaryLeg.id) == nil else { return }
        let paths = check.failures.map(\.relativePath)
        updateCardCheck(slotID) {
            $0.copiedAgain = Array(Set(($0.copiedAgain ?? []) + paths)).sorted()
            $0.note = "Copying \(paths.count) file\(paths.count == 1 ? "" : "s") again from the card, then reading "
                + "\(paths.count == 1 ? "it" : "them") a second time."
        }
        if !launchItemJobs(legID: primaryLeg.id, paths: paths, reason: "copy again", fromCard: true) {
            let note = context(ofSlot: slotID).flatMap { found in
                found.slot.legs.first { $0.id == primaryLeg.id }?.note
            }
            updateCardCheck(slotID) { $0.note = note ?? "Couldn't copy them again." }
        }
    }

    /// Stops and forgets a slot's re-read, when its card is taken off the slot.
    private func dropCardCheck(_ slot: CardSlot, of project: IngestProject) {
        guard let check = slot.cardCheck else { return }
        if let job = cardCheckJob(of: slot) {
            cardCheckJobs[job.id] = nil
            jobWatchers[job.id] = nil
            queue.cancelJob(job)
        }
        legChecksums[check.id] = nil
        try? FileManager.default.removeItem(at: privateHashURL(legID: check.id, project: project))
    }

    // MARK: - Copying to several drives at once

    /// Drives known to be solid-state, by volume key, besides those IOKit says are. For the
    /// ingest test, whose disk images can't say.
    var solidStateVolumes: Set<String> = []
    private var solidStateCache: [String: Bool] = [:]

    /// How the concurrency rule names a drive: its volume UUID, else its path.
    func volumeKey(_ destination: IngestDestination) -> String {
        destination.volumeUUID ?? Self.volumeUUID(of: destination.rootURL) ?? destination.rootURL.standardizedFileURL.path
    }

    private func cardKey(_ card: CardIdentity) -> String {
        "card:" + (card.volumeUUID ?? card.mountPath)
    }

    private func isSolidState(_ key: String, at url: URL) -> Bool {
        if solidStateVolumes.contains(key) { return true }
        if let known = solidStateCache[key] { return known }
        let answer = Self.isSolidState(volumeAt: url)
        solidStateCache[key] = answer
        return answer
    }

    /// Whether the disk holding `url` reports itself as solid-state. False when it can't be
    /// told, which is the careful answer: a spinning drive is never read and written at once.
    nonisolated static func isSolidState(volumeAt url: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { return false }
        let media = DADiskCopyIOMedia(DADiskCopyWholeDisk(disk) ?? disk)
        guard media != 0 else { return false }
        defer { IOObjectRelease(media) }
        let found = IORegistryEntrySearchCFProperty(media, kIOServicePlane, "Device Characteristics" as CFString,
                                                    kCFAllocatorDefault,
                                                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        return (found as? [String: Any])?["Medium Type"] as? String == "Solid State"
    }

    /// What a project job reads and writes, for the queue to run it beside others. Nil, so
    /// it runs alone, unless its project has "Copy to several drives at once" on.
    func resources(for job: TransferJob) -> JobResources? {
        if let slotID = cardCheckJobs[job.id] {
            guard let (project, _, slot) = context(ofSlot: slotID), project.copiesConcurrently,
                  let card = slot.card else { return nil }
            var resources = JobResources()
            resources.cards = [cardKey(card)]
            resources.unavailable = cardRootURL(card) == nil
            return resources
        }
        guard let binding = bindings[job.id], let (loc, l) = locate(leg: binding.legID) else { return nil }
        let project = projects[loc.p]
        let slot = project.cameras[loc.c].slots[loc.s]
        guard project.copiesConcurrently, let destination = project.destination(slot.legs[l].destinationID) else { return nil }
        var resources = JobResources()
        let written = volumeKey(destination)
        resources.writes = [written]
        if isSolidState(written, at: destination.rootURL) { resources.solidState.insert(written) }
        var available = isAvailable(destination)
        if binding.readsCard {
            guard let card = slot.card else { return nil }
            resources.cards = [cardKey(card)]
            available = available && cardRootURL(card) != nil
        } else if let primary = project.primary {
            let read = volumeKey(primary)
            resources.reads = [read]
            if isSolidState(read, at: primary.rootURL) { resources.solidState.insert(read) }
            available = available && isAvailable(primary)
        }
        resources.unavailable = !available
        return resources
    }

    // MARK: - Offload reports

    /// The card has settled: safe to format, or finished with failures and nothing left
    /// running for it.
    private func cardHasSettled(_ slot: CardSlot, in project: IngestProject) -> Bool {
        if isSafeToFormat(slotID: slot.id) { return true }
        let busy = slot.legs.contains { liveJob(forLeg: $0.id) != nil || legItemJobs[$0.id] != nil }
            || cardCheckJob(of: slot) != nil
        let failed = slot.legs.contains { $0.state.isFailed }
            || (project.rereadsCard && slot.cardCheck?.failures.isEmpty == false)
        let over = slot.legs.allSatisfy { leg in
            switch leg.state {
            case .verified, .failed, .held, .cancelled: return true
            default: return false
            }
        }
        return !busy && failed && over
    }

    /// Writes the card's report when it settles, and again whenever its status changes.
    /// In the background: it never holds up the queue.
    func considerReport(slotID: UUID) {
        guard writesReports, let (project, _, slot) = context(ofSlot: slotID), slot.card != nil,
              cardHasSettled(slot, in: project) else { return }
        let outcome = reportStatus(project: project, slot: slot)
        guard slot.report?.outcome != outcome else { return }
        guard !reportsWriting.contains(slotID) else {
            reportsDue.insert(slotID)
            return
        }
        reportsWriting.insert(slotID)
        let day = project.day(of: slot)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let url = await self.writeReport(projectID: project.id, slotIDs: [slotID], day: day,
                                             base: slot.label, title: "\(slot.label) offload report")
            if let url, let loc = self.locate(slot: slotID), self.projects[loc.p].cameras[loc.c].slots[loc.s].card != nil {
                self.projects[loc.p].cameras[loc.c].slots[loc.s].report =
                    SlotReport(path: url.path, outcome: outcome, writtenAt: Date())
            }
            self.reportsWriting.remove(slotID)
            if self.reportsDue.remove(slotID) != nil { self.considerReport(slotID: slotID) }
        }
    }

    /// Writes a report of every card on a shooting day (the current one if `dayID` is nil).
    /// Returns where it went on the primary drive, or the first drive it reached.
    @discardableResult
    func exportDayReport(projectID: UUID, dayID: UUID? = nil) async -> URL? {
        guard let project = project(projectID) else { return nil }
        let day = project.days.first { $0.id == dayID } ?? project.currentDay
        let slots = project.allSlots.filter { $0.card != nil && project.day(of: $0).id == day.id }.map(\.id)
        guard !slots.isEmpty else {
            queue.alertMessage = "\(day.label) has no cards yet, so there is nothing to report."
            return nil
        }
        return await writeReport(projectID: projectID, slotIDs: slots, day: day,
                                 base: "\(day.label) report", title: "\(project.name) · \(day.label) offload report")
    }

    /// Builds a report, reads its clips from the primary copy (in the background, at low
    /// priority), and writes JSON, HTML and PDF to `_Reports` on every drive that is plugged in.
    private func writeReport(projectID: UUID, slotIDs: [UUID], day: ShootingDay,
                             base: String, title: String) async -> URL? {
        guard let project = project(projectID),
              let report = makeReport(projectID: projectID, slotIDs: slotIDs, title: title) else { return nil }
        // Clips are read from the primary copy, never from the card.
        var folders: [String: URL] = [:]
        if let primary = project.primary, isAvailable(primary) {
            for camera in project.cameras {
                for slot in camera.slots where slotIDs.contains(slot.id) {
                    folders[slot.label] = project.cardFolder(on: primary, camera: camera, slot: slot)
                }
            }
        }
        let thumbnails = project.makesReportThumbnails
        let (filled, images) = await Task.detached(priority: .background) {
            await ReportWriter.describeClips(report, folders: folders, thumbnails: thumbnails)
        }.value
        let html = ReportHTML.render(filled, thumbnails: images, logo: ReportWriter.logoDataURI(project.reportLogoPath))
        let pdf = await ReportPDF.make(html: html)
        var written: [UUID: URL] = [:]
        var problems: [String] = []
        for destination in project.destinations where isAvailable(destination) {
            guard let folder = ReportWriter.reportsFolder(for: project, on: destination) else {
                problems.append("\(destination.name): no place for _Reports outside the card folders")
                continue
            }
            do {
                written[destination.id] = try ReportWriter.write(
                    filled, html: html, pdf: pdf,
                    to: folder.appendingPathComponent(ReportWriter.dayFolderName(day), isDirectory: true), base: base)
            } catch {
                problems.append("\(destination.name): \(error.localizedDescription)")
            }
        }
        if !problems.isEmpty {
            queue.alertMessage = "\(title) couldn't be written everywhere.\n\n" + problems.joined(separator: "\n")
        }
        return project.primary.flatMap { written[$0.id] } ?? project.destinations.lazy.compactMap { written[$0.id] }.first
    }

    // MARK: - Shooting days

    func addDay(toProject projectID: UUID) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[p].addDay()
    }

    @discardableResult
    func removeDay(_ dayID: UUID, fromProject projectID: UUID) -> Bool {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return false }
        return projects[p].removeDay(dayID)
    }

    func setCurrentDay(_ dayID: UUID, inProject projectID: UUID) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }),
              projects[p].days.contains(where: { $0.id == dayID }) else { return }
        projects[p].currentDayID = dayID
    }

    @discardableResult
    func updateDay(_ dayID: UUID, inProject projectID: UUID, date: Date, label: String) -> Bool {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return false }
        return projects[p].updateDay(dayID, date: date, label: label)
    }

    /// Whether a card can still be moved to another day: none of its copies has started, so
    /// nothing, not even an empty folder, has been made on a drive for it. Once a job is set
    /// up for it, queued or not, its folder exists and stays where it is.
    func canChangeDay(ofSlot slotID: UUID) -> Bool {
        guard let (project, _, slot) = context(ofSlot: slotID) else { return false }
        let unstarted: [LegState] = [.notStarted, .waitingForDrive, .waitingForCard]
        return slot.card != nil && project.days.count > 1
            && slot.legs.allSatisfy { unstarted.contains($0.state) && $0.claimedFolder != true && $0.jobID == nil }
            && !bindings.values.contains { $0.slotID == slotID }
    }

    /// Moves a card that hasn't started copying to another day. Refused once any copy has.
    @discardableResult
    func setDay(_ dayID: UUID, ofSlot slotID: UUID) -> Bool {
        guard canChangeDay(ofSlot: slotID), let loc = locate(slot: slotID),
              projects[loc.p].days.contains(where: { $0.id == dayID }) else { return false }
        projects[loc.p].cameras[loc.c].slots[loc.s].dayID = dayID
        projects[loc.p].cameras[loc.c].slots[loc.s].reelFolder = reelFolder(slot: loc)
        return true
    }

    /// The same card back in the slot it was removed from: the folders its copies went into
    /// are still its own. A different card, or this one shot on since, gets no such claim, so
    /// startLeg won't let it replace what is there.
    private func restoreFolders(for card: DetectedCard, slot loc: SlotLocation) {
        let slot = projects[loc.p].cameras[loc.c].slots[loc.s]
        guard let removed = slot.removedCard else { return }
        projects[loc.p].cameras[loc.c].slots[loc.s].removedCard = nil
        guard card.matches(removed.card), card.looksUnchanged(since: removed.card) else { return }
        for (l, leg) in slot.legs.enumerated() {
            if let path = folderPath(of: leg, at: loc), removed.folders.contains(path) {
                projects[loc.p].cameras[loc.c].slots[loc.s].legs[l].claimedFolder = true
            }
        }
    }

    private func folderPath(of leg: Leg, at loc: SlotLocation) -> String? {
        let project = projects[loc.p]
        let camera = project.cameras[loc.c]
        guard let destination = project.destination(leg.destinationID) else { return nil }
        return project.cardFolder(on: destination, camera: camera, slot: camera.slots[loc.s]).path
    }

    /// Takes the card off its slot, so it or another card can be assigned. Cancels the card's
    /// unfinished copies. Never deletes a file: the card isn't touched, and whatever already
    /// reached the drives stays there.
    func removeCard(fromSlot slotID: UUID) {
        guard let loc = locate(slot: slotID) else { return }
        let project = projects[loc.p]
        let slot = project.cameras[loc.c].slots[loc.s]
        guard let card = slot.card else { return }

        for (jobID, binding) in bindings where binding.slotID == slotID {
            unbind(jobID)
            guard let job = queue.jobs.first(where: { $0.id == jobID }) else { continue }
            // The job stays in the classic list as an ordinary one, so running it again there
            // must ask before replacing files, like any other. Not until it has stopped: a
            // question must not pop up while it is being cancelled.
            if job.state == .finished {
                job.replacesExisting = false
            } else {
                jobWatchers[jobID] = job.$state.filter { $0 == .finished }.sink { [weak self, weak job] _ in
                    job?.replacesExisting = false
                    DispatchQueue.main.async { self?.jobWatchers[jobID] = nil }
                }
                queue.cancelJob(job)
            }
        }
        forgetLegs(slot.legs.map(\.id), of: project)
        dropCardCheck(slot, of: project)

        let folders = slot.legs.filter(\.ownsFolder).compactMap { folderPath(of: $0, at: loc) }
        var cleared = slot
        cleared.card = nil
        cleared.assignedAt = nil
        cleared.backupsReleased = false
        cleared.reelFolder = nil
        cleared.dayID = nil
        cleared.cardCheck = nil
        cleared.report = nil
        cleared.removedCard = folders.isEmpty ? nil
            : RemovedCard(card: card, folders: folders, dayID: project.day(of: slot).id)
        // New legs, with new ids: nothing found out about this card may carry over to the next.
        cleared.legs = slot.legs.map { Leg(destinationID: $0.destinationID) }
        projects[loc.p].cameras[loc.c].slots[loc.s] = cleared

        // The camera's look was learned from a card that may have been the wrong one.
        if projects[loc.p].cameras[loc.c].slots.allSatisfy({ $0.card == nil }) {
            projects[loc.p].cameras[loc.c].signature = nil
        }
    }

    /// Whether removing the card would stop a copy that is set up or running.
    func hasUnfinishedCopies(slotID: UUID) -> Bool {
        guard let (_, _, slot) = context(ofSlot: slotID) else { return false }
        return slot.legs.contains { liveJob(forLeg: $0.id) != nil }
    }

    /// The slot a card belongs in, without assigning it: the slot it was assigned to before,
    /// else the next empty slot of the camera whose card folders look the same, else the
    /// first empty slot.
    func suggestedSlot(for card: DetectedCard, in project: IngestProject) -> CardSlot? {
        if let known = project.allSlots.first(where: { holds(card, slot: $0, in: project) }) {
            return known
        }
        let signature = CardDetection.signature(of: card.topLevelNames)
        if !signature.isEmpty,
           let camera = project.cameras.first(where: { $0.signature == signature }),
           let slot = camera.slots.first(where: { $0.card == nil }) {
            return slot
        }
        return project.allSlots.first { $0.card == nil }
    }

    /// A card whose reel name says it came from a different camera than the slot it would go in.
    struct CameraMismatch {
        let reel: String
        let slot: CardSlot
        let camera: Camera
        /// The next empty slot of the camera the reel name points to, if there is one.
        let betterSlot: CardSlot?

        var message: String {
            "This card's reel is \(reel), but \(slot.label) is \(Self.article(camera.label)) \(camera.label) slot."
        }

        /// "an A-cam", "a B-cam": by how a lone letter sounds, else by the word's first letter.
        static func article(_ label: String) -> String {
            let first = label.prefix(1).uppercased()
            let lone = label.dropFirst().first.map { !$0.isLetter } ?? true
            return (lone ? "AEFHILMNORSX" : "AEIOU").contains(first) && !first.isEmpty ? "an" : "a"
        }
    }

    /// Compares a camera letter from a reel name with the prefix of the camera owning `slot`.
    private func mismatch(letter: String?, reel: String?, slot: CardSlot, in project: IngestProject) -> CameraMismatch? {
        func letters(_ camera: Camera) -> String? {
            let first = camera.cardPrefix.trimmingCharacters(in: .whitespaces).prefix(1).uppercased()
            return first.first?.isLetter == true ? first : nil
        }
        guard let letter, let reel,
              let camera = project.cameras.first(where: { $0.slots.contains { $0.id == slot.id } }),
              let mine = letters(camera), mine != letter else { return nil }
        let better = project.cameras.first { letters($0) == letter }?.slots.first { $0.card == nil }
        return CameraMismatch(reel: reel, slot: slot, camera: camera, betterSlot: better)
    }

    /// Whether a detected card looks like it belongs to a different camera than the one whose
    /// slot is suggested for it. Only ever a warning: the user decides.
    func cameraMismatch(for card: DetectedCard, in project: IngestProject) -> CameraMismatch? {
        guard let slot = suggestedSlot(for: card, in: project) else { return nil }
        let letter = CardDetection.reelCameraLetter(topLevelNames: card.topLevelNames, volumeName: card.name)
        return mismatch(letter: letter, reel: card.reelName, slot: slot, in: project)
    }

    /// The same, for a card already in a slot.
    func cameraMismatch(of slot: CardSlot, in project: IngestProject) -> CameraMismatch? {
        guard let card = slot.card else { return nil }
        let letter = CardDetection.reelCameraLetter(topLevelNames: card.topLevelNames, volumeName: card.volumeName)
        return mismatch(letter: letter, reel: card.reelName, slot: slot, in: project)
    }

    /// The slot to offer first: the suggested one, or the right camera's if that one is wrong.
    func offeredSlot(for card: DetectedCard, in project: IngestProject) -> CardSlot? {
        cameraMismatch(for: card, in: project)?.betterSlot ?? suggestedSlot(for: card, in: project)
    }

    /// Whether a project copies *to* this volume, so it must not be offered as a card.
    func isDestination(_ card: DetectedCard) -> Bool {
        projects.contains { project in
            project.destinations.contains { destination in
                if let mine = card.volumeUUID, let theirs = destination.volumeUUID { return mine == theirs }
                return destination.rootPath == card.url.path || destination.rootPath.hasPrefix(card.url.path + "/")
            }
        }
    }

    /// The slot this mounted card is assigned to, in any project.
    func assignedSlot(for card: DetectedCard) -> (project: IngestProject, slot: CardSlot)? {
        for project in projects {
            if let slot = project.allSlots.first(where: { holds(card, slot: $0, in: project) }) {
                return (project, slot)
            }
        }
        return nil
    }

    // MARK: - Legs to jobs

    /// Creates the leg's job, or records what it is waiting for. Returns true if a job was made.
    @discardableResult
    private func startLeg(_ legID: UUID, autoStart: Bool) -> Bool {
        guard let (loc, l) = locate(leg: legID) else { return false }
        let project = projects[loc.p]
        let camera = project.cameras[loc.c]
        let slot = camera.slots[loc.s]
        let leg = slot.legs[l]
        guard let card = slot.card, let destination = project.destination(leg.destinationID),
              liveJob(forLeg: legID) == nil else { return false }

        guard isAvailable(destination) else {
            updateLeg(legID) {
                $0.state = .waitingForDrive
                $0.note = "Copies to \(destination.name) wait until you plug it in. Nothing else is held up."
            }
            return false
        }
        guard let root = sourceRoot(for: leg, project: project, camera: camera, slot: slot) else {
            updateLeg(legID) {
                if readsCard(leg, in: project) {
                    $0.state = .waitingForCard
                    $0.note = cardRootURL(card) != nil
                        ? "The card in the reader named \(card.volumeName) isn't what it was when the primary copy "
                            + "was made from it (formatted or shot on again?), so it isn't read for \(slot.label). "
                            + "Assign it to a new slot to copy what is on it now."
                        : "Insert \(card.volumeName) to continue."
                } else {
                    $0.state = .waitingForDrive
                    $0.note = "Waiting for \(project.primary?.name ?? "the primary drive"), which this backup copies from."
                }
            }
            return false
        }

        let excluded = namesToLeave(for: leg, project: project, slot: slot)
        let sources = CardDetection.visibleTopLevelEntries(of: root, excluding: excluded)
        guard !sources.isEmpty else {
            updateLeg(legID) {
                $0.state = .failed(0)
                $0.nothingToCopy = true
                $0.note = "Nothing to copy: \(root.lastPathComponent) has no visible files or folders."
            }
            return false
        }

        // A backup released from a failed primary copies only what the primary verified. The
        // rest of the primary's folder is not known to match the card: a file that failed
        // verification is left where it landed, so copying the folder would spread it.
        var keeping: Set<String>?
        if !readsCard(leg, in: project), let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }),
           primaryLeg.state != .verified {
            let failed = Set(primaryLeg.failures.map(\.relativePath))
            let verified = (checksums(forLeg: primaryLeg.id) ?? [:]).keys.filter { !failed.contains($0) }
            guard !verified.isEmpty else {
                updateLeg(legID) {
                    $0.state = .held
                    $0.note = "The primary copy has no verified files to back up yet."
                }
                return false
            }
            keeping = Set(verified)
        }

        let folder = project.cardFolder(on: destination, camera: camera, slot: slot)
        // Project jobs replace what is in the card folder without asking, so the folder must
        // be this leg's. One that already holds files this leg never put there belongs to
        // something else (another project with the same folder names, say): leave it alone.
        guard leg.ownsFolder || CardDetection.visibleTopLevelEntries(of: folder).isEmpty else {
            updateLeg(legID) {
                $0.state = .failed(0)
                $0.note = "\(folder.path) already holds files that didn't come from this card, so nothing "
                    + "was copied there. Move them somewhere else, then Re-queue."
            }
            return false
        }
        // An earlier attempt may have left folders here that can't be written into.
        if leg.ownsFolder { Self.makeWritable(folder, throughout: true) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            updateLeg(legID) {
                $0.state = .failed(0)
                $0.note = "Couldn't create \(folder.path): \(error.localizedDescription)"
            }
            return false
        }

        // The card check compares the scan with everything under the source, so it can't run
        // on a scan that leaves files out on purpose. The hash chain still checks that job:
        // every file it copies must match the checksum the primary read off the card.
        var audit: (@Sendable (TransferPlan) -> [String])?
        if keeping == nil {
            audit = { CardCensus.problems(root: root, excluding: excluded, plan: $0) }
        }
        let job = makeJob(name: "\(project.name) · \(slot.label) → \(destination.name)",
                          sources: sources, destination: folder, project: project,
                          keeping: keeping, audit: audit)
        bind(job, JobBinding(projectID: project.id, slotID: slot.id, legID: legID, role: .main,
                             readsCard: readsCard(leg, in: project)))
        copyCardFirst(job, in: project)
        legMainJobs[legID] = job.id
        legChecksums[legID] = nil
        // From here this folder is this slot's. A card removed from another slot that used the
        // same folder can't have it back.
        for (p, c, s) in slotIndices where projects[p].cameras[c].slots[s].id != slot.id {
            projects[p].cameras[c].slots[s].removedCard?.folders.removeAll { $0 == folder.path }
        }
        updateLeg(legID) {
            $0.resetResults()
            $0.claimedFolder = true
            $0.state = .queued
            $0.jobID = job.id
            $0.copiesSubset = keeping != nil ? true : nil
        }
        enqueue(job, autoStart: autoStart)
        return true
    }

    /// VeriCopy's own files at the top of a primary copy, which a backup of it leaves out: the
    /// checksum manifest, and the ASC MHL history, unless that came off the card.
    private func namesToLeave(for leg: Leg, project: IngestProject, slot: CardSlot) -> Set<String> {
        guard !readsCard(leg, in: project) else { return [] }
        var names: Set<String> = [project.manifestName(for: slot)]
        let primaryMap = slot.legs.first { isPrimary($0, in: project) }.flatMap { checksums(forLeg: $0.id) } ?? [:]
        if !primaryMap.keys.contains(where: { $0.hasPrefix(ASCMHL.folderName + "/") }) {
            names.insert(ASCMHL.folderName)
        }
        return names
    }

    /// An ordinary queue job, set up the way a person would in the window.
    private func makeJob(name: String, sources: [URL], destination: URL, project: IngestProject,
                         keeping: Set<String>? = nil,
                         audit: (@Sendable (TransferPlan) -> [String])? = nil) -> TransferJob {
        let job = queue.newJob(select: false)
        // First, before anything else: otherwise the algorithm and verification didSets below
        // would overwrite the user's saved defaults with this project's choices.
        job.persistsSettings = false
        // The queue would write an ASC MHL in every folder off the card, into copies that
        // backups are reading. Card projects write one per card instead (see `writeMHL`).
        job.writesASCMHL = false
        // The card folder is this card's (startLeg checks), so what is there is replaced.
        job.replacesExisting = true
        job.name = name
        job.mode = .copy
        job.algorithm = project.algorithm
        job.verification = project.verification
        job.destination = destination
        job.addSources(sources, keeping: keeping, audit: audit) // scans on a background task; the queue waits for it
        return job
    }

    /// Puts a new job that reads a card ahead of waiting ones that read a drive, in any
    /// project, so the reader isn't idle while backups catch up. Called once, as the job is
    /// made. Cards stay in the order they were assigned, and jobs that aren't Visual Ingest's
    /// are never passed.
    private func copyCardFirst(_ job: TransferJob, in project: IngestProject) {
        guard project.copiesCardsFirst, bindings[job.id]?.readsCard == true else { return }
        queue.placeQueuedJob(job) { bindings[$0.id]?.readsCard == false }
    }

    /// Puts a job in front of the queue, or, with `autoStart` off, sets it up to wait for
    /// Start Copying.
    ///
    /// A running queue takes a job created mid-run by itself: the run loop picks up new ready
    /// jobs (and waits for ones still scanning) after each job. A job that waits is held back
    /// from that run instead. An idle queue is started for this job only, so drafts the user
    /// set up by hand in the classic list stay where they are; the project jobs already
    /// queued are then let in, but not the ones waiting for their own Start Copying.
    private func enqueue(_ job: TransferJob, autoStart: Bool) {
        if autoStart {
            awaitingStart.remove(job.id)
        } else {
            awaitingStart.insert(job.id)
        }
        if queue.queueActive {
            if autoStart {
                queue.addToQueue(job)
            } else {
                queue.holdBack(job)
            }
            return
        }
        guard autoStart else { return }
        queue.startQueue(startingWith: job, only: true)
        for other in queue.jobs where other !== job && other.state == .draft && bindings[other.id] != nil
            && !awaitingStart.contains(other.id) {
            queue.addToQueue(other)
        }
    }

    /// The card has a copy set up that nothing will run until Start Copying (or the classic
    /// window's Start) is pressed: the queue is idle, or this run left it out.
    func isWaitingToStart(slotID: UUID) -> Bool {
        guard let (_, _, slot) = context(ofSlot: slotID) else { return false }
        return slot.legs.contains { leg in liveJob(forLeg: leg.id).map { isWaitingToStart($0) } ?? false }
    }

    /// A project job with work set up that the queue will not run by itself.
    func isWaitingToStart(_ job: TransferJob) -> Bool {
        job.hasWorkSetUp && (!queue.queueActive || queue.isHeldBack(job))
    }

    private var slotIndices: [(Int, Int, Int)] {
        projects.indices.flatMap { p in
            projects[p].cameras.indices.flatMap { c in
                projects[p].cameras[c].slots.indices.compactMap { s in
                    projects[p].cameras[c].slots[s].removedCard == nil ? nil : (p, c, s)
                }
            }
        }
    }

    private func bind(_ job: TransferJob, _ binding: JobBinding) {
        bindings[job.id] = binding
        // `$state` publishes before the value is stored, and hands over the new value. The
        // summary is set before the state in QueueViewModel.run, so it is final by then.
        // Handling `.finished` here, inside that same turn, matters: a backup job created now
        // is already scanning when the run loop next looks for work, so the run carries on
        // instead of ending and restarting.
        jobWatchers[job.id] = job.$state
            .dropFirst()
            .sink { [weak self, weak job] state in
                guard let self, let job else { return }
                self.jobStateChanged(job, to: state)
            }
        resumeWatchers[job.id] = job.$resumeIssue
            .dropFirst()
            .compactMap { $0 }
            .sink { [weak self, weak job] issue in
                guard let self, let job, let binding = self.bindings[job.id] else { return }
                self.updateLeg(binding.legID) { if $0.state == .interrupted { $0.note = issue } }
            }
        // The board says "Scanning" or "No files found" from the job's scan, which the board
        // does not observe itself. `$scansInFlight` publishes before the value is stored, but
        // the scan's files are merged before the count drops, so they are in place by then.
        scanWatchers[job.id] = job.$scansInFlight
            .dropFirst()
            .sink { [weak self, weak job] count in
                guard let self, let job else { return }
                self.objectWillChange.send()
                if count == 0, job.state == .draft, job.items.isEmpty {
                    self.queue.alertMessage = "\(job.name): no files were found to copy, so this copy "
                        + "can't start. Nothing was copied. Check the card's contents in Finder."
                    // A job with no files can never start, so it would sit in the queue for
                    // good and its leg would never finish. Taking it off the queue settles the
                    // leg: a one-file retry whose file is gone records the file as failed, ready
                    // to retry; a card's copy fails as "nothing to copy", ready to re-queue.
                    if self.bindings[job.id] != nil {
                        Task { @MainActor [weak self] in self?.queue.cancelJob(job) }
                    }
                }
            }
    }

    private func unbind(_ jobID: UUID) {
        bindings[jobID] = nil
        awaitingStart.remove(jobID)
        jobWatchers[jobID] = nil
        scanWatchers[jobID] = nil
        resumeWatchers[jobID] = nil
        resumedFromBoard.remove(jobID)
        resumeChecks[jobID] = nil
    }

    private func jobStateChanged(_ job: TransferJob, to state: JobState) {
        guard let binding = bindings[job.id] else { return }
        switch state {
        case .draft:
            // Run Again or Resume from the classic list.
            updateLeg(binding.legID) {
                guard binding.role == .main || $0.state == .interrupted else { return }
                $0.state = .queued
                $0.note = nil
            }
        case .running:
            // However it was started (the classic window's Start runs every ready job), it
            // no longer waits for Start Copying.
            awaitingStart.remove(job.id)
            updateLeg(binding.legID) {
                $0.state = .running
                if $0.startedAt == nil { $0.startedAt = Date() }
                if job.resumeInfo == nil, binding.role == .main, !job.scanErrors.isEmpty {
                    $0.scanProblems = Array(job.scanErrors.prefix(200))
                }
            }
            if job.resumeInfo != nil, binding.role == .main { checkResumedCard(job, binding) }
            if resumedFromBoard.remove(job.id) != nil {
                for other in queue.jobs where other !== job && other.state == .draft && bindings[other.id] != nil
                    && !awaitingStart.contains(other.id) {
                    queue.addToQueue(other)
                }
            }
        case .paused:
            break
        case .interrupted:
            // A drive went away, or a resume couldn't start. The job keeps its place.
            resumeChecks[job.id] = nil
            updateLeg(binding.legID) {
                $0.state = .interrupted
                $0.note = job.resumeIssue ?? "This copy was interrupted. Resume carries on from where it stopped."
            }
        case .finished:
            switch binding.role {
            case .main: mainJobFinished(job, binding)
            case .item(let path): itemJobFinished(job, binding, relativePath: path)
            }
        }
    }

    /// Lists the source of a resuming job and compares it with the saved file list. A job that
    /// resumes doesn't scan again, so anything that has changed on the card since (a card shot
    /// on or formatted, say) would go unnoticed, and the card could be called safe to format.
    private func checkResumedCard(_ job: TransferJob, _ binding: JobBinding) {
        guard let (loc, l) = locate(leg: binding.legID) else { return }
        let project = projects[loc.p]
        let camera = project.cameras[loc.c]
        let slot = camera.slots[loc.s]
        let leg = slot.legs[l]
        guard leg.copiesSubset != true else { return }
        var plan = TransferPlan()
        plan.items = job.items
        let root = sourceRoot(for: leg, project: project, camera: camera, slot: slot)
        let excluded = namesToLeave(for: leg, project: project, slot: slot)
        let identity = readsCard(leg, in: project) ? slot.card : nil
        let items = plan
        let check = ResumeCheck {
            guard let root else { return ["The card couldn't be found to check it"] }
            var problems: [String] = []
            if let identity, let now = Self.mountedCard(at: root, identity: identity),
               !now.looksUnchanged(since: identity) {
                problems.append("\(identity.volumeName) has changed since this copy began")
            }
            return problems + CardCensus.problems(root: root, excluding: excluded, plan: items)
        }
        resumeChecks[job.id] = check
        Task.detached(priority: .userInitiated) { _ = check.problems }
    }

    /// Whether a finished job proves its files reached the drive intact.
    private func isVerified(_ job: TransferJob) -> Bool {
        guard let summary = job.summary else { return false }
        return !summary.cancelled
            && summary.failed == 0
            && summary.fatalError == nil
            && summary.skipped == 0 // a skipped file was never read back
            && job.verification != .off
            && job.unverifiedFileCount == 0
    }

    /// The files in a finished job that kept it from verifying. Paths are as the camera wrote
    /// them, relative to the card folder, so they can be found again on the card.
    private static func failures(in items: [FileItem], prefix: String) -> [LegFailure] {
        items.compactMap { item in
            let path = prefix.isEmpty ? item.relativePath : prefix + "/" + item.relativePath
            switch item.status {
            case .failed:
                return LegFailure(relativePath: path, size: item.size,
                                  message: item.message ?? "Failed", kind: .copy)
            case .skipped:
                return LegFailure(relativePath: path, size: item.size,
                                  message: "Skipped: a file with this name was already there, so it wasn't verified.",
                                  kind: .unverified)
            case .doneNoVerify where !item.isSymlink:
                return LegFailure(relativePath: path, size: item.size,
                                  message: "Copied without being read back.", kind: .unverified)
            default:
                return nil
            }
        }
    }

    /// Checksums of a job's verified files, keyed by card-relative path.
    private static func checksums(in items: [FileItem], prefix: String) -> [String: String] {
        var map: [String: String] = [:]
        for item in items where item.status == .done {
            guard let checksum = item.checksum else { continue }
            let path = ChecksumManifest.manifestPath(for: item)
            map[prefix.isEmpty ? path : prefix + "/" + path] = checksum
        }
        return map
    }

    private func mainJobFinished(_ job: TransferJob, _ binding: JobBinding) {
        guard legMainJobs[binding.legID] == job.id,
              let (loc, l) = locate(leg: binding.legID) else { return }
        let project = projects[loc.p]
        let leg = projects[loc.p].cameras[loc.c].slots[loc.s].legs[l]
        let primary = isPrimary(leg, in: project)
        let summary = job.summary ?? TransferSummary()

        // What the scans of this card couldn't account for: now, before an interruption, and
        // as it resumed.
        var seen = Set<String>()
        let scanProblems = ((leg.scanProblems ?? []) + job.scanErrors
            + (resumeChecks.removeValue(forKey: job.id)?.problems ?? [])).filter { seen.insert($0).inserted }

        legChecksums[leg.id] = Self.checksums(in: job.items, prefix: "")
        updateLeg(leg.id) {
            $0.fileCount = job.items.count
            $0.verifiedCount = job.statusCounts.verified
            $0.totalBytes = job.totalBytes
            $0.finishedAt = job.finishedAt ?? Date()
            $0.elapsed = summary.elapsed
            $0.failures = Self.failures(in: job.items, prefix: "")
                // A file the scan couldn't read was never in the job, so nothing else would
                // say it is missing. It must keep the card from being called safe to format.
                + scanProblems.prefix(200).map {
                    LegFailure(relativePath: $0, size: 0,
                               message: "Not copied. Re-queue this card to read it again.", kind: .unverified)
                }
            $0.note = nil
        }

        // Taken off the queue (see `bind`) because its scan found nothing it could copy.
        if summary.cancelled, job.items.isEmpty, job.scansInFlight == 0 {
            let source = readsCard(leg, in: project)
                ? projects[loc.p].cameras[loc.c].slots[loc.s].card?.volumeName ?? "the card"
                : "the primary copy"
            updateLeg(leg.id) {
                $0.state = .failed($0.failures.count)
                if $0.failures.isEmpty {
                    $0.nothingToCopy = true
                    $0.note = "Nothing to copy: no files were found on \(source). Check it in Finder, then Re-queue."
                } else {
                    $0.note = "\(source.prefix(1).uppercased() + source.dropFirst()) couldn't be read, so nothing "
                        + "was copied. Re-queue to read it again."
                }
            }
            return
        }
        if summary.cancelled {
            updateLeg(leg.id) {
                $0.state = .cancelled
                $0.note = "Cancelled before it finished. Re-queue to copy it again."
            }
            if primary { holdBackups(slotID: binding.slotID) }
            return
        }
        if let fatal = summary.fatalError {
            updateLeg(leg.id) {
                $0.state = .failed($0.failures.count)
                $0.note = fatal
            }
            if primary { holdBackups(slotID: binding.slotID) }
            considerReport(slotID: binding.slotID)
            return
        }
        if !isVerified(job) && project.verification == .off {
            updateLeg(leg.id) { $0.note = "Verification is off, so this copy can't be called verified." }
        }
        settleLeg(leg.id)
    }

    private func itemJobFinished(_ job: TransferJob, _ binding: JobBinding, relativePath: String) {
        legItemJobs[binding.legID]?.remove(job.id)
        updateLeg(binding.legID) { $0.itemJobs?[job.id.uuidString] = nil }
        unbind(job.id)
        let item = job.items.first
        // What the card held when the primary first read it. A file copied again must still
        // match that, whichever drive it lands on: otherwise the card itself (or its reader)
        // gave something different this time, and neither read can be trusted.
        let primaryLeg = context(ofSlot: binding.slotID).flatMap { found in
            found.slot.legs.first { isPrimary($0, in: found.project) }
        }
        let isPrimaryLeg = primaryLeg?.id == binding.legID
        // A file copied again because the card read differently the second time: which read
        // was right is what this copy and the next re-read decide, so it isn't held to the first.
        let copiedAgain = isPrimaryLeg
            && context(ofSlot: binding.slotID)?.slot.cardCheck?.copiedAgain?.contains(relativePath) == true
        let expected = copiedAgain ? nil : primaryLeg.flatMap { checksums(forLeg: $0.id)?[relativePath] }
        // The file must also be where it was meant to go: a copy put under another name
        // leaves whatever is at this path unchecked.
        if isVerified(job), let item, item.status == .done, item.destinationName == nil,
           let checksum = item.checksum {
            var map = checksums(forLeg: binding.legID) ?? [:]
            if let expected, expected.caseInsensitiveCompare(checksum) != .orderedSame {
                // The primary keeps its original checksum: it is what the backups are held to.
                if !isPrimaryLeg { map[relativePath] = nil }
                legChecksums[binding.legID] = map
                updateLeg(binding.legID) {
                    $0.failures.removeAll { $0.relativePath == relativePath }
                    $0.failures.append(LegFailure(
                        relativePath: relativePath, size: item.size,
                        message: "Copied again, but it still doesn't match the checksum read off the card the "
                            + "first time. The card, the card reader or the copy it came from may be failing.",
                        kind: .hashMismatch))
                }
            } else {
                map[relativePath] = checksum
                legChecksums[binding.legID] = map
                updateLeg(binding.legID) {
                    $0.failures.removeAll { $0.relativePath == relativePath }
                    $0.fileCount = max($0.fileCount, map.count)
                }
            }
            updateLeg(binding.legID) { leg in
                let failed = Set(leg.failures.map(\.relativePath))
                leg.verifiedCount = map.keys.filter { !failed.contains($0) }.count
            }
        } else {
            // A backup's old checksum for this file is no longer what is on the drive.
            if !isPrimaryLeg, var map = checksums(forLeg: binding.legID), map[relativePath] != nil {
                map[relativePath] = nil
                legChecksums[binding.legID] = map
            }
            let message = job.summary?.fatalError ?? item?.message
                ?? (job.summary?.cancelled == true ? "Cancelled" : "Failed again")
            updateLeg(binding.legID) {
                $0.failures.removeAll { $0.relativePath == relativePath }
                $0.failures.append(LegFailure(relativePath: relativePath, size: item?.size ?? 0,
                                              message: message, kind: .copy))
            }
        }
        if legItemJobs[binding.legID]?.isEmpty ?? true {
            legItemJobs[binding.legID] = nil
            settleLeg(binding.legID)
        }
    }

    /// Decides a leg's outcome from its checksums and failures, then moves the card along:
    /// a verified primary releases its backups, a failed one holds them, and a backup is
    /// compared against what the primary read off the card.
    private func settleLeg(_ legID: UUID) {
        guard let (loc, l) = locate(leg: legID) else { return }
        let project = projects[loc.p]
        let camera = project.cameras[loc.c]
        let slot = camera.slots[loc.s]
        defer { considerReport(slotID: slot.id) }
        let leg = slot.legs[l]
        guard let destination = project.destination(leg.destinationID) else { return }
        let map = checksums(forLeg: legID) ?? [:]
        let verificationOn = project.verification != .off

        if isPrimary(leg, in: project) {
            let failures = leg.failures
            let ok = failures.isEmpty && verificationOn && !map.isEmpty
            // A file copied again that still didn't match keeps its original checksum in the
            // map (the backups are held to it), so it is counted once, as a mismatch.
            let failedPaths = Set(failures.map(\.relativePath))
            let matched = map.keys.filter { !failedPaths.contains($0) }.count
            let mismatched = failures.filter { $0.kind == .hashMismatch }.count
            updateLeg(legID) {
                $0.hashCheck = HashCheck(total: matched + failures.count, matched: matched,
                                         mismatched: mismatched, missing: failures.count - mismatched, extra: 0)
                $0.state = ok ? .verified : .failed(failures.count)
            }
            saveChecksums(map, legID: legID, project: project, slot: slot,
                          folder: project.cardFolder(on: destination, camera: camera, slot: slot),
                          writeManifest: ok)
            if ok {
                writeMHL(legID: legID)
                scheduleBackups(slotID: slot.id)
                recheckBackups(slotID: slot.id)
                if project.rereadsCard { startCardCheck(slotID: slot.id) }
            } else {
                holdBackups(slotID: slot.id)
                // A backup waiting on the primary for files only it has hears how that went.
                recheckBackups(slotID: slot.id)
            }
            return
        }

        // A backup: every checksum must match the one read off the card by the primary leg.
        // That proves the backup equals the card, not merely the copy it was made from. Only
        // files the primary has verified count: one it is still failing on isn't settled yet.
        let primaryLeg = slot.legs.first { isPrimary($0, in: project) }
        let primaryFailed = Set(primaryLeg?.failures.map(\.relativePath) ?? [])
        let primaryMap = (primaryLeg.flatMap { checksums(forLeg: $0.id) } ?? [:])
            .filter { !primaryFailed.contains($0.key) }
        let check = HashCheck.compare(primary: primaryMap, leg: map)
        let mismatchedPaths = primaryMap.keys.filter { path in
            guard let actual = map[path] else { return false }
            return actual.caseInsensitiveCompare(primaryMap[path] ?? "") != .orderedSame
        }.sorted()
        let source = readsCard(leg, in: project) ? "" : " and to the primary"
        updateLeg(legID) {
            $0.hashCheck = check
            // Mismatches are worked out again from the checksums. One whose checksum isn't in
            // the map is kept: a retry copied it again and it still didn't match.
            $0.failures.removeAll { $0.kind == .hashMismatch && map[$0.relativePath] != nil }
            for path in mismatchedPaths {
                $0.failures.append(LegFailure(
                    relativePath: path, size: 0,
                    message: "Its checksum here doesn't match the one read off the card. The copy it was made "
                        + "from may have changed after it was verified. Retry Failed Files copies it again "
                        + "from the card, to this drive\(source).",
                    kind: .hashMismatch))
            }
        }
        let failures = projects[loc.p].cameras[loc.c].slots[loc.s].legs[l].failures

        // Files the card has that this drive doesn't (a primary fixed by a retry after its
        // backups ran): copy just those. Files that already failed here are left to the user.
        let primaryVerified = primaryLeg?.state == .verified
        let failedPaths = Set(failures.map(\.relativePath))
        let missing = primaryMap.keys.filter { map[$0] == nil && !failedPaths.contains($0) }.sorted()
        if primaryVerified, !missing.isEmpty, legItemJobs[legID] == nil,
           launchItemJobs(legID: legID, paths: missing, reason: "top-up") {
            return
        }

        // Files this drive has that the primary never read (not even as a failure): the card
        // held more when this backup read it. The card isn't safe to format until the primary
        // has them too, so the backup doesn't pass either. When it read them off the card, the
        // primary copies just those files from the card, and this backup is checked again then.
        let extraPaths = map.keys.filter { primaryMap[$0] == nil && !primaryFailed.contains($0) }.sorted()
        var primaryToppingUp = false
        if !extraPaths.isEmpty, primaryVerified, readsCard(leg, in: project), let primaryLeg,
           legItemJobs[primaryLeg.id] == nil, liveJob(forLeg: primaryLeg.id) == nil {
            primaryToppingUp = launchItemJobs(legID: primaryLeg.id, paths: extraPaths, reason: "top-up")
        }

        let ok = failures.isEmpty && verificationOn && !map.isEmpty && check.mismatched == 0 && check.missing == 0
            && extraPaths.isEmpty
        if check.mismatched > 0 {
            updateLeg(legID) {
                $0.note = "Hash check failed: \(check.mismatched) file\(check.mismatched == 1 ? "" : "s") on "
                    + "\(destination.name) \(check.mismatched == 1 ? "doesn't" : "don't") match the card."
            }
        } else if !extraPaths.isEmpty {
            let n = extraPaths.count
            let them = n == 1 ? "it" : "them"
            let next = primaryToppingUp
                ? "Copying \(them) to the primary now; this backup is checked again after."
                : primaryVerified
                    ? "Re-queue the primary copy to copy \(them) from the card."
                    : "This backup is checked again once the primary copy is fixed."
            updateLeg(legID) {
                $0.note = "\(n) file\(n == 1 ? "" : "s") on \(destination.name) \(n == 1 ? "isn't" : "aren't") in the "
                    + "primary copy, so the card isn't safe to format yet. \(next)"
            }
        } else if ok {
            updateLeg(legID) { $0.note = nil }
        }
        updateLeg(legID) { $0.state = ok ? .verified : .failed(failures.count + check.missing + extraPaths.count) }
        if ok { writeMHL(legID: legID) }
        saveChecksums(map, legID: legID, project: project, slot: slot,
                      folder: project.cardFolder(on: destination, camera: camera, slot: slot),
                      writeManifest: ok)
    }

    /// Backups wait for a verified primary, or for the user to release them.
    private func holdBackups(slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID), !slot.backupsReleased else { return }
        for leg in slot.legs where !isPrimary(leg, in: project) {
            switch leg.state {
            case .notStarted, .waitingForDrive, .waitingForCard:
                updateLeg(leg.id) {
                    $0.state = .held
                    $0.note = "Held until the primary copy's failed files are fixed, so a bad copy never spreads."
                }
            default:
                break
            }
        }
    }

    /// Starts the backups of a card whose primary verified (or whose hold was released).
    private func scheduleBackups(slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID), slot.card != nil,
              let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }),
              primaryLeg.state == .verified || slot.backupsReleased else { return }
        // A file the card read differently the second time isn't settled: backups wait.
        if project.rereadsCard, slot.cardCheck?.failures.isEmpty == false, !slot.backupsReleased { return }
        for leg in slot.legs where !isPrimary(leg, in: project) {
            switch leg.state {
            case .notStarted, .waitingForDrive, .waitingForCard, .held:
                startLeg(leg.id, autoStart: true)
            default:
                break
            }
        }
    }

    /// The primary's checksums changed (a retry fixed a file), so backups that already
    /// finished are compared again, and any file they lack is copied to them.
    private func recheckBackups(slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID) else { return }
        // Only backups that copied something: one refused its folder, or that found nothing,
        // has nothing to compare, and a top-up must never land in a folder it doesn't own.
        for leg in slot.legs where !isPrimary(leg, in: project) && liveJob(forLeg: leg.id) == nil
            && leg.ownsFolder && leg.nothingToCopy != true {
            if leg.state == .verified || leg.state.isFailed { settleLeg(leg.id) }
        }
    }

    /// One job per file, each landing in that file's own folder on the drive, so the folder
    /// structure is kept. A file already there is replaced (see `makeJob`). `fromCard` reads
    /// the card even for a backup that usually copies the primary copy.
    @discardableResult
    private func launchItemJobs(legID: UUID, paths: [String], reason: String, fromCard: Bool = false) -> Bool {
        guard !paths.isEmpty, let (loc, l) = locate(leg: legID) else { return false }
        let project = projects[loc.p]
        let camera = project.cameras[loc.c]
        let slot = camera.slots[loc.s]
        let leg = slot.legs[l]
        guard let destination = project.destination(leg.destinationID) else { return false }
        guard isAvailable(destination) else {
            updateLeg(legID) { $0.note = "Plug in \(destination.name) to \(reason)." }
            return false
        }
        let readsTheCard = fromCard || readsCard(leg, in: project)
        guard let root = fromCard ? cardRoot(of: slot, in: project)
                : sourceRoot(for: leg, project: project, camera: camera, slot: slot) else {
            updateLeg(legID) {
                $0.note = readsTheCard
                    ? (cardRootURL(slot.card) != nil
                        ? "\(slot.card?.volumeName ?? "The card") has changed since it was copied, so it can't be read to \(reason)."
                        : "Insert \(slot.card?.volumeName ?? "the card") to \(reason).")
                    : "Plug in \(project.primary?.name ?? "the primary drive") to \(reason)."
            }
            return false
        }
        let folder = project.cardFolder(on: destination, camera: camera, slot: slot)
        var created: [TransferJob] = []
        for path in paths {
            let parent = (path as NSString).deletingLastPathComponent
            let target = parent.isEmpty ? folder : folder.appendingPathComponent(parent, isDirectory: true)
            // Each folder on the way down must take a new file, whatever an earlier copy left.
            Self.makeWritable(folder, throughout: false)
            var step = folder
            for component in parent.split(separator: "/") {
                step = step.appendingPathComponent(String(component), isDirectory: true)
                Self.makeWritable(step, throughout: false)
            }
            do {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            } catch {
                continue
            }
            let fileName = (path as NSString).lastPathComponent
            let job = makeJob(name: "\(project.name) · \(slot.label) → \(destination.name) · \(reason) \(fileName)",
                              sources: [root.appendingPathComponent(path)], destination: target, project: project)
            bind(job, JobBinding(projectID: project.id, slotID: slot.id, legID: legID, role: .item(path),
                                 readsCard: readsTheCard))
            copyCardFirst(job, in: project)
            created.append(job)
        }
        guard !created.isEmpty else { return false }
        legItemJobs[legID, default: []].formUnion(created.map(\.id))
        updateLeg(legID) {
            $0.state = .queued
            $0.note = nil
            for job in created {
                if let binding = bindings[job.id], case .item(let path) = binding.role {
                    $0.itemJobs = ($0.itemJobs ?? [:]).merging([job.id.uuidString: path]) { $1 }
                }
            }
        }
        for job in created { enqueue(job, autoStart: true) }
        return true
    }

    /// Gives the owner read, write and search on a card folder that VeriCopy copies into, and
    /// with `throughout`, on every folder inside it; nothing else about them changes. A copy
    /// stamps each folder with the card's own permissions, so a card folder that couldn't be
    /// read (no permissions at all) leaves a copy nothing can be written into, and a Re-queue
    /// or retry into it would fail. Folders that don't exist are left alone.
    static func makeWritable(_ folder: URL, throughout: Bool) {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: folder.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return }
        if let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode & 0o700 != 0o700 {
            try? fm.setAttributes([.posixPermissions: mode | 0o700], ofItemAtPath: folder.path)
        }
        guard throughout else { return }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        for child in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? [] {
            guard let values = try? child.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            makeWritable(child, throughout: true)
        }
    }

    // MARK: - Checksums and manifests

    /// A leg's verified checksums: from memory, else (after a relaunch) from the private copy
    /// or the manifest written beside the card's folder.
    func checksums(forLeg legID: UUID) -> [String: String]? {
        if let map = legChecksums[legID] { return map }
        guard let (loc, l) = locate(leg: legID) else { return nil }
        let project = projects[loc.p]
        let leg = project.cameras[loc.c].slots[loc.s].legs[l]
        let candidates = [privateHashURL(legID: legID, project: project)]
            + (leg.manifestPath.map { [URL(fileURLWithPath: $0)] } ?? [])
        for url in candidates {
            if let map = ManifestReader.read(url, algorithm: project.algorithm) {
                legChecksums[legID] = map
                return map
            }
        }
        return nil
    }

    private func privateHashURL(legID: UUID, project: IngestProject) -> URL {
        store.hashDirectory.appendingPathComponent("\(legID.uuidString).\(project.algorithm.manifestExtension)")
    }

    /// Keeps a private copy of the checksums for the hash chain, and writes the visible
    /// manifest beside a verified copy when the project asks for one. Paths in it are
    /// relative to the card folder, so `shasum -c` works from inside that folder.
    private func saveChecksums(_ map: [String: String], legID: UUID, project: IngestProject,
                               slot: CardSlot, folder: URL, writeManifest: Bool) {
        guard !map.isEmpty else { return }
        let items = map.keys.sorted().map { path -> FileItem in
            var item = FileItem(sourceURL: folder.appendingPathComponent(path), relativePath: path,
                                size: 0, isSymlink: false)
            item.status = .done
            item.checksum = map[path]
            return item
        }
        let text = ChecksumManifest.build(from: items, algorithm: project.algorithm).text
        let fm = FileManager.default
        try? fm.createDirectory(at: store.hashDirectory, withIntermediateDirectories: true)
        try? text.write(to: privateHashURL(legID: legID, project: project), atomically: true, encoding: .utf8)

        // An ASC MHL takes the manifest's place. Both would mean the history listing a file
        // that is rewritten later, which would then read as a failed check.
        guard writeManifest, project.writeManifests, !project.writesASCMHL else { return }
        let manifestURL = folder.appendingPathComponent(project.manifestName(for: slot))
        do {
            try text.write(to: manifestURL, atomically: true, encoding: .utf8)
            updateLeg(legID) { $0.manifestPath = manifestURL.path }
        } catch {
            updateLeg(legID) { $0.note = "Couldn't write the checksum manifest: \(error.localizedDescription)" }
        }
    }

    // MARK: - ASC MHL

    /// Adds an ASC MHL generation to a verified copy, one history for the whole card, at the
    /// top of its folder. Written again only if the copy gains files.
    private func writeMHL(legID: UUID) {
        guard let (loc, l) = locate(leg: legID) else { return }
        let project = projects[loc.p]
        let camera = project.cameras[loc.c]
        let slot = camera.slots[loc.s]
        let leg = slot.legs[l]
        guard project.writesASCMHL, leg.state == .verified, !writingMHL.contains(legID),
              let map = checksums(forLeg: legID), !map.isEmpty, leg.mhlFileCount != map.count,
              let destination = project.destination(leg.destinationID) else { return }
        // Adding to a history that came off the card rewrites a file that was verified against
        // the card, so the copies would no longer match it.
        if map.keys.contains(where: { $0.lowercased().split(separator: "/").contains("ascmhl") }) {
            updateLeg(legID) {
                $0.mhlFileCount = map.count
                $0.mhlPending = nil
                $0.note = "This card already carries an ASC MHL history. It was copied as it is, so nothing was added to it."
            }
            return
        }
        updateLeg(legID) { $0.mhlPending = true }
        guard isAvailable(destination) else { return }
        writingMHL.insert(legID)

        let folder = project.cardFolder(on: destination, camera: camera, slot: slot)
        let name = folder.lastPathComponent
        let items = map.keys.sorted().map { path -> FileItem in
            var item = FileItem(sourceURL: folder.appendingPathComponent(path), relativePath: name + "/" + path,
                                size: 0, isSymlink: false)
            item.status = .done
            item.checksum = map[path]
            return item
        }
        let algorithm = project.algorithm
        let label = "\(project.name) · \(slot.label) on \(destination.name)"
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try ASCMHL.write(items: items, algorithm: algorithm,
                                          destinationRoot: folder.deletingLastPathComponent(),
                                          options: ASCMHL.Options(toolVersion: AppVersion.mhlToolVersion,
                                                                  process: .transfer)) }
            }.value
            guard let self else { return }
            self.writingMHL.remove(legID)
            var problem: String?
            switch outcome {
            case .success(let report):
                if report.hasProblems || report.writtenCount == 0 {
                    problem = report.summaryLines.joined(separator: "\n\n")
                }
            case .failure(let error):
                problem = error.localizedDescription
            }
            // Unplugged part-way: still due, and written once the drive is back.
            if problem != nil, !self.isAvailable(destination) { return }
            self.updateLeg(legID) {
                $0.mhlFileCount = map.count
                $0.mhlPending = nil
                if problem != nil { $0.note = "The copy is verified, but its ASC MHL needs attention." }
            }
            if let problem { self.queue.alertMessage = "\(label): ASC MHL needs attention\n\n\(problem)" }
        }
    }

    /// Any ASC MHL that was due when VeriCopy quit or its drive was unplugged.
    private func writePendingMHLs() {
        for leg in projects.flatMap({ $0.allSlots.flatMap(\.legs) }) where leg.mhlPending == true {
            writeMHL(legID: leg.id)
        }
    }

    // MARK: - Actions from the board

    /// The leg's interrupted job, if it has one that can carry on from where it stopped.
    func interruptedJob(forLeg legID: UUID) -> TransferJob? {
        var ids = legItemJobs[legID] ?? []
        if let main = legMainJobs[legID] { ids.insert(main) }
        return queue.jobs.first { ids.contains($0.id) && $0.state == .interrupted }
    }

    /// Carries on an interrupted copy. If a drive or the card is missing, the leg says so.
    func resume(legID: UUID) {
        guard let job = interruptedJob(forLeg: legID) else { return }
        resumedFromBoard.insert(job.id)
        queue.resume(job)
    }

    /// Takes a leg's unfinished jobs off the queue, forgetting anything saved to resume, so
    /// the leg can be copied afresh. Files already on the drive stay.
    private func dropUnfinishedJobs(legID: UUID) {
        var ids = legItemJobs[legID] ?? []
        if let main = legMainJobs[legID] { ids.insert(main) }
        for job in queue.jobs where ids.contains(job.id) && job.state != .finished && !job.isActive {
            unbind(job.id)
            legItemJobs[legID]?.remove(job.id)
            if legMainJobs[legID] == job.id { legMainJobs[legID] = nil }
            queue.removeJob(job)
        }
        if legItemJobs[legID]?.isEmpty == true { legItemJobs[legID] = nil }
        updateLeg(legID) { $0.itemJobs = nil }
    }

    /// Re-creates the job for an interrupted, cancelled or removed leg.
    func requeue(legID: UUID) {
        guard let (loc, l) = locate(leg: legID) else { return }
        let project = projects[loc.p]
        let slot = project.cameras[loc.c].slots[loc.s]
        let leg = slot.legs[l]
        guard leg.canRequeue, slot.card != nil else { return }
        if leg.state == .interrupted { dropUnfinishedJobs(legID: legID) }
        if !isPrimary(leg, in: project),
           let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }),
           primaryLeg.state != .verified, !slot.backupsReleased {
            updateLeg(legID) { $0.state = .notStarted }
            holdBackups(slotID: slot.id)
            return
        }
        startLeg(legID, autoStart: true)
    }

    /// Copies each failed file again in its own job. Primary first; a backup's files only
    /// once the primary has none left.
    ///
    /// A backup file that doesn't match the card is copied again from the card itself: its
    /// usual source may be what changed. When backups copy the primary copy, a mismatch also
    /// means the primary's file may have changed since it was verified, so that file is copied
    /// again from the card to the primary too. Every one of these must match the checksum the
    /// primary first read off the card (see `itemJobFinished`).
    func retryFailedFiles(slotID: UUID) {
        guard let (project, _, slot) = context(ofSlot: slotID) else { return }
        // A retry that was interrupted carries on before any other is started.
        if let leg = slot.legs.first(where: { interruptedJob(forLeg: $0.id) != nil }) {
            resume(legID: leg.id)
            return
        }
        let primaryLeg = slot.legs.first { isPrimary($0, in: project) }
        if let primaryLeg, liveJob(forLeg: primaryLeg.id) == nil,
           launchItemJobs(legID: primaryLeg.id, paths: primaryLeg.retryablePaths, reason: "retry") {
            return
        }
        let backups = slot.legs.filter { !isPrimary($0, in: project) && liveJob(forLeg: $0.id) == nil }

        // The primary's suspect files first, so they are put right before anything is
        // compared with them again.
        let suspect = Set(backups.filter { !readsCard($0, in: project) }.flatMap { leg in
            leg.failures.filter { $0.kind == .hashMismatch }.map(\.relativePath)
        })
        if !suspect.isEmpty, let primaryLeg, liveJob(forLeg: primaryLeg.id) == nil {
            launchItemJobs(legID: primaryLeg.id, paths: suspect.sorted(), reason: "re-copy", fromCard: true)
        }
        for leg in backups {
            launchItemJobs(legID: leg.id, paths: leg.failures.filter { $0.kind == .copy }.map(\.relativePath),
                           reason: "retry")
            launchItemJobs(legID: leg.id, paths: leg.failures.filter { $0.kind == .hashMismatch }.map(\.relativePath),
                           reason: "re-copy", fromCard: true)
        }
    }

    /// "Back Up the N Verified Files": lets the backups copy what the primary did verify.
    /// The card stays not safe to format until a retry fixes the rest.
    func releaseHeldBackups(slotID: UUID) {
        guard let loc = locate(slot: slotID) else { return }
        projects[loc.p].cameras[loc.c].slots[loc.s].backupsReleased = true
        scheduleBackups(slotID: slotID)
    }

    /// Starts a card's set-up jobs when the project doesn't start cards on assign.
    func startCard(slotID: UUID) {
        guard let (_, _, slot) = context(ofSlot: slotID) else { return }
        for leg in slot.legs {
            if let job = liveJob(forLeg: leg.id), job.hasWorkSetUp { enqueue(job, autoStart: true) }
        }
    }

    func eject(slotID: UUID) {
        guard let (_, _, slot) = context(ofSlot: slotID), canEject(slotID: slotID),
              let url = cardRootURL(slot.card) else { return }
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: url)
        } catch {
            queue.alertMessage = "Couldn't eject \(slot.card?.volumeName ?? "the card"): \(error.localizedDescription)"
        }
    }

    // MARK: - Card status

    /// Every copy verified, each backup's checksums match the card's, nothing failed.
    func isSafeToFormat(slotID: UUID) -> Bool {
        guard let (project, _, slot) = context(ofSlot: slotID), slot.card != nil,
              project.verification != .off,
              let primaryLeg = slot.legs.first(where: { isPrimary($0, in: project) }),
              primaryLeg.state == .verified, primaryLeg.failures.isEmpty,
              let primaryMap = checksums(forLeg: primaryLeg.id), !primaryMap.isEmpty else { return false }
        for leg in slot.legs where !isPrimary(leg, in: project) {
            guard leg.state == .verified, leg.failures.isEmpty,
                  let map = checksums(forLeg: leg.id),
                  HashCheck.compare(primary: primaryMap, leg: map).isComplete else { return false }
        }
        return cardCheckPassed(slot, in: project)
    }

    /// Every leg that reads the card has verified, so it is no longer needed. Not the same
    /// as safe to format: with backups reading the primary copy, they may still be running.
    func isDoneReading(slotID: UUID) -> Bool {
        guard let (project, _, slot) = context(ofSlot: slotID), slot.card != nil else { return false }
        return slot.legs.filter { readsCard($0, in: project) }.allSatisfy { $0.state == .verified }
            && cardCheckPassed(slot, in: project)
    }

    /// Mounted, and no queued or running leg reads from it.
    func canEject(slotID: UUID) -> Bool {
        guard let (project, _, slot) = context(ofSlot: slotID), cardRootURL(slot.card) != nil else { return false }
        if cardCheckJob(of: slot) != nil { return false }
        // An interrupted job isn't reading anything. Resume asks for the card back.
        return !slot.legs.contains {
            readsCard($0, in: project) && ($0.state.isInFlight
                || liveJob(forLeg: $0.id).map { $0.state != .interrupted } ?? false)
        }
    }

    // MARK: - Jobs, for the board and the Files view

    /// The leg's unfinished job (its main job or a retry), if any.
    func liveJob(forLeg legID: UUID) -> TransferJob? {
        var ids = legItemJobs[legID] ?? []
        if let main = legMainJobs[legID] { ids.insert(main) }
        guard !ids.isEmpty else { return nil }
        return queue.jobs.first { ids.contains($0.id) && $0.state != .finished }
    }

    /// The leg's current job, else its most recent one if it is still in the list.
    func latestJob(forLeg legID: UUID) -> TransferJob? {
        if let live = liveJob(forLeg: legID) { return live }
        guard let main = legMainJobs[legID] else { return nil }
        return queue.jobs.first { $0.id == main }
    }

    /// The leg a queue job belongs to, if it belongs to a project.
    func legID(forJob jobID: UUID) -> UUID? { bindings[jobID]?.legID }

    func slotID(forJob jobID: UUID) -> UUID? { bindings[jobID]?.slotID }

    func projectID(forJob jobID: UUID) -> UUID? {
        bindings[jobID]?.projectID ?? cardCheckJobs[jobID].flatMap { context(ofSlot: $0)?.project.id }
    }

    /// "A002 → Archive 28TB", for the run strip.
    func jobLabel(_ jobID: UUID) -> String? {
        guard let binding = bindings[jobID], let (project, _, slot) = context(ofSlot: binding.slotID),
              let leg = slot.legs.first(where: { $0.id == binding.legID }),
              let destination = project.destination(leg.destinationID) else { return nil }
        if case .item(let path) = binding.role {
            return "\(slot.label) → \(destination.name) · \((path as NSString).lastPathComponent)"
        }
        return "\(slot.label) → \(destination.name)"
    }

    /// Show Jobs: the card's current job, else its most recent one, in the Files view and
    /// selected in the classic list.
    func showJobs(slotID: UUID) {
        guard let (_, _, slot) = context(ofSlot: slotID) else { return }
        let leg = slot.legs.first { liveJob(forLeg: $0.id) != nil }
            ?? slot.legs.last { latestJob(forLeg: $0.id) != nil }
        guard let leg, let job = latestJob(forLeg: leg.id) else { return }
        filesJobID = job.id
        queue.selectedJobID = job.id
        UserDefaults.standard.set(IngestDetailMode.files.rawValue, forKey: IngestSettingsKey.detailMode)
    }

    /// Whether Show Jobs has anything to show for this card.
    func hasJobs(slotID: UUID) -> Bool {
        guard let (_, _, slot) = context(ofSlot: slotID) else { return false }
        return slot.legs.contains { latestJob(forLeg: $0.id) != nil }
    }

    // MARK: - Following the classic list

    /// A project job removed from the classic list: an unfinished leg goes back to not
    /// started, with Re-queue. A finished one keeps its result.
    private func reconcileWithQueue() {
        let present = Set(queue.jobs.map(\.id))
        for (jobID, binding) in bindings where !present.contains(jobID) {
            unbind(jobID)
            switch binding.role {
            case .main:
                guard legMainJobs[binding.legID] == jobID else { continue }
                legMainJobs[binding.legID] = nil
                updateLeg(binding.legID) {
                    if $0.state.isInFlight || $0.state == .interrupted {
                        $0.state = .notStarted
                        $0.note = "Its job was removed from the queue. Re-queue to copy it."
                    }
                }
            case .item(let path):
                guard legItemJobs[binding.legID]?.contains(jobID) ?? false else { continue }
                legItemJobs[binding.legID]?.remove(jobID)
                updateLeg(binding.legID) { $0.itemJobs?[jobID.uuidString] = nil }
                // Recorded as a failure so it is offered for retry, not copied again unasked.
                updateLeg(binding.legID) {
                    $0.failures.removeAll { $0.relativePath == path }
                    $0.failures.append(LegFailure(relativePath: path, size: 0,
                                                  message: "Its job was removed from the queue.", kind: .copy))
                }
                if legItemJobs[binding.legID]?.isEmpty ?? false {
                    legItemJobs[binding.legID] = nil
                    settleLeg(binding.legID)
                }
            }
        }
    }
}

/// A look at a resuming job's source, worked out once, off the main thread when there is time.
private final class ResumeCheck: @unchecked Sendable {
    private let lock = NSLock()
    private let look: @Sendable () -> [String]
    private var found: [String]?

    init(_ look: @escaping @Sendable () -> [String]) { self.look = look }

    /// Waits for the look if it is still going.
    var problems: [String] {
        lock.lock()
        defer { lock.unlock() }
        if let found { return found }
        let result = look()
        found = result
        return result
    }
}

/// Which project sheet is open.
enum ProjectSheetMode: Identifiable, Equatable {
    case new
    case edit(UUID)

    var id: String {
        switch self {
        case .new: return "new"
        case .edit(let id): return id.uuidString
        }
    }
}
