import Foundation
import zlib

/// One segment file of a stream of the Biome store, the system's own record of activity on
/// the user's devices (`~/Library/Biome/streams/restricted/<stream>/local` for this Mac and
/// `remote/<device>` for each other device).
///
/// The layout, with every number little-endian: `SEGB`; the number of entries; the time the
/// segment was made; the store version; 12 bytes not read here; then from byte 32 the
/// records, each beginning at a multiple of 4 bytes with the CRC-32 of its body, the data
/// version of its event, and the body, a protobuf message. From the end of the file
/// backwards stands one entry of 16 bytes for each record, the first record's last: the
/// record's end counted from byte 32, its state, and its time in seconds since 2001.
///
/// A file has a fixed size. The system adds a record in three steps: it adds the record's
/// entry in the state `writing`, with the record's end, and counts it in the header; it
/// writes the record; it sets the state to `written`. When a record does not fit, it adds
/// one last entry instead, `closed`, which has no record and an end of 0, and begins a new
/// file. So the newest file of a folder may still grow, and its last entry may be one the
/// system is adding at that moment.
nonisolated struct BiomeSegment: Sendable {
    static let storeVersion: UInt32 = 10
    static let headerSize = 32
    private static let entrySize = 16
    private static let recordPrefixSize = 8

    /// The state of an entry, by the system's own numbers.
    enum State: UInt32, Sendable {
        /// Added, its record not yet written. With entries after it, a record whose writing
        /// was given up.
        case writing = 0
        case written = 1
        /// Pruned or deleted by the system: the body is zeroed in place.
        case removed = 3
        /// The file is full: the last entry, with no record.
        case closed = 4
    }

    struct Record: Sendable {
        /// The record's entry among the file's entries, counted from 0.
        let index: Int
        /// Where the record begins, counted from byte 32 as the file's own entries count.
        let offset: Int
        /// The record's bytes, with its CRC-32 and data version.
        let length: Int
        /// Never `closed`.
        let state: State
        /// Whether the body is the one the CRC-32 was made of. A written record that is not
        /// intact was zeroed in place by the system without its state being changed.
        let isIntact: Bool
        let date: Date
        let dataVersion: UInt32
        let body: Data
    }

    let records: [Record]
    /// How many of the file's entries were read, the closing entry included: the place to
    /// read on from. An entry the system is still adding is not read.
    let readCount: Int
    /// Whether the file ends with the closing entry, so that nothing is added to it any more.
    let isClosed: Bool

    /// How many entries a segment holds, from the first bytes of its file.
    static func recordCount(header: Data) throws(BiomeFormatError) -> Int {
        guard header.count >= headerSize, header.prefix(4) == Data("SEGB".utf8) else { throw BiomeFormatError("no SEGB header") }
        let version = number(UInt32.self, in: header, at: 16)
        guard version == storeVersion else { throw BiomeFormatError("store version \(version)") }
        return Int(number(UInt32.self, in: header, at: 4))
    }

    /// - Parameters:
    ///   - firstIndex: The first entry wanted; the ones before it are not read.
    ///   - mayGrow: Whether the system may still add to the file: the newest of its folder.
    ///     Its last entry, when it is being written or cannot be read as a record, is left
    ///     for a later reading; in any other file such an entry is a format this reader does
    ///     not know.
    init(_ data: Data, from firstIndex: Int = 0, mayGrow: Bool = false) throws(BiomeFormatError) {
        let count = try Self.recordCount(header: data)
        let limit = data.count - Self.headerSize - count * Self.entrySize
        guard limit >= 0 else { throw BiomeFormatError("more entries than the file holds") }
        var records: [Record] = []
        var isClosed = false
        var readCount = min(firstIndex, count)
        var start = readCount == 0 ? 0 : Int(Self.number(UInt32.self, in: data, at: data.count - Self.entrySize * readCount))
        for index in readCount..<count {
            let isLast = index == count - 1
            let entry = data.count - Self.entrySize * (index + 1)
            let end = Int(Self.number(UInt32.self, in: data, at: entry))
            let stateNumber = Self.number(UInt32.self, in: data, at: entry + 4)
            let time = Double(bitPattern: Self.number(UInt64.self, in: data, at: entry + 8))
            if stateNumber == State.closed.rawValue, isLast, end == 0 {
                isClosed = true
                readCount = count
                break
            }
            start = (start + 3) & ~3
            guard let state = State(rawValue: stateNumber), state != .closed, end - start >= Self.recordPrefixSize, end <= limit else {
                if mayGrow, isLast { break }
                let detail = switch State(rawValue: stateNumber) {
                case nil: "entry state \(stateNumber)"
                case .closed: "a closing entry before the last"
                default: "a record's end outside the records"
                }
                throw BiomeFormatError(detail)
            }
            if state == .writing, mayGrow, isLast { break }
            let base = data.startIndex + Self.headerSize + start
            let body = data.subdata(in: base + Self.recordPrefixSize..<base + end - start)
            let sum = body.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
            records.append(Record(
                index: index, offset: start, length: end - start, state: state,
                isIntact: UInt32(truncatingIfNeeded: sum) == Self.number(UInt32.self, in: data, at: Self.headerSize + start),
                date: Date(timeIntervalSinceReferenceDate: time),
                dataVersion: Self.number(UInt32.self, in: data, at: Self.headerSize + start + 4), body: body
            ))
            readCount = index + 1
            start = end
        }
        self.records = records
        self.readCount = readCount
        self.isClosed = isClosed
    }

    private static func number<T: FixedWidthInteger>(_ type: T.Type, in data: Data, at offset: Int) -> T {
        data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
