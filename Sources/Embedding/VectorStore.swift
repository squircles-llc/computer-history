import Accelerate
import CVectorScan
import Foundation
import zlib

/// The vectors of the passages: kept in files of their own and searched where they lie.
///
/// The files are the only record of the vectors. A row is the vector of one passage, or of
/// one window of a passage too long for the model to read at once, so a passage may have
/// several rows: a unit vector as signed bytes, each component times 127. Three files hold the rows side by
/// side: `vectors` (the bytes), `passages` (whose vector it is, and a checksum of both)
/// and `bits` (one bit for each component, made from the bytes). A fourth, `state`, says
/// how many rows count. Rows are written and reach the disk before `state` counts them, and
/// `state` is replaced in one step, so what counts is always whole. A change that moves
/// rows is announced in `state` first; a store found in the middle of one checks every
/// row before it is used. A passage whose vector is lost that way is one without a vector,
/// and gets a new one like any other.
///
/// The files are mapped into memory, not read: the system holds their pages while they
/// are in use and may drop them at any time, and the app's own memory stays small.
///
/// A store is not safe to share between threads. Its owner uses it from one actor.
nonisolated final class VectorStore {
    struct Failure: Error, CustomStringConvertible {
        let description: String

        init(_ action: String, code: Int32 = errno) {
            description = "\(action): \(String(cString: strerror(code)))"
        }
    }

    /// One file of rows of a fixed size, read through a mapping and written through its descriptor.
    private final class RowFile {
        let rowSize: Int
        private let descriptor: Int32
        private var base: UnsafeMutableRawPointer?
        private var capacity = 0

        init(url: URL, rowSize: Int) throws {
            self.rowSize = rowSize
            descriptor = open(url.path, O_RDWR | O_CREAT, 0o644)
            guard descriptor >= 0 else { throw Failure("Could not open \(url.lastPathComponent)") }
        }

        deinit {
            if let base { munmap(base, capacity) }
            close(descriptor)
        }

        /// How many whole rows the file holds.
        func rowCount() throws -> Int {
            var information = stat()
            guard fstat(descriptor, &information) == 0 else { throw Failure("Could not measure a file of vectors") }
            return Int(information.st_size) / rowSize
        }

        /// Makes `rowCount` rows readable. The mapping is larger than the file, so that it
        /// seldom has to be made again; nothing beyond the file's end is ever read.
        func map(rowCount: Int) throws {
            let needed = rowCount * rowSize
            guard needed > capacity || base == nil else { return }
            if let base { munmap(base, capacity) }
            base = nil
            var wanted = 1 << 20
            while wanted < needed * 2 { wanted <<= 1 }
            let mapped = mmap(nil, wanted, PROT_READ, MAP_SHARED, descriptor, 0)
            guard mapped != MAP_FAILED else { throw Failure("Could not map a file of vectors") }
            base = mapped
            capacity = wanted
        }

        func row(_ index: Int) -> UnsafeRawPointer {
            UnsafeRawPointer(base! + index * rowSize)
        }

        func write(_ bytes: UnsafeRawBufferPointer, atRow index: Int) throws {
            var written = 0
            while written < bytes.count {
                let count = pwrite(descriptor, bytes.baseAddress! + written, bytes.count - written, off_t(index * rowSize + written))
                guard count > 0 else { throw Failure("Could not write vectors") }
                written += count
            }
        }

        func truncate(rowCount: Int) throws {
            guard ftruncate(descriptor, off_t(rowCount * rowSize)) == 0 else { throw Failure("Could not shorten a file of vectors") }
        }

        /// Returns once what was written is on the disk itself, not in a cache in front of it.
        func synchronize() throws {
            guard fcntl(descriptor, F_FULLFSYNC) == 0 else { throw Failure("Could not flush vectors to disk") }
        }
    }

    private struct State: Codable {
        var version = VectorStore.version
        var dimension: Int
        /// How many rows count. Whatever the files hold beyond them was never finished.
        var count = 0
        /// Rows are being moved; if the store is found so, the change did not end.
        var isChanging = false
    }

    /// The design of the files. A store of another design cannot be read.
    private static let version = 1
    /// The size of a row of `passages`: the passage's identifier, the checksum, and padding.
    private static let passageRowSize = 16

    let dimension: Int
    private let directory: URL
    private let wordCount: Int
    /// The most bytes of vectors that a search reads through. A larger store is searched
    /// by its bits first, which are an eighth of the size.
    private let scanBudget: Int
    /// With the scan of bytes, how many of the nearest passages get the exact score.
    private let scanCandidateCount: Int
    /// With the scan of bits, how many of the nearest passages get the exact score.
    private let bitCandidateCount: Int
    /// How many rows a thread should have before another thread is worth starting.
    private let rowsPerThread: Int
    private let vectors: RowFile
    private let passages: RowFile
    private let bits: RowFile
    private var state: State
    /// The most rows that one passage has, once worked out; forgotten at each change.
    private var mostRowsOfAPassage: Int?
    /// Rows whose checksum did not hold when a search read them.
    private(set) var hasDamage = false

    var count: Int { state.count }

    /// Opens the store in `directory`, or begins an empty one there.
    /// - Parameters:
    ///   - scanBudget: The most bytes of vectors that a search reads through.
    ///   - scanCandidateCount: How many passages the scan of bytes passes on for the exact score.
    ///   - bitCandidateCount: How many passages the scan of bits passes on for the exact score.
    ///   - rowsPerThread: How many rows a thread should have before another is started.
    init(
        directory: URL, dimension: Int, scanBudget: Int = 1 << 30, scanCandidateCount: Int = 200, bitCandidateCount: Int = 20_000,
        rowsPerThread: Int = 16_384
    ) throws {
        self.directory = directory
        self.dimension = dimension
        self.scanBudget = scanBudget
        self.scanCandidateCount = scanCandidateCount
        self.bitCandidateCount = bitCandidateCount
        self.rowsPerThread = rowsPerThread
        wordCount = (dimension + 63) / 64
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vectors = try RowFile(url: directory.appending(path: "vectors"), rowSize: dimension)
        passages = try RowFile(url: directory.appending(path: "passages"), rowSize: Self.passageRowSize)
        bits = try RowFile(url: directory.appending(path: "bits"), rowSize: wordCount * MemoryLayout<UInt64>.size)
        let stored = (try? Data(contentsOf: directory.appending(path: "state"))).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        state = stored.flatMap { $0.version == Self.version && $0.dimension == dimension ? $0 : nil } ?? State(dimension: dimension)
        // Rows that the files do not hold in full are not there, whatever was counted.
        let held = min(state.count, try vectors.rowCount(), try passages.rowCount())
        let isShort = held != state.count
        state.count = held
        try vectors.truncate(rowCount: held)
        try passages.truncate(rowCount: held)
        try map()
        if state.isChanging || isShort {
            try repair()
        } else {
            if try bits.rowCount() != held { try makeBits() }
            if stored == nil || isShort { try writeState() }
        }
    }

    /// A unit vector as stored: each component times 127, rounded to a signed byte. Search
    /// quality is the same as with the full floating-point values at a quarter of the size.
    static func quantized(_ vector: [Float]) -> Data {
        Data(vector.map { UInt8(bitPattern: Int8(max(-127, min(127, ($0 * 127).rounded())))) })
    }

    // MARK: Reading

    /// The passages that have rows, each once.
    var passageIDs: Set<Int64> {
        Set((0..<count).map(passageID(ofRow:)))
    }

    /// How many rows a first pass passes on so that the rows of the nearest `passageCount`
    /// passages are among them: a passage's best row has above it only rows of passages
    /// nearer than it, and each of those has at most the most rows that one passage has.
    private func rowCount(holdingNearest passageCount: Int) -> Int {
        if mostRowsOfAPassage == nil {
            var rows: [Int64: Int] = [:]
            for row in 0..<count { rows[passageID(ofRow: row), default: 0] += 1 }
            mostRowsOfAPassage = rows.values.max() ?? 1
        }
        return min(count, passageCount * (mostRowsOfAPassage ?? 1))
    }

    private func passageID(ofRow row: Int) -> Int64 {
        Int64(littleEndian: passages.row(row).loadUnaligned(as: Int64.self))
    }

    private func storedChecksum(ofRow row: Int) -> UInt32 {
        UInt32(littleEndian: passages.row(row).loadUnaligned(fromByteOffset: 8, as: UInt32.self))
    }

    private static func checksum(passageID: Int64, vector: UnsafeRawBufferPointer) -> UInt32 {
        var identifier = passageID.littleEndian
        var value = withUnsafeBytes(of: &identifier) { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt32($0.count)) }
        value = crc32(value, vector.bindMemory(to: UInt8.self).baseAddress, uInt32(vector.count))
        return UInt32(truncatingIfNeeded: value)
    }

    private static func uInt32(_ count: Int) -> UInt32 { UInt32(count) }

    private func isIntact(row: Int) -> Bool {
        let vector = UnsafeRawBufferPointer(start: vectors.row(row), count: dimension)
        return Self.checksum(passageID: passageID(ofRow: row), vector: vector) == storedChecksum(ofRow: row)
    }

    /// The passages closest to `query`, best first, each with its similarity: that of its
    /// closest row. Nothing is left out by its similarity; the order says how related each is.
    /// With `among`, only those passages are ranked: the rows of others are passed over in
    /// the first pass, so the nearest of them are found however few they are.
    ///
    /// A first pass picks the nearest rows by a cheap measure, and those get the exact
    /// score. While the vectors fit the scan budget the first pass is the dot product of
    /// the bytes with the query rounded to bytes; beyond it, the number of bits that
    /// differ (binary quantization with rescoring).
    func nearest(to query: [Float], limit: Int, among passageIDs: IdentifierSet? = nil) -> [RelatedPassage] {
        guard query.count == dimension, count > 0 else { return [] }
        let allowed = passageIDs.map { passageIDs in (0..<count).map { passageIDs.contains(passageID(ofRow: $0)) ? UInt8(1) : 0 } }
        let candidates = allowed.withOptionalBuffer { allowed in
            count * dimension <= scanBudget ? nearestByDot(to: query, allowed: allowed) : nearestByBits(to: query, allowed: allowed)
        }
        var best: [Int64: (score: Float, row: Int)] = [:]
        var floats = [Float](repeating: 0, count: dimension)
        for row in candidates {
            var product: Float = 0
            vDSP_vflt8(vectors.row(row).assumingMemoryBound(to: Int8.self), 1, &floats, 1, vDSP_Length(dimension))
            vDSP_dotpr(floats, 1, query, 1, &product, vDSP_Length(dimension))
            let score = product / 127
            let passageID = passageID(ofRow: row)
            // Rows that are not allowed come last by their bits when too few are, and are not wanted.
            if let passageIDs, !passageIDs.contains(passageID) { continue }
            if score > best[passageID]?.score ?? -2 { best[passageID] = (score, row) }
        }
        return best
            .sorted { $0.value.score != $1.value.score ? $0.value.score > $1.value.score : $0.key > $1.key }
            .prefix(limit)
            .filter { found in
                // A row that is not what was written says nothing about its passage.
                if isIntact(row: found.value.row) { return true }
                hasDamage = true
                return false
            }
            .map { RelatedPassage(passageID: $0.key, score: $0.value.score) }
    }

    private var threadCount: Int {
        max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8, count / rowsPerThread))
    }

    private func nearestByDot(to query: [Float], allowed: UnsafePointer<UInt8>?) -> [Int] {
        let rounded = query.map { Int8(max(-127, min(127, ($0 * 127).rounded()))) }
        let threads = threadCount
        let limit = rowCount(holdingNearest: scanCandidateCount)
        let indices = UnsafeMutablePointer<UInt32>.allocate(capacity: threads * limit)
        let scores = UnsafeMutablePointer<Int32>.allocate(capacity: threads * limit)
        let found = UnsafeMutablePointer<Int>.allocate(capacity: threads)
        defer {
            indices.deallocate()
            scores.deallocate()
            found.deallocate()
        }
        let rows = vectors.row(0).assumingMemoryBound(to: Int8.self)
        let (count, dimension) = (count, dimension)
        rounded.withUnsafeBufferPointer { rounded in
            // Each thread writes only its own part of the buffers.
            nonisolated(unsafe) let (indices, scores, found, rows, rounded, allowed) = (indices, scores, found, rows, rounded.baseAddress!, allowed)
            DispatchQueue.concurrentPerform(iterations: threads) { thread in
                let first = count * thread / threads
                let last = count * (thread + 1) / threads
                found[thread] = vector_scan_nearest_by_dot(
                    rows + first * dimension, first, last - first, dimension, rounded, allowed, limit, indices + thread * limit, scores + thread * limit
                )
            }
        }
        var nearest: [(row: Int, score: Int32)] = []
        for thread in 0..<threads {
            for place in 0..<found[thread] { nearest.append((Int(indices[thread * limit + place]), scores[thread * limit + place])) }
        }
        return nearest.sorted { $0.score != $1.score ? $0.score > $1.score : $0.row < $1.row }.prefix(limit).map(\.row)
    }

    private func nearestByBits(to query: [Float], allowed: UnsafePointer<UInt8>?) -> [Int] {
        var queryBits = [UInt64](repeating: 0, count: wordCount)
        for (index, value) in query.enumerated() where value > 0 { queryBits[index / 64] |= 1 << UInt64(index % 64) }
        let threads = threadCount
        let distances = UnsafeMutablePointer<UInt16>.allocate(capacity: count)
        let limit = rowCount(holdingNearest: bitCandidateCount)
        let indices = UnsafeMutablePointer<UInt32>.allocate(capacity: limit)
        defer {
            distances.deallocate()
            indices.deallocate()
        }
        let rows = bits.row(0).assumingMemoryBound(to: UInt64.self)
        let (count, wordCount) = (count, wordCount)
        queryBits.withUnsafeBufferPointer { queryBits in
            nonisolated(unsafe) let (distances, rows, queryBits, allowed) = (distances, rows, queryBits.baseAddress!, allowed)
            DispatchQueue.concurrentPerform(iterations: threads) { thread in
                let first = count * thread / threads
                let last = count * (thread + 1) / threads
                vector_scan_distances(rows + first * wordCount, first, last - first, wordCount, queryBits, allowed, distances + first)
            }
        }
        let found = vector_scan_nearest_by_distance(distances, count, limit, indices)
        return (0..<found).map { Int(indices[$0]) }
    }

    // MARK: Writing

    /// Adds the vectors of passages. They count once they are on the disk. A vector of
    /// another length is left out.
    func append(_ rows: [(passageID: Int64, vector: Data)]) throws {
        let rows = rows.filter { $0.vector.count == dimension }
        guard !rows.isEmpty else { return }
        var vectorBytes = Data(capacity: rows.count * dimension)
        var passageBytes = Data(capacity: rows.count * Self.passageRowSize)
        for row in rows {
            vectorBytes.append(row.vector)
            let checksum = row.vector.withUnsafeBytes { Self.checksum(passageID: row.passageID, vector: $0) }
            withUnsafeBytes(of: row.passageID.littleEndian) { passageBytes.append(contentsOf: $0) }
            withUnsafeBytes(of: checksum.littleEndian) { passageBytes.append(contentsOf: $0) }
            passageBytes.append(contentsOf: [0, 0, 0, 0])
        }
        var bitWords = [UInt64](repeating: 0, count: rows.count * wordCount)
        vectorBytes.withUnsafeBytes { vector_scan_bits($0.bindMemory(to: Int8.self).baseAddress, rows.count, dimension, &bitWords) }
        try vectorBytes.withUnsafeBytes { try vectors.write($0, atRow: count) }
        try passageBytes.withUnsafeBytes { try passages.write($0, atRow: count) }
        try bitWords.withUnsafeBytes { try bits.write($0, atRow: count) }
        try synchronize()
        mostRowsOfAPassage = nil
        state.count += rows.count
        try map()
        try writeState()
    }

    /// Removes the vectors of the given passages.
    func remove(passageIDs: Set<Int64>) throws {
        guard !passageIDs.isEmpty else { return }
        try remove(rows: (0..<count).filter { passageIDs.contains(passageID(ofRow: $0)) })
    }

    /// Removes every vector.
    func removeAll() throws {
        state.count = 0
        state.isChanging = false
        hasDamage = false
        try writeState()
        for file in [vectors, passages, bits] { try file.truncate(rowCount: 0) }
    }

    /// Checks every row against its checksum and removes the rows that are not what was
    /// written, and all but the first of rows that are the same (a passage and a vector that
    /// stand twice, as an interrupted removal leaves them). The rows of a long passage's
    /// windows differ in their vectors, and stay.
    /// - Returns: How many rows were removed.
    @discardableResult
    func verify() throws -> Int {
        struct Row: Hashable {
            let passageID: Int64
            let checksum: UInt32
        }
        var seen = Set<Row>(minimumCapacity: count)
        let unsound = (0..<count).filter {
            !isIntact(row: $0) || !seen.insert(Row(passageID: passageID(ofRow: $0), checksum: storedChecksum(ofRow: $0))).inserted
        }
        try remove(rows: unsound)
        hasDamage = false
        return unsound.count
    }

    /// Brings a store found in the middle of a change back to rows that are all whole.
    private func repair() throws {
        state.isChanging = true
        try writeState()
        try makeBits()
        if try verify() == 0 {
            state.isChanging = false
            try writeState()
        }
    }

    /// Removes rows by moving the last rows into their places and cutting the files.
    ///
    /// A row moves in three writes, the passage last: until then the place still names the
    /// passage that is going, with a checksum that no longer holds. If the change is cut
    /// short, the rows moved so far stand twice and the rest of the going rows still
    /// stand; `repair` finds both.
    private func remove(rows: [Int]) throws {
        let going = Set(rows.filter { $0 < count })
        guard !going.isEmpty else { return }
        state.isChanging = true
        try writeState()
        let remaining = count - going.count
        var moving = (remaining..<count).filter { !going.contains($0) }
        for hole in going.sorted() where hole < remaining {
            let row = moving.removeLast()
            for file in [vectors, bits, passages] {
                // Copied out first: a write whose source is a mapped page of the same file does not return.
                let bytes = [UInt8](UnsafeRawBufferPointer(start: file.row(row), count: file.rowSize))
                try bytes.withUnsafeBytes { try file.write($0, atRow: hole) }
            }
        }
        try synchronize()
        mostRowsOfAPassage = nil
        state.count = remaining
        state.isChanging = false
        try writeState()
        for file in [vectors, passages, bits] { try file.truncate(rowCount: remaining) }
    }

    /// Makes the file of bits again from the vectors.
    private func makeBits() throws {
        try bits.truncate(rowCount: 0)
        let batch = 65_536
        var words = [UInt64](repeating: 0, count: min(batch, max(count, 1)) * wordCount)
        for first in stride(from: 0, to: count, by: batch) {
            let rowCount = min(batch, count - first)
            vector_scan_bits(vectors.row(first).assumingMemoryBound(to: Int8.self), rowCount, dimension, &words)
            try words.withUnsafeBytes { try bits.write(UnsafeRawBufferPointer(rebasing: $0.prefix(rowCount * bits.rowSize)), atRow: first) }
        }
        try bits.synchronize()
        try bits.map(rowCount: count)
    }

    private func map() throws {
        for file in [vectors, passages, bits] { try file.map(rowCount: count) }
    }

    private func synchronize() throws {
        for file in [vectors, passages, bits] { try file.synchronize() }
    }

    /// Replaces `state` in one step: the new one is written beside it, reaches the disk,
    /// and takes its name.
    private func writeState() throws {
        let data = try JSONEncoder().encode(state)
        let new = directory.appending(path: "state.new")
        let descriptor = open(new.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw Failure("Could not write the state of the vectors") }
        let isWritten = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) == $0.count } && fcntl(descriptor, F_FULLFSYNC) == 0
        let code = errno
        close(descriptor)
        guard isWritten else { throw Failure("Could not write the state of the vectors", code: code) }
        guard rename(new.path, directory.appending(path: "state").path) == 0 else { throw Failure("Could not replace the state of the vectors") }
        // The new name is in the folder, which has to reach the disk too.
        let folder = open(directory.path, O_RDONLY)
        if folder >= 0 {
            _ = fcntl(folder, F_FULLFSYNC)
            close(folder)
        }
    }
}

private nonisolated extension Optional where Wrapped == [UInt8] {
    /// Calls `body` with a pointer to the bytes, or with `nil` when there are none.
    func withOptionalBuffer<Result>(_ body: (UnsafePointer<UInt8>?) -> Result) -> Result {
        switch self {
        case .some(let bytes): bytes.withUnsafeBufferPointer { body($0.baseAddress) }
        case .none: body(nil)
        }
    }
}
