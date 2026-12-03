import SwiftUI
import VeriCopyCore

/// The Visual Ingest main window: projects in the sidebar, the selected project's board (or a
/// card's job, in Files mode) in the detail pane. ContentView supplies the shared toolbar.
struct VisualIngestView: View {
    @EnvironmentObject var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared
    @ObservedObject private var watcher = CardWatcher.shared
    @AppStorage(IngestSettingsKey.detailMode) private var detailModeRaw = IngestDetailMode.board.rawValue
    @State private var projectToRemove: IngestProject?

    private var detailMode: IngestDetailMode {
        IngestDetailMode(rawValue: detailModeRaw) ?? .board
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $coordinator.selectedProjectID) {
                Section("Projects") {
                    ForEach(coordinator.projects) { project in
                        ProjectRow(project: project)
                            .tag(project.id)
                            .contextMenu {
                                Button("Project Settings…") { coordinator.projectSheet = .edit(project.id) }
                                Divider()
                                Button("Remove Project…", role: .destructive) { projectToRemove = project }
                            }
                    }
                }
                if watcher.isActive {
                    Section("Cards in readers") {
                        if watcher.cards.isEmpty {
                            Text("No camera cards inserted")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(watcher.cards) { card in
                            ReaderCardRow(card: card)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 270)
            .safeAreaInset(edge: .top, spacing: 0) { InterfaceModeSwitch() }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button {
                        coordinator.projectSheet = .new
                    } label: {
                        Label("New Project", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        } detail: {
            switch detailMode {
            case .board:
                boardOrEmpty
            case .files:
                IngestFilesView()
            }
        }
        .sheet(item: $coordinator.projectSheet) { mode in
            ProjectSheet(mode: mode)
        }
        .confirmationDialog("Remove \u{201C}\(projectToRemove?.name ?? "")\u{201D}?",
                            isPresented: removeDialogShown, presenting: projectToRemove) { project in
            Button("Remove Project", role: .destructive) { coordinator.removeProject(project.id) }
        } message: { _ in
            Text("VeriCopy stops this project's unfinished copies and forgets the project. Nothing is deleted: files already copied stay on your drives, and cards are untouched.")
        }
    }

    private var removeDialogShown: Binding<Bool> {
        Binding { projectToRemove != nil } set: { if !$0 { projectToRemove = nil } }
    }

    @ViewBuilder
    private var boardOrEmpty: some View {
        if let project = coordinator.project(coordinator.selectedProjectID) {
            ProjectBoardView(projectID: project.id)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "sdcard")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text("No project yet")
                    .font(.title3.weight(.semibold))
                Text("Projects, cameras and cards are drawn here, flowing to your primary drive and backups.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                Button("New Project…") { coordinator.projectSheet = .new }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
            .padding()
            .navigationTitle("Visual Ingest")
        }
    }
}

/// A project in the sidebar: a progress ring, its name, and where it stands.
private struct ProjectRow: View {
    let project: IngestProject
    @EnvironmentObject private var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        let current = queue.currentJob
        let belongs = current.map { coordinator.projectID(forJob: $0.id) == project.id } ?? false
        JobObserving(job: belongs ? current : nil) { job in
            content(live: coordinator.liveLeg(in: project, current: job))
        }
    }

    private func content(live: LiveLeg?) -> some View {
        let progress = coordinator.progress(of: project, live: live)
        return HStack(spacing: 10) {
            ProgressRing(fraction: progress.fraction, failed: progress.failedFiles > 0, active: live != nil)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(project.name).lineLimit(1)
                Text(subtitle(progress, live: live))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// "Copying A002 · 1 of 4 safe", "2 files failed", "4 of 4 cards safe to format"
    private func subtitle(_ progress: ProjectProgress, live: LiveLeg?) -> String {
        let cards = project.allSlots.filter { $0.card != nil }.count
        let slots = project.allSlots.count
        if let live, let slotID = coordinator.slotID(forJob: live.job.id),
           let slot = project.allSlots.first(where: { $0.id == slotID }) {
            return "\(live.job.isVerificationPhase ? "Verifying" : "Copying") \(slot.label) · \(progress.cardsSafe) of \(slots) safe"
        }
        if progress.failedFiles > 0 {
            return "\(progress.failedFiles) file\(progress.failedFiles == 1 ? "" : "s") failed"
        }
        if cards == 0 { return "\(slots) card\(slots == 1 ? "" : "s") · \(project.destinations.count) drive\(project.destinations.count == 1 ? "" : "s")" }
        return "\(progress.cardsSafe) of \(slots) card\(slots == 1 ? "" : "s") safe to format"
    }
}

/// A small ring that fills with the project's verified bytes. A failure shows the failure
/// symbol inside, so it never depends on colour alone.
private struct ProgressRing: View {
    let fraction: Double
    let failed: Bool
    let active: Bool

    var body: some View {
        let color = failed ? StatusColor.failed : (fraction >= 1 ? StatusColor.verified : (active ? StatusColor.copying : StatusColor.inactive))
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 3)
            Circle()
                .trim(from: 0, to: max(0.001, fraction))
                .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if failed {
                Image(systemName: failureSymbolName)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(StatusColor.failed)
            } else if fraction >= 1 {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(StatusColor.verified)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Files mode: the existing job detail (file list or statistics) for the job a card's
/// Show Jobs picked. Reused as is rather than rebuilt.
struct IngestFilesView: View {
    @EnvironmentObject var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared

    var body: some View {
        if let job = queue.jobs.first(where: { $0.id == coordinator.filesJobID }) {
            JobDetailView(job: job)
                .id(job.id)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(coordinator.filesJobID == nil
                     ? "Pick a card on the board and choose Show Jobs to see its files here."
                     : "That copy's job has been cleared from the queue.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            .padding()
            .navigationTitle("Visual Ingest")
        }
    }
}

/// Board | Files, in the toolbar where the classic window has its file list/statistics picker.
struct IngestDetailModePicker: View {
    @AppStorage(IngestSettingsKey.detailMode) private var detailModeRaw = IngestDetailMode.board.rawValue

    var body: some View {
        Picker("View", selection: $detailModeRaw) {
            Text("Board").tag(IngestDetailMode.board.rawValue)
            Text("Files").tag(IngestDetailMode.files.rawValue)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .help("Switch between the project board and the selected card's files")
    }
}

/// The switch at the top of the sidebar, in the main window's top-left corner: off is the
/// classic queue, on is Visual Ingest. It only swaps the view; both drive the same queue, so a
/// running copy carries on. Also in View ▸ Classic Queue (⌃⌘1) and View ▸ Visual Ingest (⌃⌘2).
struct InterfaceModeSwitch: View {
    @AppStorage(IngestSettingsKey.interfaceMode) private var interfaceModeRaw = InterfaceMode.classic.rawValue

    var body: some View {
        Toggle(isOn: Binding {
            interfaceModeRaw == InterfaceMode.visual.rawValue
        } set: { on in
            interfaceModeRaw = (on ? InterfaceMode.visual : .classic).rawValue
        }) {
            Label("Visual Ingest", systemImage: "rectangle.connected.to.line.below")
                .font(.callout.weight(.medium))
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .help("Switch between the classic job queue and Visual Ingest. Both run the same queue, so a running copy carries on.")
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider().padding(.horizontal, 10) }
    }
}
