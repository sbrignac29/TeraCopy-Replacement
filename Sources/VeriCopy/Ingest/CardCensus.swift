import Darwin
import Foundation
import VeriCopyCore

/// A second, independent look at what is on a card, to check the scan against.
///
/// The scan decides what gets copied, and a file it misses is never copied, never fails and
/// never shows up as missing: a card could read "Safe to format" with footage still only on
/// it. So this lists the same folder with plain `readdir`, sharing no code with SourceScanner,
/// and reports anything the scan did not pick up. It reads names and sizes, never contents.
enum CardCensus {
    /// What the scan missed under `root`, as messages for the user. Empty when it got everything.
    static func problems(root: URL, excluding excluded: Set<String>, plan: TransferPlan) -> [String] {
        var planned: [String: Int64] = [:]
        for item in plan.items { planned[key(item.relativePath)] = item.size }
        var problems: [String] = []
        walk(root.path, prefix: "", excluded: excluded, planned: planned, problems: &problems)
        return problems
    }

    /// File systems differ in case and in how they compose accents; neither is a missing file.
    private static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func walk(_ path: String, prefix: String, excluded: Set<String>,
                             planned: [String: Int64], problems: inout [String]) {
        guard let dir = opendir(path) else {
            problems.append("\(prefix.isEmpty ? path : prefix) couldn't be read: \(String(cString: strerror(errno)))")
            return
        }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                // readdir returns nil both at the end and on a read error.
                if errno != 0 {
                    problems.append("\(prefix.isEmpty ? path : prefix) couldn't be read to the end: \(String(cString: strerror(errno)))")
                }
                return
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            // Dot files are macOS's own (._x, .DS_Store) and can appear at any moment.
            if name.hasPrefix(".") { continue }
            if prefix.isEmpty, !CardDetection.isCopyable(name) || excluded.contains(name) { continue }

            let relative = prefix.isEmpty ? name : prefix + "/" + name
            let full = path + "/" + name
            var info = stat()
            guard lstat(full, &info) == 0 else {
                problems.append("\(relative) couldn't be read: \(String(cString: strerror(errno)))")
                continue
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                walk(full, prefix: relative, excluded: excluded, planned: planned, problems: &problems)
            case S_IFREG:
                guard let size = planned[key(relative)] else {
                    problems.append("\(relative) is on the card but was missed by the scan")
                    continue
                }
                if size != Int64(info.st_size) {
                    problems.append("\(relative) changed size while the card was being read")
                }
            default:
                if planned[key(relative)] == nil { problems.append("\(relative) was missed by the scan") }
            }
        }
    }
}
