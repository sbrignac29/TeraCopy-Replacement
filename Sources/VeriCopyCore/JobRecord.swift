import Foundation

/// The saved form of one job, kept so the job can be resumed after VeriCopy quits or the Mac
/// restarts in the middle of it.
///
/// It holds everything a resume needs and nothing it does not: the job's settings, the plan the
/// scan produced, and for each file the last state that was *durable* — data renamed into place,
/// a checksum known, a final verdict. Progress within a file is never saved; a file that was
/// part-way through is recorded as `started`, and a resume works out from the disk what became
/// of it. See `JobStore` for how it is written and `ResumeRules` for how it is read back.
///
/// Settings are stored as the raw values of their enums rather than the enums themselves, so a
/// value this build does not know makes the record unreadable (and left alone) instead of
/// quietly decoding as something else.
public struct JobRecord: Codable, Sendable, Equatable {
    /// Bumped whenever a change would make an older build misread the file. A build refuses a
    /// record newer than it understands, and leaves it untouched on disk.
    public static let currentFormatVersion = 1

    public var formatVersion: Int
    public var id: UUID
    /// The job's creation number in the window ("Job 3").
    public var number: Int
    public var name: String
    /// `TransferMode.rawValue`.
    public var mode: String
    /// `HashAlgorithm.rawValue`.
    public var algorithm: String
    /// `VerificationPolicy.rawValue`.
    public var verification: String
    /// `MetadataPolicy.rawValue` in effect when the job started, so a resume carries the same
    /// metadata as the files already copied even if the setting has changed since.
    public var metadataPolicy: String
    public var createdViaAPI: Bool
    /// Whether the job adds an ASC MHL generation when it finishes. Kept with the job so a
    /// resume writes one exactly when the job set out to, whatever the setting is now.
    public var writesASCMHL: Bool
    /// Whether the job writes a report into `_Reports` when it finishes. Kept for the same reason.
    public var writesReport: Bool
    /// Absolute path of the destination root.
    public var destination: String
    /// Identity of the volume the destination was on, when the system would say. A resume
    /// refuses to write to a different drive that happens to be mounted at the same path.
    public var destinationVolume: String?
    public var sources: [SourceRoot]
    public var directories: [String]
    public var directorySources: [DirectorySource]
    public var totalBytes: Int64
    public var startedAt: Date?
    /// When this snapshot was written.
    public var savedAt: Date
    /// Which journal file belongs to this snapshot. Every snapshot starts a new generation, so
    /// a journal left over from before it can never be replayed on top of it.
    public var generation: Int
    public var items: [Item]

    public struct SourceRoot: Codable, Sendable, Equatable {
        public var path: String
        public var volume: String?

        public init(path: String, volume: String?) {
            self.path = path
            self.volume = volume
        }
    }

    public struct DirectorySource: Codable, Sendable, Equatable {
        public var source: String
        public var relative: String

        public init(source: String, relative: String) {
            self.source = source
            self.relative = relative
        }
    }

    /// How far one file got, as far as anything durable can show.
    public enum Stage: String, Codable, Sendable, CaseIterable {
        /// Not reached, or reached too briefly for anything to be recorded.
        case pending
        /// Conflict handling was over and writing had begun at the file's destination path.
        /// Whatever is at that path now is either this job's own copy or a file the user chose
        /// to overwrite.
        case started
        /// Renamed into place with its source checksum known; the read-back had not finished.
        case landed
        case done
        case doneNoVerify
        case skipped
        case failed
    }

    public struct Item: Codable, Sendable, Equatable {
        public var id: UUID
        /// Absolute path of the source file.
        public var source: String
        /// Path under the destination root, as the scan produced it.
        public var relativePath: String
        public var size: Int64
        public var isSymlink: Bool
        public var stage: Stage
        /// The source checksum, once known.
        public var checksum: String?
        public var message: String?
        /// A Keep Both rename chosen before the interruption. Always one path component.
        public var destinationName: String?

        public init(id: UUID, source: String, relativePath: String, size: Int64, isSymlink: Bool,
                    stage: Stage = .pending, checksum: String? = nil, message: String? = nil,
                    destinationName: String? = nil) {
            self.id = id
            self.source = source
            self.relativePath = relativePath
            self.size = size
            self.isSymlink = isSymlink
            self.stage = stage
            self.checksum = checksum
            self.message = message
            self.destinationName = destinationName
        }

        /// A file in the plan, recorded as not yet started.
        public init(planned item: FileItem) {
            self.init(id: item.id, source: item.sourceURL.path, relativePath: item.relativePath,
                      size: item.size, isSymlink: item.isSymlink)
        }

        enum CodingKeys: String, CodingKey {
            case id, source, relativePath, size, isSymlink, stage, checksum, message, destinationName
        }

        /// Fields added after the first version decode with a fallback, so an older record
        /// still loads rather than being thrown away for a field it never had.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            source = try c.decode(String.self, forKey: .source)
            relativePath = try c.decode(String.self, forKey: .relativePath)
            size = try c.decode(Int64.self, forKey: .size)
            isSymlink = try c.decodeIfPresent(Bool.self, forKey: .isSymlink) ?? false
            stage = try c.decodeIfPresent(Stage.self, forKey: .stage) ?? .pending
            checksum = try c.decodeIfPresent(String.self, forKey: .checksum)
            message = try c.decodeIfPresent(String.self, forKey: .message)
            destinationName = try c.decodeIfPresent(String.self, forKey: .destinationName)
        }

        /// What a resume needs to know about this file, or nil if it never got anywhere.
        public var priorState: PriorState? {
            switch stage {
            case .pending:
                return nil
            case .started:
                return .started
            case .landed:
                // A landed file always carries its checksum. One without has nothing to verify
                // against, so it is treated as what it was before the checksum: started.
                return checksum.map { .landed(checksum: $0) } ?? .started
            case .done:
                return .completed(status: .done, checksum: checksum, message: message)
            case .doneNoVerify:
                return .completed(status: .doneNoVerify, checksum: checksum, message: message)
            case .skipped:
                return .skipped(message: message)
            case .failed:
                return .failed(checksum: checksum, message: message)
            }
        }

        /// The item's state as a journal entry would leave it, so a repeat can be dropped.
        func matches(_ entry: JournalEntry) -> Bool {
            stage == entry.stage && checksum == entry.checksum && message == entry.message
                && destinationName == entry.destinationName
        }
    }

    public init(id: UUID, number: Int, name: String, mode: String, algorithm: String,
                verification: String, metadataPolicy: String, createdViaAPI: Bool,
                writesASCMHL: Bool = false, writesReport: Bool = false,
                destination: String, destinationVolume: String?, sources: [SourceRoot],
                directories: [String], directorySources: [DirectorySource], totalBytes: Int64,
                startedAt: Date?, items: [Item]) {
        self.formatVersion = Self.currentFormatVersion
        self.id = id
        self.number = number
        self.name = name
        self.mode = mode
        self.algorithm = algorithm
        self.verification = verification
        self.metadataPolicy = metadataPolicy
        self.createdViaAPI = createdViaAPI
        self.writesASCMHL = writesASCMHL
        self.writesReport = writesReport
        self.destination = destination
        self.destinationVolume = destinationVolume
        self.sources = sources
        self.directories = directories
        self.directorySources = directorySources
        self.totalBytes = totalBytes
        self.startedAt = startedAt
        self.savedAt = Date()
        self.generation = 0
        self.items = items
    }

    /// The record of a job about to start: its settings and plan, with no file started yet.
    /// The drives' UUIDs are taken now, so a resume can tell the same drive from another one
    /// mounted at the same path.
    public static func starting(id: UUID, number: Int, name: String, mode: TransferMode,
                                algorithm: HashAlgorithm, verification: VerificationPolicy,
                                metadataPolicy: MetadataPolicy, createdViaAPI: Bool,
                                writesASCMHL: Bool = false, writesReport: Bool = false,
                                destination: URL, sources: [URL], plan: TransferPlan,
                                startedAt: Date = Date(),
                                volumeID: (String) -> String? = ResumePreflight.volumeIdentifier)
        -> JobRecord {
        JobRecord(
            id: id, number: number, name: name, mode: mode.rawValue, algorithm: algorithm.rawValue,
            verification: verification.rawValue, metadataPolicy: metadataPolicy.rawValue,
            createdViaAPI: createdViaAPI, writesASCMHL: writesASCMHL, writesReport: writesReport,
            destination: destination.path,
            destinationVolume: volumeID(destination.path),
            sources: sources.map { SourceRoot(path: $0.path, volume: volumeID($0.path)) },
            directories: plan.directories,
            directorySources: plan.directorySources.map {
                DirectorySource(source: $0.source.path, relative: $0.relative)
            },
            totalBytes: plan.totalBytes, startedAt: startedAt,
            items: plan.items.map { Item(planned: $0) })
    }

    enum CodingKeys: String, CodingKey {
        case formatVersion, id, number, name, mode, algorithm, verification, metadataPolicy
        case createdViaAPI, writesASCMHL, writesReport, destination, destinationVolume, sources, directories, directorySources
        case totalBytes, startedAt, savedAt, generation, items
    }

    /// Decoded key by key, like `APIConfig`: what a resume cannot work without is required, and
    /// everything else falls back, so a record from an earlier build is not discarded for
    /// lacking a field that build never wrote.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        id = try c.decode(UUID.self, forKey: .id)
        number = try c.decodeIfPresent(Int.self, forKey: .number) ?? 0
        mode = try c.decode(String.self, forKey: .mode)
        algorithm = try c.decode(String.self, forKey: .algorithm)
        verification = try c.decode(String.self, forKey: .verification)
        metadataPolicy = try c.decodeIfPresent(String.self, forKey: .metadataPolicy) ?? "native"
        createdViaAPI = try c.decodeIfPresent(Bool.self, forKey: .createdViaAPI) ?? false
        // Older records predate ASC MHL, so their jobs never wrote one.
        writesASCMHL = try c.decodeIfPresent(Bool.self, forKey: .writesASCMHL) ?? false
        writesReport = try c.decodeIfPresent(Bool.self, forKey: .writesReport) ?? false
        destination = try c.decode(String.self, forKey: .destination)
        destinationVolume = try c.decodeIfPresent(String.self, forKey: .destinationVolume)
        sources = try c.decodeIfPresent([SourceRoot].self, forKey: .sources) ?? []
        directories = try c.decodeIfPresent([String].self, forKey: .directories) ?? []
        directorySources = try c.decodeIfPresent([DirectorySource].self, forKey: .directorySources) ?? []
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? .distantPast
        generation = try c.decodeIfPresent(Int.self, forKey: .generation) ?? 0
        items = try c.decode([Item].self, forKey: .items)
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes)
            ?? items.reduce(0) { $0 + $1.size }
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Job \(number)"
    }

    // MARK: - Journal

    /// Applies one journal line. Ignored if it names a file the plan does not have.
    @discardableResult
    public mutating func apply(_ entry: JournalEntry) -> Bool {
        guard items.indices.contains(entry.index) else { return false }
        items[entry.index].stage = entry.stage
        items[entry.index].checksum = entry.checksum
        items[entry.index].message = entry.message
        items[entry.index].destinationName = entry.destinationName
        return true
    }

    // MARK: - Validation

    /// Why this record must not be used, or nil if it is sound. Checks structure only: every
    /// setting is one this build knows, and no path can lead a resume outside the destination.
    /// Whether the drives are there is `ResumePreflight`'s question, asked when Resume is pressed.
    public func validationProblem() -> String? {
        guard TransferMode(rawValue: mode) != nil else { return "unknown transfer mode “\(mode)”" }
        guard HashAlgorithm(rawValue: algorithm) != nil else { return "unknown checksum “\(algorithm)”" }
        guard VerificationPolicy(rawValue: verification) != nil else {
            return "unknown verification setting “\(verification)”"
        }
        guard MetadataPolicy(rawValue: metadataPolicy) != nil else {
            return "unknown metadata setting “\(metadataPolicy)”"
        }
        guard destination.hasPrefix("/") else { return "the destination is not an absolute path" }
        guard !items.isEmpty else { return "the job has no files" }
        for root in sources where !root.path.hasPrefix("/") {
            return "a source is not an absolute path"
        }
        for item in items {
            guard item.source.hasPrefix("/") else { return "a source file is not an absolute path" }
            guard Self.isContainedRelativePath(item.relativePath) else {
                return "the file path “\(item.relativePath)” would lead outside the destination"
            }
            if let renamed = item.destinationName, !Self.isSingleComponent(renamed) {
                return "the file name “\(renamed)” would lead outside its folder"
            }
            guard item.size >= 0 else { return "a file has a negative size" }
        }
        for directory in directories where !Self.isContainedRelativePath(directory) {
            return "the folder path “\(directory)” would lead outside the destination"
        }
        for entry in directorySources {
            guard entry.source.hasPrefix("/"), Self.isContainedRelativePath(entry.relative) else {
                return "a folder entry would lead outside the destination"
            }
        }
        return nil
    }

    /// A relative path that stays beneath the folder it is resolved against: not absolute, and
    /// no empty, `.` or `..` component.
    static func isContainedRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    static func isSingleComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }

    // MARK: - What a resume will do

    /// The plan a resume runs: every file in its recorded order, back at `.pending`, with what
    /// the interrupted run reached handed to the engine as `priorStates`. Item IDs are kept, and
    /// so is a Keep Both name chosen before the interruption, so a file goes back to the name it
    /// was given rather than being copied a second time under its own.
    ///
    /// `note` supplies the message a file shows while it waits for the resume pass to reach it.
    public func resumePlan(note: (Item) -> String? = { _ in nil }) -> TransferPlan {
        var plan = TransferPlan()
        plan.isResume = true
        plan.directories = directories
        plan.directorySources = directorySources.map {
            (source: URL(fileURLWithPath: $0.source, isDirectory: true), relative: $0.relative)
        }
        plan.totalBytes = totalBytes
        plan.items.reserveCapacity(items.count)
        for (index, saved) in items.enumerated() {
            var item = FileItem(id: saved.id, sourceURL: URL(fileURLWithPath: saved.source),
                                relativePath: saved.relativePath, size: saved.size,
                                isSymlink: saved.isSymlink)
            item.destinationName = saved.destinationName
            item.message = note(saved)
            plan.items.append(item)
            if let prior = saved.priorState { plan.priorStates[index] = prior }
        }
        return plan
    }

    /// Counts for the Resume panel, taken from the record alone, without touching the disk.
    public var resumeSummary: ResumeSummary {
        var summary = ResumeSummary()
        for item in items {
            switch item.stage {
            case .pending:
                summary.notStarted += 1
            case .started:
                summary.interrupted += 1
            case .landed:
                summary.unverified += 1
                summary.bytesToRecheck += item.size
            case .done, .doneNoVerify:
                if item.checksum != nil && !item.isSymlink {
                    summary.toRecheck += 1
                    summary.bytesToRecheck += item.size
                } else {
                    summary.toConfirm += 1
                }
            case .skipped:
                summary.skipped += 1
            case .failed:
                summary.failed += 1
            }
        }
        return summary
    }
}

/// One line of a job's journal: the durable state one file has reached.
///
/// Each line states a file's whole saved state, not a change to it, so replaying a line twice
/// is harmless, and losing one only means a resume starts that file from an earlier state —
/// which it then checks against the disk anyway.
public struct JournalEntry: Codable, Sendable, Equatable {
    public var index: Int
    public var stage: JobRecord.Stage
    public var checksum: String?
    public var message: String?
    public var destinationName: String?

    public init(index: Int, stage: JobRecord.Stage, checksum: String? = nil,
                message: String? = nil, destinationName: String? = nil) {
        self.index = index
        self.stage = stage
        self.checksum = checksum
        self.message = message
        self.destinationName = destinationName
    }

    /// Short keys: a journal holds a line per file, and a job can have tens of thousands.
    enum CodingKeys: String, CodingKey {
        case index = "i", stage = "s", checksum = "c", message = "m", destinationName = "d"
    }

    /// The entry an engine update amounts to, or nil when the update is not a durable state —
    /// progress within a file, or a file that has not reached the destination yet.
    ///
    /// `.verifying` counts as landed only when it carries a checksum: in a copy that is the
    /// read-back of a file already renamed into place. Verify mode writes nothing, so nothing
    /// in it is "landed"; and a resume's own recheck reports `.verifying` without a checksum,
    /// so it never overwrites a finished file's record with a weaker one.
    public static func durable(_ item: FileItem, at index: Int, mode: TransferMode) -> JournalEntry? {
        let stage: JobRecord.Stage
        switch item.status {
        case .pending:
            return nil
        case .copying:
            guard mode != .verify else { return nil }
            return JournalEntry(index: index, stage: .started, destinationName: item.destinationName)
        case .verifying:
            guard mode != .verify, let checksum = item.checksum else { return nil }
            return JournalEntry(index: index, stage: .landed, checksum: checksum,
                                destinationName: item.destinationName)
        case .copied:
            guard let checksum = item.checksum else { return nil }
            return JournalEntry(index: index, stage: .landed, checksum: checksum,
                                destinationName: item.destinationName)
        case .done: stage = .done
        case .doneNoVerify: stage = .doneNoVerify
        case .skipped: stage = .skipped
        case .failed: stage = .failed
        }
        return JournalEntry(index: index, stage: stage, checksum: item.checksum,
                            message: item.message, destinationName: item.destinationName)
    }
}

/// What an interrupted job will do when resumed, counted from its record.
public struct ResumeSummary: Sendable, Equatable {
    /// Finished with a checksum: re-read and compared before being skipped.
    public var toRecheck = 0
    /// Finished without a checksum (a same-volume rename, a symlink): confirmed present.
    public var toConfirm = 0
    /// Renamed into place, verification still owed.
    public var unverified = 0
    /// Mid-copy when the job stopped.
    public var interrupted = 0
    public var notStarted = 0
    /// Failed before the interruption; retried.
    public var failed = 0
    /// Skipped because of a conflict; left as they are.
    public var skipped = 0
    /// Bytes that rechecking and verifying will read back.
    public var bytesToRecheck: Int64 = 0

    public init() {}

    /// Files that will be copied (or moved) again from scratch, at most.
    public var toTransfer: Int { interrupted + notStarted + failed }
}
