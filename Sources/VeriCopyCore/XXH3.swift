import Foundation

// XXH3-64 and XXH128 with the default secret and seed 0, as `xxhsum -H3` and `xxhsum -H2`
// compute them and ASC MHL records them (`xxh3`, `xxh128`). Ported from the reference
// implementation, xxHash 0.8.3 (github.com/Cyan4973/xxHash, BSD 2-Clause).
//
// The two share almost everything. Up to 240 bytes each has its own short formulas. Beyond
// that, both run the same loop over 64-byte stripes and differ only in how the loop's eight
// lanes are folded into a result at the end.

/// The state of a hash in progress. Both hashers wrap one of these.
struct XXH3Core {
    static let prime32x1: UInt64 = 0x9E37_79B1
    static let prime32x2: UInt64 = 0x85EB_CA77
    static let prime32x3: UInt64 = 0xC2B2_AE3D
    static let prime1: UInt64 = 0x9E37_79B1_85EB_CA87
    static let prime2: UInt64 = 0xC2B2_AE3D_27D4_EB4F
    static let prime3: UInt64 = 0x1656_67B1_9E37_79F9
    static let prime4: UInt64 = 0x85EB_CA77_C2B2_AE63
    static let prime5: UInt64 = 0x27D4_EB2F_1656_67C5
    static let mix1: UInt64 = 0x1656_6791_9E37_79F9
    static let mix2: UInt64 = 0x9FB2_1C65_1E98_DF25

    static let stripe = 64
    static let stripesPerBlock = 16
    static let bufferSize = 256
    /// The longest input that uses the short formulas.
    static let shortLimit = 240

    /// The default secret. Kept in memory that is never freed, so the loops can read it
    /// through a plain pointer.
    static let secret: UnsafeRawPointer = {
        let bytes: [UInt8] = [
            0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
            0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
            0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
            0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
            0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
            0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
            0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
            0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31, 0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
            0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
            0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
            0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
            0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
        ]
        let memory = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 64)
        bytes.withUnsafeBytes { memory.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
        return UnsafeRawPointer(memory)
    }()

    private var lanes = SIMD8<UInt64>(prime32x3, prime1, prime2, prime3, prime4, prime32x2, prime5, prime32x1)
    /// Input not yet folded in. The end of a hash treats its last 64 bytes specially, so the
    /// most recent bytes always wait here until it is known that more follow. Once anything
    /// has been folded in, the last 64 bytes of the buffer are the last 64 folded.
    private var buffer = [UInt8](repeating: 0, count: bufferSize)
    private var buffered = 0
    /// Stripes folded into the current 1,024-byte block.
    private var stripesInBlock = 0
    private var totalLength: UInt64 = 0

    // MARK: Reading the input

    @inline(__always)
    static func load64(_ base: UnsafeRawPointer, _ offset: Int) -> UInt64 {
        UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    @inline(__always)
    static func load32(_ base: UnsafeRawPointer, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    private static func loadStripe(_ base: UnsafeRawPointer) -> SIMD8<UInt64> {
        base.loadUnaligned(as: SIMD8<UInt64>.self) // every Mac is little-endian, as xxHash is
    }

    /// Folds one 64-byte stripe into the lanes.
    @inline(__always)
    private static func fold(_ lanes: inout SIMD8<UInt64>, _ input: UnsafeRawPointer, _ key: UnsafeRawPointer) {
        let data = loadStripe(input)
        let keyed = data ^ loadStripe(key)
        // Each lane's data goes to its neighbour.
        let swapped = SIMD8<UInt64>(data[1], data[0], data[3], data[2], data[5], data[4], data[7], data[6])
        lanes &+= swapped
        lanes &+= (keyed & SIMD8(repeating: 0xFFFF_FFFF)) &* (keyed &>> SIMD8(repeating: 32))
    }

    /// Folds in `count` stripes, mixing the lanes after every sixteenth.
    private static func consume(_ lanes: inout SIMD8<UInt64>, _ stripesInBlock: inout Int,
                                _ start: UnsafeRawPointer, stripes count: Int) {
        let secret = Self.secret
        let scrambleKey = loadStripe(secret + 128)
        var local = lanes
        var position = stripesInBlock
        var input = start
        var left = count
        while left > 0 {
            let run = min(left, stripesPerBlock - position)
            var key = secret + position * 8
            for _ in 0..<run {
                fold(&local, input, key)
                input += stripe
                key += 8
            }
            left -= run
            position += run
            if position == stripesPerBlock {
                local ^= local &>> SIMD8(repeating: 47)
                local ^= scrambleKey
                local &*= SIMD8(repeating: prime32x1)
                position = 0
            }
        }
        lanes = local
        stripesInBlock = position
    }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        guard var input = bytes.baseAddress, !bytes.isEmpty else { return }
        var left = bytes.count
        totalLength &+= UInt64(left)

        buffer.withUnsafeMutableBytes { raw in
            let waiting = raw.baseAddress!
            if left <= Self.bufferSize - buffered {
                (waiting + buffered).copyMemory(from: input, byteCount: left)
                buffered += left
                return
            }
            // More than fits: fill the buffer and fold it in.
            if buffered > 0 {
                let take = Self.bufferSize - buffered
                (waiting + buffered).copyMemory(from: input, byteCount: take)
                input += take
                left -= take
                Self.consume(&lanes, &stripesInBlock, UnsafeRawPointer(waiting), stripes: Self.bufferSize / Self.stripe)
                buffered = 0
            }
            // The bulk of it straight from the caller, always leaving at least one byte.
            if left > Self.bufferSize {
                let stripes = (left - 1) / Self.stripe
                Self.consume(&lanes, &stripesInBlock, input, stripes: stripes)
                input += stripes * Self.stripe
                left -= stripes * Self.stripe
                (waiting + Self.bufferSize - Self.stripe).copyMemory(from: input - Self.stripe, byteCount: Self.stripe)
            }
            waiting.copyMemory(from: input, byteCount: left)
            buffered = left
        }
    }

    // MARK: The result

    /// Calls `short` with the whole input when there are at most 240 bytes of it, otherwise
    /// `long` with the finished lanes. Leaves the state unchanged.
    func finish<Result>(short: (UnsafeRawPointer, Int) -> Result,
                        long: (SIMD8<UInt64>, UInt64) -> Result) -> Result {
        buffer.withUnsafeBytes { raw in
            let waiting = raw.baseAddress!
            if totalLength <= UInt64(Self.shortLimit) { return short(waiting, Int(totalLength)) }

            var lanes = self.lanes
            let lastKey = Self.secret + 121
            if buffered >= Self.stripe {
                var position = stripesInBlock
                Self.consume(&lanes, &position, waiting, stripes: (buffered - 1) / Self.stripe)
                Self.fold(&lanes, waiting + buffered - Self.stripe, lastKey)
            } else {
                // The last 64 bytes straddle what was folded in before and what waits now.
                let earlier = Self.stripe - buffered
                withUnsafeTemporaryAllocation(byteCount: Self.stripe, alignment: 16) { last in
                    let base = last.baseAddress!
                    base.copyMemory(from: waiting + Self.bufferSize - earlier, byteCount: earlier)
                    (base + earlier).copyMemory(from: waiting, byteCount: buffered)
                    Self.fold(&lanes, UnsafeRawPointer(base), lastKey)
                }
            }
            return long(lanes, totalLength)
        }
    }

    // MARK: Mixing

    @inline(__always)
    static func rotateLeft(_ value: UInt64, _ bits: UInt64) -> UInt64 {
        (value &<< bits) | (value &>> (64 - bits))
    }

    /// 64 × 64 → 128-bit multiply, with the two halves of the result combined.
    @inline(__always)
    static func multiplyFold(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let product = a.multipliedFullWidth(by: b)
        return product.high ^ product.low
    }

    static func avalanche(_ value: UInt64) -> UInt64 {
        var h = value
        h ^= h &>> 37
        h &*= mix1
        return h ^ (h &>> 32)
    }

    /// xxHash64's own final mix, which the shortest inputs use.
    static func avalanche64(_ value: UInt64) -> UInt64 {
        var h = value
        h ^= h &>> 33
        h &*= prime2
        h ^= h &>> 29
        h &*= prime3
        return h ^ (h &>> 32)
    }

    @inline(__always)
    static func mix16(_ input: UnsafeRawPointer, _ key: UnsafeRawPointer) -> UInt64 {
        multiplyFold(load64(input, 0) ^ load64(key, 0), load64(input, 8) ^ load64(key, 8))
    }

    /// Folds the eight lanes into 64 bits.
    static func merge(_ lanes: SIMD8<UInt64>, _ key: UnsafeRawPointer, start: UInt64) -> UInt64 {
        var result = start
        for i in 0..<4 {
            result &+= multiplyFold(lanes[2 * i] ^ load64(key, 16 * i), lanes[2 * i + 1] ^ load64(key, 16 * i + 8))
        }
        return avalanche(result)
    }

    /// 1 to 3 bytes packed into one word, with the length.
    static func pack(_ input: UnsafeRawPointer, _ length: Int) -> UInt32 {
        let first = UInt32(input.load(as: UInt8.self))
        let middle = UInt32(input.load(fromByteOffset: length >> 1, as: UInt8.self))
        let last = UInt32(input.load(fromByteOffset: length - 1, as: UInt8.self))
        return first << 16 | middle << 24 | last | UInt32(length) << 8
    }
}

/// XXH3-64. `finalizedHex()` is xxHash's canonical form: 16 hex digits, big-endian.
public final class XXH3Hasher: StreamingHasher {
    private typealias Core = XXH3Core
    private var core = XXH3Core()

    public init() {}

    public func update(_ data: Data) { data.withUnsafeBytes { core.update($0) } }
    public func update(buffer: UnsafeRawBufferPointer) { core.update(buffer) }

    /// Reads the state without changing it, so asking twice is harmless.
    public func finalizedValue() -> UInt64 {
        core.finish(short: Self.short) { lanes, length in
            Core.merge(lanes, Core.secret + 11, start: length &* Core.prime1)
        }
    }

    public func finalizedHex() -> String {
        withUnsafeBytes(of: finalizedValue().bigEndian) { HexEncoding.lowercase($0) }
    }

    private static func short(_ input: UnsafeRawPointer, _ length: Int) -> UInt64 {
        let secret = Core.secret
        let size = UInt64(length)
        switch length {
        case 0:
            return Core.avalanche64(Core.load64(secret, 56) ^ Core.load64(secret, 64))
        case 1...3:
            let key = UInt64(Core.load32(secret, 0) ^ Core.load32(secret, 4))
            return Core.avalanche64(UInt64(Core.pack(input, length)) ^ key)
        case 4...8:
            let word = UInt64(Core.load32(input, length - 4)) &+ UInt64(Core.load32(input, 0)) << 32
            var h = word ^ Core.load64(secret, 8) ^ Core.load64(secret, 16)
            h ^= Core.rotateLeft(h, 49) ^ Core.rotateLeft(h, 24)
            h &*= Core.mix2
            h ^= (h &>> 35) &+ size
            h &*= Core.mix2
            return h ^ (h &>> 28)
        case 9...16:
            let low = Core.load64(input, 0) ^ Core.load64(secret, 24) ^ Core.load64(secret, 32)
            let high = Core.load64(input, length - 8) ^ Core.load64(secret, 40) ^ Core.load64(secret, 48)
            return Core.avalanche(size &+ low.byteSwapped &+ high &+ Core.multiplyFold(low, high))
        case 17...128:
            var h = size &* Core.prime1
            for i in 0...((length - 1) / 32) {
                h &+= Core.mix16(input + 16 * i, secret + 32 * i)
                h &+= Core.mix16(input + length - 16 * (i + 1), secret + 32 * i + 16)
            }
            return Core.avalanche(h)
        default:
            var h = size &* Core.prime1
            for i in 0..<8 { h &+= Core.mix16(input + 16 * i, secret + 16 * i) }
            h = Core.avalanche(h)
            for i in 8..<(length / 16) { h &+= Core.mix16(input + 16 * i, secret + 16 * (i - 8) + 3) }
            h &+= Core.mix16(input + length - 16, secret + 119)
            return Core.avalanche(h)
        }
    }
}

/// XXH128. `finalizedHex()` is xxHash's canonical form: 32 hex digits, big-endian, the high
/// half first.
public final class XXH128Hasher: StreamingHasher {
    private typealias Core = XXH3Core
    public typealias Value = (high: UInt64, low: UInt64)
    private var core = XXH3Core()

    public init() {}

    public func update(_ data: Data) { data.withUnsafeBytes { core.update($0) } }
    public func update(buffer: UnsafeRawBufferPointer) { core.update(buffer) }

    /// Reads the state without changing it, so asking twice is harmless.
    public func finalizedValue() -> Value {
        core.finish(short: Self.short) { lanes, length in
            (high: Core.merge(lanes, Core.secret + 117, start: ~(length &* Core.prime2)),
             low: Core.merge(lanes, Core.secret + 11, start: length &* Core.prime1))
        }
    }

    public func finalizedHex() -> String {
        let value = finalizedValue()
        return withUnsafeBytes(of: (value.high.bigEndian, value.low.bigEndian)) { HexEncoding.lowercase($0) }
    }

    private static func mix32(_ h: inout Value, _ first: UnsafeRawPointer, _ second: UnsafeRawPointer,
                              _ key: UnsafeRawPointer) {
        h.low &+= Core.mix16(first, key)
        h.low ^= Core.load64(second, 0) &+ Core.load64(second, 8)
        h.high &+= Core.mix16(second, key + 16)
        h.high ^= Core.load64(first, 0) &+ Core.load64(first, 8)
    }

    /// The last step for 17 to 240 bytes.
    private static func close(_ h: Value, _ size: UInt64) -> Value {
        let low = h.low &+ h.high
        let high = h.low &* Core.prime1 &+ h.high &* Core.prime4 &+ size &* Core.prime2
        return (high: 0 &- Core.avalanche(high), low: Core.avalanche(low))
    }

    private static func short(_ input: UnsafeRawPointer, _ length: Int) -> Value {
        let secret = Core.secret
        let size = UInt64(length)
        switch length {
        case 0:
            return (high: Core.avalanche64(Core.load64(secret, 80) ^ Core.load64(secret, 88)),
                    low: Core.avalanche64(Core.load64(secret, 64) ^ Core.load64(secret, 72)))
        case 1...3:
            let packed = Core.pack(input, length)
            let swapped = packed.byteSwapped
            let rotated = swapped << 13 | swapped >> 19
            let lowKey = Core.load32(secret, 0) ^ Core.load32(secret, 4)
            let highKey = Core.load32(secret, 8) ^ Core.load32(secret, 12)
            return (high: Core.avalanche64(UInt64(rotated ^ highKey)), low: Core.avalanche64(UInt64(packed ^ lowKey)))
        case 4...8:
            let word = UInt64(Core.load32(input, 0)) &+ UInt64(Core.load32(input, length - 4)) << 32
            let keyed = word ^ Core.load64(secret, 16) ^ Core.load64(secret, 24)
            let product = keyed.multipliedFullWidth(by: Core.prime1 &+ size << 2)
            let high = product.high &+ product.low << 1
            var low = product.low ^ high &>> 3
            low ^= low &>> 35
            low &*= Core.mix2
            low ^= low &>> 28
            return (high: Core.avalanche(high), low: low)
        case 9...16:
            let first = Core.load64(input, 0)
            var last = Core.load64(input, length - 8)
            let lowKey = Core.load64(secret, 32) ^ Core.load64(secret, 40)
            let product = (first ^ last ^ lowKey).multipliedFullWidth(by: Core.prime1)
            var low = product.low &+ (size - 1) << 54
            last ^= Core.load64(secret, 48) ^ Core.load64(secret, 56)
            let high = product.high &+ last &+ (last & 0xFFFF_FFFF) &* (Core.prime32x2 - 1)
            low ^= high.byteSwapped
            let second = low.multipliedFullWidth(by: Core.prime2)
            return (high: Core.avalanche(second.high &+ high &* Core.prime2), low: Core.avalanche(second.low))
        case 17...128:
            var h: Value = (high: 0, low: size &* Core.prime1)
            for i in (0...((length - 1) / 32)).reversed() {
                mix32(&h, input + 16 * i, input + length - 16 * (i + 1), secret + 32 * i)
            }
            return close(h, size)
        default:
            var h: Value = (high: 0, low: size &* Core.prime1)
            for i in 0..<4 { mix32(&h, input + 32 * i, input + 32 * i + 16, secret + 32 * i) }
            h = (high: Core.avalanche(h.high), low: Core.avalanche(h.low))
            for i in 4..<(length / 32) { mix32(&h, input + 32 * i, input + 32 * i + 16, secret + 32 * (i - 4) + 3) }
            mix32(&h, input + length - 16, input + length - 32, secret + 103)
            return close(h, size)
        }
    }
}
