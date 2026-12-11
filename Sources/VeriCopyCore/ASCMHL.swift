import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(Glibc)
import Glibc
#endif

/// ASC Media Hash List (ASC MHL v2.0): the American Society of Cinematographers' record of what
/// a folder of media held, and of every copy and check made of it since.
///
/// A history lives in an `ascmhl` folder at the root of the folder it covers — usually one
/// camera card or sound roll. Each copy or check adds a numbered manifest (a "generation") that
/// lists every file with its size, date and hash, marked `original` the first time a file is
/// seen and `verified` or `failed` after that, against what the earliest generation recorded.
/// `ascmhl_chain.xml` lists the generations with the C4 ID of each, so a manifest changed after
/// it was written gives itself away.
///
/// A copy carries the `ascmhl` folder along with the media, so writing here continues whatever
/// history the source had: generation 1 from the first offload, generation 2 from the next hop,
/// and so on. Nothing is written to the source.
///
/// Files are hashed from what is already known where possible: a copy that VeriCopy read back
/// has a hash for exactly the bytes on the destination. A file the job did not copy — one it
/// skipped because it was already there, a same-volume move, or anything else in the folder —
/// is read from the destination and hashed there, so the generation covers the whole folder the
/// way the reference `ascmhl create` does. A file whose copy failed its check is left out: what
/// is on the destination is not what the source holds, and recording it would vouch for it.
///
/// Directory hashes are optional in the specification and are not written.
public enum ASCMHL {

    public static let folderName = "ascmhl"
    public static let chainFileName = "ascmhl_chain.xml"
    public static let defaultIgnorePatterns = [".DS_Store", "ascmhl", "ascmhl/"]

    static let manifestNamespace = "urn:ASC:MHL:v2.0"
    static let chainNamespace = "urn:ASC:MHL:DIRECTORY:v2.0"

    /// Every hash format the specification names, in the order its schema requires them to
    /// appear inside a `<hash>`.
    static let formatOrder = ["c4", "md5", "sha1", "xxh128", "xxh3", "xxh64"]

    /// The formats VeriCopy can compute itself, so can check an earlier generation's record in.
    static func makeHasher(for format: String) -> StreamingHasher? {
        switch format {
        case "c4": return C4Hasher()
        case "md5": return HashAlgorithm.md5.makeHasher()
        case "sha1": return HashAlgorithm.sha1.makeHasher()
        case "xxh64": return HashAlgorithm.xxh64.makeHasher()
        case "xxh3": return HashAlgorithm.xxh3.makeHasher()
        case "xxh128": return HashAlgorithm.xxh128.makeHasher()
        default: return nil
        }
    }

    /// What the generation records happening to the files.
    public enum Process: String, Sendable {
        /// Files checked where they are (Verify mode).
        case inPlace = "in-place"
        /// Files copied or moved here.
        case transfer
    }

    public struct Options: Sendable {
        public var toolName: String
        public var toolVersion: String
        public var process: Process
        public var hostName: String
        /// When the generation was made. Also stamped as each hash's date.
        public var date: Date
        public var timeZone: TimeZone

        public init(toolName: String = "VeriCopy",
                    toolVersion: String,
                    process: Process,
                    hostName: String = ASCMHL.currentHostName(),
                    date: Date = Date(),
                    timeZone: TimeZone = .current) {
            self.toolName = toolName
            self.toolVersion = toolVersion
            self.process = process
            self.hostName = hostName
            self.date = date
            self.timeZone = timeZone
        }
    }

    public enum WriteError: LocalizedError, Equatable {
        case unsupportedAlgorithm(String)

        public var errorDescription: String? {
            switch self {
            case .unsupportedAlgorithm(let name):
                return "ASC MHL can't record \(name) hashes. Use XXH128, XXH3-64, xxHash64, MD5 or SHA-1."
            }
        }
    }

    /// What happened to one history: one folder with its own `ascmhl` folder.
    public struct HistoryResult: Sendable {
        /// The folder the history covers, relative to the job's destination.
        public var path: String
        /// The manifest written, or nil when nothing was (see `error`).
        public var manifestName: String?
        public var generation: Int?
        /// Files seen for the first time.
        public var original = 0
        /// Files that matched what an earlier generation recorded.
        public var verified = 0
        /// Files read from the destination because the job had no hash for them.
        public var hashedInPlace = 0
        /// Files copied with verification off: their hash is the source's, and the destination
        /// was never read back.
        public var unverifiedCopies = 0
        /// Files whose copy failed its check. Left out.
        public var failedCopies: [String] = []
        /// Files whose hash differs from what an earlier generation recorded. Recorded as failed.
        public var mismatched: [String] = []
        /// Files whose earlier records are only in formats VeriCopy cannot compute. Left out.
        public var notComparable: [String] = []
        /// Those formats, such as xxh128.
        public var unsupportedFormats: [String] = []
        /// Files listed in earlier generations that are no longer there.
        public var missing: [String] = []
        /// Files that could not be read to hash them. Left out.
        public var unreadable: [String] = []
        /// Why nothing was written, when nothing was.
        public var error: String?

        public init(path: String) { self.path = path }

        /// Anything here that someone relying on the history needs to act on.
        public var hasProblems: Bool {
            error != nil || !failedCopies.isEmpty || !mismatched.isEmpty || !notComparable.isEmpty
                || !missing.isEmpty || !unreadable.isEmpty
        }
    }

    public struct Report: Sendable {
        public var histories: [HistoryResult] = []
        /// Files at the top of the destination rather than in a folder. A history covers a
        /// folder, so these are in none.
        public var looseFiles = 0

        public init() {}

        public var writtenCount: Int { histories.filter { $0.manifestName != nil }.count }
        public var hasProblems: Bool { looseFiles > 0 || histories.contains(where: \.hasProblems) }

        /// Plain sentences for an alert, problems first.
        public var summaryLines: [String] {
            var problems: [String] = []
            var notes: [String] = []
            for history in histories {
                let name = history.path
                if let error = history.error {
                    problems.append("\(name): no ASC MHL written — \(error)")
                    continue
                }
                if !history.mismatched.isEmpty {
                    problems.append("\(name): \(countText(history.mismatched.count, "file")) did not match "
                        + "the hash an earlier generation recorded, and \(were(history.mismatched.count)) "
                        + "recorded as failed: \(list(history.mismatched)).")
                }
                if !history.failedCopies.isEmpty {
                    problems.append("\(name): \(countText(history.failedCopies.count, "file")) that failed "
                        + "their copy check \(were(history.failedCopies.count)) left out: "
                        + "\(list(history.failedCopies)).")
                }
                if !history.missing.isEmpty {
                    problems.append("\(name): \(countText(history.missing.count, "file")) listed in an "
                        + "earlier generation \(history.missing.count == 1 ? "is" : "are") missing: "
                        + "\(list(history.missing)).")
                }
                if !history.notComparable.isEmpty {
                    problems.append("\(name): \(countText(history.notComparable.count, "file")) "
                        + "\(history.notComparable.count == 1 ? "has" : "have") earlier records only in "
                        + "\(history.unsupportedFormats.joined(separator: " and ")), which VeriCopy can't "
                        + "compute, so \(history.notComparable.count == 1 ? "it was" : "they were") left out: "
                        + "\(list(history.notComparable)).")
                }
                if !history.unreadable.isEmpty {
                    problems.append("\(name): \(countText(history.unreadable.count, "file")) could not be "
                        + "read to hash and \(were(history.unreadable.count)) left out: "
                        + "\(list(history.unreadable)).")
                }

                guard let manifest = history.manifestName, let generation = history.generation else { continue }
                var counts: [String] = []
                if history.verified > 0 { counts.append("\(history.verified) verified against earlier generations") }
                if history.original > 0 { counts.append("\(history.original) recorded for the first time") }
                let what = counts.isEmpty ? "no files" : counts.joined(separator: ", ")
                notes.append("\(name): wrote generation \(generation) (\(manifest)) — \(what).")
                if history.hashedInPlace > 0 {
                    notes.append("\(name): \(countText(history.hashedInPlace, "file")) the job didn't copy "
                        + "\(were(history.hashedInPlace)) hashed from the destination.")
                }
                if history.unverifiedCopies > 0 {
                    notes.append("\(name): \(countText(history.unverifiedCopies, "file")) \(were(history.unverifiedCopies)) "
                        + "copied with verification off, so \(history.unverifiedCopies == 1 ? "its hash comes" : "their hashes come") "
                        + "from the source; the destination was not read back.")
                }
            }
            if looseFiles > 0 {
                problems.append("\(countText(looseFiles, "file")) at the top of the destination "
                    + "\(looseFiles == 1 ? "isn't" : "aren't") inside a folder, so no ASC MHL covers "
                    + "\(looseFiles == 1 ? "it" : "them"). Copy the card's folder to include "
                    + "\(looseFiles == 1 ? "it" : "them").")
            }
            if histories.isEmpty && looseFiles == 0 {
                notes.append("There were no folders to write an ASC MHL for.")
            }
            return problems + notes
        }

        private func countText(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
        private func were(_ n: Int) -> String { n == 1 ? "was" : "were" }
        private func list(_ paths: [String]) -> String {
            let shown = paths.prefix(5).joined(separator: ", ")
            return paths.count > 5 ? "\(shown) and \(paths.count - 5) more" : shown
        }
    }

    // MARK: - Writing

    /// Adds a generation to the history of every folder the job copied, continuing any history
    /// it already has, and to every history nested inside one.
    ///
    /// `items` are the job's files as the engine left them; their checksums must be in
    /// `algorithm`. Runs synchronously and may read files that need hashing, so call it off the
    /// main thread.
    public static func write(items: [FileItem],
                             algorithm: HashAlgorithm,
                             destinationRoot: URL,
                             options: Options) throws -> Report {
        guard let format = algorithm.ascMHLFormat else {
            throw WriteError.unsupportedAlgorithm(algorithm.rawValue)
        }

        var report = Report()
        var known: [String: FileItem] = [:]
        var folders: [String] = []
        var seenFolders = Set<String>()
        for item in items {
            known[ChecksumManifest.manifestPath(for: item)] = item
            guard let slash = item.relativePath.firstIndex(of: "/") else {
                report.looseFiles += 1
                continue
            }
            let folder = String(item.relativePath[..<slash])
            if seenFolders.insert(folder).inserted { folders.append(folder) }
        }

        let writer = Writer(format: format, known: known, destinationRoot: destinationRoot, options: options)
        for folder in folders {
            writer.writeHistory(at: folder)
        }
        report.histories = writer.results
        return report
    }

    /// The machine's name, as the manifest's `<hostname>` records it.
    public static func currentHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "unknown" }
        let name = String(cString: buffer)
        return name.isEmpty ? "unknown" : name
    }

    private final class Writer {
        let format: String
        let known: [String: FileItem]
        let destinationRoot: URL
        let options: Options
        var results: [HistoryResult] = []

        /// xs:dateTime with the local offset, "2024-05-01T10:15:00+02:00", as the reference
        /// implementation writes it.
        private let dateFormatter: DateFormatter
        /// When the generation was made, in that form.
        private let timestamp: String
        /// The same moment in UTC for the manifest's name, "2024-05-01_081500Z".
        private let fileNameStamp: String

        init(format: String, known: [String: FileItem], destinationRoot: URL, options: Options) {
            self.format = format
            self.known = known
            self.destinationRoot = destinationRoot
            self.options = options

            func formatter(_ pattern: String, _ zone: TimeZone) -> DateFormatter {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
                formatter.timeZone = zone
                formatter.dateFormat = pattern
                return formatter
            }
            dateFormatter = formatter("yyyy-MM-dd'T'HH:mm:ssxxx", options.timeZone)
            timestamp = dateFormatter.string(from: options.date)
            fileNameStamp = formatter("yyyy-MM-dd_HHmmss'Z'", TimeZone(identifier: "UTC")!)
                .string(from: options.date)
        }

        struct Reference {
            let path: String
            let c4: String
        }

        /// Writes a generation for the history rooted at `folder` (relative to the destination),
        /// after one for every history nested inside it, which this one then references.
        /// Returns this one's reference, for an enclosing history to list.
        @discardableResult
        func writeHistory(at folder: String) -> Reference? {
            let root = destinationRoot.appendingPathComponent(folder)
            var result = HistoryResult(path: folder)

            var history = History()
            var loadError: String?
            do {
                history = try History.load(at: root)
            } catch {
                loadError = error.localizedDescription
            }

            let writtenPatterns = history.ignorePatterns ?? ASCMHL.defaultIgnorePatterns
            let ignore = IgnoreSpec(writtenPatterns)
            var walk = Walk()
            walk.collect(root, relative: "", ignore: ignore)

            // Nested histories first: each needs its own generation written before this one can
            // reference it, and their files belong to them rather than to this history.
            var references: [Reference] = []
            for nested in walk.nestedHistories {
                if let reference = writeHistory(at: folder + "/" + nested) {
                    references.append(Reference(path: nested + "/" + ASCMHL.folderName + "/" + reference.path,
                                                c4: reference.c4))
                }
            }

            if let loadError {
                result.error = loadError
                results.append(result)
                return nil
            }
            if let unreadable = walk.unreadableFolder {
                result.error = "the folder \(unreadable.isEmpty ? folder : unreadable) could not be listed."
                results.append(result)
                return nil
            }

            var records: [Record] = []
            for file in walk.files {
                if let record = record(for: file, folder: folder, history: history, result: &result) {
                    records.append(record)
                }
            }

            // Every file this history knows of is recorded in formats VeriCopy can't compute, so a
            // generation would check nothing — and an empty one would read as if it had.
            if records.isEmpty && !result.notComparable.isEmpty {
                let formats = result.unsupportedFormats.joined(separator: " and ")
                result.error = "its earlier generations record hashes only in \(formats), which VeriCopy "
                    + "can't compute, so nothing could be checked. Add this generation with a tool that "
                    + "supports \(formats), such as ascmhl."
                results.append(result)
                return nil
            }

            let present = Set(walk.files.map(\.relative))
            for path in history.allPaths.sorted()
            where !present.contains(path)
                && !ignore.ignores(filePath: path)
                && !walk.nestedHistories.contains(where: { path.hasPrefix($0 + "/") }) {
                result.missing.append(path)
            }

            let generation = history.latestGeneration + 1
            let rootName = (folder as NSString).lastPathComponent
            let number = String(generation)
            let manifestName = String(repeating: "0", count: max(0, 4 - number.count)) + number
                + "_\(rootName)_\(fileNameStamp).mhl"
            let manifest = manifestXML(records: records, patterns: writtenPatterns, references: references)
            let manifestData = Data(manifest.utf8)
            let c4 = C4ID.identify(manifestData)

            let historyFolder = root.appendingPathComponent(ASCMHL.folderName)
            let manifestURL = historyFolder.appendingPathComponent(manifestName)
            do {
                try FileManager.default.createDirectory(at: historyFolder, withIntermediateDirectories: true)
                try manifestData.write(to: manifestURL, options: .atomic)
            } catch {
                result.error = "the manifest could not be saved: \(error.localizedDescription)"
                results.append(result)
                return nil
            }

            var chain = history.chain
            chain.append(ChainEntry(sequence: generation, path: manifestName, format: "c4", hash: c4))
            do {
                try Data(chainXML(chain).utf8)
                    .write(to: historyFolder.appendingPathComponent(ASCMHL.chainFileName), options: .atomic)
            } catch {
                // A manifest the chain does not list would be taken for a generation next time
                // and fail the chain check, so it goes too.
                try? FileManager.default.removeItem(at: manifestURL)
                result.error = "the chain file could not be saved: \(error.localizedDescription)"
                results.append(result)
                return nil
            }

            result.manifestName = manifestName
            result.generation = generation
            results.append(result)
            return Reference(path: manifestName, c4: c4)
        }

        /// The hashes to record for one file, or nil when it is left out.
        private func record(for file: Walk.File, folder: String, history: History,
                            result: inout HistoryResult) -> Record? {
            let item = known[folder + "/" + file.relative]
            if let item, item.status == .failed {
                result.failedCopies.append(file.relative)
                return nil
            }

            // A hash the job already has for exactly these bytes: the source's, which the read-back
            // proved the destination matches (or, with verification off, which it was never
            // checked against).
            var ours: String?
            var unverified = false
            if let item, !item.isSymlink, let checksum = item.checksum,
               item.status == .done || item.status == .doneNoVerify {
                ours = checksum
                unverified = item.status == .doneNoVerify
            }

            let isKnown = history.hasOriginal(file.relative)
            var needed: [String] = []
            if ours == nil { needed.append(format) }

            // Recorded before, but never in this format: the earlier record has to be checked in
            // a format it does have before this one can be vouched for. That means reading the
            // destination, as the reference implementation does.
            var otherFormat: String?
            if isKnown && history.firstHash(file.relative, format: format) == nil {
                otherFormat = history.formats(file.relative).first { ASCMHL.makeHasher(for: $0) != nil }
                guard let otherFormat else {
                    result.notComparable.append(file.relative)
                    for format in history.formats(file.relative) where !result.unsupportedFormats.contains(format) {
                        result.unsupportedFormats.append(format)
                    }
                    return nil
                }
                needed.append(otherFormat)
            }

            var computed: [String: String] = [:]
            if !needed.isEmpty {
                do {
                    computed = try ASCMHL.hashFile(file.url, formats: needed)
                } catch {
                    result.unreadable.append(file.relative)
                    return nil
                }
                if ours == nil {
                    ours = computed[format]
                    result.hashedInPlace += 1
                }
            }
            guard let ours else { return nil }
            if unverified { result.unverifiedCopies += 1 }

            var entries: [Record.Entry] = []
            if !isKnown {
                entries.append(.init(format: format, value: ours, action: "original"))
                result.original += 1
            } else if let recorded = history.firstHash(file.relative, format: format) {
                if ASCMHL.same(recorded, ours, format: format) {
                    entries.append(.init(format: format, value: ours, action: "verified"))
                    result.verified += 1
                } else {
                    entries.append(.init(format: format, value: ours, action: "failed"))
                    result.mismatched.append(file.relative)
                }
            } else if let otherFormat, let value = computed[otherFormat],
                      let recorded = history.firstHash(file.relative, format: otherFormat) {
                if ASCMHL.same(recorded, value, format: otherFormat) {
                    entries.append(.init(format: otherFormat, value: value, action: "verified"))
                    entries.append(.init(format: format, value: ours, action: "verified"))
                    result.verified += 1
                } else {
                    // The new format is only recorded once the old one checks out.
                    entries.append(.init(format: otherFormat, value: value, action: "failed"))
                    result.mismatched.append(file.relative)
                }
            }
            return Record(path: file.relative, size: file.size, modified: file.modified, entries: entries)
        }

        // MARK: XML

        private func manifestXML(records: [Record], patterns: [String], references: [Reference]) -> String {
            var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            xml += "<hashlist version=\"2.0\" xmlns=\"\(ASCMHL.manifestNamespace)\">\n"
            xml += "  <creatorinfo>\n"
            xml += "    <creationdate>\(timestamp)</creationdate>\n"
            xml += "    <hostname>\(escape(options.hostName))</hostname>\n"
            xml += "    <tool version=\"\(escape(options.toolVersion))\">\(escape(options.toolName))</tool>\n"
            xml += "  </creatorinfo>\n"
            xml += "  <processinfo>\n"
            xml += "    <process>\(options.process.rawValue)</process>\n"
            if !patterns.isEmpty {
                xml += "    <ignore>\n"
                for pattern in patterns {
                    xml += "      <pattern>\(escape(pattern))</pattern>\n"
                }
                xml += "    </ignore>\n"
            }
            xml += "  </processinfo>\n"
            // The schema allows no `<hashes>` at all, but not an empty one.
            let listed = records.filter { !$0.entries.isEmpty }
            if !listed.isEmpty {
                xml += "  <hashes>\n"
                for record in listed {
                    xml += "    <hash>\n"
                    var attributes = " size=\"\(record.size)\""
                    if let modified = record.modified {
                        attributes += " lastmodificationdate=\"\(dateFormatter.string(from: modified))\""
                    }
                    xml += "      <path\(attributes)>\(escape(record.path))</path>\n"
                    let ordered = record.entries.sorted {
                        (ASCMHL.formatOrder.firstIndex(of: $0.format) ?? .max)
                            < (ASCMHL.formatOrder.firstIndex(of: $1.format) ?? .max)
                    }
                    for entry in ordered {
                        xml += "      <\(entry.format) action=\"\(entry.action)\" hashdate=\"\(timestamp)\">"
                            + "\(escape(entry.value))</\(entry.format)>\n"
                    }
                    xml += "    </hash>\n"
                }
                xml += "  </hashes>\n"
            }
            if !references.isEmpty {
                xml += "  <references>\n"
                for reference in references {
                    xml += "    <hashlistreference>\n"
                    xml += "      <path>\(escape(reference.path))</path>\n"
                    xml += "      <c4>\(reference.c4)</c4>\n"
                    xml += "    </hashlistreference>\n"
                }
                xml += "  </references>\n"
            }
            xml += "</hashlist>\n"
            return xml
        }

        private func chainXML(_ chain: [ChainEntry]) -> String {
            var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            xml += "<ascmhldirectory xmlns=\"\(ASCMHL.chainNamespace)\">\n"
            for entry in chain {
                xml += "  <hashlist sequencenr=\"\(entry.sequence)\">\n"
                xml += "    <path>\(escape(entry.path))</path>\n"
                xml += "    <\(entry.format)>\(escape(entry.hash))</\(entry.format)>\n"
                xml += "  </hashlist>\n"
            }
            xml += "</ascmhldirectory>\n"
            return xml
        }

        private func escape(_ text: String) -> String {
            var escaped = ""
            escaped.reserveCapacity(text.utf8.count)
            for character in text {
                switch character {
                case "&": escaped += "&amp;"
                case "<": escaped += "&lt;"
                case ">": escaped += "&gt;"
                case "\"": escaped += "&quot;"
                default: escaped.append(character)
                }
            }
            return escaped
        }
    }

    /// One file's line in a manifest.
    struct Record {
        struct Entry {
            let format: String
            let value: String
            let action: String
        }
        let path: String
        let size: Int64
        let modified: Date?
        let entries: [Entry]
    }

    /// Hex digests compare without regard to case — some tools write capitals. C4 IDs are
    /// base 58, where case is part of the value.
    static func same(_ a: String, _ b: String, format: String) -> Bool {
        format == "c4" ? a == b : a.lowercased() == b.lowercased()
    }

    /// Reads a file once and hashes it in each of `formats`.
    static func hashFile(_ url: URL, formats: [String]) throws -> [String: String] {
        let hashers = formats.compactMap { format in makeHasher(for: format).map { (format, $0) } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        #if canImport(Darwin)
        // Check what is on the disk, not what the cache remembers.
        _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
        #endif
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            for (_, hasher) in hashers { hasher.update(chunk) }
        }
        var results: [String: String] = [:]
        for (format, hasher) in hashers { results[format] = hasher.finalizedHex() }
        return results
    }

    // MARK: - Walking the folder

    struct Walk {
        struct File {
            let relative: String
            let url: URL
            let size: Int64
            let modified: Date?
        }
        var files: [File] = []
        /// Folders below the root with an `ascmhl` folder of their own.
        var nestedHistories: [String] = []
        /// Set (to the folder's relative path) when a folder could not be listed.
        var unreadableFolder: String?

        mutating func collect(_ directory: URL, relative: String, ignore: IgnoreSpec) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
                if unreadableFolder == nil { unreadableFolder = relative }
                return
            }
            for name in names.sorted() {
                let path = relative.isEmpty ? name : relative + "/" + name
                let url = directory.appendingPathComponent(name)
                guard let facts = FileFacts.probe(url.path, followLinks: false) else { continue }
                switch facts.kind {
                case .directory:
                    // History folders are never content, whatever the patterns say.
                    if name == ASCMHL.folderName || ignore.matches(path, isDirectory: true) { continue }
                    if FileFacts.probe(url.appendingPathComponent(ASCMHL.folderName).path,
                                       followLinks: false)?.kind == .directory {
                        nestedHistories.append(path)
                    } else {
                        collect(url, relative: path, ignore: ignore)
                    }
                case .regular:
                    if ignore.matches(path, isDirectory: false) { continue }
                    files.append(File(relative: path, url: url, size: facts.size, modified: facts.modified))
                case .symlink:
                    // Hashed by what it points to, as the reference implementation does. A link
                    // to a folder or to nothing has no content to hash.
                    if ignore.matches(path, isDirectory: false) { continue }
                    guard let target = FileFacts.probe(url.path, followLinks: true),
                          target.kind == .regular else { continue }
                    files.append(File(relative: path, url: url, size: target.size, modified: target.modified))
                case .other:
                    continue
                }
            }
        }
    }

    /// `lstat`/`stat` in one place, so walking a card is one system call per entry.
    struct FileFacts {
        enum Kind { case regular, directory, symlink, other }
        let kind: Kind
        let size: Int64
        let modified: Date?

        static func probe(_ path: String, followLinks: Bool) -> FileFacts? {
            var info = stat()
            let status = followLinks ? stat(path, &info) : lstat(path, &info)
            guard status == 0 else { return nil }
            let kind: Kind
            switch UInt32(info.st_mode) & 0o170000 {
            case 0o100000: kind = .regular
            case 0o040000: kind = .directory
            case 0o120000: kind = .symlink
            default: kind = .other
            }
            #if canImport(Darwin)
            let time = info.st_mtimespec
            #else
            let time = info.st_mtim
            #endif
            let modified = Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
            return FileFacts(kind: kind, size: Int64(info.st_size), modified: modified)
        }
    }

    /// The manifest's ignore patterns, in the subset of gitignore syntax manifests use: a
    /// pattern without a slash matches a name anywhere, one with a slash matches a path from the
    /// history's root, and a trailing slash limits it to folders. `*`, `?` and `[...]` work;
    /// `**` and `!` negation are not supported, and a negation is skipped rather than guessed at.
    struct IgnoreSpec {
        private struct Rule {
            let pattern: String
            let foldersOnly: Bool
            let anchored: Bool
        }
        private let rules: [Rule]

        init(_ patterns: [String]) {
            rules = patterns.compactMap { raw in
                var pattern = raw.trimmingCharacters(in: .whitespaces)
                guard !pattern.isEmpty, !pattern.hasPrefix("#"), !pattern.hasPrefix("!") else { return nil }
                var foldersOnly = false
                while pattern.hasSuffix("/") {
                    foldersOnly = true
                    pattern.removeLast()
                }
                var anchored = false
                if pattern.hasPrefix("/") {
                    anchored = true
                    pattern.removeFirst()
                }
                if pattern.contains("/") { anchored = true }
                guard !pattern.isEmpty else { return nil }
                return Rule(pattern: pattern, foldersOnly: foldersOnly, anchored: anchored)
            }
        }

        /// Whether the entry at `path` (relative to the history root) is ignored, by its own name
        /// or path — not by a folder it is in.
        func matches(_ path: String, isDirectory: Bool) -> Bool {
            let name = (path as NSString).lastPathComponent
            for rule in rules {
                if rule.foldersOnly && !isDirectory { continue }
                let subject = rule.anchored ? path : name
                if fnmatch(rule.pattern, subject, rule.anchored ? FNM_PATHNAME : 0) == 0 { return true }
            }
            return false
        }

        /// Whether a file is ignored, by its own name or by any folder it is in.
        func ignores(filePath path: String) -> Bool {
            let components = path.split(separator: "/").map(String.init)
            var prefix = ""
            for (index, component) in components.enumerated() {
                prefix = prefix.isEmpty ? component : prefix + "/" + component
                if matches(prefix, isDirectory: index < components.count - 1) { return true }
            }
            return false
        }
    }

    // MARK: - Reading an existing history

    struct ChainEntry {
        let sequence: Int
        let path: String
        let format: String
        let hash: String
    }

    enum HistoryError: LocalizedError {
        case missingChain
        case unreadableChain
        case missingManifest(String)
        case modifiedManifest(String)
        case unsupportedChainFormat(String)
        case unreadableManifest(String)

        var errorDescription: String? {
            switch self {
            case .missingChain:
                return "its ascmhl folder has no \(ASCMHL.chainFileName), so the history can't be checked."
            case .unreadableChain:
                return "its \(ASCMHL.chainFileName) could not be read."
            case .missingManifest(let name):
                return "the chain lists \(name), which is missing from the ascmhl folder."
            case .modifiedManifest(let name):
                return "\(name) no longer matches the chain — it was changed or damaged after it "
                    + "was written, so the history can't be trusted."
            case .unsupportedChainFormat(let format):
                return "the chain records manifests in \(format), which VeriCopy can't check."
            case .unreadableManifest(let name):
                return "\(name) could not be read as an ASC MHL manifest."
            }
        }
    }

    /// What the earlier generations of one history say.
    struct History {
        var chain: [ChainEntry] = []
        var latestGeneration = 0
        /// The newest generation's ignore patterns; nil when there is no generation yet.
        var ignorePatterns: [String]?
        /// Paths with an `original` entry in any generation.
        private var originals = Set<String>()
        /// Per path, the first value recorded in each format, oldest generation first.
        private var firstHashes: [String: [String: String]] = [:]
        /// Per path, the formats recorded, in the order first seen.
        private var recordedFormats: [String: [String]] = [:]
        private(set) var allPaths = Set<String>()

        func hasOriginal(_ path: String) -> Bool { originals.contains(path) }
        func firstHash(_ path: String, format: String) -> String? { firstHashes[path]?[format] }
        func formats(_ path: String) -> [String] { recordedFormats[path] ?? [] }

        /// Loads and checks the history at `root`: every generation the chain lists must be
        /// present and unchanged. Mirrors the reference implementation's checks.
        static func load(at root: URL) throws -> History {
            var history = History()
            let folder = root.appendingPathComponent(ASCMHL.folderName)
            guard FileFacts.probe(folder.path, followLinks: true)?.kind == .directory else { return history }

            let chainURL = folder.appendingPathComponent(ASCMHL.chainFileName)
            guard FileFacts.probe(chainURL.path, followLinks: true) != nil else { throw HistoryError.missingChain }
            guard let chainData = try? Data(contentsOf: chainURL),
                  let chain = ChainParser.parse(chainData) else { throw HistoryError.unreadableChain }
            history.chain = chain

            for entry in chain {
                let url = folder.appendingPathComponent(entry.path)
                guard let data = try? Data(contentsOf: url) else { throw HistoryError.missingManifest(entry.path) }
                guard let hasher = ASCMHL.makeHasher(for: entry.format) else {
                    throw HistoryError.unsupportedChainFormat(entry.format)
                }
                hasher.update(data)
                guard ASCMHL.same(hasher.finalizedHex(), entry.hash, format: entry.format) else {
                    throw HistoryError.modifiedManifest(entry.path)
                }
                history.latestGeneration = max(history.latestGeneration, entry.sequence)
            }

            // Every manifest in the folder, by generation — as the reference implementation reads
            // them, whether or not the chain lists them.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            var manifests: [(generation: Int, name: String)] = []
            for name in names where name.hasSuffix(".mhl") && !name.hasPrefix("._") {
                if let generation = generationNumber(of: String(name.dropLast(4))) {
                    manifests.append((generation, name))
                }
            }
            manifests.sort { $0.generation < $1.generation }

            for manifest in manifests {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent(manifest.name)),
                      let parsed = ManifestParser.parse(data) else {
                    throw HistoryError.unreadableManifest(manifest.name)
                }
                history.latestGeneration = max(history.latestGeneration, manifest.generation)
                history.ignorePatterns = parsed.patterns.isEmpty ? ASCMHL.defaultIgnorePatterns : parsed.patterns
                for record in parsed.hashes {
                    history.allPaths.insert(record.path)
                    for entry in record.entries {
                        if entry.action == "original" { history.originals.insert(record.path) }
                        if history.firstHashes[record.path]?[entry.format] == nil {
                            history.firstHashes[record.path, default: [:]][entry.format] = entry.value
                            history.recordedFormats[record.path, default: []].append(entry.format)
                        }
                    }
                }
            }
            return history
        }

        /// The generation number in a manifest's name: four or more digits, then optionally
        /// "_" and anything ("0003_A001_2024-05-01_101500Z").
        static func generationNumber(of stem: String) -> Int? {
            let digits = stem.prefix { $0.isASCII && $0.isNumber }
            guard digits.count >= 4, let number = Int(digits) else { return nil }
            let rest = stem.dropFirst(digits.count)
            guard rest.isEmpty || (rest.hasPrefix("_") && rest.count > 1) else { return nil }
            return number
        }
    }

    // MARK: - XML parsing

    /// Parses a manifest's file hashes and ignore patterns. Directory hashes are skipped.
    final class ManifestParser: NSObject, XMLParserDelegate {
        struct Entry {
            let format: String
            let value: String
            let action: String?
        }
        struct Hash {
            var path = ""
            var entries: [Entry] = []
        }

        private(set) var hashes: [Hash] = []
        private(set) var patterns: [String] = []
        private var stack: [String] = []
        private var current: Hash?
        private var text = ""
        private var action: String?

        static func parse(_ data: Data) -> (hashes: [Hash], patterns: [String])? {
            let delegate = ManifestParser()
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = true
            parser.delegate = delegate
            guard parser.parse(), delegate.stack.isEmpty else { return nil }
            return (delegate.hashes, delegate.patterns)
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let parent = stack.last
            stack.append(elementName)
            text = ""
            if elementName == "hash" && parent == "hashes" {
                current = Hash()
            } else if current != nil && parent == "hash" {
                action = attributeDict["action"]
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            stack.removeLast()
            let parent = stack.last
            if elementName == "hash" && parent == "hashes", let finished = current {
                if !finished.path.isEmpty { hashes.append(finished) }
                current = nil
            } else if current != nil && parent == "hash" {
                if elementName == "path" {
                    current?.path = text
                } else if elementName != "previousPath" && elementName != "metadata" {
                    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    current?.entries.append(Entry(format: elementName, value: value, action: action))
                }
            } else if elementName == "pattern" && parent == "ignore" && stack.contains("processinfo") {
                patterns.append(text)
            }
            text = ""
        }
    }

    /// Parses `ascmhl_chain.xml`.
    final class ChainParser: NSObject, XMLParserDelegate {
        private var entries: [ChainEntry] = []
        private var stack: [String] = []
        private var sequence: Int?
        private var path: String?
        private var format: String?
        private var digest: String?
        private var text = ""
        private var valid = true

        static func parse(_ data: Data) -> [ChainEntry]? {
            let delegate = ChainParser()
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = true
            parser.delegate = delegate
            guard parser.parse(), delegate.valid else { return nil }
            return delegate.entries
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            stack.append(elementName)
            text = ""
            if elementName == "hashlist" {
                sequence = attributeDict["sequencenr"].flatMap { Int($0) }
                path = nil
                format = nil
                digest = nil
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            stack.removeLast()
            if stack.last == "hashlist" {
                if elementName == "path" {
                    path = text
                } else {
                    format = elementName
                    digest = text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else if elementName == "hashlist" {
                if let sequence, let path, let format, let digest {
                    entries.append(ChainEntry(sequence: sequence, path: path, format: format, hash: digest))
                } else {
                    valid = false
                }
            }
            text = ""
        }
    }
}
