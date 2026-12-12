import SwiftUI
import VeriCopyCore

// What the board shows, worked out from a project's legs and the job that is running now.
// Kept apart from the views so the chip, the drive tiles, the connectors and (later) the run
// strip and inspector all agree on what a state is called and which colour it gets.

/// How one leg looks on the board.
enum LegVisual: Equatable {
    case verified
    case copying(Double)
    case verifying(Double)
    case failed
    case queued
    case held
    /// Waiting for a drive or the card to be plugged in.
    case waiting
    /// Not started, interrupted or cancelled: nothing is happening and nothing is owed.
    case idle

    var color: Color {
        switch self {
        case .verified: return StatusColor.verified
        case .copying: return StatusColor.copying
        case .verifying: return StatusColor.verifying
        case .failed: return StatusColor.failed
        case .queued, .held, .waiting, .idle: return StatusColor.inactive
        }
    }

    var isActive: Bool {
        switch self {
        case .copying, .verifying: return true
        default: return false
        }
    }

    var fraction: Double? {
        switch self {
        case .copying(let f), .verifying(let f): return f
        default: return nil
        }
    }

    /// Words for VoiceOver and the inspector.
    var phrase: String {
        switch self {
        case .verified: return "verified"
        case .copying(let f): return "copying, \(Int((f * 100).rounded())) percent"
        case .verifying(let f): return "verifying, \(Int((f * 100).rounded())) percent"
        case .failed: return "failed"
        case .queued: return "queued"
        case .held: return "held"
        case .waiting: return "waiting"
        case .idle: return "not started"
        }
    }
}

/// The job running right now, if it belongs to a leg of the project being drawn.
struct LiveLeg {
    let legID: UUID
    let job: TransferJob
}

/// Every running job that is one of a project's legs. Usually none or one; with "Copy to
/// several drives at once", up to the queue's limit.
struct LiveLegs {
    var legs: [LiveLeg] = []

    var isEmpty: Bool { legs.isEmpty }
    /// The one that started first.
    var first: LiveLeg? { legs.first }

    func leg(_ legID: UUID) -> LiveLeg? { legs.first { $0.legID == legID } }
}

extension ProjectCoordinator {
    /// The project's running legs, from the jobs given (the queue's running jobs).
    func liveLegs(in project: IngestProject, running: [TransferJob]) -> LiveLegs {
        LiveLegs(legs: running.compactMap { job in
            guard job.isActive, let legID = legID(forJob: job.id), projectID(forJob: job.id) == project.id else { return nil }
            return LiveLeg(legID: legID, job: job)
        })
    }

    func visual(of leg: Leg, live: LiveLegs) -> LegVisual {
        if let live = live.leg(leg.id) {
            let fraction = live.job.progressFraction
            return live.job.isVerificationPhase ? .verifying(fraction) : .copying(fraction)
        }
        switch leg.state {
        case .verified: return .verified
        case .failed: return .failed
        case .queued, .running: return .queued
        case .held: return .held
        case .waitingForDrive, .waitingForCard: return .waiting
        case .notStarted, .cancelled, .interrupted: return .idle
        }
    }
}

// MARK: - Card chip status

/// The chip's right-hand status and its border colour.
struct ChipStatus {
    let text: String
    let symbol: String?
    let color: Color
    /// Draws WarningSymbol instead of `symbol`.
    var isWarning = false
}

extension ProjectCoordinator {
    func chipStatus(project: IngestProject, slot: CardSlot, live lives: LiveLegs) -> ChipStatus {
        let live = lives.legs.first { running in slot.legs.contains { $0.id == running.legID } }
        guard slot.card != nil else {
            return ChipStatus(text: "Insert a card", symbol: nil, color: StatusColor.inactive)
        }
        if isSafeToFormat(slotID: slot.id) {
            return ChipStatus(text: "Safe to format", symbol: "checkmark.seal.fill", color: StatusColor.verified)
        }
        // The running leg first: it is what is happening.
        if let live, let leg = slot.legs.first(where: { $0.id == live.legID }),
           let role = project.destination(leg.destinationID)?.role {
            let percent = Int((live.job.progressFraction * 100).rounded())
            if live.job.isVerificationPhase {
                return ChipStatus(text: "\(role.title) · verifying \(percent)%", symbol: nil, color: StatusColor.verifying)
            }
            return ChipStatus(text: "\(role.title) · \(percent)%", symbol: nil, color: StatusColor.copying)
        }
        let primaryLeg = slot.legs.first { $0.destinationID == project.primary?.id }
        let failedFiles = slot.legs.reduce(0) { $0 + $1.failures.count }
        // Found nothing to copy: the leg has failed, but there is no file to name.
        if slot.legs.contains(where: { $0.state.isFailed && $0.nothingToCopy == true })
            || slot.legs.contains(where: { liveJob(forLeg: $0.id)?.foundNothingToCopy == true }) {
            return ChipStatus(text: "No files found", symbol: nil, color: StatusColor.inactive, isWarning: true)
        }
        if slot.legs.contains(where: { $0.state.isFailed }) {
            let text: String
            if failedFiles > 0 {
                text = "\(failedFiles) file\(failedFiles == 1 ? "" : "s") failed"
            } else {
                text = "Copy failed"
            }
            return ChipStatus(text: text, symbol: failureSymbolName, color: StatusColor.failed)
        }
        if project.rereadsCard, let check = slot.cardCheck {
            if !check.failures.isEmpty {
                let n = check.failures.count
                return ChipStatus(text: "\(n) file\(n == 1 ? "" : "s") read differently", symbol: failureSymbolName,
                                  color: StatusColor.failed)
            }
            if let job = cardCheckJob(of: slot), job.isActive {
                return ChipStatus(text: "Reading card again · \(Int((job.progressFraction * 100).rounded()))%",
                                  symbol: nil, color: StatusColor.verifying)
            }
            if check.state == .waitingForCard {
                return ChipStatus(text: "Insert the card to re-read", symbol: nil, color: StatusColor.inactive, isWarning: true)
            }
        }
        if slot.legs.contains(where: { $0.state == .waitingForCard }) {
            return ChipStatus(text: "Insert the card", symbol: nil, color: StatusColor.inactive, isWarning: true)
        }
        if primaryLeg?.state == .verified, slot.legs.contains(where: { $0.state.isInFlight }) {
            return ChipStatus(text: "Backups up next", symbol: nil, color: StatusColor.inactive)
        }
        if slot.legs.contains(where: { liveJob(forLeg: $0.id).map { $0.state == .draft && $0.scansInFlight > 0 } == true }) {
            return ChipStatus(text: "Scanning the card", symbol: nil, color: StatusColor.inactive)
        }
        if slot.legs.contains(where: { $0.state.isInFlight }) {
            return ChipStatus(text: isWaitingToStart(slotID: slot.id) ? "Ready to start" : "Queued",
                              symbol: nil, color: StatusColor.inactive)
        }
        if slot.legs.contains(where: { $0.state == .waitingForDrive }) {
            return ChipStatus(text: "Waiting for a drive", symbol: nil, color: StatusColor.inactive, isWarning: true)
        }
        if slot.legs.contains(where: { $0.state == .interrupted || $0.state == .cancelled }) {
            let canResume = slot.legs.contains { interruptedJob(forLeg: $0.id) != nil }
            return ChipStatus(text: canResume ? "Stopped · resume" : "Stopped · re-queue", symbol: "pause.circle", color: StatusColor.inactive)
        }
        if slot.legs.contains(where: { $0.state == .held }) {
            return ChipStatus(text: "Backups held", symbol: nil, color: StatusColor.inactive)
        }
        return ChipStatus(text: "Not started", symbol: nil, color: StatusColor.inactive)
    }
}

// MARK: - Drives

/// Space on a drive and this project's share of it.
struct DriveSpace {
    var total: Int64?
    var free: Int64?
    /// Bytes this project has already verified on the drive.
    var projectDone: Int64 = 0
    /// Bytes still to come for cards already assigned.
    var projectRemaining: Int64 = 0
    var format: String?
    var isInternal = false

    var projectTotal: Int64 { projectDone + projectRemaining }
    var freeAfter: Int64? { free.map { $0 - projectRemaining } }
    var tooSmall: Bool { (freeAfter ?? 0) < 0 }
}

extension ProjectCoordinator {
    /// Bytes one card puts on each drive: what its leg measured, else what the card held.
    private func bytes(of slot: CardSlot, leg: Leg) -> Int64 {
        leg.totalBytes > 0 ? leg.totalBytes : (slot.card?.usedBytes ?? 0)
    }

    func space(of destination: IngestDestination, in project: IngestProject) -> DriveSpace {
        var space = DriveSpace()
        if isAvailable(destination) {
            let url = destination.rootURL
            let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                           .volumeLocalizedFormatDescriptionKey,
                                                           .volumeIsInternalKey])
            space.total = values?.volumeTotalCapacity.map(Int64.init)
            space.free = TransferEngine.systemAvailableCapacity(at: url)
            space.format = values?.volumeLocalizedFormatDescription
            space.isInternal = values?.volumeIsInternal ?? false
        }
        for slot in project.allSlots where slot.card != nil {
            guard let leg = slot.leg(for: destination.id) else { continue }
            if leg.state == .verified {
                space.projectDone += bytes(of: slot, leg: leg)
            } else {
                space.projectRemaining += bytes(of: slot, leg: leg)
            }
        }
        return space
    }

    /// The drive tile's status line.
    func driveStatus(_ destination: IngestDestination, in project: IngestProject, live lives: LiveLegs) -> String {
        let slots = project.allSlots
        let legs = slots.compactMap { $0.leg(for: destination.id) }
        // What is being written here, and, on the primary, which backups are reading from it.
        let writing = lives.legs.compactMap { live -> (CardSlot, LiveLeg)? in
            guard let slot = slots.first(where: { $0.leg(for: destination.id)?.id == live.legID }) else { return nil }
            return (slot, live)
        }
        let readers = destination.role.isPrimary && project.backupSource == .primaryCopy
            ? lives.legs.compactMap { live in
                slots.first { slot in slot.legs.contains { $0.id == live.legID && $0.destinationID != destination.id } }
            }
            : []
        if !writing.isEmpty || !readers.isEmpty {
            var parts: [String] = []
            if let (slot, live) = writing.first {
                let verb = live.job.isVerificationPhase ? "Verifying" : "Copying"
                let speed = live.job.speedBytesPerSecond > 0 ? " · \(byteText(Int64(live.job.speedBytesPerSecond)))/s" : ""
                parts.append("\(verb) \(slot.label)\(speed)")
            }
            if !readers.isEmpty {
                let labels = readers.map(\.label)
                let names = labels.count > 1 ? labels.dropLast().joined(separator: ", ") + " and " + labels.last! : labels.joined()
                parts.append(writing.isEmpty ? "Copying \(names) backup\(readers.count == 1 ? "" : "s")"
                                             : "reading for the \(names) backup\(readers.count == 1 ? "" : "s")")
            }
            return parts.joined(separator: " · ")
        }
        let verified = legs.filter { $0.state == .verified }.count
        let queued = legs.filter { $0.state.isInFlight }.count
        let held = legs.filter { $0.state == .held }.count
        let failed = legs.filter { $0.state.isFailed }.count
        if queued > 0 || held > 0 {
            var parts: [String] = []
            if queued > 0 { parts.append("\(queued) cop\(queued == 1 ? "y" : "ies") queued") }
            if held > 0 { parts.append("\(held) held") }
            return "Waiting · " + parts.joined(separator: ", ")
        }
        if failed > 0 {
            return "\(verified) of \(slots.count) cards verified · \(failed) failed"
        }
        let stopped = legs.filter { $0.state == .interrupted || $0.state == .cancelled }.count
        if stopped > 0 {
            return "\(verified) of \(slots.count) verified · \(stopped) stopped, resume or re-queue to finish"
        }
        if verified > 0 {
            return "\(verified) of \(slots.count) card\(slots.count == 1 ? "" : "s") verified"
        }
        if destination.role.isPrimary || project.backupSource == .card {
            return "Ready · copies from the cards"
        }
        return "Ready · copies from \(project.primary?.name ?? "the primary")"
    }
}

// MARK: - Project totals

/// Progress across every leg of a project, weighted by bytes.
struct ProjectProgress {
    /// Cards times drives, counting empty slots.
    var copyCount = 0
    var verifiedCount = 0
    var doneBytes: Double = 0
    var totalBytes: Double = 0
    var cardsSafe = 0
    var failedFiles = 0

    var fraction: Double { totalBytes > 0 ? min(1, doneBytes / totalBytes) : 0 }
}

extension ProjectCoordinator {
    func progress(of project: IngestProject, live lives: LiveLegs) -> ProjectProgress {
        var result = ProjectProgress()
        for slot in project.allSlots {
            result.copyCount += slot.legs.count
            if isSafeToFormat(slotID: slot.id) { result.cardsSafe += 1 }
            for leg in slot.legs {
                result.failedFiles += leg.failures.count
                if leg.state == .verified { result.verifiedCount += 1 }
                guard slot.card != nil else { continue }
                let bytes = Double(bytes(of: slot, leg: leg))
                result.totalBytes += bytes
                if leg.state == .verified {
                    result.doneBytes += bytes
                } else if let live = lives.leg(leg.id) {
                    result.doneBytes += bytes * live.job.progressFraction
                }
            }
        }
        return result
    }
}

extension VerificationPolicy {
    /// "verify each file", for the project subtitle.
    var phrase: String {
        switch self {
        case .perFile: return "verify each file"
        case .afterAll: return "verify at the end"
        case .off: return "no verification"
        }
    }
}
