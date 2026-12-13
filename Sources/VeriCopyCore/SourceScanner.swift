import Foundation

/// Expands user-selected files/folders into a flat, per-file work list.
/// Safe to run off the main thread; never throws — problems are reported in `scanErrors`.
public enum SourceScanner {

    public static func scan(sources: [URL]) -> TransferPlan {
        var plan = TransferPlan()
        var seenDirectories = Set<String>()
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]

        for source in sources {
            let source = source.standardizedFileURL
            guard let values = try? source.resourceValues(forKeys: keys) else {
                plan.scanErrors.append("Could not read \(source.path)")
                continue
            }

            if values.isSymbolicLink == true {
                appendFile(&plan, source: source, relative: source.lastPathComponent, size: 0, symlink: true)
            } else if values.isDirectory == true {
                let rootName = source.lastPathComponent
                addDirectory(&plan, relative: rootName, source: source, seen: &seenDirectories)

                let enumerator = fm.enumerator(
                    at: source,
                    includingPropertiesForKeys: Array(keys),
                    options: [],
                    errorHandler: { url, error in
                        plan.scanErrors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                        return true // keep enumerating
                    }
                )
                let rootComponents = source.pathComponents

                while let child = enumerator?.nextObject() as? URL {
                    // Where the child sits inside the source, by counting path components rather
                    // than matching text. The enumerator does not always spell the source's own
                    // components as they were given: inside a folder named "PRIVATE" (every Sony
                    // card's footage folder) it reports ".../private/...", and a prefix
                    // comparison then dropped every file in it without a word.
                    let childComponents = child.standardizedFileURL.pathComponents
                    guard childComponents.count > rootComponents.count,
                          zip(rootComponents, childComponents).allSatisfy({
                              $0.compare($1, options: .caseInsensitive) == .orderedSame
                          }) else {
                        plan.scanErrors.append("Skipped \(child.path): not inside \(source.path)")
                        continue
                    }
                    let tail = Array(childComponents.dropFirst(rootComponents.count))
                    let relative = ([rootName] + tail).joined(separator: "/")
                    // The source as given plus the child's own components, so the folder names
                    // keep the case they have on disk.
                    let childURL = tail.reduce(source) { $0.appendingPathComponent($1) }

                    // Read from the enumerator's URL, which already holds these values.
                    guard let childValues = try? child.resourceValues(forKeys: keys) else {
                        plan.scanErrors.append("Could not read \(childURL.path)")
                        continue
                    }
                    if childValues.isSymbolicLink == true {
                        appendFile(&plan, source: childURL, relative: relative, size: 0, symlink: true)
                    } else if childValues.isDirectory == true {
                        addDirectory(&plan, relative: relative, source: childURL, seen: &seenDirectories)
                    } else {
                        appendFile(&plan, source: childURL, relative: relative,
                                   size: Int64(childValues.fileSize ?? 0), symlink: false)
                    }
                }
            } else {
                appendFile(&plan, source: source, relative: source.lastPathComponent,
                           size: Int64(values.fileSize ?? 0), symlink: false)
            }
        }

        // Create shallow directories before deep ones. Each path's depth is counted once and the
        // sort compares the counts, rather than splitting both paths again at every comparison.
        plan.directories = plan.directories
            .map { (depth: $0.components(separatedBy: "/").count, path: $0) }
            .sorted { $0.depth < $1.depth }
            .map { $0.path }
        return plan
    }

    private static func appendFile(_ plan: inout TransferPlan, source: URL, relative: String, size: Int64, symlink: Bool) {
        plan.items.append(FileItem(sourceURL: source, relativePath: relative, size: size, isSymlink: symlink))
        plan.totalBytes += size
    }

    private static func addDirectory(_ plan: inout TransferPlan, relative: String, source: URL, seen: inout Set<String>) {
        guard seen.insert(relative).inserted else { return }
        plan.directories.append(relative)
        plan.directorySources.append((source: source, relative: relative))
    }
}
