import Foundation

/// One finished job, as the history log keeps it. See `HistoryLog`.
///
/// The field names follow `GET /api/jobs/:id` wherever the meaning is the same, so a reader of
/// the API reads these the same way. What the live status does not carry, and a reader needs
/// long after the job is gone from the window: `run`, one count per source (`sources`), and the
/// version of VeriCopy that ran it.
///
/// Optional fields that are nil are left out of the JSON, as everywhere else in the API.
public struct HistoryEntry: Codable, Equatable, Sendable {
    /// The entry's place in the history: 1 for the first entry ever written, then one more each
    /// time. Set by `HistoryLog.append`, never by the caller.
    public var seq: Int
    public var jobId: String
    /// 1 for a job's first run. "Run again" in the window runs the same job, under the same
    /// `jobId`; that run's entry says 2, and so on. Set by `HistoryLog.append`.
    public var run: Int
    public var name: String
    /// `"api"` for a job created over the API, `"ui"` for one built in the window.
    public var origin: String
    /// `"copy"`, `"move"` or `"verify"`.
    public var mode: String
    /// The checksum, by its API name (`"sha256"`, `"xxh128"`, …).
    public var algorithm: String
    /// Only final statuses: `verified`, `failed`, `cancelled`, `completed_unverified`.
    public var status: String
    public var destination: String?
    public var sources: [Source]
    public var bytesCopied: Int64
    public var bytesTotal: Int64
    public var filesTotal: Int
    public var filesCopied: Int
    public var filesVerified: Int
    public var filesFailed: Int
    public var filesUnverified: Int
    public var startedAt: Date?
    public var finishedAt: Date?
    public var fatalError: String?
    /// At most the first `HistoryEntry.failedFilesKept`; `failedFilesTotal` has the full count.
    public var failedFiles: [FailedFile]
    public var failedFilesTotal: Int
    /// "1.0 (13)": the version and build that ran the job.
    public var appVersion: String?

    /// How many failed files an entry lists by name. The count is always complete.
    public static let failedFilesKept = 100

    public struct FailedFile: Codable, Equatable, Sendable {
        public var path: String
        public var message: String

        public init(path: String, message: String) {
            self.path = path
            self.message = message
        }
    }

    public init(seq: Int = 0, jobId: String, run: Int = 0, name: String, origin: String, mode: String,
                algorithm: String, status: String, destination: String?, sources: [Source],
                bytesCopied: Int64, bytesTotal: Int64, filesTotal: Int, filesCopied: Int,
                filesVerified: Int, filesFailed: Int, filesUnverified: Int, startedAt: Date?,
                finishedAt: Date?, fatalError: String?, failedFiles: [FailedFile],
                failedFilesTotal: Int, appVersion: String?) {
        self.seq = seq
        self.jobId = jobId
        self.run = run
        self.name = name
        self.origin = origin
        self.mode = mode
        self.algorithm = algorithm
        self.status = status
        self.destination = destination
        self.sources = sources
        self.bytesCopied = bytesCopied
        self.bytesTotal = bytesTotal
        self.filesTotal = filesTotal
        self.filesCopied = filesCopied
        self.filesVerified = filesVerified
        self.filesFailed = filesFailed
        self.filesUnverified = filesUnverified
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.fatalError = fatalError
        self.failedFiles = failedFiles
        self.failedFilesTotal = failedFilesTotal
        self.appVersion = appVersion
    }

    /// One thing the job was given to copy: a folder (usually a whole project) or a single file.
    ///
    /// The counts are of what the job set out to copy, made the way the SSD Offload Dashboard
    /// counts a folder, so the dashboard can later count the copy and compare: `files` and
    /// `bytes` leave out Finder's `.DS_Store` files and macOS's `._` AppleDouble files (counted
    /// in `housekeepingFiles` / `housekeepingBytes` instead) and symlinks (counted in
    /// `symlinks`, which carry no data).
    public struct Source: Codable, Equatable, Sendable {
        public var path: String
        /// `"folder"` or `"file"`.
        public var kind: String
        /// Where it lands: the destination plus the folder's (or file's) name.
        public var landedAt: String?
        public var files: Int
        public var bytes: Int64
        public var symlinks: Int
        public var housekeepingFiles: Int
        public var housekeepingBytes: Int64

        public init(path: String, kind: String, landedAt: String?, files: Int = 0, bytes: Int64 = 0,
                    symlinks: Int = 0, housekeepingFiles: Int = 0, housekeepingBytes: Int64 = 0) {
            self.path = path
            self.kind = kind
            self.landedAt = landedAt
            self.files = files
            self.bytes = bytes
            self.symlinks = symlinks
            self.housekeepingFiles = housekeepingFiles
            self.housekeepingBytes = housekeepingBytes
        }

        /// Finder's `.DS_Store` and macOS's `._` AppleDouble companions: rewritten just by
        /// browsing a folder, so they are counted apart rather than as the folder's content.
        public static func isHousekeeping(_ name: String) -> Bool {
            name == ".DS_Store" || name.hasPrefix("._")
        }

        /// One `Source` per root, counting the files of `items` that came from it.
        ///
        /// A file belongs to the root its source path starts with (the scanner builds every
        /// file's path from its root, so the comparison is exact). If one root sits inside
        /// another, the innermost one counts it. A root that is itself one of the files is a
        /// `"file"` source; every other root is a folder (an empty one included).
        public static func counts(items: [FileItem], roots: [URL], destination: URL?) -> [Source] {
            let ordered = roots.map(\.standardizedFileURL).sorted { $0.path < $1.path }
            var sources = ordered.map { root in
                Source(path: root.path, kind: "folder",
                       landedAt: destination?.appendingPathComponent(root.lastPathComponent).path)
            }
            let innermostFirst = sources.indices.sorted { ordered[$0].path.count > ordered[$1].path.count }
            for item in items {
                let path = item.sourceURL.standardizedFileURL.path
                guard let index = innermostFirst.first(where: {
                    path == ordered[$0].path || path.hasPrefix(ordered[$0].path + "/")
                }) else { continue }
                if path == ordered[index].path { sources[index].kind = "file" }
                if item.isSymlink {
                    sources[index].symlinks += 1
                } else if isHousekeeping(item.sourceURL.lastPathComponent) {
                    sources[index].housekeepingFiles += 1
                    sources[index].housekeepingBytes += item.size
                } else {
                    sources[index].files += 1
                    sources[index].bytes += item.size
                }
            }
            return sources
        }
    }
}

/// What `GET /api/history` was asked for: entries after `after`, at most `limit` of them.
public struct HistoryQuery: Equatable, Sendable {
    public var after: Int
    public var limit: Int

    public static let defaultLimit = 500
    public static let maxLimit = 1000

    public init(after: Int = 0, limit: Int = HistoryQuery.defaultLimit) {
        self.after = after
        self.limit = limit
    }

    /// Reads a query string such as `after=41&limit=200`. Nil or empty gives the defaults.
    /// Anything else — an unknown name, a name given twice, a value that is not a whole number
    /// in range — is refused with a message saying what was wrong.
    public static func parse(_ query: String?) -> Result<HistoryQuery, HistoryQueryError> {
        var result = HistoryQuery()
        guard let query, !query.isEmpty else { return .success(result) }
        var seen = Set<String>()
        for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            guard name == "after" || name == "limit" else {
                return .failure(HistoryQueryError("Unknown parameter \"\(name)\". Use after and limit."))
            }
            guard seen.insert(name).inserted else {
                return .failure(HistoryQueryError("\(name) is given more than once."))
            }
            let text = parts.count == 2 ? String(parts[1]) : ""
            // Digits only, so "+1", " 1" and "1e3" are refused rather than read some other way;
            // at most 9 of them, so the number always fits.
            guard !text.isEmpty, text.count <= 9, text.allSatisfy({ ("0"..."9").contains($0) }),
                  let value = Int(text) else {
                return .failure(HistoryQueryError("\(name) must be a whole number, not \"\(text)\"."))
            }
            if name == "after" {
                result.after = value
            } else {
                guard (1...maxLimit).contains(value) else {
                    return .failure(HistoryQueryError("limit must be between 1 and \(maxLimit)."))
                }
                result.limit = value
            }
        }
        return .success(result)
    }
}

public struct HistoryQueryError: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// A lasting record of every job VeriCopy finished: the window's job list is cleared when
/// VeriCopy quits (and by Clear Finished), this is not.
///
/// Two files, next to `api-config.json` in `~/Library/Application Support/VeriCopy`:
///
/// - `history.jsonl` — JSON Lines: one finished job per line, each line a whole JSON object.
///   Lines are only ever added at the end. Nothing in VeriCopy rewrites or removes one.
/// - `history-info.json` — `{ "historyId", "createdAt" }`, made together with `history.jsonl`.
///   If the history file is ever deleted, the next one gets a new id, so a reader can tell "a
///   different history" from "nothing new".
///
/// Each line is added with one write and flushed to the device before the next job's line. A
/// line cut short by a crash or a power cut is skipped when the file is read, and the next
/// line starts on a fresh line rather than being glued to it.
///
/// Recording is best effort, like `JobStore`: a failure to write never stops or fails a copy;
/// it is kept in `lastError`.
///
/// All reading and writing happens in order on one private queue, off the main thread.
public final class HistoryLog: @unchecked Sendable {

    public struct Info: Codable, Equatable, Sendable {
        public let historyId: String
        public let createdAt: Date
    }

    /// One page of the history, oldest first. `next` is set only when more entries are waiting:
    /// ask again with it as `after`.
    public struct Page: Equatable, Sendable {
        public let historyId: String
        public let entries: [HistoryEntry]
        public let next: Int?
    }

    static let fileName = "history.jsonl"
    static let infoName = "history-info.json"

    /// `~/Library/Application Support/VeriCopy`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VeriCopy", isDirectory: true)
    }

    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    public var infoURL: URL { directory.appendingPathComponent(Self.infoName) }

    private let queue = DispatchQueue(label: "com.vericopy.history", qos: .utility)

    // Touched only on `queue`.
    private var ready = false
    private var info: Info?
    private var lastSeq = 0
    private var runsByJob: [String: Int] = [:]
    private var suspended = false
    private var lastFailure: String?

    public init(directory: URL) {
        self.directory = directory
    }

    /// The last write that failed, if any.
    public var lastError: String? { queue.sync { lastFailure } }

    // MARK: - Writing

    /// Adds one entry at the end of the history, numbering it (`seq`, `run`). Asynchronous;
    /// ordered with every other read and write.
    public func append(_ entry: HistoryEntry) {
        queue.async { [self] in
            guard !suspended else { return }
            appendOnQueue(entry)
        }
    }

    /// Waits for every write so far to land.
    public func flush() {
        queue.sync {}
    }

    /// Stops all further writing, for the rest of this process. Used when the app quits with a
    /// job running: the job is wound down as part of quitting, and that is not the job ending —
    /// it comes back as interrupted at the next launch and gets its entry when it really ends.
    public func suspend() {
        queue.sync { suspended = true }
    }

    private func appendOnQueue(_ entry: HistoryEntry) {
        do {
            try prepare()
            var entry = entry
            let previousRun = runsByJob[entry.jobId]
            entry.seq = lastSeq + 1
            entry.run = (previousRun ?? 0) + 1

            var line = try Self.encoder().encode(entry)
            line.append(0x0A)

            let handle = try FileHandle(forUpdating: fileURL)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            if end > 0 {
                // A line cut short by a crash has no newline: start this one on a line of its own.
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data([0x0A]) { line.insert(0x0A, at: 0) }
                _ = try handle.seekToEnd()
            }
            try handle.write(contentsOf: line)
            try handle.synchronize()

            lastSeq = entry.seq
            runsByJob[entry.jobId] = entry.run
        } catch {
            lastFailure = "Could not add \(entry.name) to the history: \(error.localizedDescription)"
        }
    }

    // MARK: - Reading

    /// One page of the history, oldest first: entries whose `seq` is greater than `after`, at
    /// most `limit` of them. Reads the file, so off the main thread is better (`loadPage`).
    public func page(after: Int, limit: Int) throws -> Page {
        try queue.sync { try pageOnQueue(after: after, limit: limit) }
    }

    /// `page(after:limit:)` without holding up the caller's thread.
    public func loadPage(after: Int, limit: Int) async throws -> Page {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try pageOnQueue(after: after, limit: limit) })
            }
        }
    }

    private func pageOnQueue(after: Int, limit: Int) throws -> Page {
        try prepare()
        let newer = try readEntries().filter { $0.seq > after }
        let entries = Array(newer.prefix(max(limit, 0)))
        let next = newer.count > entries.count ? entries.last?.seq : nil
        return Page(historyId: info?.historyId ?? "", entries: entries, next: next)
    }

    /// Every readable entry in the file, by `seq`. A line that cannot be read (cut short, or
    /// damaged) is skipped; the file is never changed to fix it.
    private func readEntries() throws -> [HistoryEntry] {
        let data = try Data(contentsOf: fileURL)
        let decoder = Self.decoder()
        var entries: [HistoryEntry] = []
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            if let entry = try? decoder.decode(HistoryEntry.self, from: Data(line)) {
                entries.append(entry)
            }
        }
        return entries.sorted { $0.seq < $1.seq }
    }

    // MARK: - Setting up

    /// Makes sure both files exist and reads where numbering left off. Runs once, and again if
    /// the history file has gone missing since (deleted by hand): that starts a new history,
    /// with a new id, numbered from 1.
    private func prepare() throws {
        let fm = FileManager.default
        if ready, fm.fileExists(atPath: fileURL.path) { return }
        ready = false
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        if !fm.fileExists(atPath: fileURL.path) {
            guard fm.createFile(atPath: fileURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: fileURL.path])
            }
            try writeInfo(Info(historyId: UUID().uuidString, createdAt: Date()))
        } else if let saved = try? Self.decoder().decode(Info.self, from: Data(contentsOf: infoURL)) {
            info = saved
        } else {
            // The history is there but its id is not: it can't be told from a new history, so it
            // gets a new id. A reader that matches jobs by jobId loses nothing.
            try writeInfo(Info(historyId: UUID().uuidString, createdAt: Date()))
        }

        lastSeq = 0
        runsByJob = [:]
        for entry in try readEntries() {
            lastSeq = max(lastSeq, entry.seq)
            runsByJob[entry.jobId] = max(runsByJob[entry.jobId] ?? 0, entry.run)
        }
        ready = true
    }

    /// Written whole to a temporary name, then renamed over the old one.
    private func writeInfo(_ new: Info) throws {
        let data = try Self.encoder().encode(new)
        let temporary = directory.appendingPathComponent(Self.infoName + ".tmp")
        try data.write(to: temporary)
        guard rename(temporary.path, infoURL.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        info = new
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
