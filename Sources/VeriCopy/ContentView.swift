import Combine
import SwiftUI
import UniformTypeIdentifiers
import VeriCopyCore

func byteText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct ContentView: View {
    @EnvironmentObject var queue: QueueViewModel
    @AppStorage(IngestSettingsKey.interfaceMode) private var interfaceModeRaw = InterfaceMode.classic.rawValue

    private var interfaceMode: InterfaceMode {
        InterfaceMode(rawValue: interfaceModeRaw) ?? .classic
    }

    var body: some View {
        // Switching modes swaps only the view. The queue, its running job and every job's
        // results live in QueueViewModel, so nothing is interrupted.
        Group {
            switch interfaceMode {
            case .classic: classicWindow
            case .visual: VisualIngestView()
            }
        }
        .frame(minWidth: 940, minHeight: 500)
        // Run controls live in the window toolbar, at the top where a moved window cannot hide
        // them. Every item is also in the menu bar (see VeriCopyCommands). The same transport
        // controls and When Done menu appear in both modes.
        .toolbar {
            // Queue controls on the left, one fixed group so nothing moves when a run starts.
            ToolbarItem(placement: .navigation) {
                QueueTransportControls(queue: queue)
            }
            ToolbarItem(placement: .navigation) {
                CompletionMenu()
            }
            if interfaceMode == .classic {
                // The selected job's action on the right, in its own capsule.
                if let job = queue.selectedJob {
                    ToolbarItem(placement: .primaryAction) {
                        JobToolbarAction(job: job, queue: queue)
                    }
                }
                if #available(macOS 26, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    ViewModePicker()
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        ProjectCoordinator.shared.projectSheet = .new
                    } label: {
                        Label("New Project", systemImage: "folder.badge.plus")
                    }
                    .help("Set up a project: cameras, cards, a primary drive and backups")
                }
                ToolbarItem(placement: .primaryAction) {
                    IngestDetailModePicker()
                }
            }
            // Last, so it sits at the right-hand end in both modes.
            if #available(macOS 26, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            ToolbarItem(placement: .primaryAction) {
                FTPServerToolbarButton()
            }
        }
        // Under the job name in the title bar, so you can tell which build is running.
        .navigationSubtitle(AppVersion.subtitle)
        .sheet(item: $queue.conflict) { prompt in
            ConflictSheet(prompt: prompt)
                .environmentObject(queue)
        }
        .alert("VeriCopy", isPresented: Binding(
            get: { queue.alertMessage != nil },
            set: { if !$0 { queue.alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(queue.alertMessage ?? "")
        }
    }

    /// Today's window, unchanged: the job list and the selected job.
    private var classicWindow: some View {
        NavigationSplitView {
            SidebarView()
                .safeAreaInset(edge: .top, spacing: 0) { InterfaceModeSwitch() }
        } detail: {
            if let job = queue.selectedJob {
                JobDetailView(job: job)
                    .id(job.id)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("No job selected")
                        .foregroundStyle(.secondary)
                    Button("New Job") { queue.newJob() }
                }
            }
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var queue: QueueViewModel

    var body: some View {
        List(selection: $queue.selectedJobID) {
            Section {
                ForEach(queue.jobs) { job in
                    JobRow(job: job,
                           runTakesJob: queue.queueActive && !queue.heldBackJobIDs.contains(job.id),
                           isEditing: Binding(
                        get: { queue.renamingJobID == job.id },
                        set: { queue.renamingJobID = $0 ? job.id : nil }
                    ))
                        .tag(job.id)
                        // Only jobs not yet started can be dragged. A running or finished job
                        // keeps its place, and a queued job cannot be dropped above one.
                        .moveDisabled(job.state != .draft)
                        .contextMenu {
                            // Not gated on `isReady`: this view does not observe the job, so that
                            // could be stale. A held-back job still scanning joins once it is done.
                            if queue.isHeldBack(job) {
                                Button("Add to Queue") {
                                    queue.addToQueue(job)
                                }
                            }
                            if job.state == .interrupted {
                                Button("Resume") {
                                    queue.resume(job)
                                }
                                Divider()
                            }
                            if job.state == .draft {
                                Button("Move Up in Queue") {
                                    queue.moveQueuedJob(job, by: -1)
                                }
                                .disabled(!queue.canMoveQueuedJob(job, by: -1))
                                Button("Move Down in Queue") {
                                    queue.moveQueuedJob(job, by: 1)
                                }
                                .disabled(!queue.canMoveQueuedJob(job, by: 1))
                                Divider()
                            }
                            Button("Rename") {
                                queue.selectedJobID = job.id
                                queue.renamingJobID = job.id
                            }
                            Button("Remove Job", role: .destructive) {
                                queue.removeJob(job)
                            }
                            .disabled(job.isActive)
                        }
                }
                .onMove { queue.moveQueuedJobs(fromOffsets: $0, toOffset: $1) }
            } header: {
                QueueHeader(queue: queue)
            }
        }
        .navigationSplitViewColumnWidth(min: 240, ideal: 270)
        // New Job sits above the job list it adds to, next to the sidebar button, rather than
        // beside Copy Now, where it read as part of the same control.
        .toolbar {
            ToolbarItem {
                Button {
                    queue.newJob()
                } label: {
                    Label("New Job", systemImage: "plus")
                }
                .help("New Job")
            }
        }
        // Housekeeping only. Starting and stopping the queue is in the toolbar, because the
        // bottom of a sidebar is the first thing a moved window hides.
        .safeAreaInset(edge: .bottom) {
            if queue.hasFinishedJobs && !queue.queueActive {
                Button("Clear Finished Jobs") {
                    queue.removeFinishedJobs()
                }
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
        }
    }
}

/// "Queue", or with several jobs running, "Queue · 3 copying · 612 MB/s". Running jobs are
/// at the top of the list, in the order they started.
private struct QueueHeader: View {
    @ObservedObject var queue: QueueViewModel

    var body: some View {
        JobsObserving(jobs: queue.runningJobs) { jobs in
            let total = jobs.reduce(0) { $0 + $1.speedBytesPerSecond }
            Text(jobs.count > 1
                 ? "Queue · \(jobs.count) copying" + (total > 0 ? " · \(byteText(Int64(total)))/s" : "")
                 : "Queue")
                .monospacedDigit()
        }
    }
}

private struct JobRow: View {
    @ObservedObject var job: TransferJob
    /// The queue is running and will take this job once it is ready. Readiness is checked
    /// here rather than by the parent, because only this row observes the job itself.
    let runTakesJob: Bool
    @Binding var isEditing: Bool
    @State private var draftName = ""
    @FocusState private var nameFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            stateIcon
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                if isEditing {
                    TextField("Job name", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFieldFocused)
                        .onSubmit { commit() }
                        .onExitCommand { isEditing = false } // Escape discards
                        .onChange(of: nameFieldFocused) { _, focused in
                            if !focused { commit() } // clicking away keeps the edit
                        }
                } else {
                    Text(job.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        // Double-click the name to rename (also available via right-click ▸ Rename).
                        .onTapGesture(count: 2) { isEditing = true }
                }
                Text(subtitle)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if job.isActive {
                    ProgressView(value: job.progressFraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .onChange(of: isEditing) { _, editing in
            if editing {
                draftName = job.name
                nameFieldFocused = true
            }
        }
    }

    private func commit() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { job.name = trimmed }
        isEditing = false
    }

    @ViewBuilder
    private var stateIcon: some View {
        switch job.state {
        case .draft:
            Image(systemName: job.isReady ? "circle" : "circle.dashed")
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .paused:
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(StatusColor.inactive)
        case .interrupted:
            Image(systemName: "arrow.clockwise.circle")
                .foregroundStyle(StatusColor.copying)
                .accessibilityLabel("Interrupted")
        case .finished:
            if let summary = job.summary {
                if summary.failed > 0 || summary.fatalError != nil {
                    Image(systemName: failureSymbolName).foregroundStyle(StatusColor.failed)
                } else if summary.cancelled {
                    Image(systemName: "minus.circle.fill").foregroundStyle(StatusColor.inactive)
                } else {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StatusColor.verified)
                }
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(StatusColor.verified)
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if job.items.isEmpty {
            parts.append("empty")
        } else {
            parts.append("\(job.items.count) file\(job.items.count == 1 ? "" : "s") · \(byteText(job.totalBytes))")
        }
        if let destination = job.destination {
            parts.append("→ \(destination.lastPathComponent)")
        }
        if runTakesJob && job.isReady {
            parts.append(job.isResumeQueued ? "queued to resume" : "queued")
        } else if job.isResumeQueued {
            parts.append("resume pending")
        }
        if job.state == .interrupted {
            parts.append("interrupted")
        }
        if job.state == .finished, let summary = job.summary {
            if summary.cancelled {
                parts.append("cancelled")
            } else if summary.failed > 0 {
                parts.append("\(summary.failed) failed")
            } else {
                parts.append("done")
            }
        }
        return parts.joined(separator: " ")
    }
}

// MARK: - Job detail

enum DetailViewMode: String {
    case files
    case stats
}

struct JobDetailView: View {
    @ObservedObject var job: TransferJob
    @EnvironmentObject var queue: QueueViewModel
    @State private var dropTargeted = false
    @AppStorage("autoScrollEnabled") private var autoScroll = true
    @AppStorage("detailViewMode") private var viewModeRaw = DetailViewMode.files.rawValue

    private var viewMode: DetailViewMode {
        DetailViewMode(rawValue: viewModeRaw) ?? .files
    }

    var body: some View {
        // Bind the whole detail to the pane's actual height. NavigationSplitView otherwise lets
        // the (greedy) stats view grow the content taller than the window, which pushed the
        // fixed footer — the Copy button — off the bottom. With an explicit height, the middle
        // region is forced to shrink and clip its overflow, so the header and footer stay put.
        GeometryReader { geo in
            VStack(spacing: 0) {
                header
                Divider()
                if job.resumeInfo != nil && !job.isActive {
                    ResumeBanner(job: job)
                    Divider()
                }
                queueArea
                    .frame(maxHeight: .infinity)
                    .clipped()
                Divider()
                footer
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted, perform: handleDrop)
        .navigationTitle(job.name)
        .focusedSceneValue(\.selectedJobFacts, SelectedJobFacts(job: job, queue: queue))
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Picker("Mode", selection: $job.mode) {
                    ForEach(TransferMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .disabled(!job.isEditable)

                Picker("Checksum:", selection: $job.algorithm) {
                    ForEach(HashAlgorithm.allCases) { algorithm in
                        Text(algorithm.rawValue).tag(algorithm)
                    }
                }
                .frame(width: 170)
                .disabled(!job.isEditable)

                Picker("Verify:", selection: $job.verification) {
                    ForEach(VerificationPolicy.allCases) { policy in
                        Text(policy.label).tag(policy)
                    }
                }
                .frame(width: 170)
                .disabled(!job.isEditable || job.mode == .verify)
                .opacity(job.mode == .verify ? 0.4 : 1)
                .help("Each file: read every file back and check it right after it copies. At end: copy everything first, then run one verification pass (for moves, sources are deleted only after they verify). Never: skip the read-back check entirely.")

                Spacer()

                if job.scansInFlight > 0 {
                    ProgressView()
                        .controlSize(.small)
                    Text("Scanning…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Button {
                    job.promptAddSources()
                } label: {
                    Label("Add…", systemImage: "plus")
                }
                .disabled(!job.isEditable)
            }

            HStack(spacing: 8) {
                Text(job.mode == .verify ? "Verify against:" : "Destination:")
                    .foregroundStyle(.secondary)

                if let destination = job.destination {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: destination.path))
                        .resizable()
                        .frame(width: 16, height: 16)
                    Text(destination.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(destination.path)
                } else {
                    // Secondary, not tertiary: this is the state that keeps the job from
                    // running, and tertiary measures about 2:1.
                    Text("No folder selected")
                        .foregroundStyle(.secondary)
                }

                Button("Choose…") {
                    job.promptChooseDestination()
                }
                .disabled(!job.isEditable)

                Toggle("Write ASC MHL", isOn: ascMHLBinding)
                    .toggleStyle(.checkbox)
                    .disabled(!job.isEditable || job.replacesExisting)
                    .help(job.replacesExisting
                          ? "A card project writes one ASC MHL per card instead. Turn it on in Project Settings."
                          : job.algorithm.ascMHLFormat == nil
                          ? "When the job finishes, add an ASC MHL generation (an ascmhl folder) to each copied folder. ASC MHL can't record \(job.algorithm.rawValue), so ticking this switches Checksum to xxHash64."
                          : "When the job finishes, add an ASC MHL generation (an ascmhl folder) to each copied folder, continuing any history it already has.")

                Toggle("Write report", isOn: $job.writesReport)
                    .toggleStyle(.checkbox)
                    .disabled(!job.isEditable || job.replacesExisting)
                    .help(job.replacesExisting
                          ? "A card project writes an offload report per card instead."
                          : "When the job finishes, write a report (PDF, HTML and JSON) of what was copied, whether it verified, and the clips, into a _Reports folder in the destination.")

                Spacer()

                if !job.items.isEmpty {
                    Text("\(job.items.count) file\(job.items.count == 1 ? "" : "s") · \(byteText(job.totalBytes))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .padding(12)
    }

    /// Ticking it on a job set to SHA-256, SHA-512 or CRC-32 also switches the job to xxHash64;
    /// see `TransferJob.writesASCMHL`.
    private var ascMHLBinding: Binding<Bool> {
        Binding(get: { job.writesASCMHLNow }, set: { job.writesASCMHL = $0 })
    }

    // MARK: File table

    private var queueArea: some View {
        ZStack {
            if job.items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("Drag files or folders here")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text("or click Add… to choose what to \(job.mode.rawValue.lowercased())")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if viewMode == .stats {
                JobStatsView(job: job)
            } else {
                fileTable
            }

            if dropTargeted && job.isEditable {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fileTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Name").frame(maxWidth: .infinity, alignment: .leading)
                Text("Size").frame(width: 80, alignment: .trailing)
                Text("Progress").frame(width: 120, alignment: .leading)
                Text("Status").frame(width: 200, alignment: .leading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            Divider()

            // .equatable(): this view re-runs only when its own feed refreshes, not every time
            // the job (and so this detail view) changes.
            FileTable(job: job)
                .equatable()
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 8) {
            ProgressView(value: job.progressFraction)
                .progressViewStyle(.linear)

            HStack(spacing: 14) {
                statsText
                Spacer()
                if viewMode == .files {
                    Toggle("Auto-scroll", isOn: $autoScroll)
                        .toggleStyle(.checkbox)
                        .help("Keep the file currently being copied or verified visible in the list")
                }
                footerButtons
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var statsText: some View {
        switch job.state {
        case .draft:
            Text(draftNote)
                .foregroundStyle(.secondary)
        case .interrupted:
            Text("Interrupted — resume to finish, or remove the job")
                .foregroundStyle(.secondary)
        case .running, .paused:
            HStack(spacing: 10) {
                if job.isRecheckPhase {
                    // Reading back what the interrupted run finished, before copying the rest.
                    Label("Rechecking finished files", systemImage: "arrow.clockwise")
                        .foregroundStyle(StatusColor.verifying)
                } else if job.isVerificationPhase {
                    Label("Verification pass", systemImage: "checkmark.shield")
                        .foregroundStyle(StatusColor.verifying)
                }
                Text("\(byteText(job.progressDone)) of \(byteText(job.progressTotal))")
                if job.state == .paused {
                    // Paused needs no alarm color; weight sets it apart from the counters.
                    Text("Paused").foregroundStyle(.primary).bold()
                } else if job.speedBytesPerSecond > 1 {
                    Text("\(byteText(Int64(job.speedBytesPerSecond)))/s")
                    if let eta = job.etaText {
                        Text("about \(eta) left")
                    }
                }
            }
            .foregroundStyle(.secondary)
            .monospacedDigit()
        case .finished:
            HStack(spacing: 12) {
                if let summary = job.summary {
                    summaryText(summary)
                }
                mhlStatus
                JobReportLabel(status: job.reportStatus)
            }
        }
    }

    /// The ASC MHL write that follows the copy: running, done, or done with something to look at.
    @ViewBuilder
    private var mhlStatus: some View {
        if job.isWritingMHL {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Writing ASC MHL…").foregroundStyle(.secondary)
            }
        } else if let report = job.mhlReport, !report.histories.isEmpty || report.looseFiles > 0 {
            HStack(spacing: 6) {
                if report.hasProblems {
                    WarningSymbol()
                    Text("ASC MHL needs attention")
                } else {
                    Image(systemName: "checkmark.seal").foregroundStyle(StatusColor.verified)
                    Text("ASC MHL written").foregroundStyle(.secondary)
                }
            }
            .help(report.summaryLines.joined(separator: "\n"))
        }
    }

    /// What a draft says about itself. While the queue runs, a ready draft is queued unless the
    /// run held it back.
    private var draftNote: String {
        if let note = job.readinessNote { return note }
        if job.isResumeQueued, queue.queuePosition(of: job) == nil, !queue.isHeldBack(job) {
            return "Ready to resume"
        }
        if let position = queue.queuePosition(of: job) {
            return position == 1
                ? "Queued — starts when the current job finishes"
                : "Queued — \(position - 1) job\(position == 2 ? "" : "s") ahead of it"
        }
        if queue.isHeldBack(job) {
            return "Not part of the current run — Add to Queue to run it in list order"
        }
        return "Ready — start this job or the whole queue"
    }

    private func summaryText(_ summary: TransferSummary) -> some View {
        let elapsed = DateComponentsFormatter.transferElapsed.string(from: summary.elapsed) ?? "\(Int(summary.elapsed))s"
        var parts: [String] = []
        if summary.cancelled { parts.append("Cancelled —") }
        parts.append("\(summary.succeeded) completed")
        if summary.skipped > 0 { parts.append("\(summary.skipped) skipped") }
        if summary.failed > 0 { parts.append("\(summary.failed) FAILED") }
        parts.append("in \(elapsed)")

        let hasFailures = summary.failed > 0 || summary.fatalError != nil
        return HStack(spacing: 6) {
            Image(systemName: hasFailures
                  ? failureSymbolName
                  : (summary.cancelled ? "minus.circle.fill" : "checkmark.seal.fill"))
                .foregroundStyle(hasFailures
                                 ? StatusColor.failed
                                 : (summary.cancelled ? StatusColor.inactive : StatusColor.verified))
            Text(parts.joined(separator: " · "))
                .foregroundStyle(summary.failed > 0 ? .primary : .secondary)
        }
    }

    /// Secondary actions on this job's contents. Starting, pausing and cancelling are in the
    /// toolbar, since people often move a window so that its bottom edge is hidden.
    @ViewBuilder
    private var footerButtons: some View {
        switch job.state {
        case .draft:
            Button("Clear") { job.clearItems() }
                .disabled(job.items.isEmpty || !job.isEditable)
        case .running, .paused, .interrupted:
            EmptyView()
        case .finished:
            if job.canWriteASCMHL {
                Button("Write ASC MHL") { Task { await job.writeASCMHL(automatic: false) } }
                    .help("Add an ASC MHL generation to each folder this job copied, using the hashes it already has.")
            }
            JobReportButton(job: job, status: job.reportStatus)
            if job.canExportChecksums {
                Button("Save Checksums…") { job.exportChecksums() }
            }
        }
    }

    // MARK: Drop handling

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard job.isEditable else { return false }
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                }
                if let url {
                    DispatchQueue.main.async {
                        QueueViewModel.shared.handleDroppedURLs([url])
                    }
                }
            }
        }
        return true
    }
}

// MARK: - Resume banner

/// Shown above the file list of a job restored from a previous launch: what happened, what
/// resuming will do, and the two ways forward.
private struct ResumeBanner: View {
    @ObservedObject var job: TransferJob
    @EnvironmentObject var queue: QueueViewModel
    @State private var confirmingRemove = false

    var body: some View {
        if let info = job.resumeInfo {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.title2)
                        .foregroundStyle(StatusColor.copying)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title(info))
                            .font(.headline)
                        Text(plan(info.summary))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    if job.state == .interrupted {
                        Button("Remove…") { confirmingRemove = true }
                            .disabled(job.isCheckingResume)
                        Button {
                            queue.resume(job)
                        } label: {
                            Label("Resume", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(job.isCheckingResume)
                        .help("Check that the drives and folders are still there, then carry on")
                    }
                }
                if job.isCheckingResume {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking drives and folders…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if let issue = job.resumeIssue, job.state == .interrupted {
                    HStack(alignment: .top, spacing: 6) {
                        WarningSymbol()
                        Text(issue)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.06))
            .confirmationDialog("Remove “\(job.name)”?", isPresented: $confirmingRemove) {
                Button("Remove Job", role: .destructive) { queue.removeJob(job) }
            } message: {
                Text("VeriCopy forgets this job and will not offer to resume it again. "
                     + "Files already at the destination stay there, and nothing at the source is changed.")
            }
        }
    }

    private func title(_ info: TransferJob.ResumeInfo) -> String {
        guard job.state == .interrupted else { return "Resuming — waits its turn in the queue" }
        guard let date = info.interruptedAt else { return "Interrupted before it finished" }
        return "Interrupted " + date.formatted(date: .abbreviated, time: .shortened)
            + " — VeriCopy quit or the Mac restarted"
    }

    /// What a resume will do, in the order it does it.
    private func plan(_ summary: ResumeSummary) -> String {
        var parts: [String] = []
        func files(_ count: Int) -> String { "\(count) file\(count == 1 ? "" : "s")" }
        if summary.toRecheck > 0 {
            parts.append("\(files(summary.toRecheck)) already finished will be read back and checked "
                         + "against their checksums, and copied again only if they no longer match")
        }
        if summary.unverified > 0 {
            parts.append("\(files(summary.unverified)) copied but not yet verified will be verified")
        }
        if summary.toConfirm > 0 {
            parts.append("\(files(summary.toConfirm)) with no checksum to recheck will be confirmed present")
        }
        if summary.interrupted > 0 {
            parts.append("\(files(summary.interrupted)) interrupted mid-copy will be checked, "
                         + "and copied again if incomplete")
        }
        if summary.failed > 0 {
            parts.append("\(files(summary.failed)) that failed will be retried")
        }
        if summary.notStarted > 0 {
            parts.append("\(files(summary.notStarted)) not yet started will be \(verb)")
        }
        if summary.skipped > 0 {
            parts.append("\(files(summary.skipped)) skipped stay skipped")
        }
        if summary.bytesToRecheck > 0 {
            parts.append("About \(byteText(summary.bytesToRecheck)) is read back first, "
                         + (job.mode == .verify ? "before the rest is verified" : "before anything new is copied"))
        }
        return parts.isEmpty ? "Nothing is left to do but confirm the results." : parts.joined(separator: ". ") + "."
    }

    private var verb: String {
        switch job.mode {
        case .copy: return "copied"
        case .move: return "moved"
        case .verify: return "verified"
        }
    }
}

// MARK: - File row

private struct FileRow: View {
    let item: FileItem

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            HStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: item.sourceURL.path))
                    .resizable()
                    .frame(width: 16, height: 16)
                Text(item.relativePath)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.sourceURL.path)
                if let renamed = item.destinationName {
                    Text("→ \(renamed)")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(item.isSymlink ? "—" : byteText(item.size))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .trailing)

            progressCell
                .frame(width: 120, alignment: .leading)

            StatusCell(item: item)
                .frame(width: 200, alignment: .leading)
        }
    }

    @ViewBuilder
    private var progressCell: some View {
        if item.status == .copying || item.status == .verifying {
            ProgressView(value: item.size > 0 ? Double(item.bytesCopied) / Double(item.size) : 1)
                .progressViewStyle(.linear)
        } else if item.status == .copied {
            ProgressView(value: 1.0)
                .progressViewStyle(.linear)
                .tint(StatusColor.copying)
        } else if item.status == .done || item.status == .doneNoVerify {
            ProgressView(value: 1.0)
                .progressViewStyle(.linear)
                .tint(StatusColor.verified)
        } else {
            ProgressView(value: 0)
                .progressViewStyle(.linear)
                .opacity(0.35)
        }
    }
}

// MARK: - Status cell

private struct StatusCell: View {
    let item: FileItem

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                // Red text is 3.57:1 on a light window, under the 4.5:1 text needs. The red
                // octagon carries the color; primary text sets a failure apart from the
                // secondary-colored statuses around it.
                .foregroundStyle(item.status == .failed ? Color.primary : Color.secondary)
        }
        .help(item.message ?? text)
    }

    private var icon: String {
        switch item.status {
        case .pending: return "clock"
        case .copying: return "arrow.forward.circle"
        case .verifying: return "magnifyingglass.circle"
        case .copied: return "clock.badge.checkmark"
        case .done: return "checkmark.seal.fill"
        case .doneNoVerify: return "checkmark.circle"
        case .skipped: return "minus.circle"
        case .failed: return failureSymbolName
        }
    }

    private var color: Color {
        switch item.status {
        case .pending: return StatusColor.inactive
        case .copying: return StatusColor.copying
        case .verifying: return StatusColor.verifying
        case .copied: return StatusColor.copying
        case .done, .doneNoVerify: return StatusColor.verified
        case .skipped: return StatusColor.inactive
        case .failed: return StatusColor.failed
        }
    }

    private var text: String {
        switch item.status {
        case .pending: return item.message ?? "Pending"
        case .copying: return "Copying…"
        case .verifying: return "Verifying…"
        case .copied: return item.message ?? "Copied — verify queued"
        case .done: return item.message ?? "Verified"
        case .doneNoVerify: return item.message ?? "Done"
        case .skipped: return item.message ?? "Skipped"
        case .failed: return item.message ?? "Failed"
        }
    }
}

// MARK: - Conflict sheet

private struct ConflictSheet: View {
    let prompt: QueueViewModel.ConflictPrompt
    @EnvironmentObject var queue: QueueViewModel
    @State private var applyToAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: prompt.existingURL.path))
                    .resizable()
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("“\(prompt.item.fileName)” already exists")
                        .font(.headline)
                    Text("\(prompt.jobName): the destination folder already contains an item with this name.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Text("Existing:").foregroundStyle(.secondary)
                    Text(describe(url: prompt.existingURL))
                }
                GridRow {
                    Text("Incoming:").foregroundStyle(.secondary)
                    Text(describe(url: prompt.item.sourceURL))
                }
            }
            .font(.callout)

            Toggle("Apply to all remaining conflicts in this job", isOn: $applyToAll)

            HStack {
                Spacer()
                Button("Skip") { queue.answerConflict(.skip, applyToAll: applyToAll) }
                    .keyboardShortcut(.cancelAction)
                Button("Keep Both") { queue.answerConflict(.keepBoth, applyToAll: applyToAll) }
                Button("Overwrite") { queue.answerConflict(.overwrite, applyToAll: applyToAll) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func describe(url: URL) -> String {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return "—" }
        var parts: [String] = []
        if let size = attrs[.size] as? Int64 {
            parts.append(byteText(size))
        }
        if let date = attrs[.modificationDate] as? Date {
            parts.append("modified " + date.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.isEmpty ? "—" : parts.joined(separator: ", ")
    }
}

extension DateComponentsFormatter {
    static let transferElapsed: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}

// MARK: - File table

/// What the Classic file list draws: the job's files, the file being worked on, and whether the
/// job is running, refreshed on its own schedule rather than on every change to the job.
///
/// The job tells its observers about every progress tick, and SwiftUI's List answers each one by
/// comparing every row. With a few hundred files that's free; with tens of thousands it kept the
/// main thread busy for the whole copy, so the window stopped responding (most visibly when
/// switching back from Visual Ingest). The rest of the window still follows the job live; only
/// the list slows down, and only on big jobs.
@MainActor
final class FileListFeed: ObservableObject {
    private(set) var items: [FileItem]
    private(set) var currentItemID: UUID?
    private(set) var isActive: Bool
    /// Goes up by one each time the list is refreshed.
    @Published private(set) var version = 0

    private let job: TransferJob
    private var subscription: AnyCancellable?
    private var refreshScheduled = false

    init(job: TransferJob) {
        self.job = job
        items = job.items
        currentItemID = job.currentItemID
        isActive = job.isActive
        subscription = job.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }
    }

    /// 15 times a second (the job's own pace) up to about 2,700 files, then slower in
    /// proportion to the list's length: 30,000 files refresh about every 0.75 s, and nothing
    /// refreshes less than once a second.
    nonisolated static func refreshInterval(forFileCount count: Int) -> TimeInterval {
        min(1.0, max(1.0 / 15.0, Double(count) / 40_000))
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // objectWillChange arrives before the change lands, so reading after the delay (never
        // inline) always picks up the change that asked for it.
        let delay = Self.refreshInterval(forFileCount: job.items.count)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            refreshScheduled = false
            items = job.items
            currentItemID = job.currentItemID
            isActive = job.isActive
            version &+= 1
        }
    }
}

/// The report written after a job: being written, or written. Watches only the report's status,
/// so the job view and its file list don't re-render for it (see `JobReportStatus`).
private struct JobReportLabel: View {
    @ObservedObject var status: JobReportStatus

    var body: some View {
        if status.isWriting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Writing report…").foregroundStyle(.secondary)
            }
        } else if let url = status.url {
            HStack(spacing: 6) {
                Image(systemName: "doc.text").foregroundStyle(StatusColor.verified)
                Text("Report written").foregroundStyle(.secondary)
            }
            .help(url.path)
        }
    }
}

/// Show Report once a report is written, else Write Report for a finished job that can have one.
private struct JobReportButton: View {
    let job: TransferJob
    @ObservedObject var status: JobReportStatus

    var body: some View {
        if let url = status.url {
            Button("Show Report") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .disabled(status.isWriting)
                .help("Show this job's report in the Finder")
        } else if job.canWriteReport {
            Button("Write Report") { Task { await job.writeReport(automatic: false) } }
                .help("Write a report of this job into a _Reports folder in the destination, and show it")
        }
    }
}

/// The Classic file list. It reads `FileListFeed`, never the job directly, so the job's frequent
/// updates don't re-diff every row.
private struct FileTable: View, Equatable {
    let job: TransferJob
    @StateObject private var feed: FileListFeed
    @AppStorage("autoScrollEnabled") private var autoScroll = true
    /// How far down the list auto-scroll has already reached since the list appeared.
    @State private var scrolledThrough = 0
    @State private var catchingUp = false

    init(job: TransferJob) {
        self.job = job
        _feed = StateObject(wrappedValue: FileListFeed(job: job))
    }

    static func == (lhs: FileTable, rhs: FileTable) -> Bool { lhs.job === rhs.job }

    var body: some View {
        let highlightedID = feed.isActive ? feed.currentItemID : nil
        ScrollViewReader { proxy in
            List {
                // No `.id(item.id)` on the row: ForEach already identifies rows by item.id, which
                // is all scrollTo needs. An explicit .id makes SwiftUI walk every row to collect
                // their IDs.
                ForEach(feed.items) { item in
                    FileRow(item: item)
                        .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12))
                        .listRowBackground(item.id == highlightedID
                                           ? Color.accentColor.opacity(0.09)
                                           : nil)
                }
            }
            .listStyle(.plain)
            .onAppear {
                scrolledThrough = 0
                autoScrollIfNeeded(proxy: proxy)
            }
            .onChange(of: feed.version) { _, _ in
                autoScrollIfNeeded(proxy: proxy)
            }
            .onChange(of: autoScroll) { _, _ in
                autoScrollIfNeeded(proxy: proxy)
            }
        }
    }

    private func autoScrollIfNeeded(proxy: ScrollViewProxy) {
        guard autoScroll, feed.isActive, let id = feed.currentItemID else { return }
        scroll(toward: id, proxy: proxy)
    }

    /// Rows auto-scroll may move past in one go before it lets the window draw again.
    private static let catchUpStep = 2_000

    /// SwiftUI's List finds a row for scrollTo by walking every row above it, building each one
    /// the first time. That's cheap while it follows a copy row by row, but when the list opens
    /// part-way through a big job (switching back from Visual Ingest, or selecting a running
    /// job), the first jump would build tens of thousands of rows at once and freeze the
    /// window. So a long jump is made in steps, letting the window respond between them.
    private func scroll(toward id: UUID, proxy: ScrollViewProxy) {
        guard !catchingUp, let index = feed.items.firstIndex(where: { $0.id == id }) else { return }
        if index <= scrolledThrough + Self.catchUpStep {
            scrolledThrough = max(scrolledThrough, index)
            proxy.scrollTo(id, anchor: .center)
            return
        }
        scrolledThrough += Self.catchUpStep
        catchingUp = true
        proxy.scrollTo(feed.items[scrolledThrough].id, anchor: .center)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            catchingUp = false
            autoScrollIfNeeded(proxy: proxy)
        }
    }
}
