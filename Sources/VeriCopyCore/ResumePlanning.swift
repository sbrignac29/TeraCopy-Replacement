import Foundation

/// What an interrupted run had recorded about one file, handed to the engine when the job is
/// resumed. A file with nothing recorded has no prior state and is treated as new.
public enum PriorState: Sendable, Equatable {
    /// Writing had begun at the file's destination path; nothing more was recorded.
    case started
    /// Renamed into place with this source checksum; verification had not finished.
    case landed(checksum: String)
    /// Finished. `checksum` is nil for a same-volume rename, a symlink, or verify-mode symlink.
    case completed(status: ItemStatus, checksum: String?, message: String?)
    /// Skipped by the conflict policy.
    case skipped(message: String?)
    /// Failed. `checksum` is set when the copy had been renamed into place before it failed —
    /// a failed read-back, or a move whose source could not be deleted.
    case failed(checksum: String?, message: String?)
}

/// What a resume decided for one file.
public enum ResumeOutcome: Sendable, Equatable {
    /// Settled without copying anything.
    case keep(status: ItemStatus, checksum: String?, message: String)
    /// A move whose destination and source both proved to match `checksum`: delete the source,
    /// then the file is done.
    case keepAfterDeletingSource(checksum: String, message: String)
    /// Transfer the file again. With `overwrite`, whatever is at its destination path is
    /// replaced without asking — the path is this job's own, or one the user already chose to
    /// overwrite. Without it, the usual conflict policy applies.
    case redo(overwrite: Bool, note: String?)
    case fail(String)

    /// Whether the main copy loop still has work to do for this file.
    public var needsTransfer: Bool {
        if case .redo = self { return true }
        return false
    }

    public var overwritesWithoutAsking: Bool {
        if case .redo(true, _) = self { return true }
        return false
    }
}

/// The filesystem as `ResumeRules` sees it. The engine supplies one that really reads and
/// hashes; the tests supply one that answers from a table.
public protocol ResumeProbe {
    /// `lstat`-style: a dangling symlink exists.
    func exists(_ url: URL) -> Bool
    func isSymlink(_ url: URL) -> Bool
    func fileSize(_ url: URL) -> Int64?
    /// Hash of the file as it is on disk now, with the cache bypassed.
    func hashDestination(_ url: URL) async throws -> String
    func hashSource(_ url: URL) async throws -> String
}

/// Decides, file by file, what a resumed job does with what an interrupted run left behind.
///
/// Three rules run through all of it:
///
/// - **A record is a claim, not proof.** A file recorded as finished is skipped only after its
///   destination has been read back and still matches the checksum recorded for it. A file
///   that is missing or no longer matches is copied again — or, when the source has gone too,
///   failed with a message saying so.
/// - **A partial is never a finished file.** The engine removes any `.vcpart` an interrupted run
///   left before it calls these rules, so nothing here can mistake one for a copy.
/// - **A source is deleted only on proof.** A move deletes a source here only when the
///   destination and the source as it is *now* both hash to the same value. A source that
///   changed since it was copied is copied again, not deleted.
public enum ResumeRules {

    public static func decide(prior: PriorState?,
                              item: FileItem,
                              mode: TransferMode,
                              source: URL,
                              destination: URL,
                              algorithmName: String,
                              probe: ResumeProbe) async throws -> ResumeOutcome {
        let destinationExists = probe.exists(destination)
        let sourceExists = probe.exists(source)

        /// True when the destination reads back as `checksum`. A destination that cannot be read
        /// does not match; cancellation is passed on.
        func destinationMatches(_ checksum: String) async throws -> Bool {
            guard destinationExists else { return false }
            do {
                return try await probe.hashDestination(destination) == checksum
            } catch where isCancellation(error) {
                throw error
            } catch {
                return false
            }
        }

        // Verify mode writes nothing, so all it can carry over is a verdict: a file that
        // matched before is skipped if its destination still reads back the same.
        if mode == .verify {
            if case .completed(let status, let checksum?, let message) = prior, !item.isSymlink,
               try await destinationMatches(checksum) {
                return .keep(status: status, checksum: checksum,
                             message: rechecked(message, fallback: "\(algorithmName) match"))
            }
            return .redo(overwrite: false, note: prior == nil ? nil : "Checking again")
        }

        guard let prior else {
            // Nothing was recorded, so this file runs as new — unless a move finished it in
            // the moment before its record could be written.
            return unrecordedMove(mode: mode, sourceExists: sourceExists,
                                  destinationExists: destinationExists) ?? .redo(overwrite: false, note: nil)
        }

        if item.isSymlink {
            return symlinkOutcome(prior: prior, mode: mode, sourceExists: sourceExists,
                                  destinationIsSymlink: probe.isSymlink(destination), source: source)
        }

        /// Destination proved to match `checksum`. For a copy that is the end of it. A move
        /// still owes the source's deletion, and only if the source still is what was copied.
        func settleVerified(_ checksum: String) async throws -> ResumeOutcome {
            let verified = "\(algorithmName) verified after resume"
            guard mode == .move else {
                return .keep(status: .done, checksum: checksum, message: verified)
            }
            guard sourceExists else {
                return .keep(status: .done, checksum: checksum,
                             message: verified + "; source already removed")
            }
            if probe.fileSize(source) == item.size {
                let current: String?
                do {
                    current = try await probe.hashSource(source)
                } catch where isCancellation(error) {
                    throw error
                } catch {
                    return .fail("Verified at the destination, but the source could not be read "
                                 + "to confirm it before deleting it: \(error.localizedDescription)")
                }
                if current == checksum {
                    return .keepAfterDeletingSource(checksum: checksum, message: verified)
                }
            }
            return .redo(overwrite: true,
                         note: "The source changed after it was copied — copying it again")
        }

        /// The destination is missing or no longer matches.
        func copyAgain(_ why: String) -> ResumeOutcome {
            guard sourceExists else {
                return .fail("\(why), and the source is gone, so it cannot be copied again")
            }
            return .redo(overwrite: true, note: "\(why) — copying again")
        }

        switch prior {
        case .skipped(let message):
            return .keep(status: .skipped, checksum: nil, message: message ?? "Already exists in destination")

        case .completed(let status, let checksum?, let message):
            if try await destinationMatches(checksum) {
                return .keep(status: status, checksum: checksum,
                             message: rechecked(message, fallback: "\(algorithmName) verified"))
            }
            return copyAgain(destinationExists ? "No longer matches its \(algorithmName) checksum"
                                               : "Missing at the destination")

        case .completed(let status, nil, let message):
            // A same-volume move renamed it, so there was no data and is no checksum. All that
            // can be confirmed is that it is still there.
            if destinationExists {
                return .keep(status: status, checksum: nil,
                             message: (message ?? "Done") + " — still at the destination (no checksum to recheck)")
            }
            guard sourceExists else {
                return .fail("Missing at the destination, and the source is gone")
            }
            return .redo(overwrite: false, note: "Missing at the destination — transferring again")

        case .landed(let checksum):
            if try await destinationMatches(checksum) {
                return try await settleVerified(checksum)
            }
            return copyAgain(destinationExists ? "Did not match its \(algorithmName) checksum"
                                               : "Missing at the destination")

        case .failed(let checksum?, let message):
            // It had been renamed into place before it failed, so the destination is this job's
            // own copy. If it reads back correctly after all, there is nothing left to redo.
            if try await destinationMatches(checksum) {
                return try await settleVerified(checksum)
            }
            guard sourceExists else {
                return .fail(message ?? "Failed before the interruption, and the source is gone")
            }
            return .redo(overwrite: true, note: "Retrying — failed before the interruption")

        case .failed(nil, let message):
            // Failed before anything reached the destination path, so whatever is there now is
            // not this job's: the conflict policy decides, as it would for a new file.
            guard sourceExists else {
                return .fail("Source file is missing" + (message.map { " (earlier: \($0))" } ?? ""))
            }
            return .redo(overwrite: false, note: "Retrying — failed before the interruption")

        case .started:
            guard destinationExists else {
                guard sourceExists else { return .fail("Source file is missing") }
                return .redo(overwrite: false, note: "Interrupted mid-copy — copying again")
            }
            guard sourceExists else {
                // A move deletes a source only after its copy verifies, so a destination with no
                // source left means this file was moved — the record just never caught up. With
                // no checksum recorded, it cannot be re-proved.
                if mode == .move {
                    return .keep(status: .doneNoVerify, checksum: nil,
                                 message: "Moved before the interruption; the source was already "
                                    + "removed, so this copy could not be rechecked")
                }
                return .fail("Source file is missing, so the copy at the destination could not be checked")
            }
            // Either the copy finished and was renamed into place before the record caught up,
            // or the destination is a file the user chose to overwrite. Compare: identical means
            // the copy is good, whichever it was.
            let sourceHash: String
            do {
                sourceHash = try await probe.hashSource(source)
            } catch where isCancellation(error) {
                throw error
            } catch {
                return .fail("Could not read the source: \(error.localizedDescription)")
            }
            if try await destinationMatches(sourceHash) {
                if mode == .move {
                    return .keepAfterDeletingSource(checksum: sourceHash,
                                                    message: "\(algorithmName) verified after resume")
                }
                return .keep(status: .done, checksum: sourceHash,
                             message: "\(algorithmName) verified after resume")
            }
            return .redo(overwrite: true, note: "Interrupted mid-copy — copying again")
        }
    }

    /// A file a move had nothing recorded for, whose source is gone and whose destination is
    /// there: the move got that far, and its record did not. Kept, honestly marked unverified,
    /// rather than sent back through a conflict prompt for a file that cannot be copied anyway.
    public static func unrecordedMove(mode: TransferMode, sourceExists: Bool,
                                      destinationExists: Bool) -> ResumeOutcome? {
        guard mode == .move, !sourceExists, destinationExists else { return nil }
        return .keep(status: .doneNoVerify, checksum: nil,
                     message: "Source already gone and the file is at the destination — "
                        + "moved before the interruption, not rechecked")
    }

    private static func symlinkOutcome(prior: PriorState, mode: TransferMode, sourceExists: Bool,
                                       destinationIsSymlink: Bool, source: URL) -> ResumeOutcome {
        switch prior {
        case .skipped(let message):
            return .keep(status: .skipped, checksum: nil, message: message ?? "Already exists in destination")
        case .completed(let status, _, let message) where destinationIsSymlink:
            return .keep(status: status, checksum: nil,
                         message: (message ?? "Symlink copied") + " — still at the destination")
        default:
            if !sourceExists {
                if mode == .move && destinationIsSymlink {
                    return .keep(status: .doneNoVerify, checksum: nil,
                                 message: "Symlink moved before the interruption")
                }
                return .fail("Source symlink is missing")
            }
            // A symlink is a path, not data: making it again costs nothing, and the conflict
            // policy covers anything else now sitting at its name.
            return .redo(overwrite: false, note: nil)
        }
    }

    private static func rechecked(_ message: String?, fallback: String) -> String {
        (message ?? fallback) + " — rechecked after resume"
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case TransferError.cancelled = error { return true }
        return false
    }
}

// MARK: - Before resuming

/// Checks, before a resume touches anything, that the job can still run safely where it was
/// left: the destination is there, writable, and the same drive; every source that still has
/// work to give is there and on the same drive; and the destination is not inside a source.
///
/// Read-only. A blocked report leaves the job interrupted, with the reasons shown, so the user
/// can plug the drive back in and try again.
public enum ResumePreflight {

    public struct Report: Sendable, Equatable {
        /// Reasons the resume cannot go ahead. Each says what to do about it.
        public var problems: [String] = []
        /// Things the user should know that do not stop the resume.
        public var notes: [String] = []

        public init() {}

        public var isBlocked: Bool { !problems.isEmpty }
    }

    /// The questions the check asks of the filesystem. Injectable for tests.
    public struct Probe: Sendable {
        public var exists: @Sendable (String) -> Bool
        public var isDirectory: @Sendable (String) -> Bool
        public var isWritable: @Sendable (String) -> Bool
        public var volumeID: @Sendable (String) -> String?

        public init(exists: @escaping @Sendable (String) -> Bool,
                    isDirectory: @escaping @Sendable (String) -> Bool,
                    isWritable: @escaping @Sendable (String) -> Bool,
                    volumeID: @escaping @Sendable (String) -> String?) {
            self.exists = exists
            self.isDirectory = isDirectory
            self.isWritable = isWritable
            self.volumeID = volumeID
        }

        public static let live = Probe(
            exists: { path in
                var info = stat()
                return lstat(path, &info) == 0
            },
            isDirectory: { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            },
            isWritable: { FileManager.default.isWritableFile(atPath: $0) },
            volumeID: { ResumePreflight.volumeIdentifier(atPath: $0) }
        )
    }

    /// The volume's UUID, which survives a remount, unlike the `/Volumes/…` path. Nil when the
    /// filesystem does not have one (many network and FAT volumes) — the check is then skipped.
    public static func volumeIdentifier(atPath path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        return (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }

    public static func check(_ record: JobRecord, probe: Probe = .live) -> Report {
        var report = Report()
        guard let mode = TransferMode(rawValue: record.mode) else {
            report.problems.append("The saved job has a transfer mode this version does not know.")
            return report
        }
        let writes = mode != .verify

        // ── Destination ───────────────────────────────────────────────
        let destination = record.destination
        let destinationName = (destination as NSString).lastPathComponent
        if !probe.exists(destination) {
            report.problems.append(
                "The destination folder “\(destinationName)” is not available (\(destination)). "
                + "If it is on an external drive, connect the drive, then press Resume again.")
        } else if !probe.isDirectory(destination) {
            report.problems.append("The destination \(destination) is no longer a folder.")
        } else {
            if writes && !probe.isWritable(destination) {
                report.problems.append(
                    "VeriCopy cannot write to the destination \(destination). Check that the drive "
                    + "is not read-only or locked and that you have permission, then try again.")
            }
            if let saved = record.destinationVolume, let now = probe.volumeID(destination), saved != now {
                report.problems.append(
                    "A different drive is mounted at \(destination) than the one this job was "
                    + "copying to. Connect the original drive, then press Resume again.")
            }
        }

        // A destination inside a source would make the copy feed on itself.
        if writes {
            for root in record.sources where isSameOrInside(destination, root.path) {
                report.problems.append("The destination \(destination) is inside the source \(root.path).")
            }
        }

        // ── Sources ───────────────────────────────────────────────────
        // Only files that still have to be read hold a source to account. A finished file is
        // rechecked against its destination alone, and a move's landed file may have lost its
        // source legitimately — that is what moving is.
        func needsSource(_ item: JobRecord.Item) -> Bool {
            switch item.stage {
            case .pending, .started, .failed: return true
            case .landed, .done, .doneNoVerify, .skipped: return false
            }
        }

        var missingRoots = Set<String>()
        for root in record.sources {
            let waiting = record.items.filter { needsSource($0) && isSameOrInside($0.source, root.path) }.count
            guard waiting > 0 else { continue }
            let name = (root.path as NSString).lastPathComponent
            if !probe.exists(root.path) {
                missingRoots.insert(root.path)
                // A same-volume move renames a single-file source away entirely. When that
                // source was on the destination's own drive — which is plainly connected — and
                // everything still waiting on it is at the destination already, the move got
                // there and the record did not. Anything else may be a drive that is unplugged.
                if mode == .move, let saved = root.volume, saved == record.destinationVolume,
                   record.items.allSatisfy({ item in
                       !(needsSource(item) && isSameOrInside(item.source, root.path))
                           || probe.exists(destinationPath(of: item, in: record))
                   }) {
                    report.notes.append(
                        "“\(name)” is no longer at its source but is at the destination: it was "
                        + "moved before the interruption and will be kept as moved.")
                    continue
                }
                report.problems.append(
                    "The source “\(name)” is not available (\(root.path)), and \(waiting) "
                    + "file\(waiting == 1 ? "" : "s") still need\(waiting == 1 ? "s" : "") it. "
                    + "If it is on an external drive, connect the drive, then press Resume again.")
            } else if let saved = root.volume, let now = probe.volumeID(root.path), saved != now {
                missingRoots.insert(root.path)
                report.problems.append(
                    "A different drive is mounted at \(root.path) than the one this job was "
                    + "copying from. Connect the original drive, then press Resume again.")
            }
        }

        // Single files gone from a source that is otherwise there do not stop the job: each one
        // fails on its own when its turn comes, like any unreadable file.
        var missingFiles = 0
        for item in record.items where needsSource(item) {
            if missingRoots.contains(where: { isSameOrInside(item.source, $0) }) { continue }
            if !probe.exists(item.source) { missingFiles += 1 }
        }
        if missingFiles > 0 {
            let files = "\(missingFiles) file\(missingFiles == 1 ? " is" : "s are")"
            report.notes.append(mode == .move
                ? "\(files) no longer at the source. Any already at the destination are kept as "
                    + "moved; the rest will be marked failed."
                : "\(files) no longer at the source and will be marked failed.")
        }
        return report
    }

    /// Where a recorded file lands, honouring a Keep Both name.
    static func destinationPath(of item: JobRecord.Item, in record: JobRecord) -> String {
        let natural = (record.destination as NSString).appendingPathComponent(item.relativePath)
        guard let renamed = item.destinationName else { return natural }
        return ((natural as NSString).deletingLastPathComponent as NSString).appendingPathComponent(renamed)
    }

    /// Path containment by component, never by string prefix: "/Volumes/A" is a string prefix
    /// of "/Volumes/AB".
    static func isSameOrInside(_ path: String, _ root: String) -> Bool {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        let rootParts = URL(fileURLWithPath: root).standardizedFileURL.pathComponents
        return parts.count >= rootParts.count && Array(parts.prefix(rootParts.count)) == rootParts
    }
}
