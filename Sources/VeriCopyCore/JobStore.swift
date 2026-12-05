import Foundation

/// Saves running jobs to disk so they can be resumed after VeriCopy quits or the Mac restarts.
///
/// One folder per job, named for the job's id, under `~/Library/Application Support/VeriCopy/Jobs`:
///
/// - `job.json` — a snapshot: settings, plan, and every file's saved state. Written to a
///   temporary name, flushed, then renamed over the old one, so a crash mid-write leaves the
///   previous snapshot intact.
/// - `journal-<generation>.jsonl` — one line per file that reached a durable state since that
///   snapshot. Appending a line is a single `write(2)`, cheap enough to do as each file finishes;
///   rewriting a snapshot of tens of thousands of files that often would not be. Once the journal
///   grows as long as the plan, it is folded into a fresh snapshot (see `JobRecorder`).
///
/// A line cut short by a crash is skipped on load. So is a whole journal that does not belong to
/// the snapshot's generation. Either way the file it described falls back to an earlier saved
/// state, which a resume checks against the disk before trusting.
///
/// Nothing that cannot be read is ever rewritten or removed: a record from a newer version, or
/// one that is damaged, is reported and left exactly as it is. The store only ever writes into
/// the folder of a job it was given, and only deletes the files it names itself.
///
/// All writing happens in order on one private queue, off the main thread.
public final class JobStore: @unchecked Sendable {

    public struct Loaded: Sendable {
        public let record: JobRecord
        /// When the job's state was last written — roughly when it was interrupted.
        public let lastWritten: Date?
        /// Journal lines that could not be used (a line cut short by a crash, say).
        public let skippedJournalLines: Int
    }

    public struct Unreadable: Sendable, Equatable {
        public let folder: URL
        public let reason: String
    }

    public struct LoadResult: Sendable {
        public var jobs: [Loaded] = []
        public var unreadable: [Unreadable] = []
    }

    static let snapshotName = "job.json"
    static let temporaryName = "job.json.tmp"
    static let journalPrefix = "journal-"
    static let journalSuffix = ".jsonl"

    /// How often an open journal is flushed to the device. Appends between flushes survive the
    /// app crashing — they are in the kernel by then — but not the power going out.
    private static let syncInterval: TimeInterval = 5

    public let directory: URL
    private let queue = DispatchQueue(label: "com.vericopy.jobstore", qos: .utility)

    // Touched only on `queue`.
    private var journals: [UUID: OpenJournal] = [:]
    private var suspended = false
    private var removed = Set<UUID>()
    private var lastFailure: String?

    private struct OpenJournal {
        let generation: Int
        let handle: FileHandle
        var lastSync: Date
    }

    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Application Support/VeriCopy/Jobs`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VeriCopy", isDirectory: true)
            .appendingPathComponent("Jobs", isDirectory: true)
    }

    func folder(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func journalName(_ generation: Int) -> String {
        "\(journalPrefix)\(generation)\(journalSuffix)"
    }

    /// The last write that failed, if any. Saving is best effort: a failure never stops a copy,
    /// it only means that job could not be resumed.
    public var lastError: String? { queue.sync { lastFailure } }

    // MARK: - Writing

    /// Writes a snapshot, replacing the job's previous one, and starts the journal for its
    /// generation. Asynchronous; ordered with every other write.
    public func save(_ record: JobRecord) {
        queue.async { [self] in
            guard !suspended else { return }
            removed.remove(record.id)
            do {
                try writeSnapshot(record)
            } catch {
                lastFailure = "Could not save \(record.name): \(error.localizedDescription)"
            }
        }
    }

    /// Appends journal lines for a job's current generation. Lines for a job with no snapshot,
    /// or for an older generation, are dropped: a journal is only meaningful beside its snapshot.
    public func append(_ entries: [JournalEntry], jobID: UUID, generation: Int) {
        guard !entries.isEmpty else { return }
        queue.async { [self] in
            guard !suspended, !removed.contains(jobID) else { return }
            do {
                guard var journal = try openJournal(jobID: jobID, generation: generation) else { return }
                let encoder = JSONEncoder()
                var data = Data()
                for entry in entries {
                    data.append(try encoder.encode(entry))
                    data.append(0x0A)
                }
                try journal.handle.write(contentsOf: data)
                if Date().timeIntervalSince(journal.lastSync) >= Self.syncInterval {
                    try? journal.handle.synchronize()
                    journal.lastSync = Date()
                    journals[jobID] = journal
                }
            } catch {
                lastFailure = "Could not record progress: \(error.localizedDescription)"
            }
        }
    }

    /// Forgets a job: deletes the files the store wrote for it, then the folder if that left it
    /// empty. Anything else found in the folder is left where it is.
    public func remove(_ jobID: UUID) {
        queue.async { [self] in
            guard !suspended else { return }
            removed.insert(jobID)
            closeJournal(jobID)
            let folder = folder(for: jobID)
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names where Self.isStoreFile(name) {
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
            if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                try? fm.removeItem(at: folder)
            }
        }
    }

    /// Waits for every write so far to land, and pushes open journals to the device.
    public func flush() {
        queue.sync {
            for (id, journal) in journals {
                try? journal.handle.synchronize()
                journals[id]?.lastSync = Date()
            }
        }
    }

    /// Stops all further writing and deleting, for the rest of this process. Used when the app
    /// quits mid-job: the saved state at that moment is what the next launch should find, so
    /// nothing that happens as the job winds down — its cancellation included — may change it.
    public func suspend() {
        flush()
        queue.sync { suspended = true }
    }

    private static func isStoreFile(_ name: String) -> Bool {
        name == snapshotName || name == temporaryName
            || (name.hasPrefix(journalPrefix) && name.hasSuffix(journalSuffix))
    }

    private func writeSnapshot(_ record: JobRecord) throws {
        let fm = FileManager.default
        let folder = folder(for: record.id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)

        let temporary = folder.appendingPathComponent(Self.temporaryName)
        let final = folder.appendingPathComponent(Self.snapshotName)
        try? fm.removeItem(at: temporary)
        guard fm.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(at: temporary)
            throw error
        }
        guard rename(temporary.path, final.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: temporary)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        // The new snapshot is in place, so the old generation's journal is folded into it and can
        // go. Until this point a crash leaves the old snapshot and its journal, which is fine.
        closeJournal(record.id)
        let current = Self.journalName(record.generation)
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix(Self.journalPrefix) && name.hasSuffix(Self.journalSuffix) && name != current {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func openJournal(jobID: UUID, generation: Int) throws -> OpenJournal? {
        if let open = journals[jobID] {
            if open.generation == generation { return open }
            // An older generation's journal is stale once a newer snapshot exists.
            guard generation > open.generation else { return nil }
            closeJournal(jobID)
        }
        let folder = folder(for: jobID)
        let fm = FileManager.default
        // No snapshot, no journal: lines on their own could never be loaded.
        guard fm.fileExists(atPath: folder.appendingPathComponent(Self.snapshotName).path) else { return nil }
        let url = folder.appendingPathComponent(Self.journalName(generation))
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        _ = try handle.seekToEnd()
        let journal = OpenJournal(generation: generation, handle: handle, lastSync: Date())
        journals[jobID] = journal
        return journal
    }

    private func closeJournal(_ id: UUID) {
        guard let journal = journals.removeValue(forKey: id) else { return }
        try? journal.handle.synchronize()
        try? journal.handle.close()
    }

    // MARK: - Reading

    /// Reads every saved job. Never throws and never writes: what cannot be used is reported in
    /// `unreadable` and left on disk untouched. Reads files, so call it off the main thread for a
    /// large store (at launch it is a handful of files and fine where it is).
    public func load() -> LoadResult {
        queue.sync { loadOnQueue() }
    }

    private func loadOnQueue() -> LoadResult {
        var result = LoadResult()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return result }

        for name in names.sorted() {
            guard let id = UUID(uuidString: name) else { continue }   // .DS_Store and the like
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            switch loadJob(id: id, folder: folder) {
            case .loaded(let loaded):
                result.jobs.append(loaded)
            case .unreadable(let reason):
                result.unreadable.append(Unreadable(folder: folder, reason: reason))
            case .empty:
                continue
            }
        }
        result.jobs.sort { $0.record.number < $1.record.number }
        return result
    }

    private enum JobLoad {
        case loaded(Loaded)
        case unreadable(String)
        /// A folder with none of the store's files in it: nothing was ever saved there.
        case empty
    }

    /// Just enough of a snapshot to tell which format it is in before decoding the rest.
    private struct Envelope: Decodable {
        let formatVersion: Int?
    }

    private func loadJob(id: UUID, folder: URL) -> JobLoad {
        let fm = FileManager.default
        let snapshot = folder.appendingPathComponent(Self.snapshotName)
        guard fm.fileExists(atPath: snapshot.path) else {
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            if names.isEmpty { return .empty }
            if names.contains(Self.temporaryName) {
                return .unreadable("the job's first save did not finish (only \(Self.temporaryName) is there)")
            }
            return .unreadable("there is no \(Self.snapshotName) in the folder")
        }

        let data: Data
        do {
            data = try Data(contentsOf: snapshot)
        } catch {
            return .unreadable("\(Self.snapshotName) could not be read: \(error.localizedDescription)")
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let envelope = try? decoder.decode(Envelope.self, from: data) else {
            return .unreadable("\(Self.snapshotName) is not valid JSON")
        }
        guard let version = envelope.formatVersion else {
            return .unreadable("\(Self.snapshotName) has no format version")
        }
        if version > JobRecord.currentFormatVersion {
            return .unreadable("it was saved by a newer version of VeriCopy (format \(version); "
                               + "this version reads up to \(JobRecord.currentFormatVersion))")
        }
        guard version >= 1 else {
            return .unreadable("format \(version) is not one VeriCopy ever wrote")
        }
        // Format 1 is the first. A later format bump migrates older records here, before the
        // decode, so an upgrade never strands a job that was interrupted under the old version.

        var record: JobRecord
        do {
            record = try decoder.decode(JobRecord.self, from: data)
        } catch {
            return .unreadable("\(Self.snapshotName) is damaged: \(Self.describe(error))")
        }
        guard record.id == id else {
            return .unreadable("the job inside does not match its folder name")
        }
        if let problem = record.validationProblem() {
            return .unreadable(problem)
        }

        var lastWritten = Self.modificationDate(snapshot)
        var skipped = 0
        let journal = folder.appendingPathComponent(Self.journalName(record.generation))
        if let contents = try? Data(contentsOf: journal) {
            lastWritten = [lastWritten, Self.modificationDate(journal)].compactMap { $0 }.max()
            let entryDecoder = JSONDecoder()
            for line in contents.split(separator: 0x0A, omittingEmptySubsequences: true) {
                guard let entry = try? entryDecoder.decode(JournalEntry.self, from: Data(line)),
                      Self.isSound(entry),
                      record.apply(entry) else {
                    skipped += 1
                    continue
                }
            }
        }
        return .loaded(Loaded(record: record, lastWritten: lastWritten, skippedJournalLines: skipped))
    }

    /// A journal line must not be able to do what a snapshot is refused for.
    private static func isSound(_ entry: JournalEntry) -> Bool {
        guard let name = entry.destinationName else { return true }
        return JobRecord.isSingleComponent(name)
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, _):
            return "“\(key.stringValue)” is missing"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
            return "“\(context.codingPath.map(\.stringValue).joined(separator: "."))” has the wrong type"
        case DecodingError.dataCorrupted(let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "“\(path)” is not valid"
        default:
            return error.localizedDescription
        }
    }
}

// MARK: - Recording a running job

/// Keeps one running job's saved state in step with the engine.
///
/// It holds the job's record in memory and updates it from the engine's item updates, writing a
/// journal line only when a file reaches a durable state — writing began, data renamed into place
/// with its checksum, or a final verdict — never for progress within a file. Updates that change
/// nothing are dropped, so a delivery pass of progress ticks writes nothing at all.
///
/// Not thread-safe: use it from one actor (the app uses the main actor, where the engine's
/// updates are delivered).
public final class JobRecorder {

    public private(set) var record: JobRecord
    private let store: JobStore
    private let mode: TransferMode
    private var journalLength = 0
    private var frozen = false
    /// Journal lines after which the record is folded into a fresh snapshot. Never smaller than
    /// the plan: until the journal is as long as the snapshot, rewriting the snapshot costs more.
    private let compactionThreshold: Int

    /// Starts recording. Writes a snapshot of `record` straight away — for a job that is just
    /// starting, that is the plan; for one being resumed, the state it was resumed from, folded
    /// with its journal into a fresh generation.
    public init(record: JobRecord, store: JobStore) {
        var record = record
        record.generation += 1
        record.savedAt = Date()
        self.record = record
        self.store = store
        self.mode = TransferMode(rawValue: record.mode) ?? .copy
        self.compactionThreshold = max(1_024, record.items.count)
        store.save(record)
    }

    public var isFrozen: Bool { frozen }

    /// Folds engine updates into the record and journals what became durable.
    public func observe(_ updates: [ItemUpdate]) {
        guard !frozen, !updates.isEmpty else { return }
        // One line per file per pass, holding its latest state: a small file can copy, verify and
        // finish inside one delivery pass, and only where it ended up matters.
        var latest: [Int: JournalEntry] = [:]
        var order: [Int] = []
        for update in updates {
            guard record.items.indices.contains(update.index),
                  let entry = JournalEntry.durable(update.item, at: update.index, mode: mode) else { continue }
            if latest.updateValue(entry, forKey: update.index) == nil { order.append(update.index) }
        }
        var entries: [JournalEntry] = []
        for index in order {
            guard let entry = latest[index], !record.items[index].matches(entry) else { continue }
            record.apply(entry)
            entries.append(entry)
        }
        guard !entries.isEmpty else { return }

        journalLength += entries.count
        if journalLength >= compactionThreshold {
            snapshot()
        } else {
            store.append(entries, jobID: record.id, generation: record.generation)
        }
    }

    /// Folds the journal into a fresh snapshot.
    public func snapshot() {
        guard !frozen else { return }
        record.generation += 1
        record.savedAt = Date()
        journalLength = 0
        store.save(record)
    }

    /// Stops recording, leaving the saved state as it is. Used when the job is cancelled: what
    /// a cancellation does to the files' states is not progress worth keeping, and if the app
    /// dies before the job winds down, the last real state is the one to resume from.
    public func freeze() {
        frozen = true
    }

    /// The job is over: forget it.
    public func discard() {
        frozen = true
        store.remove(record.id)
    }
}
