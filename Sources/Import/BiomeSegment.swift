import Foundation
import zlib

/// One segment file of a stream of the Biome store, the system's own record of activity on
/// the user's devices (`~/Library/Biome/streams/restricted/<stream>/local` for this Mac and
/// `remote/<device>` for each other device).
///
/// The layout, with every number little-endian: `SEGB`; the number of records; the time the
/// segment was made; the store version; 12 bytes not read here; then from byte 32 the
/// records, each beginning at a multiple of 4 bytes with the CRC-32 of its body, the data
/// version of its event, and the body, a protobuf message. From the end of the file
/// backwards stands one entry of 16 bytes for each record, the first record's last: the
/// record's end counted from byte 32, its state, and its time in seconds since 2001.
nonisolated struct BiomeSegment: Sendable {
    static let storeVersion: UInt32 = 10
    static let headerSize = 32
    private static let entrySize = 16
    private static let recordPrefixSize = 8

    struct Record: Sendable {
        /// Where the record begins, counted from byte 32 as the file's own entries count.
        let offset: Int
        /// The record's bytes, with its CRC-32 and data version.
        let length: Int
        /// Whether the system still holds the record: a pruned record is zeroed in place.
        let isLive: Bool
        /// Whether the body is the one the CRC-32 was made of. A live record that is not
        /// intact is half written, or was zeroed without its state being changed.
        let isIntact: Bool
        let date: Date
        let dataVersion: UInt32
        let body: Data
    }

    let records: [Record]

    /// How many records a segment holds, from the first bytes of its file.
    static func recordCount(header: Data) throws(BiomeFormatError) -> Int {
        guard header.count >= headerSize, header.prefix(4) == Data("SEGB".utf8) else { throw BiomeFormatError("no SEGB header") }
        let version = number(UInt32.self, in: header, at: 16)
        guard version == storeVersion else { throw BiomeFormatError("store version \(version)") }
        return Int(number(UInt32.self, in: header, at: 4))
    }

    /// - Parameter firstIndex: The first record wanted; the ones before it are not read.
    init(_ data: Data, from firstIndex: Int = 0) throws(BiomeFormatError) {
        let count = try Self.recordCount(header: data)
        let limit = data.count - Self.headerSize - count * Self.entrySize
        guard limit >= 0 else { throw BiomeFormatError("more entries than the file holds") }
        var records: [Record] = []
        var start = firstIndex == 0 || firstIndex > count ? 0 : Self.end(ofRecord: firstIndex - 1, in: data)
        for index in min(firstIndex, count)..<count {
            let entry = data.count - Self.entrySize * (index + 1)
            let end = Int(Self.number(UInt32.self, in: data, at: entry))
            let state = Self.number(UInt32.self, in: data, at: entry + 4)
            let time = Double(bitPattern: Self.number(UInt64.self, in: data, at: entry + 8))
            start = (start + 3) & ~3
            guard end >= start, end <= limit else { throw BiomeFormatError("a record's end outside the records") }
            let length = end - start
            var dataVersion: UInt32 = 0
            var body = Data()
            var isIntact = false
            if length >= Self.recordPrefixSize {
                let base = data.startIndex + Self.headerSize + start
                dataVersion = Self.number(UInt32.self, in: data, at: Self.headerSize + start + 4)
                body = data.subdata(in: base + Self.recordPrefixSize..<base + length)
                let sum = body.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
                isIntact = UInt32(truncatingIfNeeded: sum) == Self.number(UInt32.self, in: data, at: Self.headerSize + start)
            }
            records.append(Record(
                offset: start, length: length, isLive: state == 1, isIntact: isIntact,
                date: Date(timeIntervalSinceReferenceDate: time), dataVersion: dataVersion, body: body
            ))
            start = end
        }
        self.records = records
    }

    private static func end(ofRecord index: Int, in data: Data) -> Int {
        Int(number(UInt32.self, in: data, at: data.count - entrySize * (index + 1)))
    }

    private static func number<T: FixedWidthInteger>(_ type: T.Type, in data: Data, at offset: Int) -> T {
        data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
