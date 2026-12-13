import Foundation
import VeriCopyCore

// Checks for XXH3-64 and XXH128. Called from main.swift, whose `check` and `makeTempDir` they use.

/// The test input the xxHash project's vectors are computed over (`XSUM_fillTestBuffer`).
private func sanityBuffer(_ count: Int) -> Data {
    var generator: UInt64 = 2_654_435_761
    return Data((0..<count).map { _ in
        defer { generator = generator &* 11_400_714_785_074_694_797 }
        return UInt8(generator >> 56)
    })
}

func runXXH3Checks() throws {
    print("== XXH3-64 and XXH128 known answers ==")
    // Official vectors, seed 0, from the xxHash repository (github.com/Cyan4973/xxHash, v0.8.3):
    // cli/xsum_sanity_check.c, and tests/sanity_test_vectors.h for the lengths that file skips.
    // They sit either side of every length the algorithm branches on: 3/4, 8/9, 16/17, 32/33,
    // 64/65, 96/97, 128/129, 240/241, the 256-byte buffer, and 1,024-byte blocks.
    let vectors: [(length: Int, xxh3: String, xxh128: String)] = [
        (0, "2d06800538d394c2", "99aa06d3014798d86001c324468d497f"),
        (1, "c44bdff4074eecdb", "a6cd5e9392000f6ac44bdff4074eecdb"),
        (2, "7a9978044cb8a8bb", "76750c3c7bf956687a9978044cb8a8bb"),
        (3, "54247382a8d6b94d", "20efc49ff02422ea54247382a8d6b94d"),
        (4, "e5dc74bc51848a51", "970d585ac632bf8e2e7d8d6876a39fe9"),
        (6, "27b56a84cd2d7325", "082afe0b8162d12a3e7039bdda43cfc6"),
        (8, "24ccc9acaa9f65e4", "47a7f080d82bb45664c69cab4bb21dc5"),
        (9, "14d5001c15dd3f2b", "564ef6078950d457ed7ccbc501eb7501"),
        (12, "a713daf0dfbb77e7", "6e3efd8fc7802b18061a192713f69ad9"),
        (16, "981b17d36c7498c9", "c68c368ecf8a9c05562980258a998629"),
        (17, "796f5acd3a60f862", "955fa78643ed3669abbc12d11973d7db"),
        (24, "a3fe70bf9d3510eb", "0ce966e4678d37611e7044d28b1b901d"),
        (32, "9feaddbdbf57eed3", "98fc6458710dc2e8278410a17595e3f9"),
        (33, "abfb2d081b400a10", "3103c192ceaa2dede593bc4e5914c9d1"),
        (48, "397da259ecba1f11", "a002ac4e5478227ef942219aed80f67b"),
        (64, "9cb48487720ec49d", "6d90e81a9b0fd622efdb6a44690721a9"),
        (65, "fd81aac4bebc3883", "6c074d65e54db85afe2f650fa500ec6e"),
        (80, "bcdefbbb2c47c90a", "fdf2cefde9eaac8a454ae6bf7a8a532d"),
        (81, "7bc96f2ee88df87d", "4952f58181ab00425e8bafb9f95fb803"),
        (96, "935a769a7f94776f", "d9d0b885f56c93f1e9324473ea9afebe"),
        (97, "ca4ca268fd3c3a6c", "09dff37faa6b284c7c87228ae9671ba7"),
        (128, "fcff24126754d861", "39992220e045260aebb15e34a7fb5ab1"),
        (129, "98f1b0a679a2ca29", "03815fc91f1b30b686c9e3bc8f0a3b5c"),
        (195, "cd94217ee362ec3a", "7729543a26b207ee3fb593c086a66075"),
        (222, "b9163b558664d356", "337e09641b948717f1aebd597cec6b3a"),
        (240, "81c3c2b67f568ccf", "aa4202daa2769dc85c9aae94c8ebe5a0"),
        (241, "c5a639ecd2030e5e", "99a80ecf0ecfc647c5a639ecd2030e5e"),
        (256, "55de574ad89d0ac5", "8b1c66091423d28855de574ad89d0ac5"),
        (257, "b17fd5a8ae75bb0b", "f15fee7f9f457599b17fd5a8ae75bb0b"),
        (403, "cdeb804d65c6dea4", "1b6de21e332dd73dcdeb804d65c6dea4"),
        (512, "617e49599013cb6b", "18d2d110dcc9bca1617e49599013cb6b"),
        (1024, "dd85c9b5c1109c5c", "0d30d24071c64c57dd85c9b5c1109c5c"),
        (1025, "d870c0fa13211c6a", "fd3ee4fe7f2954c6d870c0fa13211c6a"),
        (2048, "dd59e2c3a5f038e0", "f736557fd47073a5dd59e2c3a5f038e0"),
        (2099, "c6b9d9b3fc9ac765", "ad48ae0a0951dc52c6b9d9b3fc9ac765"),
        (2240, "6e73a90539cf2948", "ccb134fbfa7ce49d6e73a90539cf2948"),
        (2367, "cb37aeb9e5d361ed", "e89c0f6ff369b427cb37aeb9e5d361ed"),
        (4160, "4f323b15321e94e1", "67140711c1e3e3354f323b15321e94e1"),
    ]
    let buffer = sanityBuffer(4160)
    for (algorithm, expected) in [(HashAlgorithm.xxh3, vectors.map(\.xxh3)), (.xxh128, vectors.map(\.xxh128))] {
        var wrong: [String] = []
        for (vector, answer) in zip(vectors, expected) {
            let actual = hexOf(algorithm, buffer.prefix(vector.length))
            if actual != answer { wrong.append("\(vector.length): \(actual)") }
        }
        check(wrong.isEmpty, "\(algorithm.rawValue) matches the official vectors at \(vectors.count) lengths, 0 to 4,160 bytes",
              detail: wrong.joined(separator: ", "))
    }

    print("== XXH3-64 and XXH128 do not depend on how the data is split ==")
    let small = patternData(70_001)
    let large = patternData(20 << 20)
    for algorithm in [HashAlgorithm.xxh3, .xxh128] {
        var wrong: [String] = []
        for (data, chunk) in [(small, 1), (small, 7), (small, 63), (small, 64), (small, 256), (small, 257),
                              (large, 4096), (large, 8 << 20)] {
            let hasher = algorithm.makeHasher()
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let size = min(chunk, raw.count - offset)
                    hasher.update(buffer: UnsafeRawBufferPointer(rebasing: raw[offset..<offset + size]))
                    offset += size
                }
            }
            if hasher.finalizedHex() != hexOf(algorithm, data) { wrong.append("\(chunk)-byte chunks") }
        }
        // Every length around the buffer's edges, in two pieces at every cut.
        for length in [240, 241, 255, 256, 257, 319, 320, 321, 512, 1024, 1025] {
            let data = buffer.prefix(length), whole = hexOf(algorithm, data)
            for cut in 0...length {
                let hasher = algorithm.makeHasher()
                hasher.update(Data(data.prefix(cut)))
                hasher.update(Data(data.dropFirst(cut)))
                if hasher.finalizedHex() != whole { wrong.append("\(length) cut at \(cut)") }
            }
        }
        check(wrong.isEmpty, "\(algorithm.rawValue) is the same in one piece and in chunks",
              detail: wrong.prefix(5).joined(separator: "; "))
        let twice = algorithm.makeHasher()
        twice.update(small)
        check(twice.finalizedHex() == twice.finalizedHex(), "reading the \(algorithm.rawValue) result twice gives the same answer")
    }

    print("== XXH3-64 and XXH128 manifests and ASC MHL names ==")
    check(HashAlgorithm.xxh3.ascMHLFormat == "xxh3" && HashAlgorithm.xxh128.ascMHLFormat == "xxh128",
          "both map to their ASC MHL element names")
    check(HashAlgorithm.xxh3.manifestExtension == "xxh3" && HashAlgorithm.xxh128.manifestExtension == "xxh128",
          "manifests use the .xxh3 and .xxh128 extensions")
    func manifest(_ algorithm: HashAlgorithm) -> String {
        ChecksumManifest.build(from: [mhlItem("clip.mov", small, algorithm: algorithm)], algorithm: algorithm).text
    }
    check(manifest(.xxh3).contains("\nXXH3_\(hexOf(.xxh3, small))  clip.mov\n"),
          "an XXH3-64 manifest marks its hashes XXH3_, as xxhsum needs to tell them from xxHash64")
    check(manifest(.xxh128).contains("\n\(hexOf(.xxh128, small))  clip.mov\n"), "an XXH128 manifest has the bare hash")

    let folder = try makeTempDir("xxhsum")
    try writeFile(folder, "clip.mov", small)
    try writeFile(folder, "short.txt", Data("abc".utf8))
    guard let xxhsum = findTool("xxhsum") else {
        print("  SKIP  checking against xxhsum: it isn't installed (brew install xxhash)")
        return
    }
    for (algorithm, flag) in [(HashAlgorithm.xxh128, "-H2"), (.xxh3, "-H3")] {
        for name in ["clip.mov", "short.txt"] {
            let expected = hexOf(algorithm, try Data(contentsOf: folder.appendingPathComponent(name)))
            let output = runTool(xxhsum, [flag, name], in: folder).output
            check(output.lowercased().contains(expected), "xxhsum \(flag) agrees on \(name)", detail: output)
        }
        let listName = "list.\(algorithm.manifestExtension)"
        try writeFile(folder, listName, Data(manifest(algorithm).utf8))
        let result = runTool(xxhsum, ["-c", listName], in: folder)
        check(result.ok, "xxhsum -c accepts a \(algorithm.rawValue) manifest", detail: result.output)
    }
}

/// ASC MHL histories in xxh128 and xxh3.
func runXXH3MHLChecks() throws {
    let clip = patternData(100_000), other = Data("other".utf8)
    for (algorithm, format) in [(HashAlgorithm.xxh128, "xxh128"), (.xxh3, "xxh3")] {
        print("== ASC MHL: histories in \(format) ==")
        let root = try makeTempDir("mhl-\(format)")
        let card = root.appendingPathComponent("A001")
        try writeFile(root, "A001/clip.mov", clip)
        try writeFile(root, "A001/note.txt", other)
        let items = [mhlItem("A001/clip.mov", clip, algorithm: algorithm), mhlItem("A001/note.txt", other, algorithm: algorithm)]
        _ = try ASCMHL.write(items: items, algorithm: algorithm, destinationRoot: root, options: mhlOptions())
        let text = try historyText(card, generation: 1)
        check(text.contains("<\(format) action=\"original\"") && text.contains(">\(hexOf(algorithm, clip))</\(format)>"),
              "a history is written in \(format)")
        if let tool = findTool("ascmhl") {
            let result = runTool(tool, ["verify", card.path], in: root)
            check(result.ok, "ascmhl verify passes it", detail: result.output)
        } else {
            print("  SKIP  ascmhl verify: the tool isn't installed")
        }

        // A card that brought this history, offloaded in VeriCopy's usual xxHash64.
        let later = Date().addingTimeInterval(60)
        var report = try ASCMHL.write(items: [mhlItem("A001/clip.mov", clip), mhlItem("A001/note.txt", other)],
                                      algorithm: .xxh64, destinationRoot: root, options: mhlOptions(date: later))
        check(report.histories.first?.verified == 2 && !report.hasProblems,
              "a card's \(format) history is checked when copying with another checksum",
              detail: report.summaryLines.joined(separator: " | "))

        // One file changed since: what is there now is not what the history recorded.
        var changed = clip
        changed[500] ^= 1
        try writeFile(root, "A001/clip.mov", changed)
        for (n, check64) in [HashAlgorithm.xxh64, algorithm].enumerated() {
            let copy = try makeTempDir("mhl-\(format)-changed-\(n)")
            try FileManager.default.copyItem(at: card, to: copy.appendingPathComponent("A001"))
            report = try ASCMHL.write(items: [mhlItem("A001/clip.mov", changed, algorithm: check64),
                                              mhlItem("A001/note.txt", other, algorithm: check64)],
                                      algorithm: check64, destinationRoot: copy,
                                      options: mhlOptions(date: later.addingTimeInterval(60)))
            check(report.hasProblems && report.histories.first?.verified == 1,
                  "a changed file is caught (copied with \(check64.rawValue))",
                  detail: report.summaryLines.joined(separator: " | "))
        }
    }
}

private func historyText(_ folder: URL, generation: Int) throws -> String {
    let directory = folder.appendingPathComponent("ascmhl")
    let prefix = String(format: "%04d_", generation)
    let name = try FileManager.default.contentsOfDirectory(atPath: directory.path).first { $0.hasPrefix(prefix) }
    return try String(contentsOf: directory.appendingPathComponent(name ?? "missing"), encoding: .utf8)
}

private func findTool(_ name: String) -> URL? {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    return (path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"])
        .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}

private func runTool(_ tool: URL, _ arguments: [String], in folder: URL) -> (ok: Bool, output: String) {
    let process = Process(), pipe = Pipe()
    process.executableURL = tool
    process.arguments = arguments
    process.currentDirectoryURL = folder
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (false, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus == 0, String(decoding: data, as: UTF8.self))
}
