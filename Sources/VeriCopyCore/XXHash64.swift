import Foundation

/// xxHash64 with seed 0, as used for camera-card offloads and recorded in ASC MHL as `xxh64`.
///
/// Written out by `finalizedHex()` in xxHash's canonical form: the 64-bit result as big-endian
/// bytes, so 16 lowercase hex digits. That is the form `xxhsum` prints and ASC MHL stores, and
/// what offload tools and delivery specs call "xxHash64BE". Printing the same number in
/// little-endian order gives a different string for identical data, and a check between the
/// two fails, so there is deliberately no other form.
///
/// The algorithm keeps four 64-bit lanes and folds the input into them 32 bytes at a step;
/// the lanes do not depend on each other, so the processor works on all four at once. Bytes
/// that do not fill a 32-byte stripe wait in `tail` for the next call, so the result does not
/// depend on how the data was split into chunks — the selftest checks that at every split.
public final class XXHash64Hasher: StreamingHasher {
    private static let prime1: UInt64 = 0x9E37_79B1_85EB_CA87
    private static let prime2: UInt64 = 0xC2B2_AE3D_27D4_EB4F
    private static let prime3: UInt64 = 0x1656_67B1_9E37_79F9
    private static let prime4: UInt64 = 0x85EB_CA77_C2B2_AE63
    private static let prime5: UInt64 = 0x27D4_EB2F_1656_67C5

    private var lane1: UInt64 = prime1 &+ prime2
    private var lane2: UInt64 = prime2
    private var lane3: UInt64 = 0
    private var lane4: UInt64 = 0 &- prime1
    private var totalLength: UInt64 = 0

    /// Input not yet folded in: fewer than 32 bytes, waiting for the rest of their stripe.
    private var tail = [UInt8](repeating: 0, count: 32)
    private var tailCount = 0

    public init() {}

    @inline(__always)
    private static func rotateLeft(_ value: UInt64, _ bits: UInt64) -> UInt64 {
        (value &<< bits) | (value &>> (64 - bits))
    }

    @inline(__always)
    private static func round(_ accumulator: UInt64, _ input: UInt64) -> UInt64 {
        rotateLeft(accumulator &+ input &* prime2, 31) &* prime1
    }

    @inline(__always)
    private static func mergeRound(_ accumulator: UInt64, _ lane: UInt64) -> UInt64 {
        (accumulator ^ round(0, lane)) &* prime1 &+ prime4
    }

    @inline(__always)
    private static func load64(_ base: UnsafeRawPointer, _ offset: Int) -> UInt64 {
        UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    @inline(__always)
    private static func load32(_ base: UnsafeRawPointer, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    public func update(_ data: Data) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            update(buffer: raw)
        }
    }

    public func update(buffer: UnsafeRawBufferPointer) {
        guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
        let count = buffer.count
        totalLength &+= UInt64(count)

        // Not enough for a stripe even with what is already waiting: keep it for later.
        if tailCount + count < 32 {
            tail.withUnsafeMutableBytes { tailBytes in
                tailBytes.baseAddress!.advanced(by: tailCount).copyMemory(from: base, byteCount: count)
            }
            tailCount += count
            return
        }

        var offset = 0
        // Lanes in locals for the loop: a stored property would be re-read and re-written on
        // every step.
        var a = lane1, b = lane2, c = lane3, d = lane4

        // Finish the stripe left over from the previous call.
        if tailCount > 0 {
            offset = 32 - tailCount
            tail.withUnsafeMutableBytes { tailBytes in
                let stripe = tailBytes.baseAddress!
                stripe.advanced(by: tailCount).copyMemory(from: base, byteCount: offset)
                a = Self.round(a, Self.load64(stripe, 0))
                b = Self.round(b, Self.load64(stripe, 8))
                c = Self.round(c, Self.load64(stripe, 16))
                d = Self.round(d, Self.load64(stripe, 24))
            }
            tailCount = 0
        }

        // The bulk of the data, a whole stripe at a time. The caller's buffer starts wherever
        // its data starts, so the loads must not assume alignment.
        while count - offset >= 32 {
            a = Self.round(a, Self.load64(base, offset))
            b = Self.round(b, Self.load64(base, offset + 8))
            c = Self.round(c, Self.load64(base, offset + 16))
            d = Self.round(d, Self.load64(base, offset + 24))
            offset += 32
        }
        lane1 = a; lane2 = b; lane3 = c; lane4 = d

        let remaining = count - offset
        if remaining > 0 {
            tail.withUnsafeMutableBytes { tailBytes in
                tailBytes.baseAddress!.copyMemory(from: base.advanced(by: offset), byteCount: remaining)
            }
            tailCount = remaining
        }
    }

    /// The 64-bit result. Reads the state without changing it, so asking twice is harmless.
    public func finalizedValue() -> UInt64 {
        var hash: UInt64
        if totalLength >= 32 {
            hash = Self.rotateLeft(lane1, 1) &+ Self.rotateLeft(lane2, 7)
                &+ Self.rotateLeft(lane3, 12) &+ Self.rotateLeft(lane4, 18)
            hash = Self.mergeRound(hash, lane1)
            hash = Self.mergeRound(hash, lane2)
            hash = Self.mergeRound(hash, lane3)
            hash = Self.mergeRound(hash, lane4)
        } else {
            hash = Self.prime5   // seed + prime5, with seed 0
        }
        hash &+= totalLength

        tail.withUnsafeBytes { tailBytes in
            let base = tailBytes.baseAddress!
            var offset = 0
            while tailCount - offset >= 8 {
                hash ^= Self.round(0, Self.load64(base, offset))
                hash = Self.rotateLeft(hash, 27) &* Self.prime1 &+ Self.prime4
                offset += 8
            }
            if tailCount - offset >= 4 {
                hash ^= UInt64(Self.load32(base, offset)) &* Self.prime1
                hash = Self.rotateLeft(hash, 23) &* Self.prime2 &+ Self.prime3
                offset += 4
            }
            while offset < tailCount {
                hash ^= UInt64(base.load(fromByteOffset: offset, as: UInt8.self)) &* Self.prime5
                hash = Self.rotateLeft(hash, 11) &* Self.prime1
                offset += 1
            }
        }

        hash ^= hash &>> 33
        hash &*= Self.prime2
        hash ^= hash &>> 29
        hash &*= Self.prime3
        hash ^= hash &>> 32
        return hash
    }

    /// Canonical (big-endian) hex: 16 lowercase digits.
    public func finalizedHex() -> String {
        withUnsafeBytes(of: finalizedValue().bigEndian) { HexEncoding.lowercase($0) }
    }
}
