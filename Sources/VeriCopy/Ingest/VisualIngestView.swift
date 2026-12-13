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
                    // A drive a project copies to is not a card, even with a DCIM folder on it.
                    let readerCards = watcher.cards.filter { !coordinator.isDestination($0) }
                    Section("Cards in readers") {
                        if readerCards.isEmpty {
                            Text("No camera cards inserted")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(readerCards) { card in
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
        .confirmationDialog(clearSlotTitle, isPresented: clearSlotDialogShown, presenting: coordinator.slotToClear) { id in
            Button("Remove Card", role: .destructive) { coordinator.removeCard(fromSlot: id) }
        } message: { id in
            Text(clearSlotMessage(id))
        }
        .confirmationDialog("Remove \u{201C}\(projectToRemove?.name ?? "")\u{201D}?",
                            isPresented: removeDialogShown, presenting: projectToRemove) { project in
            Button("Remove Project", role: .destructive) { coordinator.removeProject(project.id) }
        } message: { _ in
            Text("VeriCopy stops this project's unfinished copies and forgets the project. Nothing is deleted: files already copied stay on your drives, and cards are untouched.")
        }
    }

    private var clearSlotTitle: String {
        guard let id = coordinator.slotToClear, let slot = coordinator.context(ofSlot: id)?.slot else { return "Remove card?" }
        return "Remove \u{201C}\(slot.card?.volumeName ?? "this card")\u{201D} from \(slot.label)?"
    }

    private func clearSlotMessage(_ slotID: UUID) -> String {
        let stops = coordinator.hasUnfinishedCopies(slotID: slotID)
            ? "Its unfinished copies stop, so the card won't be fully copied. " : ""
        return stops + "VeriCopy forgets this card's copies here, including whether it's safe to format. "
            + "Nothing is deleted: files already copied stay on your drives, and the card is untouched."
    }

    private var clearSlotDialogShown: Binding<Bool> {
        Binding { coordinator.slotToClear != nil } set: { if !$0 { coordinator.slotToClear = nil } }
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
        let mine = queue.runningJobs.filter { coordinator.projectID(forJob: $0.id) == project.id }
        JobsObserving(jobs: mine) { jobs in
            content(live: coordinator.liveLegs(in: project, running: jobs))
        }
    }

    private func content(live: LiveLegs) -> some View {
        let progress = coordinator.progress(of: project, live: live)
        return HStack(spacing: 10) {
            ProgressRing(fraction: progress.fraction, failed: progress.failedFiles > 0, active: !live.isEmpty)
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
    private func subtitle(_ progress: ProjectProgress, live lives: LiveLegs) -> String {
        let live = lives.first
        let cards = project.allSlots.filter { $0.card != nil }.count
        let slots = project.allSlots.count
        if let live, let slotID = coordinator.slotID(forJob: live.job.id),
           let slot = project.allSlots.first(where: { $0.id == slotID }) {
            let more = lives.legs.count > 1 ? " +\(lives.legs.count - 1)" : ""
            return "\(live.job.isVerificationPhase ? "Verifying" : "Copying") \(slot.label)\(more) · \(progress.cardsSafe) of \(slots) safe"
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

/// The switch at the top of the sidebar, in the main window's top-left corner: both modes
/// side by side in a capsule, with a highlight that slides to the one you're in. It only swaps
/// the view; both drive the same queue, so a running copy carries on. Also in View ▸ Classic
/// Queue (⌃⌘1) and View ▸ Visual Ingest (⌃⌘2).
struct InterfaceModeSwitch: View {
    @AppStorage(IngestSettingsKey.interfaceMode) private var interfaceModeRaw = InterfaceMode.classic.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlight
    /// What the switch shows. It moves first and the window follows once the slide is done:
    /// each mode has its own sidebar, so swapping right away would cut the slide off.
    @State private var shown: InterfaceMode?
    /// Hex colours set from the colour preview panel (see ColorPreview.swift). Empty means
    /// the built-in colour.
    @AppStorage(ModeTint.classicKey) private var classicHex = ""
    @AppStorage(ModeTint.visualKey) private var visualHex = ""
    @AppStorage(ModeTint.classicEndKey) private var classicEndHex = ""
    @AppStorage(ModeTint.visualEndKey) private var visualEndHex = ""

    /// A colour, or a left-to-right gradient when a second colour is set.
    private func tint(_ option: InterfaceMode) -> AnyShapeStyle {
        option == .classic
            ? ModeTint.style(for: option, hex: classicHex, endHex: classicEndHex)
            : ModeTint.style(for: option, hex: visualHex, endHex: visualEndHex)
    }

    private var mode: InterfaceMode { InterfaceMode(rawValue: interfaceModeRaw) ?? .classic }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(InterfaceMode.allCases) { option in
                segment(option)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.secondary.opacity(0.14)))
        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.2)))
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider().padding(.horizontal, 10) }
        .help("Switch between the classic job queue and Visual Ingest. Both run the same queue, so a running copy carries on.")
        // The View menu (⌃⌘1 / ⌃⌘2) changes the mode directly; keep the switch in step.
        .onChange(of: interfaceModeRaw) { _, _ in shown = nil }
    }

    private func segment(_ option: InterfaceMode) -> some View {
        let selected = option == (shown ?? mode)
        let tint = tint(option)
        return Button {
            guard !selected else { return }
            // The highlight slides across; with Reduce Motion it just moves.
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) {
                shown = option
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0 : 0.3)) {
                interfaceModeRaw = option.rawValue
            }
        } label: {
            Label(option.shortTitle, systemImage: option.symbolName)
                .font(.callout.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? tint : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .background {
                    if selected {
                        Capsule()
                            .fill(tint.opacity(0.18))
                            .overlay(Capsule().strokeBorder(tint.opacity(0.75), lineWidth: 1.5))
                            .matchedGeometryEffect(id: "highlight", in: highlight)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.menuTitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension InterfaceMode {
    var shortTitle: String {
        switch self {
        case .classic: return "Classic"
        case .visual: return "Visual Ingest"
        }
    }

    var symbolName: String {
        switch self {
        case .classic: return "list.bullet"
        case .visual: return "rectangle.connected.to.line.below"
        }
    }
}
