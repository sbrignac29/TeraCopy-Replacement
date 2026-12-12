import Combine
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
        // Watch the running jobs only if they belong to this project. Their progress changes
        // many times a second; nothing here needs to redraw for a classic job.
        let mine = queue.runningJobs.filter { coordinator.projectID(forJob: $0.id) == projectID }
        if let project = coordinator.project(projectID) {
            JobsObserving(jobs: mine) { jobs in
                BoardContent(project: project, live: coordinator.liveLegs(in: project, running: jobs))
            }
            .navigationTitle(project.name)
        }
    }
}

/// Re-renders `content` whenever any of `jobs` publishes a change.
struct JobsObserving<Content: View>: View {
    let jobs: [TransferJob]
    @ViewBuilder let content: ([TransferJob]) -> Content
    @StateObject private var relay = ChangeRelay()

    var body: some View {
        content(jobs)
            .onAppear { relay.watch(jobs) }
            .onChange(of: jobs.map(\.id)) { _, _ in relay.watch(jobs) }
    }
}

/// Passes on every change of the jobs it watches, so a view can observe a list of them.
@MainActor
final class ChangeRelay: ObservableObject {
    private var watchers: [AnyCancellable] = []

    func watch(_ jobs: [TransferJob]) {
        watchers = jobs.map { job in
            job.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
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
    let live: LiveLegs

    @ObservedObject private var coordinator = ProjectCoordinator.shared
    @ObservedObject private var watcher = CardWatcher.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(IngestSettingsKey.animation) private var animationEnabled = true
    /// Earlier days' groups opened by the user, as "camera id/day id".
    @State private var openedDays: Set<String> = []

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

            RunStrip(project: project, live: live)
        }
    }

    private var suggestedSlotID: UUID? {
        watcher.unassignedCards.first.flatMap { coordinator.offeredSlot(for: $0, in: project)?.id }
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
                    ForEach(dayGroups(camera)) { group in
                        dayGroup(group, camera: camera, suggested: suggested)
                    }
                }
            }
        }
    }

    /// One camera's cards on one day. The current day's group also holds the empty slots.
    private struct DayGroup: Identifiable {
        let day: ShootingDay
        let slots: [CardSlot]
        let isCurrent: Bool
        let allSafe: Bool
        var id: UUID { day.id }
    }

    private func dayGroups(_ camera: Camera) -> [DayGroup] {
        let current = project.currentDay.id
        return project.days.compactMap { day in
            let slots = camera.slots.filter { project.day(of: $0).id == day.id }
            guard !slots.isEmpty || day.id == current else { return nil }
            return DayGroup(day: day, slots: slots, isCurrent: day.id == current,
                            allSafe: slots.allSatisfy { coordinator.isSafeToFormat(slotID: $0.id) })
        }
    }

    @ViewBuilder
    private func dayGroup(_ group: DayGroup, camera: Camera, suggested: UUID?) -> some View {
        let key = "\(camera.id)/\(group.day.id)"
        let single = project.days.count == 1
        // Another day's cards fold away once every one is safe to format. One that isn't
        // stays in view, so a failure is never hidden.
        let canFold = !group.isCurrent && group.allSafe
        if canFold && !openedDays.contains(key) {
            Button {
                openedDays.insert(key)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                        .accessibilityHidden(true)
                    Image(systemName: "checkmark.circle.fill").font(.caption)
                        .foregroundStyle(StatusColor.verified)
                        .accessibilityHidden(true)
                    Text(foldedLine(group))
                        .font(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(width: CardChip.size.width, height: 30, alignment: .leading)
                .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.3)))
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(camera.label), \(foldedLine(group))")
            .accessibilityHint("Shows these cards")
        } else {
            if !single {
                HStack(spacing: 4) {
                    if canFold {
                        Button {
                            openedDays.remove(key)
                        } label: {
                            Label(group.day.label, systemImage: "chevron.down")
                        }
                        .buttonStyle(.link)
                        .accessibilityLabel("Hide \(camera.label)'s \(group.day.label) cards")
                    } else {
                        Text(group.day.label)
                    }
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            }
            ForEach(group.slots) { slot in
                CardChip(project: project, slot: slot, live: live, isSuggested: slot.id == suggested)
            }
        }
    }

    /// "Day 01 · 4 cards · all safe to format"
    private func foldedLine(_ group: DayGroup) -> String {
        "\(group.day.label) · \(group.slots.count) card\(group.slots.count == 1 ? "" : "s") · "
            + (group.slots.count == 1 ? "safe to format" : "all safe to format")
    }

    /// "A-cam · Sony FX6", or just "A-cam" with no model
    private func cameraTitle(_ camera: Camera) -> String {
        [camera.label, camera.model].filter { !$0.isEmpty }.joined(separator: " · ")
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
                    .lineLimit(3)
            }
            .layoutPriority(-1)
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 8) {
                    DayControls(project: project)
                    Divider().frame(height: 16)
                    Button("Day Report") { exportDayReport(project.id) }
                        .help("Write a report of this day's cards to _Reports on every drive, and show it")
                    Button("Project Settings…") { coordinator.projectSheet = .edit(project.id) }
                }
                .controlSize(.small)
                // The buttons keep their full width; the project's name and subtitle give way.
                .fixedSize()
                Legend(project: project)
            }
        }
    }

    /// "Day 02 · Dec 7, 2026 · 3 cameras · 4 cards · 472 GB of footage · SHA-256, verify each file"
    private var subtitle: String {
        let cards = project.allSlots.count
        let footage = project.allSlots.compactMap(\.card).reduce(Int64(0)) { $0 + $1.usedBytes }
        let day = project.currentDay
        var parts = ["\(day.label) · \(day.date.formatted(date: .abbreviated, time: .omitted))",
                     "\(project.cameras.count) camera\(project.cameras.count == 1 ? "" : "s")",
                     "\(cards) card\(cards == 1 ? "" : "s")"]
        if footage > 0 { parts.append("\(byteText(footage)) of footage") }
        parts.append("\(project.algorithm.rawValue), \(project.verification.phrase)")
        return parts.joined(separator: " · ")
    }
}

/// Writes the current day's report and shows it in the Finder. From the board and the File menu.
@MainActor
func exportDayReport(_ projectID: UUID) {
    Task { @MainActor in
        if let url = await ProjectCoordinator.shared.exportDayReport(projectID: projectID) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

/// The day new cards go to, New Day, and editing a day's date and label.
private struct DayControls: View {
    let project: IngestProject
    @ObservedObject private var coordinator = ProjectCoordinator.shared
    @State private var editing = false
    @State private var label = ""
    @State private var date = Date()

    var body: some View {
        let current = project.currentDay
        HStack(spacing: 6) {
            Picker("Day", selection: Binding(get: { current.id },
                                             set: { coordinator.setCurrentDay($0, inProject: project.id) })) {
                ForEach(project.days) { day in
                    Text("\(day.label) · \(day.date.formatted(.dateTime.month(.abbreviated).day()))").tag(day.id)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Shooting day")
            .help("New cards are assigned to this day")
            Button {
                label = current.label
                date = current.date
                editing = true
            } label: {
                Image(systemName: "pencil")
            }
            .accessibilityLabel("Edit \(current.label)")
            .help("Change this day's label or date")
            .popover(isPresented: $editing, arrowEdge: .bottom) { editor(current) }
            // Says which day it starts, so it can't be mistaken for anything else.
            let next = ShootingDay.label(number: project.days.count + 1)
            Button {
                coordinator.addDay(toProject: project.id)
            } label: {
                Label("Start \(next)", systemImage: "calendar.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .help("Start the next shooting day, \(next). New cards go to it, and card numbers carry on from the last day's.")
        }
        .fixedSize()
    }

    private func editor(_ day: ShootingDay) -> some View {
        let inUse = project.dayIsInUse(day.id)
        return VStack(alignment: .leading, spacing: 10) {
            TextField("Label", text: $label)
                .frame(width: 200)
                .disabled(inUse)
            DatePicker("Date", selection: $date, displayedComponents: .date)
                .disabled(inUse)
            if inUse {
                Text("Cards are already on this day, so its folders are fixed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if project.canRemoveDay(day.id) {
                    Button("Remove \(day.label)", role: .destructive) {
                        coordinator.removeDay(day.id, fromProject: project.id)
                        editing = false
                    }
                    .help("No card is on this day, so it can be taken out. Nothing on any drive changes.")
                }
                Spacer()
                Button("Cancel") { editing = false }
                Button("Save") {
                    coordinator.updateDay(day.id, inProject: project.id, date: date, label: label)
                    editing = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(inUse)
            }
            if !inUse, !project.canRemoveDay(day.id), project.days.count > 1 {
                Text("Only the last day can be removed, and only while no card is on it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 300)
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
