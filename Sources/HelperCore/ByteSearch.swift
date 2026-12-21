import Foundation

/// Finding a short marker in large JSON. The C library's memmem goes byte by byte from the marker's first byte,
/// which is a quote for most markers and so matches everywhere in JSON. This looks for the marker's rarest
/// byte with memchr instead, and compares the rest only there.
public struct ByteMarker: Sendable {
    public let bytes: [UInt8]
    let anchor: Int

    public init(_ s: String) {
        let b = Array(s.utf8)
        bytes = b
        anchor = b.indices.min { Self.rank(b[$0]) < Self.rank(b[$1]) } ?? 0
    }

    /// Rough rarity in transcripts: uncommon letters first, punctuation last.
    static func rank(_ b: UInt8) -> Int {
        let order = Array("jqxzJQXZkvKVwyWYEUTbgBGfpmhPHMFOINDCRLSAucldrnsoaite".utf8)
        if let i = order.firstIndex(of: b) { return i }
        return b == UInt8(ascii: "\"") || b == UInt8(ascii: ":") || b == UInt8(ascii: ",") || b == UInt8(ascii: " ") ? 200 : 100
    }

    public var count: Int { bytes.count }

    /// First position of the marker in `base[from..<count]`.
    public func find(in base: UnsafeRawPointer, count: Int, from: Int = 0) -> Int? {
        let n = bytes.count
        guard n > 0, from >= 0, count - from >= n else { return nil }
        let a = bytes[anchor]
        // Positions the anchor byte can take for a match to fit: [from + anchor, count - n + anchor].
        var i = from + anchor
        let last = count - n + anchor
        return bytes.withUnsafeBytes { nb -> Int? in
            while i <= last {
                guard let p = memchr(base + i, Int32(a), last - i + 1) else { return nil }
                let at = base.distance(to: UnsafeRawPointer(p))
                let start = at - anchor
                if memcmp(base + start, nb.baseAddress!, n) == 0 { return start }
                i = at + 1
            }
            return nil
        }
    }

    public func find(in bytes: [UInt8], from: Int = 0) -> Int? {
        bytes.withUnsafeBytes { p in p.baseAddress.flatMap { find(in: $0, count: p.count, from: from) } }
    }
}
