import Foundation

/// Paths compared by their text alone.
///
/// Foundation's `standardizedFileURL` looks at the disk: on macOS it drops a leading `/private`
/// only while the shorter path exists. So a folder's path changes spelling at the moment the
/// folder goes — `/var/folders/…/card` while it is there, `/private/var/folders/…/card` once it
/// is not — and a comparison made then fails. That is exactly when the drive-loss checks and the
/// resume preflight make theirs. Worked out from the text, a path reads the same whether or not
/// anything is at it.
enum PathText {
    /// macOS's top-level folders that are links into `/private`.
    private static let privateAliases: Set<Substring> = ["var", "tmp", "etc"]

    /// An absolute path's components, with `.` and `..` worked out, and `/private/var`,
    /// `/private/tmp` and `/private/etc` read as `/var`, `/tmp` and `/etc`.
    static func components(_ path: String) -> [Substring] {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        if parts.count >= 2, parts[0] == "private", privateAliases.contains(parts[1]) {
            parts.removeFirst()
        }
        return parts
    }

    /// `path` in that one spelling.
    static func canonical(_ path: String) -> String {
        "/" + components(path).joined(separator: "/")
    }

    /// Whether `path` is `root` or inside it, by component: "/Volumes/A" is a string prefix of
    /// "/Volumes/AB", and contains nothing of it.
    static func isSameOrInside(_ path: String, _ root: String) -> Bool {
        let parts = components(path), rootParts = components(root)
        return parts.count >= rootParts.count && parts.starts(with: rootParts)
    }
}
