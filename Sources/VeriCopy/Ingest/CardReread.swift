import Foundation
import VeriCopyCore

/// What a card re-read job does instead of copying: reads each file on the card once more,
/// straight from the card (the file cache is bypassed, so nothing comes from memory), and
/// compares its checksum with the one the primary copy recorded. Files are opened read-only;
/// nothing is written anywhere.
///
/// `QueueViewModel` runs a job that carries one of these instead of starting the copy engine.
final class CardRereadWork: @unchecked Sendable {
    enum Result: Sendable {
        case matched(String)
        case mismatched(String)
        case unreadable(String)
        case cancelled
    }

    static let mismatchMessage = "Read differently the second time"

    /// Card-relative path → the checksum the primary copy recorded.
    let expected: [String: String]
    let algorithm: HashAlgorithm

    private let lock = NSLock()
    private var cancelled = false
    private var paused = false
    private var bytesSoFar: Int64 = 0

    init(expected: [String: String], algorithm: HashAlgorithm) {
        self.expected = expected
        self.algorithm = algorithm
    }

    func cancel() { lock.withLock { cancelled = true } }
    func pause() { lock.withLock { paused = true } }
    func resume() { lock.withLock { paused = false } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    /// Bytes of the current file read so far, for the progress bar.
    var currentFileBytes: Int64 { lock.withLock { bytesSoFar } }

    /// Reads one file and compares it. Blocks, so call it off the main thread.
    func check(_ url: URL, relativePath: String) -> Result {
        lock.withLock { bytesSoFar = 0 }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            return .unreadable(errno == ENOENT ? "No longer on the card" : "Couldn't be opened: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        // Straight from the card, never from memory: the first read may still be cached.
        _ = fcntl(fd, F_NOCACHE, 1)
        let hasher = algorithm.makeHasher()
        let size = 4 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { buffer.deallocate() }
        while true {
            while lock.withLock({ paused && !cancelled }) { usleep(100_000) }
            if isCancelled { return .cancelled }
            let count = read(fd, buffer, size)
            if count < 0 {
                if errno == EINTR { continue }
                return .unreadable("Couldn't be read: \(String(cString: strerror(errno)))")
            }
            if count == 0 { break }
            hasher.update(buffer: UnsafeRawBufferPointer(start: buffer, count: count))
            lock.withLock { bytesSoFar += Int64(count) }
        }
        let hex = hasher.finalizedHex()
        guard let first = expected[relativePath] else { return .unreadable("Not in the primary copy's checksums") }
        return first.caseInsensitiveCompare(hex) == .orderedSame ? .matched(hex) : .mismatched(hex)
    }
}
