import Foundation

nonisolated extension UUID {
    /// A UUID that begins with the time it was made at, so that the UUIDs of rows stored one
    /// after the other stand side by side in an index and a new one is written at its end:
    /// version 7 of RFC 9562, 48 bits of milliseconds since 1970 and 74 random bits. A fully
    /// random UUID falls anywhere in the index, and each one stored rewrites another page.
    static func timeOrdered(at date: Date = Date()) -> UUID {
        var bytes = UUID().uuid
        let milliseconds = UInt64(max(date.timeIntervalSince1970, 0) * 1000)
        bytes.0 = UInt8(truncatingIfNeeded: milliseconds >> 40)
        bytes.1 = UInt8(truncatingIfNeeded: milliseconds >> 32)
        bytes.2 = UInt8(truncatingIfNeeded: milliseconds >> 24)
        bytes.3 = UInt8(truncatingIfNeeded: milliseconds >> 16)
        bytes.4 = UInt8(truncatingIfNeeded: milliseconds >> 8)
        bytes.5 = UInt8(truncatingIfNeeded: milliseconds)
        // The version; the variant bits of a random UUID are those of RFC 9562 already.
        bytes.6 = 0x70 | (bytes.6 & 0x0F)
        return UUID(uuid: bytes)
    }
}
