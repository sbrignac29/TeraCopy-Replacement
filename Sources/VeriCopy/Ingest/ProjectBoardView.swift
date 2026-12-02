import SwiftUI
import VeriCopyCore

/// One project, drawn as a board: cards on the left, the primary drive in the middle, backups
/// on the right, with lines showing where each card's data is going.
struct ProjectBoardView: View {
    let projectID: UUID

    @EnvironmentObject var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        // Watch the running job only if it belongs to this project. Its progress changes many
        // times a second; nothing here needs to redraw for a classic job.
        let current = queue.currentJob
        let belongs = current.map { coordinator.projectID(forJob: $0.id) == projectID } ?? false
        if let project = coordinator.project(projectID) {
            JobObserving(job: belongs ? current : nil) { job in
                BoardContent(project: project,
                             live: coordinator.liveLeg(in: project, current: job))
            }
            .navigationTitle(project.name)
        }
    }
}

/// Re-renders `content` whenever `job` publishes a change. A plain `@ObservedObject` can't be
/// optional, so the observing happens in a small inner view only when there is a job.
struct JobObserving<Content: View>: View {
    let job: TransferJob?
    @ViewBuilder let content: (TransferJob?) -> Content

    var body: some View {
        if let job {
            Observed(job: job, content: content)
        } else {
            content(nil)
        }
    }

    private struct Observed: View {
        @ObservedObject var job: TransferJob
        let content: (TransferJob?) -> Content
        var body: some View { content(job) }
    }
}

private struct BoardContent: View {
    let project: IngestProject
    let live: LiveLeg?

    @ObservedObject private var coordinator = ProjectCoordinator.shared
    @ObservedObject private var watcher = CardWatcher.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(IngestSettingsKey.animation) private var animationEnabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                BoardHeader(project: project)
                CardDetectedBanner(project: project)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 12)

            ScrollView([.horizontal, .vertical]) {
                board
                    .padding(.horizontal, 24)
                    .padding(.vertical, 28)
            }
            .background(DotGrid())
        }
    }

    private var suggestedSlotID: UUID? {
        watcher.unassignedCards.first.flatMap { coordinator.suggestedSlot(for: $0, in: project)?.id }
    }

    private var board: some View {
        let suggested = suggestedSlotID
        let connectors = coordinator.connectors(for: project, live: live)
        let animate = animationEnabled && !reduceMotion && connectors.contains { $0.visual.isActive }
        let cardCount = project.allSlots.count
        // The primary is tall enough for every card line to land on it with room to spare.
        let primaryHeight = max(260, CGFloat(cardCount) * 46)

        return HStack(alignment: .center, spacing: 64) {
            cardsColumn(suggested: suggested)
            if let primary = project.primary {
                DriveTile(project: project, destination: primary, live: live, height: primaryHeight)
            }
            if !project.backups.isEmpty {
                VStack(spacing: 24) {
                    ForEach(project.backups) { backup in
                        DriveTile(project: project, destination: backup, live: live, height: 180)
                    }
                }
            }
        }
        .backgroundPreferenceValue(BoardNodeKey.self) { anchors in
            GeometryReader { proxy in
                ConnectorLayer(connectors: connectors,
                               frames: anchors.mapValues { proxy[$0] },
                               animate: animate)
            }
        }
    }

    private func cardsColumn(suggested: UUID?) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(project.cameras) { camera in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(cameraTitle(camera))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("+ Card") {
                            var updated = project
                            updated.addSlot(toCamera: camera.id)
                            coordinator.updateProject(updated)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("Add another card slot to \(camera.label)")
                    }
                    .frame(width: CardChip.size.width)
                    ForEach(camera.slots) { slot in
                        CardChip(project: project, slot: slot, live: live, isSuggested: slot.id == suggested) {
                            showJobs(for: slot)
                        }
                    }
                }
            }
        }
    }

    /// "A-cam · Canon R5C"
    private func cameraTitle(_ camera: Camera) -> String {
        [camera.label, camera.model].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Until the inspector arrives: picking a card shows its current or latest job in Files.
    private func showJobs(for slot: CardSlot) {
        let leg = slot.legs.first { coordinator.liveJob(forLeg: $0.id) != nil }
            ?? slot.legs.last { coordinator.latestJob(forLeg: $0.id) != nil }
        guard let leg, let job = coordinator.latestJob(forLeg: leg.id) else { return }
        coordinator.filesJobID = job.id
        UserDefaults.standard.set(IngestDetailMode.files.rawValue, forKey: IngestSettingsKey.detailMode)
    }
}

// MARK: - Header

private struct BoardHeader: View {
    let project: IngestProject
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name)
                    .font(.system(size: 22, weight: .bold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 12)
            Legend(project: project)
        }
    }

    /// "Shot Dec 6, 2026 · 3 cameras · 4 cards · 472 GB of footage · SHA-256, verify each file"
    private var subtitle: String {
        let cards = project.allSlots.count
        let footage = project.allSlots.compactMap(\.card).reduce(Int64(0)) { $0 + $1.usedBytes }
        var parts = ["Shot \(project.shootDate.formatted(date: .abbreviated, time: .omitted))",
                     "\(project.cameras.count) camera\(project.cameras.count == 1 ? "" : "s")",
                     "\(cards) card\(cards == 1 ? "" : "s")"]
        if footage > 0 { parts.append("\(byteText(footage)) of footage") }
        parts.append("\(project.algorithm.rawValue), \(project.verification.phrase)")
        return parts.joined(separator: " · ")
    }
}

/// What a card's bar means, and the status colours.
private struct Legend: View {
    let project: IngestProject

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            Text("Each card's bar, left to right: " + project.destinations.map(\.role.title).joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                key("Copying", StatusColor.copying)
                key("Verifying", StatusColor.verifying)
                key("Verified", StatusColor.verified)
                key("Failed", StatusColor.failed)
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.secondary.opacity(0.2))
                        .overlay(Hatch(spacing: 3).stroke(Color.secondary.opacity(0.7), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .frame(width: 14, height: 6)
                    Text("Held").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func key(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 14, height: 6)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// The board's dotted background.
private struct DotGrid: View {
    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 20
            var y: CGFloat = spacing / 2
            while y < size.height {
                var x: CGFloat = spacing / 2
                while x < size.width {
                    context.fill(Path(ellipseIn: CGRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5)),
                                 with: .color(.secondary.opacity(0.22)))
                    x += spacing
                }
                y += spacing
            }
        }
        .accessibilityHidden(true)
    }
}
