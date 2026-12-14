import AppKit
import SwiftUI
import VeriCopyCore

/// The popover on a card chip: whether the card is safe to format, each copy's progress or
/// result, the hash check, and what you can do about it.
struct CardInspector: View {
    let slotID: UUID
    @ObservedObject var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        JobsObserving(jobs: queue.runningJobs) { jobs in
            if let (project, camera, slot) = coordinator.context(ofSlot: slotID) {
                InspectorContent(project: project, camera: camera, slot: slot,
                                 live: coordinator.liveLegs(in: project, running: jobs), queue: queue)
            }
        }
        .frame(width: 420)
    }
}

private struct InspectorContent: View {
    let project: IngestProject
    let camera: Camera
    let slot: CardSlot
    let live: LiveLegs
    @ObservedObject var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    private var primaryLeg: Leg? { slot.legs.first { $0.destinationID == project.primary?.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let mismatch = coordinator.cameraMismatch(of: slot, in: project) {
                Label { Text(mismatch.message) } icon: { WarningSymbol() }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
            }
            statusBox
            VStack(alignment: .leading, spacing: 10) {
                ForEach(slot.legs) { leg in
                    LegRow(project: project, slot: slot, leg: leg, live: live, queue: queue)
                }
                if project.rereadsCard, slot.primaryVerified(in: project) || slot.cardCheck != nil {
                    CardCheckRow(slot: slot)
                }
            }
            hashAndManifest
            if let report = slot.report {
                HStack(spacing: 8) {
                    Image(systemName: "doc.richtext").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text("Report").fontWeight(.medium)
                    Text(URL(fileURLWithPath: report.path).lastPathComponent)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: report.path)])
                    }
                    .controlSize(.small)
                    .disabled(!FileManager.default.fileExists(atPath: report.path))
                    .help(FileManager.default.fileExists(atPath: report.path)
                          ? "Show this card's offload report" : "Plug in the drive the report is on")
                }
                .accessibilityElement(children: .contain)
            }
            buttons
        }
        .padding(16)
    }

    // MARK: Header

    /// The card's day: a menu until its copy starts, then plain text.
    @ViewBuilder
    private var dayLine: some View {
        let day = project.day(of: slot)
        if coordinator.canChangeDay(ofSlot: slot.id) {
            Picker("Day", selection: Binding(get: { day.id }, set: { coordinator.setDay($0, ofSlot: slot.id) })) {
                ForEach(project.days) { Text($0.label).tag($0.id) }
            }
            .fixedSize()
            .controlSize(.small)
            .help("The shooting day this card's folders go under. Fixed once its copy starts.")
        } else {
            Text("\(day.label) · \(day.date.formatted(date: .abbreviated, time: .omitted))")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sdcard.fill")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(slot.label) · \(camera.label)\(camera.model.isEmpty ? "" : ", \(camera.model)")")
                    .font(.headline)
                if let reel = slot.card?.reelName {
                    Text("Reel \(reel)")
                        .font(.callout.weight(.medium))
                        .textSelection(.enabled)
                }
                Text(cardLine)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if project.days.count > 1 { dayLine }
            }
            Spacer(minLength: 8)
            if slot.card != nil {
                Button("Remove Card…") { coordinator.slotToClear = slot.id }
                    .controlSize(.small)
                    .help("Take this card off \(slot.label), so you can assign it somewhere else")
            }
        }
    }

    /// "EOS_DIGITAL · 178 GB · 1,214 files"
    private var cardLine: String {
        guard let card = slot.card else { return "No card assigned" }
        var parts = [card.volumeName, byteText(card.usedBytes)]
        let files = primaryLeg?.fileCount ?? 0
        if files > 0 { parts.append("\(files.formatted()) file\(files == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    // MARK: Status

    @ViewBuilder
    private var statusBox: some View {
        let failedLegs = slot.legs.filter { $0.state.isFailed }
        if slot.card == nil {
            box(title: "No card yet", detail: "Insert a card and assign it to \(slot.label), or add a folder to it.", tint: nil)
        } else if coordinator.isSafeToFormat(slotID: slot.id) {
            let names = (["the card"] + project.destinations.map(\.name))
            box(title: "Safe to format",
                detail: "All \(slot.legs.count) cop\(slot.legs.count == 1 ? "y" : "ies") verified. Each file's "
                    + "\(project.algorithm.rawValue) matches on \(InspectorList.join(names)).",
                tint: StatusColor.verified, symbol: "checkmark.seal.fill")
        } else if let failed = failedLegs.first, let destination = project.destination(failed.destinationID) {
            let count = failed.failures.count
            let detail = failureDetail(failed)
            VStack(alignment: .leading, spacing: 8) {
                box(title: count > 0 ? "\(count) file\(count == 1 ? "" : "s") failed on \(destination.name)"
                                     : "The copy to \(destination.name) failed",
                    detail: detail, tint: StatusColor.failed, symbol: failureSymbolName)
                if !failed.failures.isEmpty { failureList(failed.failures) }
            }
        } else if project.rereadsCard, let check = slot.cardCheck, !check.failures.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                box(title: "\(check.failures.count) file\(check.failures.count == 1 ? "" : "s") read differently the second time",
                    detail: "The card gave different data when it was read again, so neither read can be trusted yet. "
                        + "Backups that hadn't copied these files are held. Copy Again from the Card copies "
                        + "\(check.failures.count == 1 ? "it" : "them") to \(project.primary?.name ?? "the primary") and reads "
                        + "\(check.failures.count == 1 ? "it" : "them") once more.",
                    tint: StatusColor.failed, symbol: failureSymbolName)
                failureList(check.failures)
            }
        } else if coordinator.isDoneReading(slotID: slot.id) {
            let pending = slot.legs.filter { $0.state != .verified }.count
            box(title: "Done reading — you can eject it",
                detail: "Not safe to format yet: \(pending) of \(slot.legs.count) copies still to verify."
                    + (project.backupSource == .primaryCopy
                       ? " The backups read from \(project.primary?.name ?? "the primary"), not the card." : ""),
                tint: nil, symbol: "eject")
        } else {
            box(title: "Reading the card",
                detail: project.rereadsCard && slot.primaryVerified(in: project)
                    ? "Keep it inserted: it is being read a second time, to compare with what was copied."
                    : project.backupSource == .primaryCopy
                    ? "Keep it inserted until its copy to \(project.primary?.name ?? "the primary") verifies."
                    : "Keep it inserted: every copy reads from the card.",
                tint: nil, symbol: "sdcard")
        }
    }

    private func failureDetail(_ failed: Leg) -> String {
        var parts: [String] = []
        if failed.destinationID == project.primary?.id && !slot.backupsReleased && !project.backups.isEmpty {
            parts.append("Backups are held, so a bad copy never reaches the other drives.")
        }
        if failed.verifiedCount > 0 {
            parts.append("The other \(failed.verifiedCount.formatted()) file\(failed.verifiedCount == 1 ? "" : "s") verified.")
        }
        if let note = failed.note { parts.append(note) }
        return parts.joined(separator: " ")
    }

    private func box(title: String, detail: String, tint: Color?, symbol: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .foregroundStyle(tint ?? .secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                if !detail.isEmpty {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill((tint ?? Color.secondary).opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder((tint ?? Color.secondary).opacity(0.35)))
        .accessibilityElement(children: .combine)
    }

    private func failureList(_ failures: [LegFailure]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(failures.prefix(5), id: \.self) { failure in
                VStack(alignment: .leading, spacing: 2) {
                    Text(failure.relativePath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text((failure.size > 0 ? "\(byteText(failure.size)) · " : "") + failure.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if failures.count > 5 {
                Text("and \(failures.count - 5) more. Show Jobs lists every file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    // MARK: Hash check and manifest

    @ViewBuilder
    private var hashAndManifest: some View {
        let lines = hashLines
        if !lines.isEmpty || primaryLeg?.manifestPath != nil {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(.secondary)
                }
                if let path = primaryLeg?.manifestPath {
                    HStack(spacing: 4) {
                        Text("Manifest: \((path as NSString).lastPathComponent) beside the copy on \(project.primary?.name ?? "the primary")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Show") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }
        }
    }

    /// "Hash check: card and Working SSD match on 1,214 of 1,214 files."
    private var hashLines: [String] {
        var lines: [String] = []
        if let primary = primaryLeg, let check = primary.hashCheck, let name = project.primary?.name {
            lines.append("Hash check: card and \(name) match on \(check.matched.formatted()) of \(check.total.formatted()) files.")
        }
        for leg in slot.legs where leg.destinationID != project.primary?.id {
            guard let check = leg.hashCheck, let name = project.destination(leg.destinationID)?.name else { continue }
            var line = "\(name) matches the card on \(check.matched.formatted()) of \(check.total.formatted())"
            if check.mismatched > 0 { line += " · \(check.mismatched) differ" }
            if check.missing > 0 { line += " · \(check.missing) missing" }
            lines.append(line + ".")
        }
        return lines
    }

    // MARK: Buttons

    private var buttons: some View {
        let retryable = slot.legs.reduce(0) { $0 + $1.retryablePaths.count }
        let held = slot.legs.contains { $0.state == .held }
        let primaryVerified = primaryLeg?.verifiedCount ?? 0
        let waitingToStart = coordinator.isWaitingToStart(slotID: slot.id)

        return HStack(spacing: 8) {
            Button("Show Jobs") { coordinator.showJobs(slotID: slot.id) }
                .disabled(!coordinator.hasJobs(slotID: slot.id))
            Button("Eject Card") { coordinator.eject(slotID: slot.id) }
                .disabled(!coordinator.canEject(slotID: slot.id))
                .help(coordinator.canEject(slotID: slot.id) ? "Unmount and eject the card"
                      : "A copy still reads from this card, or it isn't inserted")
            Spacer(minLength: 0)
            if held && !slot.backupsReleased && primaryVerified > 0 {
                Button("Back Up the \(primaryVerified.formatted()) Verified Files") {
                    coordinator.releaseHeldBackups(slotID: slot.id)
                }
                .help("The card stays not safe to format until a retry fixes the rest")
            }
            if project.rereadsCard, slot.cardCheck?.failures.isEmpty == false {
                Button("Copy Again from the Card") { coordinator.copyAgainFromCard(slotID: slot.id) }
                    .buttonStyle(.borderedProminent)
                    .disabled(coordinator.cardCheckJob(of: slot) != nil)
                    .help("Copy these files from the card to the primary again, then read them off the card once more")
            } else if coordinator.canStartCardCheck(slotID: slot.id) {
                Button("Re-read Card") { coordinator.startCardCheck(slotID: slot.id) }
                    .help("Read the card a second time and compare it with what was copied")
            }
            if retryable > 0 {
                Button("Retry Failed Files") { coordinator.retryFailedFiles(slotID: slot.id) }
                    .buttonStyle(.borderedProminent)
            } else if waitingToStart {
                Button("Start Copying") { coordinator.startCard(slotID: slot.id) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// One copy of the card: a status symbol, the drive, and what is happening.
private struct LegRow: View {
    let project: IngestProject
    let slot: CardSlot
    let leg: Leg
    let live: LiveLegs
    @ObservedObject var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        let visual = coordinator.visual(of: leg, live: live)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                symbol(visual).frame(width: 18)
                Text(project.destination(leg.destinationID)?.name ?? "Drive")
                    .fontWeight(.medium)
                Spacer(minLength: 8)
                Text(detail(visual))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if slot.card != nil, coordinator.interruptedJob(forLeg: leg.id) != nil {
                    Button("Resume") { coordinator.resume(legID: leg.id) }
                        .controlSize(.small)
                        .help("Carry on from where it stopped. Finished files are checked, not copied again.")
                }
                if leg.canRequeue && slot.card != nil {
                    Button("Re-queue") { coordinator.requeue(legID: leg.id) }
                        .controlSize(.small)
                        .help("Copy all of it again from the start")
                }
            }
            if let fraction = visual.fraction, let job = live.leg(leg.id)?.job {
                ProgressView(value: fraction)
                    .tint(visual.color)
                    .padding(.leading, 26)
                Text(progressLine(job))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 26)
            } else if let note = leg.note, !leg.state.isFailed {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 26)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func symbol(_ visual: LegVisual) -> some View {
        switch visual {
        case .verified:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(StatusColor.verified)
        case .copying:
            Image(systemName: "arrow.right.circle.fill").foregroundStyle(StatusColor.copying)
        case .verifying:
            Image(systemName: "checkmark.shield.fill").foregroundStyle(StatusColor.verifying)
        case .failed:
            Image(systemName: failureSymbolName).foregroundStyle(StatusColor.failed)
        case .queued:
            Image(systemName: "clock").foregroundStyle(StatusColor.inactive)
        case .held:
            Image(systemName: "pause.circle").foregroundStyle(StatusColor.inactive)
        case .waiting:
            WarningSymbol()
        case .idle:
            Image(systemName: "circle.dashed").foregroundStyle(StatusColor.inactive)
        }
    }

    private func detail(_ visual: LegVisual) -> String {
        switch visual {
        case .verified:
            var text = "\(leg.verifiedCount.formatted()) verified"
            if let elapsed = leg.elapsed { text += " · \(Self.duration(elapsed))" }
            return text
        case .copying(let f): return "Copying · \(Int((f * 100).rounded()))%"
        case .verifying(let f): return "Verifying · \(Int((f * 100).rounded()))%"
        case .failed:
            if leg.nothingToCopy == true { return "No files found to copy" }
            return leg.failures.isEmpty ? "Failed" : "\(leg.failures.count) failed"
        case .queued:
            if let job = coordinator.liveJob(forLeg: leg.id), job.state == .draft {
                if job.scansInFlight > 0 { return "Scanning the card…" }
                if job.foundNothingToCopy { return "No files found to copy" }
            }
            if let job = coordinator.liveJob(forLeg: leg.id), let position = queue.queuePosition(of: job) {
                return position == 1 ? "Queued · next in line" : "Queued · \(position.ordinalText) in line"
            }
            if let job = coordinator.liveJob(forLeg: leg.id), coordinator.isWaitingToStart(job) {
                return "Ready · press Start Copying"
            }
            return "Queued"
        case .held: return "Held"
        case .waiting: return leg.state == .waitingForCard ? "Waiting for the card" : "Waiting for the drive"
        case .idle:
            switch leg.state {
            case .interrupted: return "Interrupted"
            case .cancelled: return "Cancelled"
            default: return "Not started"
            }
        }
    }

    /// "114 of 178 GB · 238 MB/s · about 5 min left"
    private func progressLine(_ job: TransferJob) -> String {
        var parts = ["\(byteText(job.progressDone)) of \(byteText(job.progressTotal))"]
        if job.speedBytesPerSecond > 0 { parts.append("\(byteText(Int64(job.speedBytesPerSecond)))/s") }
        if let eta = job.etaText { parts.append(etaPhrase(eta)) }
        return parts.joined(separator: " · ")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = seconds < 3600 ? [.minute, .second] : [.hour, .minute]
        return formatter.string(from: max(1, seconds.rounded())) ?? ""
    }
}

/// "about 5m left", from the job's smoothed estimate.
func etaPhrase(_ eta: String) -> String {
    if eta.hasPrefix("less") { return eta + " left" }
    if eta.hasPrefix("almost") { return eta }
    return "about \(eta) left"
}

extension Int {
    /// "2nd", "3rd"…
    var ordinalText: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .ordinal
        return formatter.string(from: NSNumber(value: self)) ?? "\(self)"
    }
}

/// The card's second read: how many files matched, or what is happening.
private struct CardCheckRow: View {
    let slot: CardSlot
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        let check = slot.cardCheck ?? CardCheck()
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                CardCheckBadge(check: check).frame(width: 18)
                Text("Card re-read").fontWeight(.medium)
                Spacer(minLength: 8)
                Text(detail(check))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let note = check.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 26)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "1,214 of 1,214 match"
    private func detail(_ check: CardCheck) -> String {
        if let job = coordinator.cardCheckJob(of: slot), job.isActive {
            return "reading · \(Int((job.progressFraction * 100).rounded()))%"
        }
        switch check.state {
        case .queued: return "queued"
        case .waitingForCard: return "waiting for the card"
        case .interrupted, .cancelled: return "stopped"
        case .notStarted: return slot.cardCheck == nil ? "not run for this card" : "not started"
        default: return "\(check.matched.formatted()) of \(check.total.formatted()) match"
        }
    }
}
