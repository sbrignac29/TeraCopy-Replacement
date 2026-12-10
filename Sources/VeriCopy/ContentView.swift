import SwiftUI
import UniformTypeIdentifiers
import VeriCopyCore

func byteText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct ContentView: View {
    @EnvironmentObject var queue: QueueViewModel

    var body: some View {
        NavigationSplitView {
            SidebarView()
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
        .frame(minWidth: 940, minHeight: 500)
        // Run controls live in the window toolbar, at the top where a moved window cannot hide
        // them. Every item is also in the menu bar (see VeriCopyCommands).
        .toolbar {
            // Queue controls on the left, one fixed group so nothing moves when a run starts.
            ToolbarItem(placement: .navigation) {
                QueueTransportControls(queue: queue)
            }
            ToolbarItem(placement: .navigation) {
                CompletionMenu()
            }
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
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var queue: QueueViewModel

    var body: some View {
        List(selection: $queue.selectedJobID) {
            Section("Queue") {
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
    @State private var lastAutoScroll = Date.distantPast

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
                    .disabled(!job.isEditable)
                    .help(job.algorithm.ascMHLFormat == nil
                          ? "When the job finishes, add an ASC MHL generation (an ascmhl folder) to each copied folder. ASC MHL can't record \(job.algorithm.rawValue), so ticking this switches Checksum to xxHash64."
                          : "When the job finishes, add an ASC MHL generation (an ascmhl folder) to each copied folder, continuing any history it already has.")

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

            ScrollViewReader { proxy in
                List {
                    ForEach(job.items) { item in
                        FileRow(item: item)
                            .id(item.id)
                            .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12))
                            .listRowBackground(item.id == job.currentItemID && job.isActive
                                               ? Color.accentColor.opacity(0.09)
                                               : nil)
                    }
                }
                .listStyle(.plain)
                .onChange(of: job.currentItemID) { _, newID in
                    autoScrollIfNeeded(to: newID, proxy: proxy)
                }
                .onChange(of: job.progressDone) { _, _ in
                    // Trailing coverage: keeps following during a long single-file copy
                    // whose earlier scroll was throttled away.
                    autoScrollIfNeeded(to: job.currentItemID, proxy: proxy)
                }
                .onChange(of: autoScroll) { _, enabled in
                    if enabled {
                        autoScrollIfNeeded(to: job.currentItemID, proxy: proxy, force: true)
                    }
                }
            }
        }
    }

    private func autoScrollIfNeeded(to id: UUID?, proxy: ScrollViewProxy, force: Bool = false) {
        guard autoScroll, job.isActive, let id else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastAutoScroll) > 0.15 else { return }
        lastAutoScroll = now
        proxy.scrollTo(id, anchor: .center)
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
