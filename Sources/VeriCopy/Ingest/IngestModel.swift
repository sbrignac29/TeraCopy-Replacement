import Foundation
import VeriCopyCore

// The Visual Ingest data model. Plain value types, all Codable, so a project and every leg's
// outcome can be written to projects.json and read back after a relaunch. Nothing in here
// copies, reads a card or touches the queue: that is ProjectCoordinator's job.

// MARK: - Destinations

/// Where a drive sits in the chain. Exactly one primary; backups are numbered from 1.
enum DestinationRole: Codable, Hashable {
    case primary
    case backup(Int)

    /// Small uppercase badge for drive tiles ("PRIMARY", "BACKUP 1").
    var badge: String {
        switch self {
        case .primary: return "PRIMARY"
        case .backup(let n): return "BACKUP \(n)"
        }
    }

    /// Title-case form for sentences and legends ("Primary", "Backup 1").
    var title: String {
        switch self {
        case .primary: return "Primary"
        case .backup(let n): return "Backup \(n)"
        }
    }

    var isPrimary: Bool { self == .primary }
}

/// A drive (or a folder on one) that every card is copied to.
///
/// The app is not sandboxed, so a plain path is enough to reach the drive again. The volume
/// UUID guards against a different drive being mounted under the same name: if the UUID no
/// longer matches, the destination counts as disconnected rather than silently receiving
/// copies meant for another disk.
struct IngestDestination: Codable, Identifiable, Hashable {
    var id = UUID()
    var role: DestinationRole
    /// What the board calls the drive ("Working SSD").
    var name: String
    /// The folder the folder template is built under.
    var rootPath: String
    var volumeUUID: String?

    var rootURL: URL { URL(fileURLWithPath: rootPath, isDirectory: true) }
}

/// Where the backup legs read from.
enum BackupSource: String, Codable, CaseIterable {
    /// Backups copy the verified primary copy, so the card can come out sooner.
    case primaryCopy
    /// Every leg reads the card itself.
    case card
}

/// One level of the per-card folder path on each drive.
enum FolderToken: String, Codable, CaseIterable, Identifiable {
    case project, date
    /// The shooting day's label: "Day 01".
    case day
    case camera, card
    /// The name the camera gave the card, or the slot label when it isn't known.
    case reel

    /// Project / date / camera / card. Not every token: `reel` is something to opt in to.
    static let defaultTemplate: [FolderToken] = [.project, .date, .camera, .card]

    var id: String { rawValue }

    var label: String {
        switch self {
        case .project: return "Project"
        case .date: return "Shoot date"
        case .camera: return "Camera"
        case .card: return "Card"
        case .reel: return "Reel"
        case .day: return "Day"
        }
    }
}

// MARK: - Cards

/// What VeriCopy recorded about a card when it was assigned to a slot.
struct CardIdentity: Codable, Hashable {
    var volumeUUID: String?
    var volumeName: String
    /// Where it was mounted when assigned. Used to find it again only when it has no UUID.
    var mountPath: String
    var usedBytes: Int64
    var totalBytes: Int64?
    /// Visible top-level entries at assignment time (DCIM, CLIPS001, …).
    var topLevelNames: [String]
    /// The reel name the camera gave it, when that is certain. Optional so projects saved
    /// before it existed still load.
    var reelName: String? = nil
}

/// A card that is mounted right now. Built by CardWatcher from volume metadata and a listing
/// of the top-level folder names, which is all VeriCopy may read before the card is assigned.
struct DetectedCard: Identifiable, Hashable {
    let url: URL
    let volumeUUID: String?
    let name: String
    let totalBytes: Int64?
    let availableBytes: Int64?
    let topLevelNames: [String]
    /// The file system, e.g. "ExFAT", when the volume reports it.
    var format: String? = nil
    /// Its folders or files are ones a camera writes, rather than just being removable media.
    var isRecognized = true

    /// Stable across remounts when the volume has a UUID.
    var id: String { volumeUUID ?? url.path }

    var usedBytes: Int64 {
        guard let total = totalBytes else { return 0 }
        return max(0, total - (availableBytes ?? 0))
    }

    /// The camera folders found at the top level (DCIM, PRIVATE, CLIPS001…).
    var cameraFolders: [String] { topLevelNames.filter(CardDetection.isCameraFolder) }

    var identity: CardIdentity {
        CardIdentity(volumeUUID: volumeUUID, volumeName: name, mountPath: url.path,
                     usedBytes: usedBytes, totalBytes: totalBytes, topLevelNames: topLevelNames,
                     reelName: reelName)
    }

    /// The reel name the camera gave this card, from names already listed.
    var reelName: String? { CardDetection.reelName(topLevelNames: topLevelNames, volumeName: name) }

    /// A folder chosen by hand to stand in for a card: one the watcher didn't offer (a card
    /// it doesn't recognise, a volume it skips, or a folder on any drive). A volume's root is
    /// described the way CardWatcher describes a card, so it is found again by its UUID when
    /// it remounts. Any other folder is found again by its path, and its size is what is in
    /// it. Lists the folder and, for a plain folder, walks it to add up sizes: call it off the
    /// main thread.
    static func chosenFolder(_ url: URL) -> DetectedCard {
        let url = url.standardizedFileURL
        let keys: Set<URLResourceKey> = [.isVolumeKey, .volumeNameKey, .volumeUUIDStringKey,
                                         .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeLocalizedFormatDescriptionKey]
        let values = try? url.resourceValues(forKeys: keys)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
            .filter(CardDetection.isCopyable)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let recognized = CardDetection.looksLikeCard(names)
        if values?.isVolume == true {
            return DetectedCard(url: url,
                                volumeUUID: values?.volumeUUIDString,
                                name: values?.volumeName ?? url.lastPathComponent,
                                totalBytes: values?.volumeTotalCapacity.map(Int64.init),
                                availableBytes: values?.volumeAvailableCapacity.map(Int64.init),
                                topLevelNames: names,
                                format: values?.volumeLocalizedFormatDescription,
                                isRecognized: recognized)
        }
        return DetectedCard(url: url, volumeUUID: nil, name: url.lastPathComponent,
                            totalBytes: folderSize(url), availableBytes: 0,
                            topLevelNames: names, isRecognized: recognized)
    }

    /// Bytes in the files under `url`, hidden ones included, symbolic links not followed.
    static func folderSize(_ url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys,
                                                          options: [], errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    /// Whether this is the card recorded in `identity`.
    func matches(_ identity: CardIdentity) -> Bool {
        if let mine = volumeUUID, let theirs = identity.volumeUUID { return mine == theirs }
        return url.path == identity.mountPath && name == identity.volumeName
    }

    /// Whether the card still holds what it held when `identity` was recorded: the same
    /// top-level folders and about the same space used. macOS adds a few small files of its
    /// own when a card mounts, hence the slack. A card formatted, or shot on again, fails
    /// this even when it kept its volume UUID, as it does on some cameras.
    func looksUnchanged(since identity: CardIdentity) -> Bool {
        guard Set(topLevelNames) == Set(identity.topLevelNames) else { return false }
        guard totalBytes != nil else { return true }
        let slack = max(Int64(16 * 1024 * 1024), identity.usedBytes / 200)
        return abs(usedBytes - identity.usedBytes) <= slack
    }
}

/// Pure rules for recognising a camera card and choosing what to copy from it.
enum CardDetection {
    /// Top-level folder names that mark a camera card. Add to these lists to recognise more.
    static let markerNames: Set<String> = [
        "DCIM",                                   // nearly every stills and hybrid camera, drones, GoPro
        "PRIVATE", "M4ROOT", "XDROOT", "BPAV", "MP_ROOT", // Sony
        "AVCHD", "BDMV",                          // AVCHD, any brand
        "CONTENTS",                               // Canon Cinema EOS, Panasonic P2
        "CINEMA",                                 // Sigma fp
        "NCFL",                                   // Nikon
        "SD_VIDEO", "EXTMOV",                     // JVC
    ]
    /// Folders named after the reel or clip, so matched by pattern: RED, ARRI, Blackmagic
    /// CinemaDNG and Kinefinity.
    static let reelPatterns = [
        #"^.+\.RD[MC]$"#, #"^[A-Z]\d{3}R[0-9A-Z]{3}$"#, #"^[A-Z]_\d{4}_[0-9A-Z]{4}$"#,
        #"^.+_C\d{3,4}$"#, #"^KINE-.+$"#,
    ]
    /// Clips some cameras (Blackmagic above all) write straight to the top of the card.
    static let footagePattern = #"^.+\.(BRAW|R3D|ARI|ARX|CRM|NEV|MXF|INSV)$|^.+_C\d{3,4}\.(MOV|MP4)$"#
    /// How each brand writes a reel name at the top of a card. The first group is the reel;
    /// `letterNamesCamera` is whether its first letter says which camera shot it. Stricter
    /// than `reelPatterns`: those only ask "is this a card?", where a wrong yes is harmless.
    private static let reelNamePatterns: [(pattern: String, letterNamesCamera: Bool)] = [
        (#"^([A-Z]\d{3}R[0-9A-Z]{3})$"#, true),                          // ARRI: A001R2AB
        (#"^([A-Z]_\d{4}_[0-9A-Z]{4})$"#, true),                         // ARRI ALEXA 35: A_0001_12NR
        (#"^([A-Z]\d{3}_\d{4}[0-9A-Z]{2})\.RDM$"#, true),                // RED: A001_1208AB.RDM
        (#"^([A-Z]\d{3})_\d{8}_C\d{3,4}\.(?:BRAW|MOV|MP4)$"#, true),     // Blackmagic: A001_08151230_C001.braw
        (#"^KINE-([A-Z]\d{3})-C\d{3,4}-\d{6}$"#, false),                // Kinefinity: KINE-A001-C001-261208
    ]
    /// Volume names that can only be a reel name. Used when nothing on the card says otherwise.
    private static let reelVolumePatterns: [(pattern: String, letterNamesCamera: Bool)] = [
        (#"^([A-Z]\d{3}R[0-9A-Z]{3})$"#, true),
        (#"^([A-Z]_\d{4}_[0-9A-Z]{4})$"#, true),
        (#"^([A-Z]\d{3}_\d{4}[0-9A-Z]{2})$"#, true),
    ]

    /// The reel name the camera gave a card, from its top-level names and volume name alone.
    /// Nil unless everything that names a reel agrees: a wrong reel name is worse than none.
    static func reelName(topLevelNames: [String], volumeName: String) -> String? {
        reel(topLevelNames: topLevelNames, volumeName: volumeName)?.name
    }

    /// The letter of the camera that shot the card ("B" for B004R1XY), when its reel name says.
    static func reelCameraLetter(topLevelNames: [String], volumeName: String) -> String? {
        guard let reel = reel(topLevelNames: topLevelNames, volumeName: volumeName),
              reel.letterNamesCamera else { return nil }
        return String(reel.name.prefix(1))
    }

    private static func reel(topLevelNames: [String],
                             volumeName: String) -> (name: String, letterNamesCamera: Bool)? {
        func find(_ text: String, in patterns: [(pattern: String, letterNamesCamera: Bool)])
            -> (name: String, letterNamesCamera: Bool)? {
            let upper = text.uppercased()
            for (pattern, letter) in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: upper, range: NSRange(upper.startIndex..., in: upper)),
                      let range = Range(match.range(at: 1), in: upper) else { continue }
                return (String(upper[range]), letter)
            }
            return nil
        }
        let onCard = topLevelNames.compactMap { find($0, in: reelNamePatterns) }
        let onVolume = find(volumeName.trimmingCharacters(in: .whitespaces), in: reelVolumePatterns)
        if let first = onCard.first {
            guard onCard.allSatisfy({ $0.name == first.name }) else { return nil }
            // A volume name that is a reel name too must be the same reel.
            if let onVolume, onVolume.name != first.name { return nil }
            return first
        }
        // Another kind of camera's card, whatever it is called.
        if topLevelNames.contains(where: { markerNames.contains($0.uppercased()) }) { return nil }
        return onVolume
    }

    /// Prefixes for numbered folders (CLIPS001, CLIPS002, …).
    static let markerPrefixes: [String] = ["CLIPS"]

    /// Entries never copied off a card: system bookkeeping that often fails to scan, raises a
    /// scan-error alert and means nothing to an editor.
    static let ignoredNames: Set<String> = [
        ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems", ".DocumentRevisions-V100",
        "System Volume Information", "$RECYCLE.BIN",
    ]

    static func isCameraFolder(_ name: String) -> Bool {
        let upper = name.uppercased()
        return markerNames.contains(upper) || markerPrefixes.contains { upper.hasPrefix($0) }
            || reelPatterns.contains { matches(upper, $0) }
    }

    private static func matches(_ upper: String, _ pattern: String) -> Bool {
        upper.range(of: pattern, options: .regularExpression) != nil
    }

    /// Whether a volume's top-level names look like a camera wrote them.
    static func looksLikeCard(_ names: [String]) -> Bool {
        names.contains { isCameraFolder($0) || matches($0.uppercased(), footagePattern) }
    }

    /// Whether to offer a volume as a card. Removable media that isn't a disk image always is,
    /// recognised or not, so a camera VeriCopy has never heard of still works. Nothing is read
    /// from it, or assigned, until the user does so.
    ///
    /// A fixed external disk (`fixedDisk`) needs more: a camera *folder* at the top. Some
    /// CFexpress readers say they are fixed, non-ejectable USB disks, exactly as backup drives
    /// do, and backup drives often hold a loose clip or two at the top (a .CRM, say). A camera
    /// folder (DCIM, CONTENTS, PRIVATE…) at the root is what tells the card apart.
    static func offersAsCard(names: [String], removable: Bool, fixedDisk: Bool = false,
                             diskImage: Bool) -> Bool {
        if fixedDisk { return names.contains(where: isCameraFolder) }
        return looksLikeCard(names) || (removable && !diskImage && !names.isEmpty)
    }

    /// A card's "shape": the camera folders it carries, with numbered ones collapsed
    /// (CLIPS001 → CLIPS*). Two cards from the same camera have the same signature.
    static func signature(of names: [String]) -> [String] {
        let normalized = names.filter(isCameraFolder).map { name -> String in
            let upper = name.uppercased()
            if let prefix = markerPrefixes.first(where: { upper.hasPrefix($0) }) { return prefix + "*" }
            // Reel names differ from card to card, so the pattern stands for them.
            return reelPatterns.first { matches(upper, $0) } ?? upper
        }
        return Array(Set(normalized)).sorted()
    }

    /// Whether an entry is copied: visible, not system bookkeeping, not an AppleDouble file.
    /// Whether a mounted volume could be a camera card, from what macOS reports about it.
    /// Removable media always can: a card in a Mac's built-in SD slot reports itself as
    /// internal *and* removable. Otherwise it must be an external disk: usually an ejectable one
    /// (a USB card reader), but some CFexpress readers report a fixed, non-ejectable disk, so
    /// those count too and `offersAsCard` asks them for a camera folder. The startup disk and
    /// other fixed internal drives never count, and neither do network volumes.
    static func isCardVolume(removable: Bool?, ejectable: Bool?, isInternal: Bool?, local: Bool?) -> Bool {
        guard local != false else { return false }
        if removable == true { return true }
        return isInternal != true
    }

    /// An external disk that says it is neither removable nor ejectable: a backup drive, or a
    /// CFexpress reader that reports itself like one.
    static func isFixedDisk(removable: Bool?, ejectable: Bool?) -> Bool {
        removable != true && ejectable != true
    }

    static func isCopyable(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.hasPrefix("._") && !ignoredNames.contains(name)
    }

    /// The top-level entries of a folder, in name order. Includes ones a camera marked hidden
    /// (FAT and exFAT have a flag for it): leaving those out would lose them without a word. These are a card leg's
    /// sources: copying them (rather than the volume root) keeps the folders exactly as the
    /// camera wrote them, because SourceScanner names each path after its top-level folder.
    static func visibleTopLevelEntries(of folder: URL, excluding excluded: Set<String> = []) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [])) ?? []
        return entries
            .filter { isCopyable($0.lastPathComponent) && !excluded.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

// MARK: - Legs

/// One card going to one destination.
enum LegState: Codable, Equatable {
    case notStarted
    case waitingForDrive
    case waitingForCard
    case queued
    case running
    case verified
    /// The number of files that need attention.
    case failed(Int)
    /// A backup held because the primary copy failed.
    case held
    case cancelled
    /// Was queued or running when VeriCopy quit.
    case interrupted

    /// A job exists (or is about to) and has not finished.
    var isInFlight: Bool { self == .queued || self == .running }

    /// Re-queue is offered for these.
    var canRequeue: Bool {
        switch self {
        case .interrupted, .cancelled, .notStarted: return true
        default: return false
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// A file that kept a leg from verifying.
struct LegFailure: Codable, Hashable {
    enum Kind: String, Codable {
        /// The engine failed to copy or verify it. Retry Failed Files can fix it.
        case copy
        /// The engine passed it, but its checksum differs from the one read off the card.
        case hashMismatch
        /// Never read back: skipped because it already existed, or copied with verification off.
        case unverified
    }

    /// Relative to the card folder, as the camera wrote it ("DCIM/100CANON/IMG_0001.CR3").
    var relativePath: String
    var size: Int64
    var message: String
    var kind: Kind
}

/// How a leg's checksums compare with the ones the primary leg read off the card.
struct HashCheck: Codable, Equatable {
    /// Files on the card (per the primary leg's checksums).
    var total: Int
    var matched: Int
    /// Present on both, with different checksums.
    var mismatched: Int
    /// In the card's list but not verified on this drive.
    var missing: Int
    /// Verified on this drive but not in the card's list (only after a failed primary).
    var extra: Int

    var isComplete: Bool { total > 0 && matched == total && mismatched == 0 && missing == 0 && extra == 0 }

    /// Compares a leg's checksums against the primary's.
    static func compare(primary: [String: String], leg: [String: String]) -> HashCheck {
        var check = HashCheck(total: primary.count, matched: 0, mismatched: 0, missing: 0, extra: 0)
        for (path, expected) in primary {
            guard let actual = leg[path] else { check.missing += 1; continue }
            if actual.caseInsensitiveCompare(expected) == .orderedSame { check.matched += 1 } else { check.mismatched += 1 }
        }
        check.extra = leg.keys.filter { primary[$0] == nil }.count
        return check
    }
}

struct Leg: Codable, Identifiable, Equatable {
    var id = UUID()
    var destinationID: UUID
    var state: LegState = .notStarted
    var fileCount = 0
    var verifiedCount = 0
    var totalBytes: Int64 = 0
    var startedAt: Date?
    var finishedAt: Date?
    /// Time the engine spent, from the job's summary.
    var elapsed: TimeInterval?
    var manifestPath: String?
    var hashCheck: HashCheck?
    var failures: [LegFailure] = []
    /// One line explaining the state, when it needs explaining.
    var note: String?
    /// A job of this leg has been set to copy into its card folder, so files found there are
    /// this card's and may be replaced. Optional so projects saved before it still load.
    var claimedFolder: Bool?
    /// Failed because what it copies from held no files (an empty or freshly formatted card).
    var nothingToCopy: Bool?

    /// The leg's queue job. A job stopped by a quit or an unplugged drive comes back with the
    /// same id, which is how the leg finds it again.
    var jobID: UUID?
    /// The job leaves files out on purpose (a backup of a partly verified primary), so it
    /// can't be checked against everything in its source.
    var copiesSubset: Bool?
    /// Unfinished one-file jobs: job id → card-relative path.
    var itemJobs: [String: String]?
    /// What the scan couldn't read. Kept with the leg because a resumed job starts from its
    /// saved file list, and must not forget that the list was incomplete.
    var scanProblems: [String]?
    /// How many files the leg's ASC MHL was written for. Nil when there is none.
    var mhlFileCount: Int?
    /// An ASC MHL is due and not yet on the drive.
    var mhlPending: Bool?

    init(destinationID: UUID) {
        self.destinationID = destinationID
    }

    /// Whether the whole leg can be copied again: it stopped, or it failed in a way that
    /// Retry Failed Files has nothing to retry (the scan missed files, or the drive was full).
    var canRequeue: Bool {
        state.canRequeue || (state.isFailed && !failures.contains { $0.kind == .copy || $0.kind == .hashMismatch })
    }

    /// Whether the files in this leg's card folder are its own. A leg saved before
    /// `claimedFolder` existed counts as its own once it ever started or finished a job.
    var ownsFolder: Bool {
        claimedFolder == true || startedAt != nil || finishedAt != nil
    }

    /// The failures Retry Failed Files can fix by copying the file again.
    var retryablePaths: [String] {
        failures.filter { $0.kind == .copy || $0.kind == .hashMismatch }.map(\.relativePath)
    }

    /// Back to a clean slate before a fresh job. Keeps `claimedFolder`.
    mutating func resetResults() {
        fileCount = 0
        verifiedCount = 0
        totalBytes = 0
        startedAt = nil
        finishedAt = nil
        elapsed = nil
        hashCheck = nil
        failures = []
        note = nil
        nothingToCopy = nil
        jobID = nil
        copiesSubset = nil
        itemJobs = nil
        scanProblems = nil
        mhlFileCount = nil
        mhlPending = nil
    }
}

/// A card taken off its slot, so that putting the same card back can carry on in the folders
/// its copies already went to.
struct RemovedCard: Codable {
    var card: CardIdentity
    /// Paths of the card folders its copies were set to go into.
    var folders: [String]
    /// The day it was on, so putting it back finds the same folders. Optional so projects
    /// saved before shooting days still load.
    var dayID: UUID?
}

/// A slot's second read of its card, for projects with "Read the card a second time and
/// compare" on. Not a leg: it copies nothing to any drive, so it has no segment on the leg bar.
struct CardCheck: Codable {
    /// Also names the private file of checksums the second read confirmed.
    var id = UUID()
    var state: LegState = .notStarted
    var jobID: UUID?
    /// Files whose second read matched the first.
    var matched = 0
    /// Files the primary copy holds, which is what is read again.
    var total = 0
    /// Files that read differently, or couldn't be read, the second time.
    var failures: [LegFailure] = []
    /// Files copied again from the card because of a mismatch. If one still disagrees after
    /// that, the card or its reader is at fault.
    var copiedAgain: [String]?
    var note: String?
    var finishedAt: Date?
}

/// Where a card's offload report was written, and what it said.
struct SlotReport: Codable {
    /// The report on the primary drive (else the first drive it reached): PDF, else HTML.
    var path: String
    /// The card's status it was written with. A report is written again when that changes.
    var outcome: String
    var writtenAt: Date
}

/// One day of a shoot. A project starts with one; New Day adds the next.
struct ShootingDay: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    /// "Day 01". The user can rename it.
    var label: String

    static func label(number: Int) -> String { "Day " + String(format: "%02d", number) }
}

struct CardSlot: Codable, Identifiable {
    var id = UUID()
    /// Prefix plus a three-digit index: A001, A002…
    var label: String
    var card: CardIdentity?
    var assignedAt: Date?
    /// One leg per destination, in the project's destination order.
    var legs: [Leg]
    /// The user chose to back up a failed primary's verified files anyway.
    var backupsReleased = false
    /// The last card removed from this slot. Optional so projects saved before it still load.
    var removedCard: RemovedCard?
    /// The folder `{Reel}` stands for, settled when the card is assigned so its path never
    /// changes after. Nil in a project that doesn't use `{Reel}`.
    var reelFolder: String?
    /// The shooting day the card was assigned on. Nil for an empty slot, and for a card
    /// assigned before shooting days existed, which belongs to the first day.
    var dayID: UUID?
    /// The second read of the card, when the project asks for one.
    var cardCheck: CardCheck?
    /// The card's offload report, once one is written.
    var report: SlotReport?

    func leg(for destinationID: UUID) -> Leg? { legs.first { $0.destinationID == destinationID } }

    /// Whether the copy to the primary drive has verified.
    func primaryVerified(in project: IngestProject) -> Bool {
        legs.contains { $0.destinationID == project.primary?.id && $0.state == .verified }
    }

    /// No card was ever assigned and no copy started, so the slot can be removed safely.
    var isUnused: Bool { card == nil && legs.allSatisfy { $0.state == .notStarted } }
}

struct Camera: Codable, Identifiable {
    var id = UUID()
    var label: String
    var model: String
    var cardPrefix: String
    var slots: [CardSlot]
    /// Learned from the first card assigned to this camera; see CardDetection.signature.
    var signature: [String]?

    /// How many slots must stay: everything up to the last one that has been used. Only unused
    /// slots at the end can be removed, so labels never shift under a card already assigned.
    var slotsInUse: Int {
        (slots.lastIndex { !$0.isUnused }).map { $0 + 1 } ?? 0
    }

    static func slotLabel(prefix: String, index: Int) -> String {
        prefix + String(format: "%03d", index)
    }
}

// MARK: - Project

struct IngestProject: Codable, Identifiable {
    var id = UUID()
    var name: String
    /// The first day's date. Kept in step with `days` so an older build, which knows only
    /// this, can still read the project.
    var shootDate: Date
    /// Nil until the project has more than its first day, or one is renamed. See `days`.
    var shootingDays: [ShootingDay]?
    /// The day new cards are assigned to. Nil means the last one.
    var currentDayID: UUID?
    var cameras: [Camera] = []
    /// Exactly one `.primary` first, then `.backup(1…3)`.
    var destinations: [IngestDestination] = []
    var backupSource: BackupSource = .primaryCopy
    var folderTemplate: [FolderToken] = FolderToken.defaultTemplate
    /// Stored by raw value: the core enums are not Codable and this keeps them that way.
    var algorithmName: String = HashAlgorithm.sha256.rawValue
    var verificationName: String = VerificationPolicy.perFile.rawValue
    var writeManifests = true
    /// Optional so projects saved before it existed still load. See `writesASCMHL`.
    var ascMHL: Bool?
    var startOnAssign = true
    /// Optional so projects saved before it existed still load. See `copiesCardsFirst`.
    var copyCardsFirst: Bool?
    /// Optional so projects saved before it existed still load. See `rereadsCard`.
    var rereadCard: Bool?
    /// Optional so projects saved before it existed still load. See `copiesConcurrently`.
    var copyToSeveralDrives: Bool?
    /// Optional so projects saved before it existed still load. See `makesReportThumbnails`.
    var reportThumbnails: Bool?
    /// An image for the header of every report.
    var reportLogoPath: String?
    var createdAt = Date()

    init(name: String, shootDate: Date, algorithm: HashAlgorithm, verification: VerificationPolicy) {
        self.name = name
        self.shootDate = shootDate
        self.algorithmName = algorithm.rawValue
        self.verificationName = verification.rawValue
    }

    var algorithm: HashAlgorithm {
        get { HashAlgorithm(rawValue: algorithmName) ?? .sha256 }
        set { algorithmName = newValue.rawValue }
    }

    var verification: VerificationPolicy {
        get { VerificationPolicy(rawValue: verificationName) ?? .perFile }
        set { verificationName = newValue.rawValue }
    }

    /// Whether each verified copy gets an ASC MHL: asked for, and with a checksum it can record.
    var writesASCMHL: Bool { ascMHL == true && algorithm.ascMHLFormat != nil }

    /// Whether a new card's copy goes ahead of waiting backups. On unless turned off.
    var copiesCardsFirst: Bool { copyCardsFirst ?? true }

    /// Whether each card is read a second time and compared once its primary copy verifies.
    var rereadsCard: Bool { rereadCard == true }

    /// Whether this project's copies may run beside others, each drive and card used by one
    /// copy at a time. Off unless turned on.
    var copiesConcurrently: Bool { copyToSeveralDrives == true }

    /// Whether offload reports show a thumbnail per clip. On unless turned off.
    var makesReportThumbnails: Bool { reportThumbnails ?? true }

    var primary: IngestDestination? { destinations.first { $0.role.isPrimary } }
    var backups: [IngestDestination] { destinations.filter { !$0.role.isPrimary } }

    func destination(_ id: UUID) -> IngestDestination? { destinations.first { $0.id == id } }

    var allSlots: [CardSlot] { cameras.flatMap(\.slots) }

    // MARK: Days

    /// Every shooting day, in order. A project from before shooting days has one, made from
    /// `shootDate`, with the project's id so it is the same day every time it is loaded.
    var days: [ShootingDay] {
        if let shootingDays, !shootingDays.isEmpty { return shootingDays }
        return [ShootingDay(id: id, date: shootDate, label: ShootingDay.label(number: 1))]
    }

    var currentDay: ShootingDay {
        let all = days
        return all.first { $0.id == currentDayID } ?? all[all.count - 1]
    }

    /// The day a slot's card belongs to. An empty slot is on the current day: that is where
    /// a card put in it would go.
    func day(of slot: CardSlot) -> ShootingDay {
        let all = days
        if let id = slot.dayID, let day = all.first(where: { $0.id == id }) { return day }
        return slot.card == nil && slot.legs.allSatisfy({ $0.state == .notStarted }) ? currentDay : all[0]
    }

    /// Whether a day's date and label decide where files already went: a card is on it.
    func dayIsInUse(_ dayID: UUID) -> Bool {
        allSlots.contains { slot in
            (slot.card != nil || slot.legs.contains { $0.state != .notStarted }) && day(of: slot).id == dayID
        }
    }

    /// Adds the day after the last one, labelled after it, and makes it current. Each camera
    /// with no empty slot gets one, numbered after its last card: numbers carry on across days.
    mutating func addDay() {
        var all = days
        let last = all[all.count - 1]
        let next = Calendar.current.date(byAdding: .day, value: 1, to: last.date) ?? last.date
        let day = ShootingDay(date: next, label: ShootingDay.label(number: all.count + 1))
        all.append(day)
        shootingDays = all
        currentDayID = day.id
        for camera in cameras where !camera.slots.contains(where: { $0.card == nil && $0.isUnused }) {
            addSlot(toCamera: camera.id)
        }
    }

    /// Renames or re-dates a day no card is on yet. Returns false if one is.
    @discardableResult
    mutating func updateDay(_ dayID: UUID, date: Date, label: String) -> Bool {
        var all = days
        guard let index = all.firstIndex(where: { $0.id == dayID }), !dayIsInUse(dayID) else { return false }
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        all[index].date = date
        all[index].label = clean.isEmpty ? ShootingDay.label(number: index + 1) : clean
        shootingDays = all
        if index == 0 { shootDate = date }
        return true
    }

    /// Whether a day can be removed: the last of several, with no card on it now and none
    /// taken off a slot that would want to go back to it.
    func canRemoveDay(_ dayID: UUID) -> Bool {
        let all = days
        guard all.count > 1, all.last?.id == dayID, !dayIsInUse(dayID) else { return false }
        return !allSlots.contains { $0.dayID == dayID || $0.removedCard?.dayID == dayID }
    }

    /// Removes the last day when nothing is on it (see `canRemoveDay`). The slots New Day
    /// added stay: they are empty, and a card can still go in them. Returns false if refused.
    @discardableResult
    mutating func removeDay(_ dayID: UUID) -> Bool {
        guard canRemoveDay(dayID) else { return false }
        var all = days
        all.removeAll { $0.id == dayID }
        shootingDays = all
        if currentDayID == dayID { currentDayID = all.last?.id }
        return true
    }

    /// After the shoot date is changed in Project Settings: the first day follows it.
    mutating func syncFirstDay() {
        guard var all = shootingDays, !all.isEmpty else { return }
        all[0].date = shootDate
        shootingDays = all
    }

    /// Whether any leg has started, which freezes the settings a started leg depends on.
    var hasStarted: Bool {
        allSlots.contains { slot in slot.card != nil || slot.legs.contains { $0.state != .notStarted } }
    }

    // MARK: Building

    /// Adds a camera with `cards` empty slots, each with a leg per destination.
    mutating func addCamera(label: String, model: String, prefix: String, cards: Int) {
        var camera = Camera(label: label, model: model, cardPrefix: prefix, slots: [])
        for index in 1...max(1, cards) {
            camera.slots.append(makeSlot(label: Camera.slotLabel(prefix: prefix, index: index)))
        }
        cameras.append(camera)
    }

    /// Adds one empty slot to a camera, numbered after its last.
    mutating func addSlot(toCamera cameraID: UUID) {
        guard let c = cameras.firstIndex(where: { $0.id == cameraID }) else { return }
        let index = cameras[c].slots.count + 1
        cameras[c].slots.append(makeSlot(label: Camera.slotLabel(prefix: cameras[c].cardPrefix, index: index)))
    }

    /// Adds a destination and a leg for it on every existing slot.
    mutating func addDestination(_ destination: IngestDestination) {
        destinations.append(destination)
        for c in cameras.indices {
            for s in cameras[c].slots.indices {
                cameras[c].slots[s].legs.append(Leg(destinationID: destination.id))
            }
        }
    }

    private func makeSlot(label: String) -> CardSlot {
        CardSlot(label: label, legs: destinations.map { Leg(destinationID: $0.id) })
    }

    // MARK: Folder layout

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// Makes a name safe as one path component: no slashes or colons, never hidden, never empty.
    static func sanitize(_ name: String) -> String {
        var clean = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix(".") { clean.removeFirst() }
        return clean.isEmpty ? "Untitled" : clean
    }

    /// The per-card folder path under a drive's root, e.g.
    /// ["Riverwalk Brand Film", "2026-12-06", "A-cam", "A001"].
    func folderComponents(camera: Camera, slot: CardSlot) -> [String] {
        folderTemplate.map { token in
            switch token {
            case .project: return Self.sanitize(name)
            case .date: return Self.dateFormatter.string(from: day(of: slot).date)
            case .day: return Self.sanitize(day(of: slot).label)
            case .camera: return Self.sanitize(camera.label)
            case .card: return Self.sanitize(slot.label)
            case .reel: return Self.sanitize(slot.reelFolder ?? slot.label)
            }
        }
    }

    func cardFolder(on destination: IngestDestination, camera: Camera, slot: CardSlot) -> URL {
        folderComponents(camera: camera, slot: slot).reduce(destination.rootURL) {
            $0.appendingPathComponent($1, isDirectory: true)
        }
    }

    /// Where a camera's cards land on a drive, with the card's number left out: two projects
    /// with the same pattern would copy their A001 into the same folder. Lowercased, because
    /// most drives a Mac uses ignore case.
    func cardFolderPattern(on destination: IngestDestination, camera: Camera) -> String {
        // A label no real card has, so the card's place in the path stands for every number.
        var marker = CardSlot(label: "\u{1}" + camera.cardPrefix.trimmingCharacters(in: .whitespaces), legs: [])
        // A reel name can start with anything, whatever the camera's prefix.
        marker.reelFolder = "\u{1}"
        return cardFolder(on: destination, camera: camera, slot: marker).standardizedFileURL.path.lowercased()
    }

    /// The first drive and camera whose cards would land in the same folders as one of
    /// `other`'s, or nil if they never meet.
    func sharedCardFolder(with other: IngestProject) -> (destination: IngestDestination, camera: Camera)? {
        for destination in destinations {
            for theirs in other.destinations {
                // The same path on two different drives is two different folders.
                if let mine = destination.volumeUUID, let yours = theirs.volumeUUID, mine != yours { continue }
                for camera in cameras {
                    let pattern = cardFolderPattern(on: destination, camera: camera)
                    if other.cameras.contains(where: { other.cardFolderPattern(on: theirs, camera: $0) == pattern }) {
                        return (destination, camera)
                    }
                }
            }
        }
        return nil
    }

    /// "VeriCopy-A001.sha256": the manifest written beside each card's copy.
    func manifestName(for slot: CardSlot) -> String {
        "VeriCopy-\(Self.sanitize(slot.label)).\(algorithm.manifestExtension)"
    }
}

// MARK: - Manifests

/// Reads back what ChecksumManifest.build writes: `hash  path` lines (shasum format), or
/// `path hash` for SFV. Comment lines are skipped.
enum ManifestReader {
    static func parse(_ text: String, algorithm: HashAlgorithm) -> [String: String] {
        var map: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("#") || line.hasPrefix(";") || line.isEmpty { continue }
            if algorithm == .crc32 {
                guard let space = line.lastIndex(of: " ") else { continue }
                map[String(line[..<space])] = String(line[line.index(after: space)...])
            } else {
                guard let range = line.range(of: "  ") else { continue }
                let prefix = ChecksumManifest.linePrefix(algorithm)
                let hash = line[..<range.lowerBound]
                map[String(line[range.upperBound...])] = String(hash.hasPrefix(prefix) ? hash.dropFirst(prefix.count) : hash)
            }
        }
        return map
    }

    static func read(_ url: URL, algorithm: HashAlgorithm) -> [String: String]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let map = parse(text, algorithm: algorithm)
        return map.isEmpty ? nil : map
    }
}

// MARK: - Persistence

/// projects.json in ~/Library/Application Support/VeriCopy, next to api-config.json.
struct ProjectStore {
    let url: URL

    static var defaultURL: URL {
        // A separate review build (its own bundle id, so its own defaults) can point this
        // elsewhere so it never touches the real projects file.
        if let override = UserDefaults.standard.string(forKey: "ingestProjectsFile"), !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VeriCopy", isDirectory: true)
            .appendingPathComponent("projects.json")
    }

    /// Private copies of each leg's checksums, so the hash chain survives a relaunch even with
    /// manifests turned off.
    var hashDirectory: URL {
        url.deletingLastPathComponent().appendingPathComponent("ingest-hashes", isDirectory: true)
    }

    private struct File: Codable {
        var version = 1
        var projects: [IngestProject]
    }

    func load() -> [IngestProject] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(File.self, from: data))?.projects ?? []
    }

    /// Atomic: the file is either the old version or the new one, never half of each.
    func save(_ projects: [IngestProject]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(File(projects: projects))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
