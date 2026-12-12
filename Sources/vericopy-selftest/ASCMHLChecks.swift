import Foundation
import VeriCopyCore

// Checks for xxHash64, C4 IDs and the ASC MHL writer that need no copy engine, so they also run
// away from a Mac. Called from main.swift, whose `check` and `makeTempDir` they use.

private let files = FileManager.default

func hexOf(_ algorithm: HashAlgorithm, _ data: Data) -> String {
    let hasher = algorithm.makeHasher()
    hasher.update(data)
    return hasher.finalizedHex()
}

/// Bytes that are the same on every run: byte i is (31 i + 7) mod 256.
func patternData(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
}

func runXXHashChecks() {
    print("== xxHash64 known answers ==")
    // Reference values from the xxHash project's own implementation (Python `xxhash`), in the
    // canonical big-endian form xxhsum prints and ASC MHL records.
    let strings: [(String, String)] = [
        ("", "ef46db3751d8e999"),
        ("a", "d24ec4f1a98c6e5b"),
        ("abc", "44bc2cf5ad770999"),
        ("hello vericopy\n", "9b5c8f675e61da20"),
        ("The quick brown fox jumps over the lazy dog", "0b242d361fda71bc"),
    ]
    for (input, expected) in strings {
        let actual = hexOf(.xxh64, Data(input.utf8))
        check(actual == expected, "xxHash64 of \"\(input.prefix(20))\"", detail: actual)
    }
    // Lengths either side of the 4-, 8- and 32-byte steps the algorithm takes.
    let lengths: [(Int, String)] = [
        (1, "a96c7f0ce858bbb7"), (3, "56e6957632a487f9"), (4, "c60d15b1e3ff8f04"),
        (7, "afbefc3d6c6f9a8e"), (8, "3da5c7aa269683e0"), (15, "ae2a37eb9357caa7"),
        (16, "a19ad429b02bc413"), (31, "4a74f3a1a39ad4a1"), (32, "8d57d6a4671cc43d"),
        (33, "62c9fd21ed857664"), (63, "5c320a0d2707057f"), (64, "7bbabbc45729d17e"),
        (65, "f3980c34bae65dc1"), (100, "efa0ad2d3e70c151"), (1000, "99594f4828043d35"),
        (1 << 20, "292cc494f5a2e5ec"),
    ]
    var wrong: [String] = []
    for (length, expected) in lengths {
        let actual = hexOf(.xxh64, patternData(length))
        if actual != expected { wrong.append("\(length): \(actual)") }
    }
    check(wrong.isEmpty, "xxHash64 matches the reference at every length from 1 byte to 1 MiB",
          detail: wrong.joined(separator: ", "))

    print("== xxHash64 does not depend on how the data is split ==")
    // The engine hands the hasher whatever chunk it read, so every split of the same bytes must
    // give the same answer. Fixed seed, so a failure names a case that can be run again.
    let data = patternData(1000)
    let whole = hexOf(.xxh64, data)
    var seed: UInt64 = 0x2545_F491_4F6C_DD1D
    func next(_ bound: Int) -> Int {
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
        return Int(seed % UInt64(bound))
    }
    var splitFailures: [String] = []
    for trial in 0..<200 {
        let hasher = XXHash64Hasher()
        var offset = 0
        var cuts: [Int] = []
        while offset < data.count {
            let size = min(data.count - offset, next(trial % 2 == 0 ? 40 : 300) + 1)
            data[offset..<offset + size].withUnsafeBytes { hasher.update(buffer: $0) }
            cuts.append(size)
            offset += size
        }
        if hasher.finalizedHex() != whole { splitFailures.append("trial \(trial): \(cuts.prefix(6))…") }
    }
    check(splitFailures.isEmpty, "200 random chunkings of 1,000 bytes all hash alike",
          detail: splitFailures.prefix(3).joined(separator: "; "))
    // Unaligned starts: the engine's buffers are aligned, but a caller's may not be.
    let offsetHash: String = data.withUnsafeBytes { raw in
        let hasher = XXHash64Hasher()
        hasher.update(buffer: UnsafeRawBufferPointer(rebasing: raw[3..<raw.count]))
        return hasher.finalizedHex()
    }
    check(offsetHash == hexOf(.xxh64, data.subdata(in: 3..<data.count)),
          "a buffer starting at an odd address hashes the same")
    let twice = XXHash64Hasher()
    twice.update(Data("abc".utf8))
    check(twice.finalizedHex() == twice.finalizedHex(), "reading the result twice gives the same answer")

    print("== C4 IDs ==")
    // Reference values from the ASC MHL reference implementation.
    let emptyID = C4ID.identify(Data())
    check(emptyID == "c459dsjfscH38cYeXXYogktxf4Cd9ibshE3BHUo6a58hBXmRQdZrAkZzsWcbWtDg5oQstpDuni4Hirj75GEmTc1sFT",
          "C4 ID of empty input", detail: emptyID)
    let abcID = C4ID.identify(Data("abc".utf8))
    check(abcID == "c45S4rnaTNWonxss1u8LzsaJdEph1AJhWUF4sh2waXKMsutyfAxg4ybUeuXVWS9HdNcEypmeXn8FZGonD4w1rj9DZp",
          "C4 ID of \"abc\"", detail: abcID)
    check(C4ID.encode(sha512Digest: [UInt8](repeating: 0, count: 64)) == "c4" + String(repeating: "1", count: 88),
          "a zero digest is all zero digits, still 90 characters")
    check(C4ID.encode(sha512Digest: [UInt8](repeating: 0xFF, count: 64)).count == 90,
          "the largest digest still fits in 90 characters")

    print("== Which algorithms ASC MHL can record ==")
    check(HashAlgorithm.xxh64.ascMHLFormat == "xxh64" && HashAlgorithm.md5.ascMHLFormat == "md5"
            && HashAlgorithm.sha1.ascMHLFormat == "sha1",
          "xxHash64, MD5 and SHA-1 map to their ASC MHL element names")
    check(HashAlgorithm.sha256.ascMHLFormat == nil && HashAlgorithm.sha512.ascMHLFormat == nil
            && HashAlgorithm.crc32.ascMHLFormat == nil,
          "SHA-256, SHA-512 and CRC-32 have no place in ASC MHL")
    check(HashAlgorithm.xxh64.manifestExtension == "xxh64", "xxHash64 manifests use the .xxh64 extension")
}

// MARK: - ASC MHL

/// A finished job's record of one file, as the engine leaves it.
func mhlItem(_ relativePath: String, _ content: Data?, status: ItemStatus = .done,
             algorithm: HashAlgorithm = .xxh64) -> FileItem {
    var item = FileItem(sourceURL: URL(fileURLWithPath: "/nonexistent/\(relativePath)"),
                        relativePath: relativePath, size: Int64(content?.count ?? 0), isSymlink: false)
    item.status = status
    item.checksum = content.map { hexOf(algorithm, $0) }
    return item
}

func mhlOptions(_ process: ASCMHL.Process = .transfer, date: Date = Date()) -> ASCMHL.Options {
    ASCMHL.Options(toolVersion: "selftest", process: process, hostName: "selftest-host", date: date,
                   timeZone: TimeZone(identifier: "UTC")!)
}

func writeFile(_ root: URL, _ relativePath: String, _ content: Data) throws {
    let url = root.appendingPathComponent(relativePath)
    try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try content.write(to: url)
}

func historyFiles(_ folder: URL) -> [String] {
    ((try? files.contentsOfDirectory(atPath: folder.appendingPathComponent("ascmhl").path)) ?? []).sorted()
}

func manifestText(_ folder: URL, generation: Int) -> String {
    let number = String(generation)
    let prefix = String(repeating: "0", count: max(0, 4 - number.count)) + number + "_"
    guard let name = historyFiles(folder).first(where: { $0.hasPrefix(prefix) }),
          let text = try? String(contentsOf: folder.appendingPathComponent("ascmhl/\(name)"), encoding: .utf8)
    else { return "" }
    return text
}

/// The `<hash>` element for one path, flattened onto one line.
func hashElement(_ manifest: String, path: String) -> String {
    let lines = manifest.components(separatedBy: "\n")
    guard let index = lines.firstIndex(where: { $0.contains(">\(path)</path>") }) else { return "" }
    var end = index
    while end < lines.count && !lines[end].contains("</hash>") { end += 1 }
    return lines[index...min(end, lines.count - 1)].joined()
}

func runASCMHLChecks() throws {
    let clip = Data("hello\n".utf8)
    let note = Data("abc".utf8)

    print("== ASC MHL: first generation ==")
    let first = try makeTempDir("mhl-first")
    try writeFile(first, "A001/Clips/A001C001.mov", clip)
    try writeFile(first, "A001/note.txt", note)
    try writeFile(first, "A001/.DS_Store", Data("finder".utf8))
    let card = first.appendingPathComponent("A001")
    let items = [mhlItem("A001/Clips/A001C001.mov", clip), mhlItem("A001/note.txt", note)]
    let date = Date(timeIntervalSince1970: 1_700_000_000)   // 2023-11-14 22:13:20 UTC
    var report = try ASCMHL.write(items: items, algorithm: .xxh64, destinationRoot: first,
                                  options: mhlOptions(date: date))
    check(report.histories.count == 1 && report.writtenCount == 1, "one history written for one folder",
          detail: "\(report.histories.map(\.path))")
    let gen1 = report.histories.first
    check(gen1?.generation == 1 && gen1?.original == 2 && gen1?.verified == 0,
          "generation 1 records both files as original",
          detail: "gen \(String(describing: gen1?.generation)), original \(gen1?.original ?? -1)")
    check(gen1?.manifestName == "0001_A001_2023-11-14_221320Z.mhl",
          "manifest named generation_folder_UTC-time.mhl", detail: gen1?.manifestName ?? "nil")
    check(historyFiles(card) == ["0001_A001_2023-11-14_221320Z.mhl", "ascmhl_chain.xml"],
          "the ascmhl folder holds the manifest and the chain", detail: "\(historyFiles(card))")
    check(!report.hasProblems, "a clean first offload reports no problems",
          detail: report.summaryLines.joined(separator: " | "))

    let manifest1 = manifestText(card, generation: 1)
    check(manifest1.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<hashlist version=\"2.0\" xmlns=\"urn:ASC:MHL:v2.0\">"),
          "manifest declares ASC MHL v2.0")
    check(manifest1.contains("<creationdate>2023-11-14T22:13:20+00:00</creationdate>")
            && manifest1.contains("<hostname>selftest-host</hostname>")
            && manifest1.contains("<tool version=\"selftest\">VeriCopy</tool>")
            && manifest1.contains("<process>transfer</process>"),
          "creator and process info are filled in")
    check(manifest1.contains("<pattern>.DS_Store</pattern>") && manifest1.contains("<pattern>ascmhl</pattern>")
            && manifest1.contains("<pattern>ascmhl/</pattern>"),
          "the default ignore patterns are recorded")
    let clipLine = hashElement(manifest1, path: "Clips/A001C001.mov")
    check(clipLine.contains("size=\"6\"") && clipLine.contains("lastmodificationdate=")
            && clipLine.contains("<xxh64 action=\"original\" hashdate=\"2023-11-14T22:13:20+00:00\">e4c191d091bd8853</xxh64>"),
          "a file is listed with size, date, and its xxh64 marked original", detail: clipLine)
    check(!manifest1.contains("DS_Store</path>"), "ignored files are not listed")

    let chain1 = (try? String(contentsOf: card.appendingPathComponent("ascmhl/ascmhl_chain.xml"), encoding: .utf8)) ?? ""
    let manifest1Data = (try? Data(contentsOf: card.appendingPathComponent("ascmhl/0001_A001_2023-11-14_221320Z.mhl"))) ?? Data()
    check(chain1.contains("<ascmhldirectory xmlns=\"urn:ASC:MHL:DIRECTORY:v2.0\">")
            && chain1.contains("<hashlist sequencenr=\"1\">")
            && chain1.contains("<c4>\(C4ID.identify(manifest1Data))</c4>"),
          "the chain lists generation 1 by the manifest's C4 ID", detail: chain1)

    print("== ASC MHL: the next hop continues the history ==")
    // A second copy of the card — shuttle drive to RAID — carries the ascmhl folder along.
    let second = try makeTempDir("mhl-second")
    try files.copyItem(at: card, to: second.appendingPathComponent("A001"))
    let card2 = second.appendingPathComponent("A001")
    report = try ASCMHL.write(items: items, algorithm: .xxh64, destinationRoot: second,
                              options: mhlOptions(date: date.addingTimeInterval(3600)))
    let gen2 = report.histories.first
    check(gen2?.generation == 2 && gen2?.verified == 2 && gen2?.original == 0 && !report.hasProblems,
          "generation 2 verifies both files against generation 1",
          detail: report.summaryLines.joined(separator: " | "))
    check(hashElement(manifestText(card2, generation: 2), path: "note.txt")
            .contains("<xxh64 action=\"verified\""), "a matching file is marked verified")
    let chain2 = (try? String(contentsOf: card2.appendingPathComponent("ascmhl/ascmhl_chain.xml"), encoding: .utf8)) ?? ""
    check(chain2.contains("<hashlist sequencenr=\"1\">") && chain2.contains("<hashlist sequencenr=\"2\">")
            && chain2.contains(C4ID.identify(manifest1Data)),
          "the chain keeps generation 1 and adds generation 2")

    print("== ASC MHL: a changed file is recorded as failed ==")
    let changed = Data("abd".utf8)
    try changed.write(to: card2.appendingPathComponent("note.txt"))
    report = try ASCMHL.write(items: [mhlItem("A001/Clips/A001C001.mov", clip), mhlItem("A001/note.txt", changed)],
                              algorithm: .xxh64, destinationRoot: second,
                              options: mhlOptions(date: date.addingTimeInterval(7200)))
    let gen3 = report.histories.first
    check(gen3?.generation == 3 && gen3?.mismatched == ["note.txt"] && gen3?.verified == 1,
          "a file that no longer matches the first record is caught",
          detail: "mismatched \(gen3?.mismatched ?? [])")
    check(hashElement(manifestText(card2, generation: 3), path: "note.txt").contains("<xxh64 action=\"failed\""),
          "and written down as failed")
    check(report.hasProblems && report.summaryLines.first?.contains("did not match") == true,
          "the report leads with the mismatch", detail: report.summaryLines.first ?? "")

    print("== ASC MHL: a tampered history is refused ==")
    let tampered = try makeTempDir("mhl-tampered")
    try files.copyItem(at: card, to: tampered.appendingPathComponent("A001"))
    let tamperedManifest = tampered.appendingPathComponent("A001/ascmhl/0001_A001_2023-11-14_221320Z.mhl")
    let edited = (try String(contentsOf: tamperedManifest, encoding: .utf8))
        .replacingOccurrences(of: "e4c191d091bd8853", with: "0000000000000000")
    try edited.write(to: tamperedManifest, atomically: true, encoding: .utf8)
    report = try ASCMHL.write(items: items, algorithm: .xxh64, destinationRoot: tampered,
                              options: mhlOptions(date: date.addingTimeInterval(3600)))
    check(report.writtenCount == 0 && report.histories.first?.error?.contains("no longer matches") == true,
          "a manifest edited after the fact stops the write", detail: report.histories.first?.error ?? "nil")
    check(historyFiles(tampered.appendingPathComponent("A001")).count == 2, "nothing new is added to that history")

    print("== ASC MHL: what is left out, and what is hashed from disk ==")
    let mixed = try makeTempDir("mhl-mixed")
    try writeFile(mixed, "B002/good.mov", clip)
    try writeFile(mixed, "B002/bad.mov", Data("corrupt".utf8))
    try writeFile(mixed, "B002/extra.txt", note)               // on the disk, not in the job
    try writeFile(mixed, "B002/unchecked.mov", Data("unchecked".utf8))
    try writeFile(mixed, "loose.txt", note)
    var renamed = mhlItem("B002/take.mov", clip)
    renamed.destinationName = "take 2.mov"                    // keep-both put it here
    try writeFile(mixed, "B002/take 2.mov", clip)
    let mixedItems = [
        mhlItem("B002/good.mov", clip),
        mhlItem("B002/bad.mov", clip, status: .failed),        // its read-back did not match
        mhlItem("B002/unchecked.mov", Data("unchecked".utf8), status: .doneNoVerify),
        renamed,
        mhlItem("loose.txt", note),
    ]
    report = try ASCMHL.write(items: mixedItems, algorithm: .xxh64, destinationRoot: mixed, options: mhlOptions())
    let b002 = report.histories.first
    let mixedManifest = manifestText(mixed.appendingPathComponent("B002"), generation: 1)
    check(b002?.failedCopies == ["bad.mov"] && !mixedManifest.contains("bad.mov"),
          "a file whose copy failed its check is left out", detail: "\(b002?.failedCopies ?? [])")
    check(b002?.hashedInPlace == 1 && hashElement(mixedManifest, path: "extra.txt").contains(">44bc2cf5ad770999<"),
          "a file the job didn't copy is hashed from the destination",
          detail: "in place \(b002?.hashedInPlace ?? -1)")
    check(b002?.unverifiedCopies == 1, "a copy made with verification off is counted for the warning")
    check(hashElement(mixedManifest, path: "take 2.mov").contains(">e4c191d091bd8853<"),
          "a keep-both rename is recorded under the name it was saved as")
    check(report.looseFiles == 1 && report.summaryLines.contains { $0.contains("isn't inside a folder") },
          "a file at the top of the destination is reported as not covered")

    print("== ASC MHL: a file gone from the folder is reported missing ==")
    let shrunk = try makeTempDir("mhl-missing")
    try files.copyItem(at: card, to: shrunk.appendingPathComponent("A001"))
    try files.removeItem(at: shrunk.appendingPathComponent("A001/note.txt"))
    report = try ASCMHL.write(items: [mhlItem("A001/Clips/A001C001.mov", clip)], algorithm: .xxh64,
                              destinationRoot: shrunk, options: mhlOptions(date: date.addingTimeInterval(60)))
    check(report.histories.first?.missing == ["note.txt"] && report.histories.first?.generation == 2,
          "missing files are named, and the generation is still written",
          detail: "\(report.histories.first?.missing ?? [])")

    print("== ASC MHL: nested histories ==")
    // A shoot day folder holding one card that already has a history and one that does not.
    let day = try makeTempDir("mhl-nested")
    try files.createDirectory(at: day.appendingPathComponent("Day01"), withIntermediateDirectories: true)
    try files.copyItem(at: card, to: day.appendingPathComponent("Day01/A001"))
    try writeFile(day, "Day01/B001/B001C001.mov", note)
    try writeFile(day, "Day01/report.pdf", note)
    report = try ASCMHL.write(items: [mhlItem("Day01/A001/Clips/A001C001.mov", clip),
                                      mhlItem("Day01/A001/note.txt", note),
                                      mhlItem("Day01/B001/B001C001.mov", note),
                                      mhlItem("Day01/report.pdf", note)],
                              algorithm: .xxh64, destinationRoot: day, options: mhlOptions(date: date.addingTimeInterval(60)))
    let byPath = Dictionary(report.histories.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    check(byPath["Day01/A001"]?.generation == 2 && byPath["Day01/A001"]?.verified == 2,
          "the card's own history gets its next generation", detail: "\(report.histories.map(\.path))")
    check(byPath["Day01"]?.generation == 1 && byPath["Day01"]?.original == 2,
          "the day folder's new history covers only the files outside the card's history",
          detail: "original \(byPath["Day01"]?.original ?? -1)")
    let dayManifest = manifestText(day.appendingPathComponent("Day01"), generation: 1)
    let cardManifestName = byPath["Day01/A001"]?.manifestName ?? "?"
    let cardManifestData = (try? Data(contentsOf: day.appendingPathComponent("Day01/A001/ascmhl/\(cardManifestName)"))) ?? Data()
    check(dayManifest.contains("<path>A001/ascmhl/\(cardManifestName)</path>")
            && dayManifest.contains("<c4>\(C4ID.identify(cardManifestData))</c4>")
            && !dayManifest.contains("A001C001.mov"),
          "the day manifest references the card's new generation instead of listing its files")

    print("== ASC MHL: an earlier record in another format is checked in that format ==")
    let crossed = try makeTempDir("mhl-cross")
    try writeFile(crossed, "C001/clip.mov", clip)
    _ = try ASCMHL.write(items: [mhlItem("C001/clip.mov", clip, algorithm: .md5)], algorithm: .md5,
                         destinationRoot: crossed, options: mhlOptions(date: date))
    report = try ASCMHL.write(items: [mhlItem("C001/clip.mov", clip)], algorithm: .xxh64,
                              destinationRoot: crossed, options: mhlOptions(date: date.addingTimeInterval(60)))
    let crossLine = hashElement(manifestText(crossed.appendingPathComponent("C001"), generation: 2), path: "clip.mov")
    check(report.histories.first?.verified == 1
            && crossLine.contains("<md5 action=\"verified\"") && crossLine.contains("<xxh64 action=\"verified\""),
          "the md5 record is checked, then xxh64 is added as verified", detail: crossLine)
    check((crossLine.range(of: "<md5")?.lowerBound ?? crossLine.endIndex)
            < (crossLine.range(of: "<xxh64")?.lowerBound ?? crossLine.startIndex),
          "hash elements are in the order the schema requires")

    print("== ASC MHL: a history only in formats VeriCopy can't compute ==")
    // VeriCopy can compute every format the specification names today, so an invented one
    // ("xxh999") stands in for a format added later.
    let foreign = try makeTempDir("mhl-unknown")
    try writeFile(foreign, "E001/clip.mov", clip)
    let foreignManifest = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0">
          <creatorinfo><creationdate>2023-11-14T22:13:20+00:00</creationdate><hostname>set</hostname><tool version="1">other</tool></creatorinfo>
          <processinfo><process>in-place</process></processinfo>
          <hashes><hash><path size="6">clip.mov</path><xxh999 action="original">0123456789abcdef0123456789abcdef</xxh999></hash></hashes>
        </hashlist>

        """
    let foreignData = Data(foreignManifest.utf8)
    try writeFile(foreign, "E001/ascmhl/0001_E001_2023-11-14_221320Z.mhl", foreignData)
    try writeFile(foreign, "E001/ascmhl/ascmhl_chain.xml", Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <ascmhldirectory xmlns="urn:ASC:MHL:DIRECTORY:v2.0">
          <hashlist sequencenr="1"><path>0001_E001_2023-11-14_221320Z.mhl</path><c4>\(C4ID.identify(foreignData))</c4></hashlist>
        </ascmhldirectory>

        """.utf8))
    report = try ASCMHL.write(items: [mhlItem("E001/clip.mov", clip)], algorithm: .xxh64,
                              destinationRoot: foreign, options: mhlOptions(date: date.addingTimeInterval(60)))
    check(report.writtenCount == 0 && report.histories.first?.error?.contains("only in xxh999") == true,
          "nothing is written when no file could be checked", detail: report.summaryLines.joined(separator: " | "))
    check(historyFiles(foreign.appendingPathComponent("E001")).count == 2, "the history is left as it was")
    try writeFile(foreign, "E001/new.mov", note)
    report = try ASCMHL.write(items: [mhlItem("E001/clip.mov", clip), mhlItem("E001/new.mov", note)],
                              algorithm: .xxh64, destinationRoot: foreign,
                              options: mhlOptions(date: date.addingTimeInterval(120)))
    check(report.histories.first?.generation == 2 && report.histories.first?.original == 1
            && report.histories.first?.notComparable == ["clip.mov"]
            && report.summaryLines.contains { $0.contains("only in xxh999") },
          "with a new file to record, the generation is written and the unchecked file named",
          detail: report.summaryLines.joined(separator: " | "))

    print("== ASC MHL: names that need escaping ==")
    let odd = try makeTempDir("mhl-escape")
    let oddName = "R&D <take> \"1\" é.mov"
    try writeFile(odd, "D001/\(oddName)", clip)
    report = try ASCMHL.write(items: [mhlItem("D001/\(oddName)", clip)], algorithm: .xxh64,
                              destinationRoot: odd, options: mhlOptions(date: date))
    check(manifestText(odd.appendingPathComponent("D001"), generation: 1)
            .contains(">R&amp;D &lt;take&gt; &quot;1&quot; é.mov</path>"),
          "&, <, > and quotes in a name are escaped")
    report = try ASCMHL.write(items: [mhlItem("D001/\(oddName)", clip)], algorithm: .xxh64,
                              destinationRoot: odd, options: mhlOptions(date: date.addingTimeInterval(60)))
    check(report.histories.first?.verified == 1 && report.histories.first?.missing.isEmpty == true,
          "and read back as the same name next time")

    print("== ASC MHL: algorithms it can't record ==")
    var refused = false
    do {
        _ = try ASCMHL.write(items: items, algorithm: .sha256, destinationRoot: first, options: mhlOptions())
    } catch let error as ASCMHL.WriteError {
        refused = error == .unsupportedAlgorithm("SHA-256")
    }
    check(refused, "SHA-256 is refused rather than written into a manifest")
}
