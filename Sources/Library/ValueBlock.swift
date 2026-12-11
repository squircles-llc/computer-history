import Foundation

/// The values of neighbouring rows of one column, kept together and compressed as one.
///
/// Rows stored one after the other hold nearly the same bytes: a passage is the passage
/// before it with a line changed, and a layout the layout of the same screen a moment
/// earlier. Compressed one by one they stay nearly as large as they are; compressed
/// together, each costs what it adds to its neighbours. Search engines keep stored text
/// this way (Lucene's stored fields, in blocks of 16 KB for speed and 60 KB for size).
nonisolated struct ValueBlock: Sendable {
    /// How many bytes of values make a block: the block size of Lucene's stored fields
    /// where they are kept for size.
    static let size = 61_440

    /// The values side by side.
    private var bytes: Data
    /// Where the value of each row is in `bytes`.
    private var ranges: [Int64: Range<Int>]

    enum FormatError: Error {
        /// The bytes are not a block's, or not whole.
        case damaged
    }

    /// How a block's bytes are compressed, in its first byte.
    private enum Format: UInt8 {
        case lzfse = 1
    }

    init(values: [Int64: Data]) {
        bytes = Data()
        ranges = [:]
        for (identifier, value) in values.sorted(by: { $0.key < $1.key }) {
            ranges[identifier] = bytes.count..<bytes.count + value.count
            bytes.append(value)
        }
    }

    /// Reads a block as `data` gives it.
    init(data: Data) throws {
        guard data.count >= 5, Format(rawValue: data[data.startIndex]) == .lzfse else { throw FormatError.damaged }
        let plain: Data
        do {
            plain = try (data.dropFirst() as NSData).decompressed(using: .lzfse) as Data
        } catch {
            throw FormatError.damaged
        }
        // The count, then the identifier and length of each value, then the values side by side.
        func integer<T: FixedWidthInteger>(at offset: Int, as type: T.Type) throws -> T {
            guard offset >= 0, offset + MemoryLayout<T>.size <= plain.count else { throw FormatError.damaged }
            return T(littleEndian: plain.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
        }
        let count = Int(try integer(at: 0, as: UInt32.self))
        let entrySize = MemoryLayout<Int64>.size + MemoryLayout<UInt32>.size
        guard count <= plain.count / entrySize else { throw FormatError.damaged }
        let start = MemoryLayout<UInt32>.size + count * entrySize
        var offset = 0
        var ranges: [Int64: Range<Int>] = [:]
        ranges.reserveCapacity(count)
        for index in 0..<count {
            let entry = MemoryLayout<UInt32>.size + index * entrySize
            let identifier = try integer(at: entry, as: Int64.self)
            let length = Int(try integer(at: entry + MemoryLayout<Int64>.size, as: UInt32.self))
            guard start + offset + length <= plain.count else { throw FormatError.damaged }
            ranges[identifier] = offset..<offset + length
            offset += length
        }
        bytes = plain.subdata(in: plain.startIndex + start..<plain.startIndex + start + offset)
        self.ranges = ranges
    }

    var isEmpty: Bool { ranges.isEmpty }

    /// The rows whose values the block holds.
    var rows: Dictionary<Int64, Range<Int>>.Keys { ranges.keys }

    /// The value of a row; `nil` when the block does not hold it.
    func value(ofRow row: Int64) -> Data? {
        ranges[row].map { bytes.subdata(in: bytes.startIndex + $0.lowerBound..<bytes.startIndex + $0.upperBound) }
    }

    /// The values with the identifiers of their rows.
    var values: [Int64: Data] {
        Dictionary(uniqueKeysWithValues: ranges.keys.map { ($0, value(ofRow: $0) ?? Data()) })
    }

    /// The block without the values of some rows.
    func removing(rows: [Int64]) -> ValueBlock {
        var values = values
        for row in rows { values[row] = nil }
        return ValueBlock(values: values)
    }

    /// The block as it is stored: its values in the order of their rows, compressed as one.
    var data: Data {
        get throws {
            let ordered = ranges.keys.sorted().map { (key: $0, value: value(ofRow: $0) ?? Data()) }
            var plain = Data(capacity: 4 + ordered.reduce(0) { $0 + 12 + $1.value.count })
            withUnsafeBytes(of: UInt32(ordered.count).littleEndian) { plain.append(contentsOf: $0) }
            for (identifier, value) in ordered {
                withUnsafeBytes(of: identifier.littleEndian) { plain.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(value.count).littleEndian) { plain.append(contentsOf: $0) }
            }
            for (_, value) in ordered { plain.append(value) }
            var data = Data([Format.lzfse.rawValue])
            data.append(try (plain as NSData).compressed(using: .lzfse) as Data)
            return data
        }
    }
}
