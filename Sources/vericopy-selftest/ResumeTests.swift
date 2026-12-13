import Foundation
import VeriCopyCore

// Resumable jobs: the saved record and its store, the rules a resume follows, the checks made
// before one starts, and the engine putting them together on real files.
//
// Everything here uses `check` from main.swift, so it runs on the main actor with the rest.

private let rtFM = FileManager.default

private func rtDir(_ name: String) throws -> URL {
    // Inside the self-test's own folder, so it is cleaned up with it.
    let url = base
        .appendingPathComponent("vericopy-resume-\(name)-\(UUID().uuidString)")
    try rtFM.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Reproducible bytes, different for each seed.
private func rtBytes(_ count: Int, seed: UInt32) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    var x = seed &* 2_654_435_761 | 1
    for i in 0..<count {
        x ^= x << 13; x ^= x >> 17; x ^= x << 5
        bytes[i] = UInt8(truncatingIfNeeded: x)
    }
    return Data(bytes)
}

private func rtInode(_ url: URL) -> UInt64? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return nil }
    return UInt64(info.st_ino)
}

private func rtExists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
}

private func rtCorrupt(_ url: URL) throws {
    var data = try Data(contentsOf: url)
    data[data.count / 2] ^= 0xFF
    try data.write(to: url)
}

private func rtSame(_ a: URL, _ b: URL) -> Bool {
    rtFM.contentsEqual(atPath: a.path, andPath: b.path)
}

/// Every `.vcpart` left anywhere under `dir`.
private func rtPartials(in dir: URL) -> [String] {
    (rtFM.enumerator(atPath: dir.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".vcpart") }
}

private func rtJobFolder(_ store: URL, _ id: UUID) -> URL {
    store.appendingPathComponent(id.uuidString)
}

private final class ResumeDelegate: TransferEngineDelegate {
    var items: [Int: FileItem] = [:]
    var conflicts: [String] = []
    var resolution = ConflictResolution(choice: .skip, applyToAll: false)
    var recorder: JobRecorder?
    var sawRechecking = false
    var sawVerifyingWhileRechecking = false
    /// Runs when a conflict is raised, before it is answered: by then everything before it has
    /// been delivered, which makes it a known point to "crash" at.
    var onConflict: (() -> Void)?
    /// Runs when the end-of-job verification pass begins.
    var onVerificationPhase: (() -> Void)?

    func engineDidUpdate(batch: [ItemUpdate]) async {
        recorder?.observe(batch)
        for update in batch { items[update.index] = update.item }
    }
    func engineDidUpdate(item: FileItem, at index: Int) async { items[index] = item }
    func engineDidUpdateOverall(bytesDone: Int64, totalBytes: Int64) async {}
    func engineResolveConflict(item: FileItem, existingURL: URL) async -> ConflictResolution {
        conflicts.append(item.relativePath)
        onConflict?()
        return resolution
    }
    func engineDidBeginVerificationPhase(fileCount: Int, totalBytes: Int64) async {
        onVerificationPhase?()
    }
    func engineDidUpdateProgress(_ progress: TransferProgress) async {
        if progress.isRechecking {
            sawRechecking = true
            if progress.isVerifying { sawVerifyingWhileRechecking = true }
        }
    }
}

/// A source folder of named files, scanned, plus the plan's index for each name.
private struct Scenario {
    let root: URL          // the folder holding the source folder and the destination
    let source: URL        // root/src/<name>
    let destination: URL   // root/dst
    let plan: TransferPlan
    let folder: String

    init(_ name: String, files: [(String, Int)]) throws {
        root = try rtDir(name)
        folder = name
        source = root.appendingPathComponent("src/\(name)")
        destination = root.appendingPathComponent("dst")
        try rtFM.createDirectory(at: source, withIntermediateDirectories: true)
        try rtFM.createDirectory(at: destination, withIntermediateDirectories: true)
        for (offset, file) in files.enumerated() {
            try rtBytes(file.1, seed: UInt32(offset + 1) &* 7919).write(to: source.appendingPathComponent(file.0))
        }
        plan = SourceScanner.scan(sources: [source])
    }

    func index(_ file: String) -> Int {
        plan.items.firstIndex { $0.relativePath == "\(folder)/\(file)" }!
    }
    func src(_ file: String) -> URL { source.appendingPathComponent(file) }
    func dst(_ file: String) -> URL { destination.appendingPathComponent("\(folder)/\(file)") }
    func partial(_ file: String) -> URL {
        destination.appendingPathComponent("\(folder)/.\(file).vcpart")
    }

    func record(mode: TransferMode, verification: VerificationPolicy = .perFile) -> JobRecord {
        JobRecord.starting(id: UUID(), number: 7, name: "Resume test", mode: mode, algorithm: .sha256,
                           verification: verification, metadataPolicy: .native, createdViaAPI: false,
                           destination: destination, sources: [source], plan: plan)
    }

    /// Copies everything once, the ordinary way, and returns each file's checksum by name.
    func copyAll() async -> [String: String] {
        let delegate = ResumeDelegate()
        _ = await TransferEngine(capacityProvider: { _ in nil })
            .run(plan: plan, mode: .copy, algorithm: .sha256, destinationRoot: destination,
                 delegate: delegate)
        var sums: [String: String] = [:]
        for (index, item) in delegate.items {
            if let checksum = item.checksum {
                sums[(plan.items[index].relativePath as NSString).lastPathComponent] = checksum
            }
        }
        return sums
    }

    func cleanUp() { try? rtFM.removeItem(at: root) }
}

private func rtSet(_ record: inout JobRecord, _ scenario: Scenario, _ file: String,
                   _ stage: JobRecord.Stage, checksum: String? = nil, message: String? = nil,
                   destinationName: String? = nil) {
    let index = scenario.index(file)
    record.items[index].stage = stage
    record.items[index].checksum = checksum
    record.items[index].message = message
    record.items[index].destinationName = destinationName
}

/// Saves a record, then loads it through a second store on the same folder, as a relaunch would.
private func rtRoundTrip(_ record: JobRecord, in folder: URL) -> JobRecord? {
    let store = JobStore(directory: folder)
    store.save(record)
    store.flush()
    let loaded = JobStore(directory: folder).load()
    return loaded.jobs.first { $0.record.id == record.id }?.record
}

private func rtResume(_ record: JobRecord, _ scenario: Scenario, crossVolume: Bool = false,
                      engine: TransferEngine? = nil,
                      delegate: ResumeDelegate = ResumeDelegate()) async -> TransferSummary {
    let plan = record.resumePlan()
    let engine = engine ?? TransferEngine(forceCrossVolume: crossVolume, capacityProvider: { _ in nil })
    return await engine.run(plan: plan, mode: TransferMode(rawValue: record.mode)!, algorithm: .sha256,
                            destinationRoot: scenario.destination,
                            verification: VerificationPolicy(rawValue: record.verification)!,
                            delegate: delegate)
}

private func rtItem(_ delegate: ResumeDelegate, _ scenario: Scenario, _ file: String) -> FileItem? {
    delegate.items[scenario.index(file)]
}

// MARK: - A fake filesystem for the rules

private final class FakeProbe: ResumeProbe {
    var files: [String: (hash: String, size: Int64)] = [:]
    var symlinks: Set<String> = []
    var unreadable: Set<String> = []
    private(set) var hashed: [String] = []

    func exists(_ url: URL) -> Bool { files[url.path] != nil || symlinks.contains(url.path) }
    func isSymlink(_ url: URL) -> Bool { symlinks.contains(url.path) }
    func fileSize(_ url: URL) -> Int64? { files[url.path]?.size }
    func hashDestination(_ url: URL) async throws -> String { try hash(url) }
    func hashSource(_ url: URL) async throws -> String { try hash(url) }

    private func hash(_ url: URL) throws -> String {
        hashed.append(url.path)
        if unreadable.contains(url.path) { throw CocoaError(.fileReadUnknown) }
        guard let file = files[url.path] else { throw CocoaError(.fileReadNoSuchFile) }
        return file.hash
    }
}

@MainActor
func runResumeTests() async throws {
    try await resumeStoreTests()
    await resumeRuleTests()
    resumePreflightTests()
    try await resumeEngineCopyTests()
    try await resumeEngineMoveTests()
    try await resumeEngineSameVolumeMoveTests()
    try await resumeEngineVerifyModeTests()
    try await resumeEngineAfterAllTests()
    try await resumeEngineCancelTests()
    try await resumeRelaunchTests()
    try await driveLossTests()
}

// MARK: - Store

@MainActor
private func resumeStoreTests() async throws {
    print("== Resume: job store ==")
    let folder = try rtDir("store")
    defer { try? rtFM.removeItem(at: folder) }

    func item(_ index: Int, _ status: ItemStatus, checksum: String? = nil) -> ItemUpdate {
        var file = FileItem(sourceURL: URL(fileURLWithPath: "/src/f\(index)"), relativePath: "f\(index)",
                            size: 10, isSymlink: false)
        file.status = status
        file.checksum = checksum
        file.message = status == .done ? "SHA-256 verified" : nil
        return ItemUpdate(index: index, item: file)
    }
    func sampleRecord(files: Int) -> JobRecord {
        var plan = TransferPlan()
        for index in 0..<files {
            plan.items.append(FileItem(sourceURL: URL(fileURLWithPath: "/src/f\(index)"),
                                       relativePath: "f\(index)", size: 10, isSymlink: false))
        }
        plan.totalBytes = Int64(files * 10)
        return JobRecord.starting(id: UUID(), number: 3, name: "Store test", mode: .copy,
                                  algorithm: .sha256, verification: .perFile, metadataPolicy: .native,
                                  createdViaAPI: false, destination: URL(fileURLWithPath: "/dst"),
                                  sources: [URL(fileURLWithPath: "/src")], plan: plan,
                                  volumeID: { _ in nil })
    }

    // Snapshot plus journal, read back by a second store as a relaunch would.
    let store = JobStore(directory: folder)
    let recorder = JobRecorder(record: sampleRecord(files: 4), store: store)
    let id = recorder.record.id
    recorder.observe([item(0, .copying), item(0, .verifying, checksum: "aa"), item(0, .done, checksum: "aa")])
    recorder.observe([item(1, .copying)])
    recorder.observe([item(2, .copied, checksum: "cc")])
    recorder.observe([item(3, .copying)])
    recorder.observe([item(3, .copying)])           // progress within the file: nothing to write
    store.flush()
    var loaded = JobStore(directory: folder).load()
    check(loaded.unreadable.isEmpty && loaded.jobs.count == 1, "store: a saved job loads back",
          detail: "\(loaded.jobs.count) jobs, \(loaded.unreadable.count) unreadable")
    if let record = loaded.jobs.first?.record {
        check(record.id == id && record.name == "Store test" && record.number == 3,
              "store: settings survive the round trip")
        check(record.items.map(\.stage) == [.done, .started, .landed, .started],
              "store: the journal is replayed onto the snapshot",
              detail: "\(record.items.map(\.stage))")
        check(record.items[0].checksum == "aa" && record.items[2].checksum == "cc",
              "store: checksums are kept with each file")
        check(record == recorder.record || record.items == recorder.record.items,
              "store: what loads is what was recorded")
    }
    let journal = try rtFM.contentsOfDirectory(atPath: rtJobFolder(folder, id).path)
        .filter { $0.hasPrefix("journal-") }
    check(journal.count == 1, "store: one journal beside the snapshot", detail: "\(journal)")
    let journalLines = journal.first.flatMap {
        try? String(contentsOf: rtJobFolder(folder, id).appendingPathComponent($0), encoding: .utf8)
    }?.split(separator: "\n").count ?? 0
    check(journalLines == 4, "store: one line per durable change, none for progress",
          detail: "\(journalLines) lines")

    // A line cut short by a crash is skipped; the lines before it still count.
    if let name = journal.first {
        let handle = try FileHandle(forWritingTo: rtJobFolder(folder, id).appendingPathComponent(name))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"i":1,"s":"do"#.utf8))
        try handle.close()
        loaded = JobStore(directory: folder).load()
        check(loaded.jobs.first?.skippedJournalLines == 1, "store: a torn journal line is skipped",
              detail: "\(loaded.jobs.first?.skippedJournalLines ?? -1)")
        check(loaded.jobs.first?.record.items[1].stage == .started,
              "store: a torn line leaves that file at its earlier state")
    }

    // A snapshot folds the journal in and retires the old journal.
    recorder.snapshot()
    store.flush()
    let afterSnapshot = try rtFM.contentsOfDirectory(atPath: rtJobFolder(folder, id).path)
    check(!afterSnapshot.contains(journal.first ?? "?"), "store: a new snapshot retires the old journal",
          detail: "\(afterSnapshot)")
    // Lines for an older generation are dropped rather than mixed into the new one.
    store.append([JournalEntry(index: 3, stage: .failed, message: "stale")], jobID: id,
                 generation: recorder.record.generation - 1)
    store.flush()
    loaded = JobStore(directory: folder).load()
    check(loaded.jobs.first?.record.items[3].stage == .started,
          "store: a journal from an older generation is ignored")

    // Compaction once the journal grows as long as the plan (never sooner than 1,024 lines).
    let before = recorder.record.generation
    for step in 0..<1_030 {
        recorder.observe([item(3, step.isMultiple(of: 2) ? .failed : .copying)])
    }
    store.flush()
    loaded = JobStore(directory: folder).load()
    check(recorder.record.generation == before + 1, "store: a long journal is folded into a snapshot",
          detail: "generation \(before) → \(recorder.record.generation)")
    check(loaded.jobs.first?.record.items[3] == recorder.record.items[3],
          "store: compaction loses nothing")

    // Records it cannot read are reported and left exactly as they are.
    let newer = folder.appendingPathComponent(UUID().uuidString)
    try rtFM.createDirectory(at: newer, withIntermediateDirectories: true)
    let newerBytes = Data(#"{"formatVersion": 99, "id": "\#(newer.lastPathComponent)", "future": true}"#.utf8)
    try newerBytes.write(to: newer.appendingPathComponent("job.json"))
    let garbage = folder.appendingPathComponent(UUID().uuidString)
    try rtFM.createDirectory(at: garbage, withIntermediateDirectories: true)
    try Data("this is not json".utf8).write(to: garbage.appendingPathComponent("job.json"))
    let unsafe = folder.appendingPathComponent(UUID().uuidString)
    try rtFM.createDirectory(at: unsafe, withIntermediateDirectories: true)
    var escaping = sampleRecord(files: 1)
    escaping.id = UUID(uuidString: unsafe.lastPathComponent)!
    escaping.items[0].relativePath = "../../escape"
    try JSONEncoder().encode(escaping).write(to: unsafe.appendingPathComponent("job.json"))
    let halfSaved = folder.appendingPathComponent(UUID().uuidString)
    try rtFM.createDirectory(at: halfSaved, withIntermediateDirectories: true)
    try Data("{".utf8).write(to: halfSaved.appendingPathComponent("job.json.tmp"))

    loaded = JobStore(directory: folder).load()
    let unreadable = Dictionary(uniqueKeysWithValues: loaded.unreadable.map { ($0.folder.lastPathComponent, $0.reason) })
    check(loaded.jobs.count == 1, "store: unreadable records do not stop the readable one loading")
    check(unreadable[newer.lastPathComponent]?.contains("newer") == true,
          "store: a record from a newer version is reported as such",
          detail: unreadable[newer.lastPathComponent] ?? "not reported")
    check(unreadable[garbage.lastPathComponent] != nil, "store: a damaged record is reported")
    check(unreadable[unsafe.lastPathComponent] != nil, "store: a record with a path escaping the destination is refused",
          detail: unreadable[unsafe.lastPathComponent] ?? "loaded")
    check(unreadable[halfSaved.lastPathComponent] != nil, "store: a first save cut short is reported")

    // Neither loading, nor saving or removing other jobs, touches them.
    let other = sampleRecord(files: 1)
    store.save(other)
    store.remove(other.id)
    store.flush()
    check((try? Data(contentsOf: newer.appendingPathComponent("job.json"))) == newerBytes,
          "store: a newer record is never rewritten")
    check(rtFM.fileExists(atPath: garbage.appendingPathComponent("job.json").path)
            && rtFM.fileExists(atPath: halfSaved.appendingPathComponent("job.json.tmp").path),
          "store: damaged records are never deleted")

    // An older record without the optional fields still loads.
    let sparseID = UUID()
    let sparse = folder.appendingPathComponent(sparseID.uuidString)
    try rtFM.createDirectory(at: sparse, withIntermediateDirectories: true)
    try Data("""
    {"formatVersion": 1, "id": "\(sparseID.uuidString)", "mode": "Copy", "algorithm": "SHA-256",
     "verification": "perFile", "destination": "/dst",
     "items": [{"source": "/src/a", "relativePath": "a", "size": 4}]}
    """.utf8).write(to: sparse.appendingPathComponent("job.json"))
    loaded = JobStore(directory: folder).load()
    let sparseRecord = loaded.jobs.first { $0.record.id == sparseID }?.record
    check(sparseRecord?.items.first?.stage == .pending && sparseRecord?.metadataPolicy.isEmpty == false
            && sparseRecord?.writesASCMHL == false,
          "store: a record missing optional fields loads with defaults",
          detail: loaded.unreadable.first { $0.folder == sparse }?.reason ?? "")

    // The ASC MHL choice is kept with the job, so a resume writes one only if the job would have.
    var withMHL = sampleRecord(files: 1)
    withMHL.writesASCMHL = true
    let mhlFolder = try rtDir("mhl")
    defer { try? rtFM.removeItem(at: mhlFolder) }
    check(rtRoundTrip(withMHL, in: mhlFolder)?.writesASCMHL == true,
          "store: a job's Write ASC MHL choice survives a relaunch")

    // After suspend (the app quitting mid-job) nothing is written or deleted.
    let bytesBefore = try Data(contentsOf: rtJobFolder(folder, id).appendingPathComponent("job.json"))
    store.suspend()
    recorder.snapshot()
    store.remove(id)
    store.flush()
    check(rtFM.fileExists(atPath: rtJobFolder(folder, id).appendingPathComponent("job.json").path)
            && (try? Data(contentsOf: rtJobFolder(folder, id).appendingPathComponent("job.json"))) == bytesBefore,
          "store: once suspended, the saved state is left exactly as it was")

    // Removing a job deletes its files and folder.
    let fresh = JobStore(directory: folder)
    fresh.remove(id)
    fresh.flush()
    check(!rtFM.fileExists(atPath: rtJobFolder(folder, id).path), "store: removing a job deletes its folder")
}

// MARK: - Rules

@MainActor
private func resumeRuleTests() async {
    print("== Resume: rules ==")
    let src = URL(fileURLWithPath: "/src/f")
    let dst = URL(fileURLWithPath: "/dst/f")

    func decide(_ prior: PriorState?, mode: TransferMode = .copy, symlink: Bool = false,
                _ build: (FakeProbe) -> Void) async -> (ResumeOutcome?, FakeProbe) {
        let probe = FakeProbe()
        build(probe)
        let item = FileItem(sourceURL: src, relativePath: "f", size: 10, isSymlink: symlink)
        let outcome = try? await ResumeRules.decide(prior: prior, item: item, mode: mode, source: src,
                                                    destination: dst, algorithmName: "SHA-256", probe: probe)
        return (outcome, probe)
    }
    func isKeep(_ outcome: ResumeOutcome?, _ status: ItemStatus) -> Bool {
        if case .keep(let kept, _, _) = outcome { return kept == status }
        return false
    }
    func isFail(_ outcome: ResumeOutcome?) -> Bool {
        if case .fail = outcome { return true }
        return false
    }

    let done = PriorState.completed(status: .done, checksum: "h1", message: "SHA-256 verified")

    var (outcome, probe) = await decide(done) { $0.files = [dst.path: ("h1", 10), src.path: ("h1", 10)] }
    check(isKeep(outcome, .done) && probe.hashed == [dst.path],
          "rules: a finished file is kept only after its destination reads back the same",
          detail: "\(String(describing: outcome)), hashed \(probe.hashed)")
    if case .keep(_, _, let message) = outcome {
        check(message.contains("rechecked"), "rules: a kept file says it was rechecked", detail: message)
    }

    (outcome, _) = await decide(done) { $0.files = [dst.path: ("changed", 10), src.path: ("h1", 10)] }
    check(outcome == .redo(overwrite: true, note: "No longer matches its SHA-256 checksum — copying again"),
          "rules: a finished file that no longer matches is copied again over its own copy",
          detail: "\(String(describing: outcome))")

    (outcome, _) = await decide(done) { $0.files = [src.path: ("h1", 10)] }
    check(outcome?.needsTransfer == true, "rules: a finished file missing at the destination is copied again")

    (outcome, _) = await decide(done) { _ in }
    check(isFail(outcome), "rules: missing at both ends is a failure, not a silent skip")

    (outcome, _) = await decide(done) { $0.files = [dst.path: ("h1", 10), src.path: ("h1", 10)]; $0.unreadable = [dst.path] }
    check(outcome?.needsTransfer == true, "rules: an unreadable destination does not count as a match")

    // Moves: the source goes only on proof, taken now.
    (outcome, probe) = await decide(.landed(checksum: "h1"), mode: .move) {
        $0.files = [dst.path: ("h1", 10), src.path: ("h1", 10)]
    }
    check(outcome == .keepAfterDeletingSource(checksum: "h1", message: "SHA-256 verified after resume"),
          "rules: a landed move whose copy and source both still match finishes by deleting the source",
          detail: "\(String(describing: outcome))")
    check(probe.hashed == [dst.path, src.path], "rules: …after reading both ends")

    (outcome, _) = await decide(.landed(checksum: "h1"), mode: .move) {
        $0.files = [dst.path: ("h1", 10), src.path: ("edited", 10)]
    }
    check(outcome?.overwritesWithoutAsking == true,
          "rules: a move whose source changed since it was copied is copied again, not deleted")

    (outcome, _) = await decide(.landed(checksum: "h1"), mode: .move) {
        $0.files = [dst.path: ("h1", 10), src.path: ("h1", 12)]
    }
    check(outcome?.needsTransfer == true, "rules: a source of a different size is not deleted")

    (outcome, _) = await decide(.landed(checksum: "h1"), mode: .move) {
        $0.files = [dst.path: ("h1", 10), src.path: ("h1", 10)]; $0.unreadable = [src.path]
    }
    check(isFail(outcome), "rules: a source that cannot be read to confirm it is never deleted")

    (outcome, _) = await decide(.landed(checksum: "h1"), mode: .move) { $0.files = [dst.path: ("h1", 10)] }
    check(isKeep(outcome, .done), "rules: a landed move whose source is already gone is done once its copy checks out")

    (outcome, _) = await decide(.landed(checksum: "h1"), mode: .move) { $0.files = [dst.path: ("bad", 10)] }
    check(isFail(outcome), "rules: a bad copy whose source is gone fails rather than passing")

    // Started: the copy may or may not have finished.
    (outcome, _) = await decide(.started) { $0.files = [src.path: ("h1", 10)] }
    check(outcome == .redo(overwrite: false, note: "Interrupted mid-copy — copying again"),
          "rules: a file interrupted mid-copy with nothing at its destination is copied again")

    (outcome, _) = await decide(.started) { $0.files = [dst.path: ("h1", 10), src.path: ("h1", 10)] }
    check(isKeep(outcome, .done), "rules: an interrupted file whose copy turns out complete is kept")

    (outcome, _) = await decide(.started) { $0.files = [dst.path: ("half", 10), src.path: ("h1", 10)] }
    check(outcome?.overwritesWithoutAsking == true, "rules: an incomplete copy is replaced")

    (outcome, _) = await decide(.started) { $0.files = [dst.path: ("h1", 10)] }
    check(isFail(outcome), "rules: a copy with no source left to check it against fails")

    (outcome, _) = await decide(.started, mode: .move) { $0.files = [dst.path: ("h1", 10)] }
    check(isKeep(outcome, .doneNoVerify), "rules: …but a move's is kept, marked unverified")

    // Failed and skipped.
    (outcome, _) = await decide(.failed(checksum: nil, message: "Permission denied")) { $0.files = [src.path: ("h1", 10)] }
    check(outcome == .redo(overwrite: false, note: "Retrying — failed before the interruption"),
          "rules: a failed file is retried under the normal conflict policy")

    (outcome, _) = await decide(.failed(checksum: "h1", message: "mismatch")) {
        $0.files = [dst.path: ("h1", 10), src.path: ("h1", 10)]
    }
    check(isKeep(outcome, .done), "rules: a failed read-back that now matches is done")

    (outcome, _) = await decide(.skipped(message: "Already exists")) { $0.files = [src.path: ("h1", 10)] }
    check(isKeep(outcome, .skipped), "rules: a skipped file stays skipped")

    // Same-volume moves leave no checksum.
    (outcome, _) = await decide(.completed(status: .doneNoVerify, checksum: nil, message: "Moved"), mode: .move) {
        $0.files = [dst.path: ("x", 10)]
    }
    check(isKeep(outcome, .doneNoVerify), "rules: a renamed file still at the destination is kept")
    (outcome, _) = await decide(nil, mode: .move) { $0.files = [dst.path: ("x", 10)] }
    check(isKeep(outcome, .doneNoVerify), "rules: a move with no record whose source is gone and copy present is kept")
    (outcome, _) = await decide(nil, mode: .copy) { $0.files = [dst.path: ("x", 10)] }
    check(outcome == .redo(overwrite: false, note: nil), "rules: a copy with no record runs as new")

    // Verify mode carries over only a verdict that still holds.
    (outcome, _) = await decide(done, mode: .verify) { $0.files = [dst.path: ("h1", 10), src.path: ("h1", 10)] }
    check(isKeep(outcome, .done), "rules: verify mode keeps a match that still reads back")
    (outcome, _) = await decide(done, mode: .verify) { $0.files = [dst.path: ("other", 10), src.path: ("h1", 10)] }
    check(outcome == .redo(overwrite: false, note: "Checking again"), "rules: verify mode checks a changed file again")

    // Symlinks.
    (outcome, _) = await decide(.completed(status: .doneNoVerify, checksum: nil, message: "Symlink copied"),
                                symlink: true) { $0.symlinks = [dst.path, src.path] }
    check(isKeep(outcome, .doneNoVerify), "rules: a copied symlink still in place is kept")
}

// MARK: - Preflight

@MainActor
private func resumePreflightTests() {
    print("== Resume: checks before resuming ==")
    func record(mode: TransferMode = .copy, stages: [JobRecord.Stage],
                sourceVolume: String? = "S", destinationVolume: String? = "D",
                sourceRoot: String = "/Volumes/Src/photos", destination: String = "/Volumes/Dst/out") -> JobRecord {
        let items = stages.enumerated().map { index, stage in
            JobRecord.Item(id: UUID(), source: "\(sourceRoot)/f\(index)", relativePath: "photos/f\(index)",
                           size: 1, isSymlink: false, stage: stage)
        }
        return JobRecord(id: UUID(), number: 1, name: "x", mode: mode.rawValue, algorithm: "SHA-256",
                         verification: "perFile", metadataPolicy: "native", createdViaAPI: false,
                         destination: destination, destinationVolume: destinationVolume,
                         sources: [.init(path: sourceRoot, volume: sourceVolume)],
                         directories: ["photos"], directorySources: [], totalBytes: 2, startedAt: nil,
                         items: items)
    }
    func probe(_ existing: Set<String>, dirs: Set<String> = ["/Volumes/Dst/out", "/Volumes/Src/photos"],
               unwritable: Set<String> = [], volumes: [String: String] = [:]) -> ResumePreflight.Probe {
        ResumePreflight.Probe(exists: { existing.contains($0) }, isDirectory: { dirs.contains($0) },
                              isWritable: { !unwritable.contains($0) }, volumeID: { volumes[$0] })
    }
    let everything: Set<String> = ["/Volumes/Dst/out", "/Volumes/Src/photos", "/Volumes/Src/photos/f0",
                                   "/Volumes/Src/photos/f1"]
    let volumes = ["/Volumes/Dst/out": "D", "/Volumes/Src/photos": "S"]

    var report = ResumePreflight.check(record(stages: [.done, .pending]), probe: probe(everything, volumes: volumes))
    check(!report.isBlocked && report.notes.isEmpty, "preflight: a job whose drives are all there may resume",
          detail: "\(report.problems)")

    report = ResumePreflight.check(record(stages: [.done, .pending]),
                                   probe: probe(everything.subtracting(["/Volumes/Dst/out"]), volumes: volumes))
    check(report.isBlocked && report.problems.first?.contains("connect the drive") == true,
          "preflight: a missing destination blocks the resume, saying what to do",
          detail: "\(report.problems)")

    report = ResumePreflight.check(record(stages: [.done, .pending]),
                                   probe: probe(everything, volumes: ["/Volumes/Dst/out": "OTHER", "/Volumes/Src/photos": "S"]))
    check(report.isBlocked, "preflight: a different drive at the destination's path blocks the resume")

    report = ResumePreflight.check(record(stages: [.done, .pending]),
                                   probe: probe(everything, unwritable: ["/Volumes/Dst/out"], volumes: volumes))
    check(report.isBlocked, "preflight: a read-only destination blocks the resume")

    report = ResumePreflight.check(record(stages: [.done, .pending]),
                                   probe: probe(["/Volumes/Dst/out"], volumes: volumes))
    check(report.isBlocked && report.problems.first?.contains("1 file still needs it") == true,
          "preflight: a missing source with work left blocks the resume, saying how much",
          detail: "\(report.problems)")

    report = ResumePreflight.check(record(stages: [.done, .landed]), probe: probe(["/Volumes/Dst/out"], volumes: volumes))
    check(!report.isBlocked, "preflight: a missing source that nothing still needs does not block")

    report = ResumePreflight.check(record(stages: [.pending, .pending]),
                                   probe: probe(everything.subtracting(["/Volumes/Src/photos/f1"]), volumes: volumes))
    check(!report.isBlocked && report.notes.count == 1,
          "preflight: one missing file is a note, not a blocker", detail: "\(report.notes)")

    report = ResumePreflight.check(record(stages: [.pending], sourceRoot: "/Volumes/Dst/out/photos"),
                                   probe: probe(["/Volumes/Dst/out", "/Volumes/Dst/out/photos"]))
    check(!report.isBlocked, "preflight: a destination beside its source is fine")
    report = ResumePreflight.check(record(stages: [.pending], sourceRoot: "/Volumes/Dst", destination: "/Volumes/Dst/out"),
                                   probe: probe(["/Volumes/Dst/out", "/Volumes/Dst"], dirs: ["/Volumes/Dst/out", "/Volumes/Dst"]))
    check(report.isBlocked, "preflight: a destination inside its source blocks the resume")

    // A same-volume move of a single file takes its source root with it.
    let single = JobRecord(id: UUID(), number: 1, name: "x", mode: TransferMode.move.rawValue, algorithm: "SHA-256",
                           verification: "perFile", metadataPolicy: "native", createdViaAPI: false,
                           destination: "/Volumes/Dst/out", destinationVolume: "D",
                           sources: [.init(path: "/Volumes/Dst/in/a.mov", volume: "D")],
                           directories: [], directorySources: [], totalBytes: 1, startedAt: nil,
                           items: [.init(id: UUID(), source: "/Volumes/Dst/in/a.mov", relativePath: "a.mov",
                                         size: 1, isSymlink: false)])
    report = ResumePreflight.check(single, probe: probe(["/Volumes/Dst/out", "/Volumes/Dst/out/a.mov"],
                                                        volumes: ["/Volumes/Dst/out": "D"]))
    check(!report.isBlocked && report.notes.count == 1,
          "preflight: a single file already moved on the same drive is not mistaken for a missing drive",
          detail: "\(report.problems)")
    report = ResumePreflight.check(single, probe: probe(["/Volumes/Dst/out"], volumes: ["/Volumes/Dst/out": "D"]))
    check(report.isBlocked, "preflight: …but one at neither end still blocks")

    // macOS spells one folder two ways: the folder the user added as /var/…, and the files a
    // listing finds in it as /private/var/…. Asking the disk can reconcile the two only while
    // the folder is there, and this check matters when it is not.
    var spelled = record(stages: [.done, .pending], sourceRoot: "/var/folders/T/photos")
    for index in spelled.items.indices {
        spelled.items[index].source = "/private/var/folders/T/photos/f\(index)"
    }
    report = ResumePreflight.check(spelled, probe: probe(["/Volumes/Dst/out"], volumes: volumes))
    check(report.isBlocked && report.problems.first?.contains("1 file still needs it") == true,
          "preflight: a missing source is found however macOS spells its path",
          detail: "\(report.problems)")
}

// MARK: - Engine: copy

@MainActor
private func resumeEngineCopyTests() async throws {
    print("== Resume: copy job ==")
    let s = try Scenario("copyjob", files: [("kept.bin", 300_000), ("corrupt.bin", 300_000), ("gone.bin", 200_000),
                                            ("landed.bin", 250_000), ("half.bin", 2_000_000), ("finished.bin", 150_000),
                                            ("waiting.txt", 5_000), ("retry.bin", 80_000), ("theirs.bin", 40_000),
                                            ("renamed.bin", 60_000), ("lured.bin", 20_000)])
    defer { s.cleanUp() }
    let sums = await s.copyAll()
    check(sums.count == 11, "copy resume: setup copied every file", detail: "\(sums.count)")

    var record = s.record(mode: .copy)
    rtSet(&record, s, "kept.bin", .done, checksum: sums["kept.bin"], message: "SHA-256 verified")
    rtSet(&record, s, "corrupt.bin", .done, checksum: sums["corrupt.bin"], message: "SHA-256 verified")
    rtSet(&record, s, "gone.bin", .done, checksum: sums["gone.bin"], message: "SHA-256 verified")
    rtSet(&record, s, "landed.bin", .landed, checksum: sums["landed.bin"])
    rtSet(&record, s, "half.bin", .started)
    rtSet(&record, s, "finished.bin", .started)
    rtSet(&record, s, "retry.bin", .failed, message: "Permission denied")
    rtSet(&record, s, "renamed.bin", .done, checksum: sums["renamed.bin"], message: "SHA-256 verified",
          destinationName: "renamed 2.bin")
    rtSet(&record, s, "lured.bin", .started)
    // waiting.txt and theirs.bin stay pending.

    // The disk as the interruption left it.
    try rtCorrupt(s.dst("corrupt.bin"))
    try rtFM.removeItem(at: s.dst("gone.bin"))
    try rtFM.removeItem(at: s.dst("half.bin"))
    try rtBytes(700_000, seed: 99).write(to: s.partial("half.bin"))       // half-written partial
    try rtBytes(10, seed: 98).write(to: s.partial("kept.bin"))            // stray partial beside a good copy
    try rtFM.removeItem(at: s.dst("waiting.txt"))
    try rtFM.removeItem(at: s.dst("retry.bin"))
    try Data("someone else's file".utf8).write(to: s.dst("theirs.bin"))  // not this job's
    try rtFM.moveItem(at: s.dst("renamed.bin"), to: s.dst("renamed 2.bin"))
    try Data("the original at the plain name".utf8).write(to: s.dst("renamed.bin"))
    try rtFM.removeItem(at: s.dst("lured.bin"))
    let victim = s.root.appendingPathComponent("victim.txt")
    try Data("must survive".utf8).write(to: victim)
    try rtFM.createSymbolicLink(at: s.partial("lured.bin"), withDestinationURL: victim)   // partial is a symlink

    let untouched = ["kept.bin", "landed.bin", "finished.bin"].map { ($0, rtInode(s.dst($0))) }
    let renamedInode = rtInode(s.dst("renamed 2.bin"))

    guard let loaded = rtRoundTrip(record, in: s.root.appendingPathComponent("store")) else {
        check(false, "copy resume: the record survives a save and reload"); return
    }
    let summary = ResumePreflight.check(loaded)
    check(!summary.isBlocked, "copy resume: preflight passes", detail: "\(summary.problems)")
    check(loaded.resumeSummary.toRecheck == 4 && loaded.resumeSummary.unverified == 1
            && loaded.resumeSummary.interrupted == 3 && loaded.resumeSummary.notStarted == 2
            && loaded.resumeSummary.failed == 1,
          "copy resume: the summary counts what will be rechecked and retried",
          detail: "\(loaded.resumeSummary)")

    let delegate = ResumeDelegate()
    delegate.resolution = ConflictResolution(choice: .skip, applyToAll: false)
    let result = await rtResume(loaded, s, delegate: delegate)

    check(result.failed == 0 && result.fatalError == nil && !result.cancelled,
          "copy resume: completes without failures", detail: "\(result.failed) failed, \(result.fatalError ?? "")")
    check(delegate.sawRechecking, "copy resume: progress reports the recheck phase")
    check(!delegate.sawVerifyingWhileRechecking, "copy resume: the recheck is not reported as the verification phase")
    for (name, inode) in untouched {
        check(inode != nil && rtInode(s.dst(name)) == inode && rtSame(s.src(name), s.dst(name)),
              "copy resume: \(name) was rechecked and kept, not copied again")
        check(rtItem(delegate, s, name)?.status == .done, "copy resume: \(name) ends verified",
              detail: "\(String(describing: rtItem(delegate, s, name)?.status)) \(rtItem(delegate, s, name)?.message ?? "")")
    }
    check(rtItem(delegate, s, "kept.bin")?.message?.contains("rechecked") == true,
          "copy resume: a kept file says it was rechecked", detail: rtItem(delegate, s, "kept.bin")?.message ?? "")
    for name in ["corrupt.bin", "gone.bin", "half.bin", "waiting.txt", "retry.bin", "lured.bin"] {
        check(rtSame(s.src(name), s.dst(name)) && rtItem(delegate, s, name)?.status == .done,
              "copy resume: \(name) was copied again and verified",
              detail: "\(String(describing: rtItem(delegate, s, name)?.status)) \(rtItem(delegate, s, name)?.message ?? "")")
    }
    check(rtPartials(in: s.destination).isEmpty, "copy resume: no partial file is left behind",
          detail: "\(rtPartials(in: s.destination))")
    check((try? String(contentsOf: victim, encoding: .utf8)) == "must survive",
          "copy resume: a partial that is a symlink is removed, not followed")
    check(delegate.conflicts == ["copyjob/theirs.bin"],
          "copy resume: only the file that is not this job's raises a conflict", detail: "\(delegate.conflicts)")
    check((try? String(contentsOf: s.dst("theirs.bin"), encoding: .utf8)) == "someone else's file"
            && rtItem(delegate, s, "theirs.bin")?.status == .skipped,
          "copy resume: the conflict policy still decides for files that are not this job's")
    check(rtInode(s.dst("renamed 2.bin")) == renamedInode && rtItem(delegate, s, "renamed.bin")?.status == .done,
          "copy resume: a Keep Both copy is rechecked under the name it was given")
    check((try? String(contentsOf: s.dst("renamed.bin"), encoding: .utf8)) == "the original at the plain name",
          "copy resume: …and the file at the plain name is left alone")
}

// MARK: - Engine: cross-volume move

@MainActor
private func resumeEngineMoveTests() async throws {
    print("== Resume: move job across volumes ==")
    let names = ["clean.bin", "edited.bin", "srcgone.bin", "badcopy.bin", "lost.bin", "todo.bin", "finished.bin", "ruined.bin"]
    let s = try Scenario("movejob", files: names.map { ($0, 120_000) })
    defer { s.cleanUp() }
    var originals: [String: Data] = [:]
    for name in names { originals[name] = try Data(contentsOf: s.src(name)) }
    let sums = await s.copyAll()

    var record = s.record(mode: .move)
    for name in ["clean.bin", "edited.bin", "srcgone.bin", "badcopy.bin", "lost.bin"] {
        rtSet(&record, s, name, .landed, checksum: sums[name])
    }
    rtSet(&record, s, "finished.bin", .done, checksum: sums["finished.bin"], message: "SHA-256 verified")
    rtSet(&record, s, "ruined.bin", .done, checksum: sums["ruined.bin"], message: "SHA-256 verified")

    // Sources and copies as the interruption — and the user — left them.
    let edited = rtBytes(120_000, seed: 4242)
    try edited.write(to: s.src("edited.bin"))                      // changed after being copied
    try rtFM.removeItem(at: s.src("srcgone.bin"))
    try rtCorrupt(s.dst("badcopy.bin"))
    try rtCorrupt(s.dst("lost.bin")); try rtFM.removeItem(at: s.src("lost.bin"))
    try rtFM.removeItem(at: s.dst("todo.bin"))
    try rtFM.removeItem(at: s.src("finished.bin"))
    try rtCorrupt(s.dst("ruined.bin")); try rtFM.removeItem(at: s.src("ruined.bin"))

    // A cancelled resume deletes nothing.
    let cancelled = TransferEngine(forceCrossVolume: true, capacityProvider: { _ in nil })
    cancelled.cancel()
    let early = await rtResume(record, s, engine: cancelled)
    check(early.cancelled && rtExists(s.src("clean.bin")) && rtExists(s.src("edited.bin")),
          "move resume: a resume cancelled before it starts deletes no source")

    let delegate = ResumeDelegate()
    let result = await rtResume(record, s, crossVolume: true, delegate: delegate)
    func status(_ name: String) -> ItemStatus? { rtItem(delegate, s, name)?.status }
    func message(_ name: String) -> String { rtItem(delegate, s, name)?.message ?? "" }

    check(status("clean.bin") == .done && !rtExists(s.src("clean.bin"))
            && (try? Data(contentsOf: s.dst("clean.bin"))) == originals["clean.bin"],
          "move resume: a verified copy whose source is unchanged finishes the move",
          detail: "\(String(describing: status("clean.bin"))) \(message("clean.bin"))")
    check(status("edited.bin") == .done && !rtExists(s.src("edited.bin"))
            && (try? Data(contentsOf: s.dst("edited.bin"))) == edited,
          "move resume: a source edited after its copy is copied again before it is deleted",
          detail: "\(String(describing: status("edited.bin"))) \(message("edited.bin"))")
    check(status("srcgone.bin") == .done && (try? Data(contentsOf: s.dst("srcgone.bin"))) == originals["srcgone.bin"],
          "move resume: a verified copy whose source is already gone is done")
    check(status("badcopy.bin") == .done && !rtExists(s.src("badcopy.bin"))
            && (try? Data(contentsOf: s.dst("badcopy.bin"))) == originals["badcopy.bin"],
          "move resume: a bad copy is replaced and verified before its source goes",
          detail: "\(String(describing: status("badcopy.bin"))) \(message("badcopy.bin"))")
    check(status("lost.bin") == .failed && rtExists(s.dst("lost.bin")),
          "move resume: a bad copy with no source left fails, and the copy is not deleted", detail: message("lost.bin"))
    check(status("todo.bin") == .done && !rtExists(s.src("todo.bin"))
            && (try? Data(contentsOf: s.dst("todo.bin"))) == originals["todo.bin"],
          "move resume: a file not yet started is moved")
    check(status("finished.bin") == .done, "move resume: a finished move is rechecked and kept")
    check(status("ruined.bin") == .failed, "move resume: a finished move whose copy went bad is reported failed",
          detail: message("ruined.bin"))
    check(result.failed == 2, "move resume: exactly the two unrecoverable files fail", detail: "\(result.failed)")
    check(rtPartials(in: s.destination).isEmpty, "move resume: no partial file is left behind")
}

// MARK: - Engine: same-volume move

@MainActor
private func resumeEngineSameVolumeMoveTests() async throws {
    print("== Resume: move job on one volume ==")
    let names = ["renamed.bin", "unrecorded.bin", "todo.bin", "vanished.bin"]
    let s = try Scenario("samevol", files: names.map { ($0, 10_000) })
    defer { s.cleanUp() }
    // Put the first two where a same-volume move would have: renamed into place.
    try rtFM.createDirectory(at: s.destination.appendingPathComponent("samevol"), withIntermediateDirectories: true)
    try rtFM.moveItem(at: s.src("renamed.bin"), to: s.dst("renamed.bin"))
    try rtFM.moveItem(at: s.src("unrecorded.bin"), to: s.dst("unrecorded.bin"))
    try rtFM.removeItem(at: s.src("vanished.bin"))

    var record = s.record(mode: .move)
    rtSet(&record, s, "renamed.bin", .doneNoVerify, message: "Moved on same volume (rename, no data rewritten)")
    rtSet(&record, s, "vanished.bin", .doneNoVerify, message: "Moved on same volume (rename, no data rewritten)")
    let todoBytes = try Data(contentsOf: s.src("todo.bin"))

    let delegate = ResumeDelegate()
    _ = await rtResume(record, s, delegate: delegate)
    check(rtItem(delegate, s, "renamed.bin")?.status == .doneNoVerify
            && rtItem(delegate, s, "renamed.bin")?.message?.contains("still at the destination") == true,
          "same-volume resume: a renamed file is confirmed present (there is no checksum to recheck)",
          detail: rtItem(delegate, s, "renamed.bin")?.message ?? "")
    check(rtItem(delegate, s, "unrecorded.bin")?.status == .doneNoVerify && rtExists(s.dst("unrecorded.bin"))
            && delegate.conflicts.isEmpty,
          "same-volume resume: a rename the record missed is kept, not raised as a conflict")
    check(rtItem(delegate, s, "todo.bin")?.status != .failed && !rtExists(s.src("todo.bin"))
            && (try? Data(contentsOf: s.dst("todo.bin"))) == todoBytes,
          "same-volume resume: the rest is moved")
    check(rtItem(delegate, s, "vanished.bin")?.status == .failed,
          "same-volume resume: a moved file gone from both ends is reported failed")
}

// MARK: - Engine: verify mode

@MainActor
private func resumeEngineVerifyModeTests() async throws {
    print("== Resume: verify job ==")
    let s = try Scenario("verifyjob", files: [("same.bin", 90_000), ("changed.bin", 90_000), ("todo.bin", 90_000),
                                              ("fixed.bin", 90_000)])
    defer { s.cleanUp() }
    let sums = await s.copyAll()
    var record = s.record(mode: .verify)
    rtSet(&record, s, "same.bin", .done, checksum: sums["same.bin"], message: "SHA-256 match")
    rtSet(&record, s, "changed.bin", .done, checksum: sums["changed.bin"], message: "SHA-256 match")
    rtSet(&record, s, "fixed.bin", .failed, message: "Checksum mismatch")
    try rtCorrupt(s.dst("changed.bin"))
    let inode = rtInode(s.dst("same.bin"))

    let delegate = ResumeDelegate()
    let result = await rtResume(record, s, delegate: delegate)
    check(rtItem(delegate, s, "same.bin")?.status == .done
            && rtItem(delegate, s, "same.bin")?.message?.contains("rechecked") == true,
          "verify resume: a match that still reads back is kept")
    check(rtItem(delegate, s, "changed.bin")?.status == .failed,
          "verify resume: a file changed since it matched is checked again and fails")
    check(rtItem(delegate, s, "todo.bin")?.status == .done && rtItem(delegate, s, "fixed.bin")?.status == .done,
          "verify resume: the rest is verified")
    check(rtInode(s.dst("same.bin")) == inode && result.failed == 1, "verify resume: verify mode writes nothing")
}

// MARK: - Engine: end-of-job verification

@MainActor
private func resumeEngineAfterAllTests() async throws {
    print("== Resume: copy with end-of-job verification ==")
    let s = try Scenario("afterall", files: [("landed.bin", 70_000), ("todo.bin", 70_000), ("spoiled.bin", 70_000)])
    defer { s.cleanUp() }
    let sums = await s.copyAll()
    var record = s.record(mode: .copy, verification: .afterAll)
    rtSet(&record, s, "landed.bin", .landed, checksum: sums["landed.bin"])
    rtSet(&record, s, "spoiled.bin", .done, checksum: sums["spoiled.bin"], message: "SHA-256 verified")
    try rtFM.removeItem(at: s.dst("todo.bin"))
    try rtCorrupt(s.dst("spoiled.bin"))

    let delegate = ResumeDelegate()
    let result = await rtResume(record, s, delegate: delegate)
    check(result.failed == 0 && ["landed.bin", "todo.bin", "spoiled.bin"].allSatisfy {
        rtItem(delegate, s, $0)?.status == .done && rtSame(s.src($0), s.dst($0))
    }, "after-all resume: copied-but-unverified files are verified, the rest copied and verified at the end",
          detail: ["landed.bin", "todo.bin", "spoiled.bin"].map { "\($0): \(String(describing: rtItem(delegate, s, $0)?.status))" }.joined(separator: ", "))
}

// MARK: - Engine: cancelling a resume

@MainActor
private func resumeEngineCancelTests() async throws {
    print("== Resume: cancelling ==")
    let s = try Scenario("cancelresume", files: [("a.bin", 50_000), ("b.bin", 50_000)])
    defer { s.cleanUp() }
    let sums = await s.copyAll()
    var record = s.record(mode: .copy)
    rtSet(&record, s, "a.bin", .done, checksum: sums["a.bin"], message: "SHA-256 verified")
    try rtBytes(10, seed: 5).write(to: s.partial("b.bin"))
    let engine = TransferEngine(capacityProvider: { _ in nil })
    engine.cancel()
    let delegate = ResumeDelegate()
    let result = await rtResume(record, s, engine: engine, delegate: delegate)
    check(result.cancelled && delegate.items.count == 2
            && delegate.items.values.allSatisfy { $0.status == .skipped && $0.message == "Cancelled" },
          "cancel: a cancelled resume marks every file cancelled",
          detail: delegate.items.values.map { "\($0.status) \($0.message ?? "")" }.joined(separator: ", "))
}

// MARK: - Relaunch, end to end

@MainActor
private func resumeRelaunchTests() async throws {
    print("== Resume: interrupted run, relaunch, resume ==")
    try await relaunchScenario(overlapped: false)
    // A Mac copying to an SSD reads each file back while the next one copies (see
    // `TransferEngine.overlapVerification`), so the run stops with the file before it still
    // being read back.
    try await relaunchScenario(overlapped: true)
}

@MainActor
private func relaunchScenario(overlapped: Bool) async throws {
    let label = overlapped ? "relaunch, read-back overlapped" : "relaunch"
    let names = (0..<10).map { String(format: "f%02d.bin", $0) }
    let s = try Scenario(overlapped ? "relaunchpipe" : "relaunch", files: names.map { ($0, 64_000) })
    defer { s.cleanUp() }
    // A file already at the destination makes the run stop at a known point: the conflict
    // prompt, which only appears once everything before it has been delivered and recorded.
    try rtFM.createDirectory(at: s.destination.appendingPathComponent(s.folder), withIntermediateDirectories: true)
    let blocker = s.plan.items[6].relativePath
    let blockerName = (blocker as NSString).lastPathComponent
    try Data("already here".utf8).write(to: s.dst(blockerName))

    let storeFolder = s.root.appendingPathComponent("store")
    let store = JobStore(directory: storeFolder)
    let record = s.record(mode: .copy)
    let recorder = JobRecorder(record: record, store: store)
    let engine = TransferEngine(capacityProvider: { _ in nil }, overlapVerification: overlapped)
    let first = ResumeDelegate()
    first.recorder = recorder
    first.onConflict = {
        // The app dies here: nothing after this moment reaches the store.
        recorder.freeze()
        engine.cancel()
    }
    _ = await engine.run(plan: s.plan, mode: .copy, algorithm: .sha256, destinationRoot: s.destination,
                         verification: .perFile, delegate: first)
    store.flush()

    // Relaunch: a new store finds the job where the run left it.
    let relaunched = JobStore(directory: storeFolder)
    let loaded = relaunched.load()
    check(loaded.jobs.count == 1 && loaded.unreadable.isEmpty, "\(label): the interrupted job is found again")
    guard let saved = loaded.jobs.first?.record else { return }
    let doneBefore = saved.items.indices.filter { saved.items[$0].stage == .done }
    // Overlapped, the file just before the conflict has landed but is still being read back.
    let finished = overlapped ? 5 : 6
    check(doneBefore == Array(0..<finished),
          "\(label): every file finished before the interruption is recorded as done",
          detail: "\(doneBefore)")
    if overlapped {
        check(saved.items[5].stage == .landed && saved.items[5].checksum != nil,
              "\(label): the file still being read back is recorded as landed, with its checksum",
              detail: "\(saved.items[5].stage)")
    }
    check(saved.items[6...].allSatisfy { $0.stage == .pending },
          "\(label): nothing after the interruption is recorded — not even its cancellation")
    let inodes = (0..<6).map { rtInode(s.destination.appendingPathComponent(s.plan.items[$0].relativePath)) }

    let resumedRecorder = JobRecorder(record: saved, store: relaunched)
    let second = ResumeDelegate()
    second.recorder = resumedRecorder
    second.resolution = ConflictResolution(choice: .skip, applyToAll: false)
    let result = await TransferEngine(capacityProvider: { _ in nil }, overlapVerification: overlapped)
        .run(plan: saved.resumePlan(), mode: .copy, algorithm: .sha256, destinationRoot: s.destination,
             verification: .perFile, delegate: second)
    check(result.failed == 0 && !result.cancelled, "\(label): the resumed job completes")
    check((0..<6).allSatisfy { rtInode(s.destination.appendingPathComponent(s.plan.items[$0].relativePath)) == inodes[$0] },
          "\(label): files that landed before the interruption are not copied again")
    check(second.conflicts == [blocker] && (try? String(contentsOf: s.dst(blockerName), encoding: .utf8)) == "already here",
          "\(label): the conflict the run stopped at is asked again, and answered by the policy")
    check(s.plan.items.indices.filter { $0 != 6 }.allSatisfy {
        let name = (s.plan.items[$0].relativePath as NSString).lastPathComponent
        return rtSame(s.src(name), s.dst(name))
    }, "\(label): every other file is at the destination, intact")

    // The job finished, so the app forgets it.
    resumedRecorder.discard()
    relaunched.flush()
    check(JobStore(directory: storeFolder).load().jobs.isEmpty, "\(label): a finished job's record is removed")
}

// MARK: - A drive unplugged mid-job

/// The bytes `Scenario` wrote for each file, by name, to compare against once a move has
/// deleted the sources.
private func rtOriginals(_ files: [(String, Int)]) -> [String: Data] {
    var originals: [String: Data] = [:]
    for (offset, file) in files.enumerated() {
        originals[file.0] = rtBytes(file.1, seed: UInt32(offset + 1) &* 7919)
    }
    return originals
}

/// Runs `plan` to the point where it stops, recording into a store the way the app does, and
/// returns the summary with the record as a relaunch would load it.
private func rtRunRecorded(_ s: Scenario, plan: TransferPlan, record: JobRecord, engine: TransferEngine,
                           delegate: ResumeDelegate, store folder: URL) async -> (TransferSummary, JobRecord?) {
    let store = JobStore(directory: folder)
    let recorder = JobRecorder(record: record, store: store)
    delegate.recorder = recorder
    let mode = TransferMode(rawValue: record.mode)!
    let summary = await engine.run(plan: plan, mode: mode, algorithm: .sha256, destinationRoot: s.destination,
                                   verification: VerificationPolicy(rawValue: record.verification)!,
                                   delegate: delegate)
    recorder.snapshot()
    store.flush()
    return (summary, JobStore(directory: folder).load().jobs.first { $0.record.id == record.id }?.record)
}

/// Unplugging is simulated by renaming a folder away at a known point (a conflict prompt, or the
/// start of the end-of-job pass), and plugging back in by renaming it back: to the engine, a
/// drive that has gone is a folder it needs that is no longer there.
@MainActor
private func driveLossTests() async throws {
    print("== Drive unplugged mid-job ==")

    // ── The destination drive goes mid-copy ──────────────────────────────
    do {
        let files = (0..<8).map { (String(format: "d%02d.bin", $0), 64_000) }
        let s = try Scenario("unplugdst", files: files)
        defer { s.cleanUp() }
        let blocker = (s.plan.items[5].relativePath as NSString).lastPathComponent
        try rtFM.createDirectory(at: s.destination.appendingPathComponent("unplugdst"), withIntermediateDirectories: true)
        try Data("already here".utf8).write(to: s.dst(blocker))
        let unplugged = s.root.appendingPathComponent("dst-unplugged")

        let delegate = ResumeDelegate()
        delegate.resolution = ConflictResolution(choice: .overwrite, applyToAll: false)
        delegate.onConflict = { try? rtFM.moveItem(at: s.destination, to: unplugged) }
        let engine = TransferEngine(capacityProvider: { _ in nil }, overlapVerification: false)
        let (result, saved) = await rtRunRecorded(s, plan: s.plan, record: s.record(mode: .copy), engine: engine,
                                                  delegate: delegate, store: s.root.appendingPathComponent("store"))
        check(result.driveLost?.contains("destination folder") == true && !result.cancelled,
              "unplugged destination: the run stops and says the destination is gone",
              detail: result.driveLost ?? "nil")
        check(result.failed == 0 && delegate.items.values.allSatisfy { $0.status != .failed },
              "unplugged destination: no file is marked failed for it",
              detail: delegate.items.values.map { "\($0.relativePath): \($0.status)" }.joined(separator: ", "))
        check(delegate.items[5]?.status == .pending && delegate.items[6] == nil && delegate.items[7] == nil,
              "unplugged destination: the file it was on is left waiting, and nothing after it is touched")
        guard let saved else { check(false, "unplugged destination: the job's record is kept"); return }
        check(saved.items[0..<5].allSatisfy { $0.stage == .done } && saved.items[5].stage == .started
                && saved.items[6...].allSatisfy { $0.stage == .pending },
              "unplugged destination: the record holds what finished, and the file cut off as started",
              detail: saved.items.map { "\($0.stage)" }.joined(separator: ","))
        check(ResumePreflight.check(saved).isBlocked, "unplugged destination: Resume is refused while it is gone")

        try rtFM.moveItem(at: unplugged, to: s.destination)
        check(!ResumePreflight.check(saved).isBlocked, "unplugged destination: Resume is allowed once it is back")
        let inodes = (0..<5).map { rtInode(s.destination.appendingPathComponent(s.plan.items[$0].relativePath)) }
        let second = ResumeDelegate()
        let resumed = await rtResume(saved, s, delegate: second)
        check(resumed.failed == 0 && resumed.driveLost == nil && second.conflicts.isEmpty,
              "unplugged destination: the resume completes, without asking again about the file it chose to overwrite",
              detail: "failed \(resumed.failed), conflicts \(second.conflicts)")
        check((0..<5).allSatisfy { rtInode(s.destination.appendingPathComponent(s.plan.items[$0].relativePath)) == inodes[$0] },
              "unplugged destination: files finished before it went are not copied again")
        check(files.allSatisfy { rtSame(s.src($0.0), s.dst($0.0)) } && rtPartials(in: s.destination.appendingPathComponent("unplugdst")).isEmpty,
              "unplugged destination: every file ends up at the destination, intact, with no partials")
    }

    // ── The source drive goes mid-move ───────────────────────────────────
    do {
        let files = (0..<6).map { (String(format: "m%02d.bin", $0), 48_000) }
        let originals = rtOriginals(files)
        let s = try Scenario("unplugsrc", files: files)
        defer { s.cleanUp() }
        let blocker = (s.plan.items[3].relativePath as NSString).lastPathComponent
        try rtFM.createDirectory(at: s.destination.appendingPathComponent("unplugsrc"), withIntermediateDirectories: true)
        try Data("already here".utf8).write(to: s.dst(blocker))
        let unplugged = s.root.appendingPathComponent("src-unplugged")

        let delegate = ResumeDelegate()
        delegate.resolution = ConflictResolution(choice: .overwrite, applyToAll: false)
        delegate.onConflict = { try? rtFM.moveItem(at: s.source, to: unplugged) }
        let engine = TransferEngine(forceCrossVolume: true, capacityProvider: { _ in nil }, overlapVerification: false)
        let (result, saved) = await rtRunRecorded(s, plan: s.plan, record: s.record(mode: .move), engine: engine,
                                                  delegate: delegate, store: s.root.appendingPathComponent("store"))
        check(result.driveLost?.contains("source folder") == true && result.failed == 0,
              "unplugged source: the move stops and says the source is gone", detail: result.driveLost ?? "nil")
        check(rtFM.fileExists(atPath: unplugged.appendingPathComponent(blocker).path)
                && (4..<6).allSatisfy { rtFM.fileExists(atPath: unplugged.appendingPathComponent(files[$0].0).path) },
              "unplugged source: no source is deleted for a file that did not finish")
        check(rtFM.fileExists(atPath: s.dst(blocker).path)
                && (try? String(contentsOf: s.dst(blocker), encoding: .utf8)) == "already here",
              "unplugged source: the file it was overwriting is left as it was")
        guard let saved else { check(false, "unplugged source: the job's record is kept"); return }
        check(ResumePreflight.check(saved).isBlocked, "unplugged source: Resume is refused while it is gone")

        try rtFM.moveItem(at: unplugged, to: s.source)
        let resumed = await rtResume(saved, s, crossVolume: true)
        check(resumed.failed == 0 && resumed.driveLost == nil, "unplugged source: the resumed move completes",
              detail: "failed \(resumed.failed)")
        check(files.allSatisfy { (try? Data(contentsOf: s.dst($0.0))) == originals[$0.0] }
                && files.allSatisfy { !rtFM.fileExists(atPath: s.src($0.0).path) },
              "unplugged source: every file is moved, intact")
    }

    // ── A read-back running alongside the next copy ──────────────────────
    do {
        // A pipelined move deletes each source when its read-back is collected, which is after
        // the next file's copy. Unplugging the source in between leaves that deletion to fail
        // on a drive that has gone; the file's copy is good, and only its source is owed.
        let files = (0..<6).map { (String(format: "p%02d.bin", $0), 96_000) }
        let originals = rtOriginals(files)
        let s = try Scenario("unplugpipe", files: files)
        defer { s.cleanUp() }
        let blocker = (s.plan.items[4].relativePath as NSString).lastPathComponent
        let previous = (s.plan.items[3].relativePath as NSString).lastPathComponent
        try rtFM.createDirectory(at: s.destination.appendingPathComponent("unplugpipe"), withIntermediateDirectories: true)
        try Data("already here".utf8).write(to: s.dst(blocker))
        let unplugged = s.root.appendingPathComponent("src-unplugged")

        let delegate = ResumeDelegate()
        delegate.resolution = ConflictResolution(choice: .overwrite, applyToAll: false)
        delegate.onConflict = { try? rtFM.moveItem(at: s.source, to: unplugged) }
        let engine = TransferEngine(forceCrossVolume: true, capacityProvider: { _ in nil }, overlapVerification: true)
        let (result, saved) = await rtRunRecorded(s, plan: s.plan, record: s.record(mode: .move), engine: engine,
                                                  delegate: delegate, store: s.root.appendingPathComponent("store"))
        check(result.driveLost != nil && result.failed == 0 && delegate.items.values.allSatisfy { $0.status != .failed },
              "pipelined: a source deletion cut off by the unplug does not fail its file",
              detail: delegate.items.values.map { "\($0.relativePath): \($0.status)" }.joined(separator: ", "))
        check(delegate.items[3]?.status == .copied && saved?.items[3].stage == .landed
                && rtFM.fileExists(atPath: unplugged.appendingPathComponent(previous).path),
              "pipelined: that file is recorded as landed, its source kept, for the resume to finish",
              detail: "\(String(describing: delegate.items[3]?.status)) \(String(describing: saved?.items[3].stage))")
        try rtFM.moveItem(at: unplugged, to: s.source)
        if let saved {
            let resumed = await rtResume(saved, s, crossVolume: true)
            check(resumed.failed == 0
                    && files.allSatisfy { (try? Data(contentsOf: s.dst($0.0))) == originals[$0.0] }
                    && files.allSatisfy { !rtFM.fileExists(atPath: s.src($0.0).path) },
                  "pipelined: the resume completes the move, deleting the source it still owed")
        }
    }

    // ── A folder whose files are spelled through another path ────────────
    do {
        // A folder listing on macOS spells the files in /var/… as /private/var/…, unlike the
        // folder the user added. Here a link stands in for /var: the plan lists the folder by
        // its own path and its files through the link, and unplugging must still be seen.
        let files = (0..<4).map { (String(format: "a%02d.bin", $0), 32_000) }
        let s = try Scenario("unplugalias", files: files)
        defer { s.cleanUp() }
        let alias = s.root.appendingPathComponent("alias")
        try rtFM.createSymbolicLink(at: alias, withDestinationURL: s.source.deletingLastPathComponent())
        var plan = s.plan
        plan.items = plan.items.map {
            FileItem(id: $0.id, sourceURL: alias.appendingPathComponent($0.relativePath),
                     relativePath: $0.relativePath, size: $0.size, isSymlink: $0.isSymlink)
        }
        let blocker = (plan.items[2].relativePath as NSString).lastPathComponent
        try rtFM.createDirectory(at: s.destination.appendingPathComponent("unplugalias"), withIntermediateDirectories: true)
        try Data("already here".utf8).write(to: s.dst(blocker))
        let unplugged = s.root.appendingPathComponent("src-unplugged")

        let delegate = ResumeDelegate()
        delegate.resolution = ConflictResolution(choice: .overwrite, applyToAll: false)
        delegate.onConflict = { try? rtFM.moveItem(at: s.source, to: unplugged) }
        let engine = TransferEngine(capacityProvider: { _ in nil }, overlapVerification: false)
        let result = await engine.run(plan: plan, mode: .copy, algorithm: .sha256, destinationRoot: s.destination,
                                      delegate: delegate)
        check(result.driveLost?.contains("source folder") == true && result.failed == 0,
              "a source spelled through another path is still seen to go",
              detail: "driveLost \(result.driveLost ?? "nil"), failed \(result.failed)")
    }

    // ── The drive goes during the end-of-job verification pass ───────────
    do {
        let files = (0..<4).map { (String(format: "v%02d.bin", $0), 80_000) }
        let s = try Scenario("unplugverify", files: files)
        defer { s.cleanUp() }
        let unplugged = s.root.appendingPathComponent("dst-unplugged")
        let delegate = ResumeDelegate()
        delegate.onVerificationPhase = { try? rtFM.moveItem(at: s.destination, to: unplugged) }
        let engine = TransferEngine(capacityProvider: { _ in nil })
        let record = s.record(mode: .copy, verification: .afterAll)
        let (result, saved) = await rtRunRecorded(s, plan: s.plan, record: record, engine: engine,
                                                  delegate: delegate, store: s.root.appendingPathComponent("store"))
        check(result.driveLost != nil && result.failed == 0
                && delegate.items.values.allSatisfy { $0.status == .copied },
              "end-of-job pass: copies awaiting verification stay copied, not failed",
              detail: delegate.items.values.map { "\($0.status)" }.joined(separator: ","))
        check(saved?.items.allSatisfy { $0.stage == .landed } == true,
              "end-of-job pass: the record holds every file as landed, to be verified on resume")
        try rtFM.moveItem(at: unplugged, to: s.destination)
        let inodes = s.plan.items.map { rtInode(s.destination.appendingPathComponent($0.relativePath)) }
        if let saved {
            let second = ResumeDelegate()
            let resumed = await rtResume(saved, s, delegate: second)
            check(resumed.failed == 0 && second.items.values.allSatisfy { $0.status == .done }
                    && s.plan.items.indices.allSatisfy {
                        rtInode(s.destination.appendingPathComponent(s.plan.items[$0].relativePath)) == inodes[$0]
                    },
                  "end-of-job pass: the resume verifies them in place, copying nothing again")
        }
    }

    // ── A missing file is still the file's problem ───────────────────────
    do {
        let files = (0..<5).map { (String(format: "n%02d.bin", $0), 20_000) }
        let s = try Scenario("notdrive", files: files)
        defer { s.cleanUp() }
        let blocker = (s.plan.items[2].relativePath as NSString).lastPathComponent
        let doomed = (s.plan.items[4].relativePath as NSString).lastPathComponent
        try rtFM.createDirectory(at: s.destination.appendingPathComponent("notdrive"), withIntermediateDirectories: true)
        try Data("already here".utf8).write(to: s.dst(blocker))
        let delegate = ResumeDelegate()
        delegate.resolution = ConflictResolution(choice: .overwrite, applyToAll: false)
        delegate.onConflict = { try? rtFM.removeItem(at: s.src(doomed)) }
        let result = await TransferEngine(capacityProvider: { _ in nil })
            .run(plan: s.plan, mode: .copy, algorithm: .sha256, destinationRoot: s.destination, delegate: delegate)
        check(result.driveLost == nil && result.failed == 1 && delegate.items[4]?.status == .failed
                && delegate.items.values.filter { $0.status == .done }.count == 4,
              "a single missing source file fails on its own; the job is not stopped for it",
              detail: "driveLost \(result.driveLost ?? "nil"), failed \(result.failed)")
    }

    // ── A folder already gone when the run starts is not a lost drive ────
    do {
        // A same-drive move took the whole source folder before the record caught up; the
        // preflight lets such a resume through. Stopping it as "unplugged" would stop every
        // resume of the job at the same place.
        let s = try Scenario("alreadygone", files: [("a.bin", 10_000), ("b.bin", 10_000)])
        defer { s.cleanUp() }
        _ = await s.copyAll()
        var record = s.record(mode: .move)
        rtSet(&record, s, "a.bin", .failed, message: "Permission denied")
        rtSet(&record, s, "b.bin", .started)
        try rtFM.removeItem(at: s.source)
        let result = await rtResume(record, s, crossVolume: true)
        check(result.driveLost == nil && result.failed == 1,
              "a source folder missing from the start is not taken for an unplugged drive",
              detail: "driveLost \(result.driveLost ?? "nil"), failed \(result.failed)")
    }
}
