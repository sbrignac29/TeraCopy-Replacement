import AppKit
import SwiftUI
import VeriCopyCore

/// New Project and Project Settings. The sheet edits a `ProjectDraft`, a plain copy of the
/// fields, and only touches the real project when you press Create or Save. Once any card has
/// been assigned, the settings that decide where files land are locked: changing them would
/// strand copies already made. You can still add cameras, cards and backups.
struct ProjectSheet: View {
    let mode: ProjectSheetMode

    @ObservedObject private var coordinator = ProjectCoordinator.shared
    @ObservedObject private var watcher = CardWatcher.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProjectDraft
    @State private var volumes: [DriveOption] = []

    init(mode: ProjectSheetMode) {
        self.mode = mode
        switch mode {
        case .new:
            _draft = State(initialValue: ProjectDraft())
        case .edit(let id):
            let project = ProjectCoordinator.shared.project(id)
            _draft = State(initialValue: project.map(ProjectDraft.init(editing:)) ?? ProjectDraft())
        }
    }

    private var isNew: Bool { mode == .new }
    /// Settings that decide where files land are frozen once a card is assigned.
    private var locked: Bool { draft.locked }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                projectSection
                camerasSection
                drivesSection
                foldersSection
                checksSection
            }
            .formStyle(.grouped)
            footer
        }
        .frame(width: 620, height: 540)
        .onAppear { volumes = DriveOption.mountedVolumes(excluding: watcher.cards.filter(\.isRecognized).map(\.url.path)) }
    }

    // MARK: Project

    private var projectSection: some View {
        Section {
            TextField("Name", text: $draft.name, prompt: Text("Required"))
                .disabled(locked)
            DatePicker(draft.dayCount > 1 ? "First day" : "Shoot date", selection: $draft.shootDate, displayedComponents: .date)
                .disabled(locked)
        } header: {
            Text(isNew ? "New Project" : "Project Settings").font(.headline)
        } footer: {
            if locked {
                Text("Cards are already assigned, so the name, date, folders and checks stay as they are. You can add cameras, cards and backups.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Cameras

    private var camerasSection: some View {
        Section {
            ForEach($draft.cameras) { $camera in
                HStack(spacing: 8) {
                    TextField("Label", text: $camera.label, prompt: Text("A-cam"))
                        .frame(width: 90)
                        .disabled(camera.isExisting && locked)
                    TextField("Model", text: $camera.model, prompt: Text("Model (optional)"))
                    TextField("Prefix", text: $camera.prefix, prompt: Text("A"))
                        .frame(width: 54)
                        .disabled(camera.isExisting && locked)
                        .help("Card names start with this: A001, A002…")
                    Text("\(camera.cards) card\(camera.cards == 1 ? "" : "s")")
                        .monospacedDigit()
                        .frame(width: 54, alignment: .trailing)
                    Stepper("Cards for \(camera.label)", value: $camera.cards, in: max(1, camera.minimumCards)...99)
                        .fixedSize()
                        .help(camera.minimumCards > 1
                              ? "The first \(camera.minimumCards) slots have been used, so they stay"
                              : "Number of card slots for this camera")
                    Button {
                        draft.cameras.removeAll { $0.id == camera.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(camera.minimumCards > 0)
                    .help(camera.minimumCards > 0 ? "This camera has cards assigned, so it stays" : "Remove this camera")
                    .accessibilityLabel("Remove \(camera.label.isEmpty ? "camera" : camera.label)")
                }
                .labelsHidden()
            }
            Button("+ Add Camera") { draft.addCamera() }
                .buttonStyle(.link)
        } header: {
            Text("Cameras")
        } footer: {
            if let problem = draft.cameraProblem {
                Label { Text(problem) } icon: { WarningSymbol() }
            } else {
                Text("\(draft.cardCount) card slot\(draft.cardCount == 1 ? "" : "s"). Add more on the board as cards come in.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Drives

    private var drivesSection: some View {
        Section {
            ForEach(Array(draft.drives.enumerated()), id: \.element.id) { index, _ in
                driveRow(index)
            }
            if draft.drives.count < 4 {
                Button("+ Add Backup") { draft.drives.append(DriveDraft()) }
                    .buttonStyle(.link)
            }
            if draft.drives.count > 1 {
                Picker("Backups copy from", selection: $draft.backupSource) {
                    Text("The verified copy on the primary").tag(BackupSource.primaryCopy)
                    Text("The card").tag(BackupSource.card)
                }
                .pickerStyle(.radioGroup)
                .disabled(locked)
            }
        } header: {
            Text("Drives")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let problem = draft.driveProblem {
                    Label { Text(problem) } icon: { WarningSymbol() }
                }
                Text(draft.backupSource == .primaryCopy
                     ? "The card can come out as soon as its primary copy verifies. Each backup is checked against the card's own checksums."
                     : "Every copy reads the card, so keep it inserted until all of them finish.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func driveRow(_ index: Int) -> some View {
        let drive = draft.drives[index]
        let role: DestinationRole = index == 0 ? .primary : .backup(index)
        let fixed = drive.existingID != nil && locked
        return HStack(spacing: 8) {
            Text(role.badge)
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .leading)
            Menu {
                ForEach(volumes) { option in
                    Button(option.menuTitle) { draft.drives[index].choose(option) }
                }
                if !volumes.isEmpty { Divider() }
                Button("Choose Folder…") { chooseFolder(for: index) }
            } label: {
                driveLabel(drive)
            }
            .disabled(fixed)
            if index > 0 {
                Button {
                    draft.drives.remove(at: index)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .disabled(fixed)
                .accessibilityLabel("Remove \(role.title)")
            }
        }
    }

    @ViewBuilder
    private func driveLabel(_ drive: DriveDraft) -> some View {
        if drive.path.isEmpty {
            Text("Choose a drive")
        } else if !drive.isConnected {
            Label { Text("\(drive.name) · not connected") } icon: { WarningSymbol() }
        } else {
            Text(drive.detailTitle)
        }
    }

    private func chooseFolder(for index: Int) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Each card's copy goes in a folder under this one."
        if panel.runModal() == .OK, let url = panel.url {
            draft.drives[index].choose(DriveOption(url: url))
        }
    }

    // MARK: Folders

    private var foldersSection: some View {
        Section {
            HStack(spacing: 6) {
                ForEach(FolderToken.allCases) { token in
                    Toggle(token.label, isOn: tokenBinding(token))
                        .toggleStyle(.button)
                        .disabled(locked || (token == .card && !draft.folderTemplate.contains(.reel)))
                        .help(tokenHelp(token))
                        .accessibilityLabel("\(token.label) folder")
                }
            }
            Text(draft.previewPath(reel: true))
                .previewStyle()
            if draft.folderTemplate.contains(.reel) {
                Text("\(draft.previewPath(reel: false))  (no reel name)")
                    .previewStyle()
            }
        } header: {
            Text("Folders on each drive")
        } footer: {
            if let clash = folderClash {
                Label {
                    Text(clash)
                } icon: { WarningSymbol() }
            }
        }
    }

    /// Another project whose cards would land in the same folders as this one's. VeriCopy
    /// refuses to copy a card into a folder another card already filled, so this is caught
    /// here, before a card is assigned. A started project's folders can't change: it is only
    /// a warning there, and the copy itself is refused.
    private var folderClash: String? {
        let candidate: IngestProject
        switch mode {
        case .new:
            candidate = draft.makeProject()
        case .edit(let id):
            guard let project = coordinator.project(id) else { return nil }
            candidate = draft.apply(to: project)
        }
        for other in coordinator.projects where other.id != candidate.id {
            guard let (destination, camera) = candidate.sharedCardFolder(with: other) else { continue }
            let fix = locked
                ? "Give \(camera.label) a card prefix \u{201C}\(other.name)\u{201D} doesn't use."
                : "Change the name or shoot date, or turn on Project and Shoot date above."
            return "\(camera.label)'s cards would go in the same folders on \(destination.name) as the cards of "
                + "\u{201C}\(other.name)\u{201D}, and VeriCopy never copies a card into a folder another card "
                + "filled. \(fix)"
        }
        return nil
    }

    private func tokenHelp(_ token: FolderToken) -> String {
        switch token {
        case .card: return "Every card gets its own folder, named after its slot"
        case .reel: return "Name the folder after the reel name the camera gave the card, when it has one"
        case .day: return "A folder for each shooting day, named after its label: Day 01, Day 02…"
        default: return "Include a \(token.label.lowercased()) folder"
        }
    }

    private func tokenBinding(_ token: FolderToken) -> Binding<Bool> {
        Binding {
            draft.folderTemplate.contains(token)
        } set: { on in
            if on {
                draft.folderTemplate = FolderToken.allCases.filter { draft.folderTemplate.contains($0) || $0 == token }
            } else {
                draft.folderTemplate.removeAll { $0 == token }
                // Every card needs a folder of its own, named one way or the other.
                if !draft.folderTemplate.contains(.card), !draft.folderTemplate.contains(.reel) {
                    draft.folderTemplate.append(.card)
                }
            }
        }
    }

    // MARK: Checks

    private var checksSection: some View {
        Section {
            Picker("Checksum", selection: $draft.algorithm) {
                Text("\(HashAlgorithm.xxh128.rawValue) · recommended for camera cards").tag(HashAlgorithm.xxh128)
                ForEach(HashAlgorithm.allCases.filter { $0 != .xxh128 }) { Text($0.rawValue).tag($0) }
            }
            .disabled(locked)
            Picker("Verify", selection: $draft.verification) {
                ForEach(VerificationPolicy.allCases) { Text($0.label).tag($0) }
            }
            .disabled(locked)
            Toggle("Write a checksum manifest beside each card's copy", isOn: Binding(
                get: { draft.writeManifests && !draft.mhlOn }, set: { draft.writeManifests = $0 }))
                .disabled(draft.mhlOn)
            Toggle(isOn: Binding(get: { draft.mhlOn }, set: { draft.writeASCMHL = $0 })) {
                Text("Write an ASC MHL in each card's copy")
                Text(draft.algorithm.ascMHLFormat == nil
                     ? "Needs the XXH128, XXH3-64, xxHash64, MD5 or SHA-1 checksum."
                     : "One history per card, in place of the checksum manifest. Applies to cards verified from now on.")
            }
            .disabled(draft.algorithm.ascMHLFormat == nil)
            Toggle("Start copying as soon as a card is assigned", isOn: $draft.startOnAssign)
            Toggle("Copy cards before backups", isOn: $draft.copyCardsFirst)
            Toggle(isOn: $draft.copyToSeveralDrives) {
                Text("Copy to several drives at once")
                Text("A new card copies to the primary while backups of earlier cards run. Each drive and card is still used by one copy at a time.")
            }
            Toggle("Thumbnails in offload reports", isOn: $draft.reportThumbnails)
            LabeledContent("Report logo") {
                HStack {
                    Text(draft.reportLogoPath.map { ($0 as NSString).lastPathComponent } ?? "None")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") { chooseLogo() }
                    if draft.reportLogoPath != nil {
                        Button("Remove") { draft.reportLogoPath = nil }
                    }
                }
            }
            Toggle(isOn: $draft.rereadCard) {
                Text("Read the card a second time and compare")
                Text("Catches a card or reader that returned bad data. The card stays in longer: about one more full read.")
            }
        } header: {
            Text("Checks")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if draft.verification == .off {
                    Label {
                        Text("With verification off, no card can ever be marked safe to format.")
                    } icon: { WarningSymbol() }
                }
                Text("A newly inserted card is copied to the primary before waiting backups run, so the reader is never idle while backups catch up.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text(draft.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(isNew ? "Create Project" : "Save") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isValid || (folderClash != nil && !locked))
        }
        .padding(16)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    /// The production logo for the header of every report.
    private func chooseLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a logo for the top of this project's offload reports"
        if panel.runModal() == .OK, let url = panel.url { draft.reportLogoPath = url.path }
    }

    private func save() {
        switch mode {
        case .new:
            coordinator.addProject(draft.makeProject())
        case .edit(let id):
            guard let project = coordinator.project(id) else { break }
            coordinator.updateProject(draft.apply(to: project))
        }
        dismiss()
    }
}

private extension Text {
    func previewStyle() -> some View {
        font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(2)
            .truncationMode(.head)
    }
}

// MARK: - Draft

/// The sheet's working copy. Plain values, so typing never touches a live project.
extension ProjectDraft.CameraDraft {
    init(default camera: DefaultCamera) {
        self.init(label: camera.label, model: camera.model, prefix: camera.prefix, cards: max(1, camera.cards))
    }
}

struct ProjectDraft {
    struct CameraDraft: Identifiable {
        var id = UUID()
        var label: String
        var model = ""
        var prefix: String
        var cards = 2
        /// Slots already used (a card assigned or a copy started); the stepper can't go below
        /// this. Zero for a camera with nothing used yet, which can also be removed.
        var minimumCards = 0
        var isExisting = false
    }

    var name = ""
    var shootDate = Date()
    var cameras: [CameraDraft] = []
    /// Index 0 is the primary, then backups 1…3.
    var drives: [DriveDraft] = [DriveDraft(), DriveDraft()]
    var backupSource: BackupSource = .primaryCopy
    var folderTemplate: [FolderToken] = FolderToken.defaultTemplate
    var algorithm: HashAlgorithm
    var verification: VerificationPolicy
    var writeManifests = true
    var writeASCMHL = false
    var mhlOn: Bool { writeASCMHL && algorithm.ascMHLFormat != nil }
    var startOnAssign = true
    var copyCardsFirst = true
    var rereadCard = false
    var copyToSeveralDrives = false
    var reportThumbnails = true
    var reportLogoPath: String?
    var locked = false
    var dayCount = 1

    /// A new project starts from the cameras and checks chosen in Settings.
    init() {
        let defaults = UserDefaults.standard
        cameras = DefaultCamera.load(from: defaults).filter(\.isIncluded).map(CameraDraft.init(default:))
        algorithm = defaults.string(forKey: "hashAlgorithm").flatMap(HashAlgorithm.init(rawValue:)) ?? .sha256
        verification = defaults.string(forKey: "verificationPolicy").flatMap(VerificationPolicy.init(rawValue:)) ?? .perFile
    }

    init(editing project: IngestProject) {
        name = project.name
        shootDate = project.shootDate
        cameras = project.cameras.map {
            CameraDraft(id: $0.id, label: $0.label, model: $0.model, prefix: $0.cardPrefix,
                        cards: $0.slots.count, minimumCards: $0.slotsInUse, isExisting: true)
        }
        drives = project.destinations.map(DriveDraft.init(existing:))
        backupSource = project.backupSource
        folderTemplate = project.folderTemplate
        algorithm = project.algorithm
        verification = project.verification
        writeManifests = project.writeManifests
        writeASCMHL = project.writesASCMHL
        startOnAssign = project.startOnAssign
        copyCardsFirst = project.copiesCardsFirst
        rereadCard = project.rereadsCard
        copyToSeveralDrives = project.copiesConcurrently
        reportThumbnails = project.makesReportThumbnails
        reportLogoPath = project.reportLogoPath
        locked = project.hasStarted
        dayCount = project.days.count
    }

    /// Adds the next camera from Settings ▸ Cameras not already in the project, else the next
    /// free letter.
    mutating func addCamera() {
        let used = Set(cameras.map { $0.prefix.trimmingCharacters(in: .whitespaces).uppercased() })
        if let next = DefaultCamera.load().first(where: {
            !used.contains($0.prefix.trimmingCharacters(in: .whitespaces).uppercased())
        }) {
            cameras.append(CameraDraft(default: next))
            return
        }
        let letter = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init).first { !used.contains($0) } ?? "X"
        cameras.append(CameraDraft(label: "\(letter)-cam", prefix: letter))
    }

    var cardCount: Int { cameras.reduce(0) { $0 + $1.cards } }
    private var chosenDrives: [DriveDraft] { drives.filter { !$0.path.isEmpty } }

    /// "6 cards × 3 copies = 18 verified copies"
    var summary: String {
        let copies = chosenDrives.count
        guard cardCount > 0, copies > 0 else { return "" }
        return "\(cardCount) card\(cardCount == 1 ? "" : "s") × \(copies) cop\(copies == 1 ? "y" : "ies") = \(cardCount * copies) verified copies"
    }

    var cameraProblem: String? {
        if cameras.isEmpty { return "Add at least one camera." }
        if cameras.contains(where: { $0.label.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return "Every camera needs a label."
        }
        let prefixes = cameras.map { $0.prefix.trimmingCharacters(in: .whitespaces).uppercased() }
        if prefixes.contains(where: \.isEmpty) { return "Every camera needs a card prefix." }
        if Set(prefixes).count != prefixes.count { return "Each camera needs its own prefix, so card names never repeat." }
        return nil
    }

    var driveProblem: String? {
        if drives.first?.path.isEmpty ?? true { return "Choose a primary drive." }
        let paths = chosenDrives.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path }
        if Set(paths).count != paths.count { return "Each copy needs a different drive or folder." }
        let uuids = chosenDrives.compactMap(\.volumeUUID)
        if Set(uuids).count != uuids.count {
            return "Two copies are on the same drive. If that drive fails, both are lost."
        }
        return nil
    }

    var isValid: Bool {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, cameraProblem == nil,
              !(drives.first?.path.isEmpty ?? true) else { return false }
        let paths = chosenDrives.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path }
        return Set(paths).count == paths.count
    }

    /// "/Volumes/Working SSD/Riverwalk Brand Film/2026-12-06/A-cam/A001/", for a card with or
    /// without a reel name
    func previewPath(reel: Bool) -> String {
        let root = drives.first.flatMap { $0.path.isEmpty ? nil : $0.path } ?? "/Volumes/Primary"
        let camera = cameras.first
        let parts: [String] = folderTemplate.map { token in
            switch token {
            case .project: return IngestProject.sanitize(name.isEmpty ? "Project" : name)
            case .date: return IngestProject.dateFormatter.string(from: shootDate)
            case .day: return ShootingDay.label(number: 1)
            case .camera: return IngestProject.sanitize(camera?.label ?? "A-cam")
            case .card: return Camera.slotLabel(prefix: camera?.prefix ?? "A", index: 1)
            case .reel: return Camera.slotLabel(prefix: camera?.prefix ?? "A", index: 1) + (reel ? "R2AB" : "")
            }
        }
        return ([root.hasSuffix("/") ? String(root.dropLast()) : root] + parts).joined(separator: "/") + "/"
    }

    // MARK: Building

    func makeProject() -> IngestProject {
        var project = IngestProject(name: name.trimmingCharacters(in: .whitespaces), shootDate: shootDate,
                                    algorithm: algorithm, verification: verification)
        applySettings(to: &project)
        // Destinations first, so every slot gets a leg per drive.
        for (index, drive) in chosenDrives.enumerated() {
            project.addDestination(drive.destination(role: index == 0 ? .primary : .backup(index)))
        }
        for camera in cameras {
            project.addCamera(label: camera.label.trimmingCharacters(in: .whitespaces), model: camera.model,
                              prefix: camera.prefix.trimmingCharacters(in: .whitespaces), cards: camera.cards)
        }
        return project
    }

    /// Before any card is assigned the project is simply rebuilt, keeping its id. After, only
    /// additions are applied, so nothing a started leg depends on can change.
    func apply(to original: IngestProject) -> IngestProject {
        guard original.hasStarted else {
            var rebuilt = makeProject()
            rebuilt.id = original.id
            rebuilt.createdAt = original.createdAt
            rebuilt.shootingDays = original.shootingDays
            rebuilt.currentDayID = original.currentDayID
            rebuilt.syncFirstDay()
            return rebuilt
        }
        var project = original
        // Cameras removed in the sheet go only if none of their slots was ever used.
        let kept = Set(cameras.map(\.id))
        project.cameras.removeAll { !kept.contains($0.id) && $0.slots.allSatisfy(\.isUnused) }
        project.writeManifests = writeManifests
        project.ascMHL = mhlOn
        project.startOnAssign = startOnAssign
        project.copyCardsFirst = copyCardsFirst
        project.rereadCard = rereadCard
        project.copyToSeveralDrives = copyToSeveralDrives
        project.reportThumbnails = reportThumbnails
        project.reportLogoPath = reportLogoPath
        // Backups added to the end.
        var backupNumber = project.backups.count
        for drive in chosenDrives where drive.existingID == nil {
            backupNumber += 1
            project.addDestination(drive.destination(role: .backup(backupNumber)))
        }
        for camera in cameras {
            if let c = project.cameras.firstIndex(where: { $0.id == camera.id }) {
                project.cameras[c].model = camera.model
                while project.cameras[c].slots.count < camera.cards {
                    project.addSlot(toCamera: camera.id)
                }
                // Fewer cards: drop unused slots from the end, never one that has been used.
                while project.cameras[c].slots.count > max(1, camera.cards),
                      project.cameras[c].slots.last?.isUnused == true {
                    project.cameras[c].slots.removeLast()
                }
            } else {
                project.addCamera(label: camera.label.trimmingCharacters(in: .whitespaces), model: camera.model,
                                  prefix: camera.prefix.trimmingCharacters(in: .whitespaces), cards: camera.cards)
            }
        }
        return project
    }

    private func applySettings(to project: inout IngestProject) {
        project.backupSource = backupSource
        project.folderTemplate = folderTemplate.contains(.card) || folderTemplate.contains(.reel)
            ? folderTemplate : folderTemplate + [.card]
        project.writeManifests = writeManifests
        project.ascMHL = mhlOn
        project.startOnAssign = startOnAssign
        project.copyCardsFirst = copyCardsFirst
        project.rereadCard = rereadCard
        project.copyToSeveralDrives = copyToSeveralDrives
        project.reportThumbnails = reportThumbnails
        project.reportLogoPath = reportLogoPath
    }
}

/// One drive row in the sheet.
struct DriveDraft: Identifiable {
    /// Identifies the row while the sheet is open.
    let id = UUID()
    var existingID: UUID?
    var name = ""
    var path = ""
    var volumeUUID: String?
    var free: Int64?
    var total: Int64?

    init() {}

    init(existing destination: IngestDestination) {
        existingID = destination.id
        name = destination.name
        path = destination.rootPath
        volumeUUID = destination.volumeUUID
        let option = DriveOption(url: destination.rootURL)
        free = option.free
        total = option.total
    }

    var isConnected: Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        guard let volumeUUID else { return true }
        return DriveOption(url: URL(fileURLWithPath: path)).volumeUUID == volumeUUID
    }

    /// "Working SSD · 1.2 TB free"
    var detailTitle: String {
        var title = name
        if !path.hasPrefix("/Volumes/") || path.split(separator: "/").count > 2 {
            title += " · \((path as NSString).abbreviatingWithTildeInPath)"
        }
        if let free { title += " · \(byteText(free)) free" }
        return title
    }

    mutating func choose(_ option: DriveOption) {
        name = option.name
        path = option.url.path
        volumeUUID = option.volumeUUID
        free = option.free
        total = option.total
    }

    func destination(role: DestinationRole) -> IngestDestination {
        if let existingID {
            return IngestDestination(id: existingID, role: role, name: name, rootPath: path, volumeUUID: volumeUUID)
        }
        return IngestDestination(role: role, name: name, rootPath: path, volumeUUID: volumeUUID)
    }
}

/// A mounted volume, or a folder on one, offered as a destination.
struct DriveOption: Identifiable {
    let url: URL
    let name: String
    let volumeUUID: String?
    let free: Int64?
    let total: Int64?

    var id: String { url.path }

    init(url: URL) {
        self.url = url
        let values = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeUUIDStringKey,
                                                       .volumeTotalCapacityKey])
        name = values?.volumeLocalizedName ?? url.lastPathComponent
        volumeUUID = values?.volumeUUIDString
        free = TransferEngine.systemAvailableCapacity(at: url)
        total = values?.volumeTotalCapacity.map(Int64.init)
    }

    /// "Working SSD — 1.2 TB free of 2 TB"
    var menuTitle: String {
        var title = name
        if let free {
            title += " — \(byteText(free)) free"
            if let total { title += " of \(byteText(total))" }
        }
        return title
    }

    /// Mounted, browsable volumes other than the startup disk and inserted camera cards. A
    /// folder on the startup disk is still one Choose Folder… away.
    static func mountedVolumes(excluding cardPaths: [String]) -> [DriveOption] {
        let keys: [URLResourceKey] = [.volumeIsBrowsableKey, .volumeIsRootFileSystemKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        let cards = Set(cardPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.volumeIsBrowsable ?? true, !(values?.volumeIsRootFileSystem ?? false),
                  !cards.contains(url.standardizedFileURL.path) else { return nil }
            return DriveOption(url: url)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
