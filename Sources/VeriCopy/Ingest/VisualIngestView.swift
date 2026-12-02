import SwiftUI
import VeriCopyCore

/// The Visual Ingest main window: projects in the sidebar, the selected project's board (or a
/// card's job, in Files mode) in the detail pane. ContentView supplies the shared toolbar.
struct VisualIngestView: View {
    @EnvironmentObject var queue: QueueViewModel
    @ObservedObject private var coordinator = ProjectCoordinator.shared
    @AppStorage(IngestSettingsKey.detailMode) private var detailModeRaw = IngestDetailMode.board.rawValue

    private var detailMode: IngestDetailMode {
        IngestDetailMode(rawValue: detailModeRaw) ?? .board
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $coordinator.selectedProjectID) {
                Section("Projects") {
                    ForEach(coordinator.projects) { project in
                        Text(project.name)
                            .lineLimit(1)
                            .tag(project.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 270)
        } detail: {
            switch detailMode {
            case .board:
                boardPlaceholder
            case .files:
                IngestFilesView()
            }
        }
    }

    // Replaced by ProjectBoardView in a later phase.
    private var boardPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "sdcard")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(coordinator.project(coordinator.selectedProjectID)?.name ?? "No project yet")
                .font(.title3.weight(.semibold))
            Text("Projects, cameras and cards will be drawn here, flowing to your primary drive and backups.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding()
        .navigationTitle(coordinator.project(coordinator.selectedProjectID)?.name ?? "Visual Ingest")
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
