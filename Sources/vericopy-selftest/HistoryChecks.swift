import Foundation
import VeriCopyCore

// Checks for the history log (HistoryLog.swift). Called from main.swift, whose `check`, `fm` and
// `makeTempDir` they use.

func runHistoryChecks() throws {
    print("== History log ==")
    let folder = try makeTempDir("history")

    func entry(_ jobId: String, status: String = "verified", name: String = "Week 1") -> HistoryEntry {
        HistoryEntry(
            jobId: jobId, name: name, origin: "ui", mode: "move", algorithm: "xxh128", status: status,
            destination: "/Volumes/LIB/Client",
            sources: [HistoryEntry.Source(path: "/Volumes/SSD/Client/\(name)", kind: "folder",
                                          landedAt: "/Volumes/LIB/Client/\(name)", files: 2, bytes: 30)],
            bytesCopied: 30, bytesTotal: 30, filesTotal: 2, filesCopied: 2, filesVerified: 2,
            filesFailed: 0, filesUnverified: 0,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            finishedAt: Date(timeIntervalSince1970: 1_800_000_600),
            fatalError: nil, failedFiles: [], failedFilesTotal: 0, appVersion: "1.0 (14)")
    }

    // A new history.
    let log = HistoryLog(directory: folder)
    let empty = try log.page(after: 0, limit: 500)
    check(empty.entries.isEmpty && empty.next == nil && !empty.historyId.isEmpty,
          "a new history reads as empty, with an id")
    check(fm.fileExists(atPath: log.fileURL.path) && fm.fileExists(atPath: log.infoURL.path),
          "a new history makes history.jsonl and history-info.json")

    // Adding entries.
    log.append(entry("A", name: "One"))
    log.append(entry("B", status: "failed", name: "Two"))
    log.append(entry("A", name: "One"))   // "Run again" in the window: the same job id
    log.flush()
    let all = try log.page(after: 0, limit: 500)
    check(all.entries.map(\.seq) == [1, 2, 3], "entries are numbered 1, 2, 3 in the order they were added",
          detail: "\(all.entries.map(\.seq))")
    check(all.entries.map(\.run) == [1, 1, 2], "a job run again gets run 2 under the same job id",
          detail: "\(all.entries.map(\.run))")
    check(all.entries.count == 3 && all.entries[1].status == "failed"
          && all.entries[0].sources == entry("A", name: "One").sources
          && all.entries[0].finishedAt == Date(timeIntervalSince1970: 1_800_000_600),
          "entries read back as they were written")
    check(all.historyId == empty.historyId, "the history id stays the same while the history lasts")

    let text = try String(contentsOf: log.fileURL, encoding: .utf8)
    let lines = text.split(separator: "\n")
    check(lines.count == 3 && text.hasSuffix("\n") && lines.allSatisfy { $0.hasPrefix("{") && $0.hasSuffix("}") },
          "the file holds one JSON object per line")
    check(!text.contains("\"fatalError\""), "a field that is nil is left out of the line")

    // Paging.
    let first = try log.page(after: 0, limit: 2)
    check(first.entries.map(\.seq) == [1, 2] && first.next == 2, "a page stops at limit and says where to go on",
          detail: "\(first.entries.map(\.seq)), next \(String(describing: first.next))")
    let second = try log.page(after: first.next ?? 0, limit: 2)
    check(second.entries.map(\.seq) == [3] && second.next == nil, "the last page has no next")
    check(try log.page(after: 3, limit: 2).entries.isEmpty, "after the newest entry there is nothing")

    // A new HistoryLog on the same folder, as after a relaunch.
    let relaunched = HistoryLog(directory: folder)
    relaunched.append(entry("A", name: "One"))
    relaunched.flush()
    let afterRelaunch = try relaunched.page(after: 3, limit: 10)
    check(afterRelaunch.entries.map(\.seq) == [4] && afterRelaunch.entries.first?.run == 3
          && afterRelaunch.historyId == all.historyId,
          "after a relaunch, seq and run carry on and the id stays")

    // A line cut short by a crash.
    let handle = try FileHandle(forWritingTo: log.fileURL)
    _ = try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"seq":5,"jobId":"C","na"#.utf8))
    try handle.close()
    let reader = HistoryLog(directory: folder)
    check(try reader.page(after: 0, limit: 10).entries.map(\.seq) == [1, 2, 3, 4],
          "a line cut short is skipped when reading")
    reader.append(entry("D", name: "Four"))
    reader.flush()
    let mended = try reader.page(after: 0, limit: 10)
    check(mended.entries.map(\.seq) == [1, 2, 3, 4, 5] && mended.entries.last?.jobId == "D",
          "the next entry starts on a line of its own after a cut-short one",
          detail: "\(mended.entries.map(\.seq))")
    check(reader.lastError == nil, "no write failed", detail: reader.lastError ?? "")

    // Quitting with a job running: nothing more is written.
    reader.suspend()
    reader.append(entry("E"))
    reader.flush()
    check(try reader.page(after: 0, limit: 10).entries.count == 5, "after suspend, nothing more is added")

    // A history deleted by hand starts again, with a new id.
    try fm.removeItem(at: log.fileURL)
    let fresh = HistoryLog(directory: folder)
    fresh.append(entry("F"))
    fresh.flush()
    let restarted = try fresh.page(after: 0, limit: 10)
    check(restarted.entries.map(\.seq) == [1] && restarted.historyId != all.historyId,
          "a deleted history starts again from 1 with a new id")

    // Counting each source the way the dashboard counts a folder.
    let ssd = URL(fileURLWithPath: "/Volumes/SSD/Client")
    func file(_ path: String, _ size: Int64, link: Bool = false) -> FileItem {
        FileItem(sourceURL: ssd.appendingPathComponent(path), relativePath: path, size: size, isSymlink: link)
    }
    let items = [
        file("Week 1/clip.mov", 100), file("Week 1/.DS_Store", 6), file("Week 1/sub/._clip.mov", 4),
        file("Week 1/sub/b.wav", 20), file("Week 1/link", 0, link: true),
        file("Week 10/a.mov", 7),
        file("poster.jpg", 9),
    ]
    let roots = ["Week 10", "poster.jpg", "Week 1", "Empty"].map { ssd.appendingPathComponent($0) }
    let counted = HistoryEntry.Source.counts(items: items, roots: roots,
                                             destination: URL(fileURLWithPath: "/Volumes/LIB/Client"))
    let byName = Dictionary(uniqueKeysWithValues: counted.map { (URL(fileURLWithPath: $0.path).lastPathComponent, $0) })
    let week1 = byName["Week 1"]
    check(counted.count == 4, "one source per root")
    check(week1?.files == 2 && week1?.bytes == 120 && week1?.housekeepingFiles == 2
          && week1?.housekeepingBytes == 10 && week1?.symlinks == 1,
          ".DS_Store, ._ files and symlinks are counted apart from a folder's real files",
          detail: "\(String(describing: week1))")
    check(week1?.kind == "folder" && week1?.landedAt == "/Volumes/LIB/Client/Week 1",
          "a folder lands at the destination plus its name")
    check(byName["Week 10"]?.files == 1 && byName["Week 10"]?.bytes == 7,
          "a folder whose name starts like another's (Week 1, Week 10) counts only its own files")
    check(byName["poster.jpg"]?.kind == "file" && byName["poster.jpg"]?.files == 1 && byName["poster.jpg"]?.bytes == 9,
          "a single file given on its own is a file source")
    check(byName["Empty"]?.kind == "folder" && byName["Empty"]?.files == 0, "an empty folder is a folder with nothing in it")

    let nested = HistoryEntry.Source.counts(
        items: [file("Week 1/sub/b.wav", 20), file("Week 1/clip.mov", 100)],
        roots: [ssd.appendingPathComponent("Week 1"), ssd.appendingPathComponent("Week 1/sub")], destination: nil)
    check(nested.first { $0.path.hasSuffix("/Week 1") }?.bytes == 100 && nested.first { $0.path.hasSuffix("/sub") }?.bytes == 20
          && nested.allSatisfy { $0.landedAt == nil },
          "a folder inside another given folder counts its own files, not both")

    // What GET /api/history accepts.
    func parsed(_ query: String?) -> HistoryQuery? {
        if case .success(let value) = HistoryQuery.parse(query) { return value }
        return nil
    }
    check(parsed(nil) == HistoryQuery(after: 0, limit: 500) && parsed("") == HistoryQuery(),
          "no query means from the start, 500 at a time")
    check(parsed("after=41&limit=200") == HistoryQuery(after: 41, limit: 200)
          && parsed("limit=7&after=0") == HistoryQuery(after: 0, limit: 7),
          "after and limit are read, in either order")
    check(parsed("limit=1000") != nil && parsed("limit=1001") == nil && parsed("limit=0") == nil,
          "limit must be 1 to 1000")
    for bad in ["after=-1", "after=+1", "after=1e3", "after=", "after", "after=1&after=2", "mode=move",
                "after=9999999999", "after=1&", "after=%31"] {
        check(parsed(bad) == nil, "refused: \(bad)")
    }
}
