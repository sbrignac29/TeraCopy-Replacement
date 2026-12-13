import SwiftUI
import VeriCopyCore

/// The strip under the board: what is copying now, the project's overall progress, and what
/// comes next. Everything in it reads from the queue, so it can never disagree with Classic.
struct RunStrip: View {
    let project: IngestProject
    let live: LiveLegs

    @EnvironmentObject private var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        let progress = coordinator.progress(of: project, live: live)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                label("NOW")
                nowText
                Spacer(minLength: 12)
                Text("Project: \(progress.verifiedCount) of \(progress.copyCount) copies verified · \(Int((progress.fraction * 100).rounded()))% of footage")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progress.fraction)
                .tint(live.first.map { $0.job.isVerificationPhase ? StatusColor.verifying : StatusColor.copying } ?? StatusColor.verified)
                .accessibilityLabel("Project progress")
                .accessibilityValue("\(Int((progress.fraction * 100).rounded())) percent")
            upNext
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
            .frame(minWidth: 52, alignment: .leading)
    }

    @ViewBuilder
    private var nowText: some View {
        if live.legs.count > 1 {
            // Several at once: each copy, briefly, and their total speed.
            let total = live.legs.reduce(0) { $0 + $1.job.speedBytesPerSecond }
            Text(live.legs.compactMap { coordinator.jobLabel($0.job.id) }.joined(separator: "  ·  ")
                 + (total > 0 ? "  ·  \(byteText(Int64(total)))/s in all" : ""))
                .font(.callout.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
        } else if let live = live.first, let name = coordinator.jobLabel(live.job.id) {
            Text(nowLine(live.job, name: name))
                .font(.callout.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
        } else if let other = queue.currentJob, other.isActive {
            Text("Another job is running: \(other.name). This project's copies queue behind it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            Text(idleText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    /// "A002 → Archive 28TB · 114 GB of 178 GB · 238 MB/s · about 5 min left"
    private func nowLine(_ job: TransferJob, name: String) -> String {
        var parts = [(job.isVerificationPhase ? "Verifying " : "") + name,
                     "\(byteText(job.progressDone)) of \(byteText(job.progressTotal))"]
        if job.speedBytesPerSecond > 0 { parts.append("\(byteText(Int64(job.speedBytesPerSecond)))/s") }
        if let eta = job.etaText { parts.append(etaPhrase(eta)) }
        return parts.joined(separator: " · ")
    }

    /// What happens when nothing is copying, in the project's own terms.
    private var idleText: String {
        let primary = project.primary?.name ?? "the primary drive"
        let backups = project.backups.map(\.name)
        var text = "Each card copies to \(primary) first"
        if !backups.isEmpty {
            text += project.backupSource == .primaryCopy
                ? ", then to \(InspectorList.join(backups)) from that verified copy."
                : ", then to \(InspectorList.join(backups)) from the card."
        } else {
            text += "."
        }
        return text + " Nothing is read from a card until you assign it."
    }

    // MARK: Up next

    @ViewBuilder
    private var upNext: some View {
        let queued = queue.jobs.filter { queue.isQueued($0) && coordinator.projectID(forJob: $0.id) == project.id }
        // Cards waiting for Start Copying, whether or not something else is running.
        let drafts = queue.jobs.filter {
            coordinator.isWaitingToStart($0) && coordinator.projectID(forJob: $0.id) == project.id
        }
        let held = heldLegs
        if !queued.isEmpty || !drafts.isEmpty || !held.isEmpty {
            HStack(spacing: 6) {
                label(queued.isEmpty && !drafts.isEmpty ? "READY" : "UP NEXT")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(queued.isEmpty ? drafts : queued, id: \.id) { job in
                            chip(coordinator.jobLabel(job.id) ?? job.name, held: false)
                        }
                        ForEach(held, id: \.self) { text in
                            chip(text, held: true)
                        }
                    }
                }
            }
        }
    }

    /// "A002 → Archive 28TB", for each backup held because its card's primary copy failed.
    private var heldLegs: [String] {
        project.allSlots.flatMap { slot in
            slot.legs.filter { $0.state == .held }.map { leg in
                "Held · \(slot.label) → \(project.destination(leg.destinationID)?.name ?? "drive")"
            }
        }
    }

    private func chip(_ text: String, held: Bool) -> some View {
        HStack(spacing: 4) {
            if held {
                Image(systemName: "pause.circle")
                    .accessibilityHidden(true)
            }
            Text(text).lineLimit(1)
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(held ? AnyShapeStyle(StatusColor.failed) : AnyShapeStyle(.primary))
        .background(Capsule().fill(held ? Color.clear : Color.secondary.opacity(0.14)))
        .overlay {
            if held {
                Capsule().strokeBorder(StatusColor.failed.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
    }
}

/// "A, B and C"
enum InspectorList {
    static func join(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }
}
