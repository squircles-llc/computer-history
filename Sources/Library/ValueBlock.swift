import Compression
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

    /// The rows whose values the block holds, in order.
    let rows: [Int64]
    /// Where the value of each row ends in `bytes`, counted from `start`.
    private let ends: [Int]
    /// The block's bytes as they are before compression; the values begin at `start`.
    private let bytes: [UInt8]
    private let start: Int

    enum FormatError: Error {
        /// The bytes are not a block's, or not whole.
        case damaged
    }

    /// How a block's bytes are compressed, in its first byte.
    private enum Format: UInt8 {
        case lzfse = 1
    }

    /// The bytes before the compressed ones: the format, and how many bytes they decompress to.
    private static let prefixSize = 1 + MemoryLayout<UInt32>.size
    /// More bytes than a block ever holds: a count beyond it is not believed, and no memory is asked for it.
    private static let greatestLength = 1 << 30
    /// The bytes that say which row a value is of and how long it is.
    private static let entrySize = MemoryLayout<Int64>.size + MemoryLayout<UInt32>.size

    init(values: [Int64: Data]) {
        let ordered = values.sorted { $0.key < $1.key }
        var bytes = [UInt8]()
        bytes.reserveCapacity(MemoryLayout<UInt32>.size + ordered.reduce(0) { $0 + Self.entrySize + $1.value.count })
        withUnsafeBytes(of: UInt32(ordered.count).littleEndian) { bytes.append(contentsOf: $0) }
        var ends: [Int] = []
        var end = 0
        for (row, value) in ordered {
            withUnsafeBytes(of: row.littleEndian) { bytes.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(value.count).littleEndian) { bytes.append(contentsOf: $0) }
            end += value.count
            ends.append(end)
        }
        start = bytes.count
        for (_, value) in ordered { bytes.append(contentsOf: value) }
        rows = ordered.map(\.key)
        self.ends = ends
        self.bytes = bytes
    }

    /// Reads a block as `data` gives it.
    init(data: Data) throws {
        guard data.count > Self.prefixSize, Format(rawValue: data[data.startIndex]) == .lzfse else { throw FormatError.damaged }
        let length = Int(UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self) }))
        guard length <= Self.greatestLength else { throw FormatError.damaged }
        // The length is known, so the bytes are decompressed once, into their place.
        let bytes = [UInt8](unsafeUninitializedCapacity: length) { buffer, count in
            count = data.withUnsafeBytes { packed in
                guard let target = buffer.baseAddress, let source = packed.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(target, length, source + Self.prefixSize, packed.count - Self.prefixSize, nil, COMPRESSION_LZFSE)
            }
        }
        guard bytes.count == length, length >= MemoryLayout<UInt32>.size else { throw FormatError.damaged }
        // The count, then the row and the length of each value, then the values side by side.
        func integer<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
            T(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
        }
        let count = Int(integer(at: 0, as: UInt32.self))
        guard count <= (length - MemoryLayout<UInt32>.size) / Self.entrySize else { throw FormatError.damaged }
        var rows: [Int64] = []
        var ends: [Int] = []
        rows.reserveCapacity(count)
        ends.reserveCapacity(count)
        var end = 0
        for index in 0..<count {
            let entry = MemoryLayout<UInt32>.size + index * Self.entrySize
            let row = integer(at: entry, as: Int64.self)
            // The rows are in order, which is how a value is found among them.
            if let last = rows.last, row <= last { throw FormatError.damaged }
            rows.append(row)
            end += Int(integer(at: entry + MemoryLayout<Int64>.size, as: UInt32.self))
            ends.append(end)
        }
        start = MemoryLayout<UInt32>.size + count * Self.entrySize
        guard start + end == length else { throw FormatError.damaged }
        self.rows = rows
        self.ends = ends
        self.bytes = bytes
    }

    var isEmpty: Bool { rows.isEmpty }

    /// Gives `body` the bytes of the value of a row, where they are; `nil` when the block
    /// does not hold the row.
    func withValue<T>(ofRow row: Int64, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T? {
        var (low, high) = (0, rows.count)
        while low < high {
            let middle = (low + high) / 2
            if rows[middle] < row { low = middle + 1 } else { high = middle }
        }
        guard low < rows.count, rows[low] == row else { return nil }
        let range = start + (low > 0 ? ends[low - 1] : 0)..<start + ends[low]
        return try bytes.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[range])) }
    }

    /// The value of a row; `nil` when the block does not hold it.
    func value(ofRow row: Int64) -> Data? {
        withValue(ofRow: row) { Data($0) }
    }

    /// The values with the identifiers of their rows.
    var values: [Int64: Data] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0, value(ofRow: $0) ?? Data()) })
    }

    /// The block without the values of some rows.
    func removing(rows: [Int64]) -> ValueBlock {
        var values = values
        for row in rows { values[row] = nil }
        return ValueBlock(values: values)
    }

    /// The block as it is stored: the format, the count of its bytes, and the bytes
    /// compressed as one.
    var data: Data {
        get throws {
            var data = Data([Format.lzfse.rawValue])
            withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(try (Data(bytes) as NSData).compressed(using: .lzfse) as Data)
            return data
        }
    }
}
