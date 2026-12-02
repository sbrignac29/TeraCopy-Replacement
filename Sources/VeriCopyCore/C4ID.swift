import Foundation

/// C4 ID (SMPTE ST 2114): a file's SHA-512, written as "c4" and 88 base-58 digits.
///
/// ASC MHL uses it to identify its own manifests: the chain file records the C4 ID of every
/// generation, so a manifest edited or damaged after it was written no longer matches. It is
/// also one of the hash formats a manifest may record for a media file.
public enum C4ID {
    /// Base 58 without 0, O, I and l. The digit for zero is "1".
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)

    /// A 512-bit number needs at most 88 base-58 digits; shorter ones are padded with zeros.
    private static let digitCount = 88

    /// The ID of a SHA-512 digest given as 64 bytes, most significant first.
    public static func encode(sha512Digest digest: [UInt8]) -> String {
        precondition(digest.count == 64, "a SHA-512 digest is 64 bytes")
        var number = digest
        var digits = [UInt8](repeating: alphabet[0], count: digitCount)
        var position = digitCount
        // Long division by 58, most significant byte first, peeling off one digit per pass.
        var start = number.firstIndex(where: { $0 != 0 }) ?? number.count
        while start < number.count {
            var remainder = 0
            for index in start..<number.count {
                let value = remainder * 256 + Int(number[index])
                number[index] = UInt8(value / 58)
                remainder = value % 58
            }
            position -= 1
            digits[position] = alphabet[remainder]
            while start < number.count && number[start] == 0 { start += 1 }
        }
        return "c4" + String(decoding: digits, as: UTF8.self)
    }

    /// The ID of a SHA-512 digest given as 128 hex digits, or nil if it is not one.
    public static func encode(sha512Hex hex: String) -> String? {
        guard let bytes = HexEncoding.bytes(hex), bytes.count == 64 else { return nil }
        return encode(sha512Digest: bytes)
    }

    /// The ID of some data.
    public static func identify(_ data: Data) -> String {
        let hasher = C4Hasher()
        hasher.update(data)
        return hasher.finalizedHex()
    }
}

/// Streams data into a C4 ID. `finalizedHex()` returns the ID itself, which is not hex; the
/// name comes from the protocol every hasher here shares.
public final class C4Hasher: StreamingHasher {
    private let sha512 = HashAlgorithm.sha512.makeHasher()

    public init() {}

    public func update(_ data: Data) { sha512.update(data) }
    public func update(buffer: UnsafeRawBufferPointer) { sha512.update(buffer: buffer) }

    public func finalizedHex() -> String {
        // The SHA-512 hasher always yields 128 hex digits, so this cannot be nil.
        C4ID.encode(sha512Hex: sha512.finalizedHex())!
    }
}

extension HexEncoding {
    /// Bytes from hex digits in either case, or nil for an odd length or a non-hex character.
    static func bytes(_ hex: String) -> [UInt8]? {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        func value(_ digit: UInt8) -> UInt8? {
            switch digit {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return digit - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return digit - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return digit - UInt8(ascii: "A") + 10
            default: return nil
            }
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }
}
