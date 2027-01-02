import Accelerate
import CVectorScan
import Foundation
import zlib

/// Vectors of one kind of thing, the entries that search ranks or the pictures: kept in files of their own
/// and searched where they lie.
///
/// The files are the only record of the vectors. A row is a unit vector with the identifier
/// of what it is the vector of. One thing may have several rows: an entry too long for the
/// model to read at once has one for each window of it. The files hold the rows side by
/// side: `vectors` (the numbers, in the store's `Format`), `identifiers` (whose vector it
/// is, and a checksum of both) and, for vectors of signed bytes, `bits` (one bit for each
/// component, made from the bytes). Another, `state`, says how many rows are known to be
/// on the disk. Rows are added at the end; `synchronize` brings them to the disk and then
/// counts them in `state`, which is replaced in one step. An owner that adds rows often
/// need not call it for each: rows found beyond that count when the store is opened count
/// while each is what its checksum says, so rows written before the app stopped without
/// notice are kept and rows half written are not. A change that
/// moves rows is announced in `state` first; a store found in the middle of one checks
/// every row before it is used. A thing whose vector is lost that way is one without a
/// vector: the owner of the store finds that it has none and has it made again.
///
/// The files are mapped into memory, not read: the system holds their pages while they
/// are in use and may drop them at any time, and the app's own memory stays small.
///
/// A store is not safe to share between threads. Its owner uses it from one actor.
nonisolated final class VectorStore {
    /// How the numbers of a vector are stored.
    enum Format: String, Codable {
        /// Each component times 127, rounded to a signed byte. A search of many rows picks
        /// its candidates by these or by the rows of bits made from them.
        case signedBytes
        /// Each component as its place in its dimension's range (`VectorRanges`), an
        /// unsigned byte. A search compares the query with every row, which is exact for
        /// the vectors as read back.
        case rangedBytes
    }

    struct Failure: Error, CustomStringConvertible {
        let code: Int32
        let description: String

        init(_ action: String, code: Int32 = errno) {
            self.code = code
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
            guard descriptor >= 0 else {
                let code = errno
                throw Failure("Could not open \(url.lastPathComponent)", code: code)
            }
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

        /// Cuts the file to `rowCount` rows. A file of that size already is left alone: cutting
        /// it to its own size changes nothing in it but the time it says it was changed at.
        func truncate(rowCount: Int, using truncateFile: (Int32, off_t) -> Int32 = ftruncate) throws {
            var information = stat()
            guard fstat(descriptor, &information) == 0 else { throw Failure("Could not measure a file of vectors") }
            guard Int(information.st_size) != rowCount * rowSize else { return }
            guard truncateFile(descriptor, off_t(rowCount * rowSize)) == 0 else { throw Failure("Could not shorten a file of vectors") }
        }

        /// Gives back the space the file system set aside beyond the file's size. APFS sets
        /// space aside for a file that grows by appends and keeps it until the file is
        /// shortened; cutting a file to its own size does not count, so the file is made one
        /// byte longer and cut back. A file without such space is left alone. A failure
        /// leaves the space set aside and nothing else, so it is not reported.
        func giveBackSetAsideSpace() {
            var information = stat()
            let block = off_t(4_096)
            guard fstat(descriptor, &information) == 0,
                  off_t(information.st_blocks) * 512 > (information.st_size + block - 1) / block * block,
                  ftruncate(descriptor, information.st_size + 1) == 0
            else { return }
            ftruncate(descriptor, information.st_size)
        }

        /// Returns once what was written is on the disk itself, not in a cache in front of it.
        func synchronize() throws {
            guard fcntl(descriptor, F_FULLFSYNC) == 0 else { throw Failure("Could not flush vectors to disk") }
        }
    }

    private struct State: Codable {
        var version = VectorStore.version
        var format: Format
        var dimension: Int
        /// The ranges that rows of `rangedBytes` are coded with.
        var ranges: VectorRanges?
        /// How many rows are known to be on the disk.
        var count = 0
        /// Rows are being moved; if the store is found so, the change did not end.
        var isChanging = false
        /// At least as many rows as any one identifier has, kept as rows are added so that a
        /// search need not count them; `nil` until counted once. Removals leave it as it is.
        var mostRowsOfOne: Int?
    }

    /// The design of the files. A store of another design cannot be read.
    private static let version = 2
    /// The size of a row of `identifiers`: the identifier, the checksum, and padding.
    private static let identifierRowSize = 16

    let format: Format
    let dimension: Int
    /// The ranges that rows of `rangedBytes` are coded with.
    let ranges: VectorRanges?
    private let directory: URL
    private let wordCount: Int
    /// The most bytes of vectors that a search reads through. A larger store is searched
    /// by its bits first, which are an eighth of the size.
    private let scanBudget: Int
    /// With the scan of bytes, how many of the nearest things get the exact score.
    private let scanCandidateCount: Int
    /// With the scan of bits, how many of the nearest things get the exact score.
    private let bitCandidateCount: Int
    /// How many rows a thread should have before another thread is worth starting.
    private let rowsPerThread: Int
    private let vectors: RowFile
    private let identifiers: RowFile
    /// The rows of bits, which only vectors of signed bytes have.
    private let bits: RowFile?
    private var state: State
    /// Once holes have been filled some files can already be shorter. Their tail
    /// must not be read or appended to before every truncation has succeeded.
    private var truncatingTo: Int?
    private let truncateFile: (Int32, off_t) -> Int32
    /// Whether rows were added that `state` does not count yet.
    private var hasUncountedRows = false
    /// The identifiers that have rows, worked out when rows are first added after opening.
    private var present: IdentifierSet?
    /// Rows whose checksum did not hold when a search read them.
    private(set) var hasDamage = false
    /// How many times rows were removed since the store was opened.
    private var removals = 0

    var count: Int { state.count }

    /// Opens the store in `directory`, or begins an empty one there. A store whose rows were
    /// written in another format, dimension or ranges is begun again, empty.
    /// - Parameters:
    ///   - ranges: The ranges that rows of `rangedBytes` are coded with, and only for them.
    ///   - scanBudget: The most bytes of vectors that a search reads through.
    ///   - scanCandidateCount: How many things the scan of bytes passes on for the exact score, or the limit when it asks for more.
    ///   - bitCandidateCount: How many things the scan of bits passes on for the exact score, or the limit when it asks for more.
    ///   - rowsPerThread: How many rows a thread should have before another is started.
    init(
        directory: URL, format: Format, dimension: Int, ranges: VectorRanges? = nil, scanBudget: Int = 1 << 30, scanCandidateCount: Int = 200,
        bitCandidateCount: Int = 20_000, rowsPerThread: Int = 16_384, truncateFile: @escaping (Int32, off_t) -> Int32 = ftruncate
    ) throws {
        precondition((format == .rangedBytes) == (ranges != nil) && ranges.map { $0.dimension == dimension } != false)
        self.directory = directory
        self.format = format
        self.dimension = dimension
        self.ranges = ranges
        self.scanBudget = scanBudget
        self.scanCandidateCount = scanCandidateCount
        self.bitCandidateCount = bitCandidateCount
        self.rowsPerThread = rowsPerThread
        self.truncateFile = truncateFile
        wordCount = (dimension + 63) / 64
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vectors = try RowFile(url: directory.appending(path: "vectors"), rowSize: dimension)
        identifiers = try RowFile(url: directory.appending(path: "identifiers"), rowSize: Self.identifierRowSize)
        bits = format == .signedBytes ? try RowFile(url: directory.appending(path: "bits"), rowSize: wordCount * MemoryLayout<UInt64>.size) : nil
        let stored = (try? Data(contentsOf: directory.appending(path: "state"))).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        let known = stored.flatMap { $0.version == Self.version && $0.format == format && $0.dimension == dimension && $0.ranges == ranges ? $0 : nil }
        state = known ?? State(format: format, dimension: dimension, ranges: ranges)
        // Rows that the files do not hold in full are not there, whatever was counted.
        let whole = known == nil ? 0 : min(try vectors.rowCount(), try identifiers.rowCount())
        let isShort = whole < state.count
        state.count = min(state.count, whole)
        try vectors.map(rowCount: whole)
        try identifiers.map(rowCount: whole)
        // Rows added since `state` was last replaced count while each is what was written.
        var held = state.count
        if !isShort { while held < whole, isIntact(row: held) { held += 1 } }
        let isLonger = held > state.count
        state.count = held
        // Rows that the state did not count may have more of one identifier than it says.
        if isLonger || isShort || state.isChanging { state.mostRowsOfOne = nil }
        try vectors.truncate(rowCount: held)
        try identifiers.truncate(rowCount: held)
        try map()
        if state.isChanging || isShort {
            try repair()
        } else {
            if let bits, try bits.rowCount() != held { try makeBits() }
            if isLonger { try flush() }
            if known == nil || isLonger { try writeState() }
        }
    }

    /// An index can outlive its model. Its state holds the encoding needed to
    /// reconcile the files while no model has the store open.
    static func removeUnreferenced(in directory: URL, keeping identifiers: Set<Int64>) throws {
        let folders: [URL]
        do {
            if identifiers.isEmpty {
                try FileManager.default.removeItem(at: directory)
                return
            }
            folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
        for folder in folders {
            let attributes = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { continue }
            let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: folder.appending(path: "state")))
            guard state.version == version, state.dimension > 0,
                  (state.format == .rangedBytes) == (state.ranges != nil), state.ranges.map({ $0.dimension == state.dimension }) != false
            else { throw Failure("Cannot read the format of the stored vectors", code: EINVAL) }
            let store = try VectorStore(directory: folder, format: state.format, dimension: state.dimension, ranges: state.ranges)
            try store.verify()
            try store.remove(identifiers: store.storedIdentifiers.subtracting(identifiers))
        }
    }

    /// A unit vector as stored: each component times 127, rounded to a signed byte. Search
    /// quality is the same as with the full floating-point values at a quarter of the size.
    static func quantized(_ vector: [Float]) -> Data {
        Data(vector.map { UInt8(bitPattern: Int8(max(-127, min(127, ($0 * 127).rounded())))) })
    }

    // MARK: Reading

    /// The identifiers that have rows, each once.
    var storedIdentifiers: Set<Int64> {
        Set((0..<(truncatingTo ?? count)).map(identifier(ofRow:)))
    }

    /// How many rows a first pass passes on so that the rows of the nearest `thingCount`
    /// things are among them: a thing's best row has above it only rows of things nearer
    /// than it, and each of those has at most the most rows that one thing has.
    private func rowCount(holdingNearest thingCount: Int) -> Int {
        min(count, thingCount * mostRowsOfOne)
    }

    /// At least as many rows as any one identifier has: kept in `state`, counted once for a
    /// store that does not keep it yet.
    var mostRowsOfOne: Int {
        if let most = state.mostRowsOfOne { return most }
        let most = Self.mostRepeated((0..<count).map(identifier(ofRow:)))
        state.mostRowsOfOne = most
        return most
    }

    /// How many times the most frequent identifier stands; 1 for none.
    private static func mostRepeated(_ identifiers: [Int64]) -> Int {
        var sorted = identifiers
        sorted.sort()
        var most = 1
        var run = 0
        for (index, identifier) in sorted.enumerated() {
            run = index > 0 && sorted[index - 1] == identifier ? run + 1 : 1
            most = max(most, run)
        }
        return most
    }

    /// Raises `mostRowsOfOne` for rows about to be added at the end: an identifier the store
    /// does not hold yet has the rows it is added with, and one it holds (seldom) is counted.
    private func countRows(adding added: [Int64]) {
        var most = mostRowsOfOne
        if present == nil { present = IdentifierSet((0..<count).map(identifier(ofRow:))) }
        var adding: [Int64: Int] = [:]
        for identifier in added { adding[identifier, default: 0] += 1 }
        let held = Set(adding.keys.filter { present!.contains($0) })
        var heldRows: [Int64: Int] = [:]
        if !held.isEmpty {
            for row in 0..<count where held.contains(identifier(ofRow: row)) { heldRows[identifier(ofRow: row), default: 0] += 1 }
        }
        for (identifier, rows) in adding {
            most = max(most, rows + heldRows[identifier, default: 0])
            present!.insert(identifier)
        }
        state.mostRowsOfOne = most
    }

    private func identifier(ofRow row: Int) -> Int64 {
        Int64(littleEndian: identifiers.row(row).loadUnaligned(as: Int64.self))
    }

    private func storedChecksum(ofRow row: Int) -> UInt32 {
        UInt32(littleEndian: identifiers.row(row).loadUnaligned(fromByteOffset: 8, as: UInt32.self))
    }

    private static func checksum(identifier: Int64, vector: UnsafeRawBufferPointer) -> UInt32 {
        var identifier = identifier.littleEndian
        var value = withUnsafeBytes(of: &identifier) { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt32($0.count)) }
        value = crc32(value, vector.bindMemory(to: UInt8.self).baseAddress, uInt32(vector.count))
        return UInt32(truncatingIfNeeded: value)
    }

    private static func uInt32(_ count: Int) -> UInt32 { UInt32(count) }

    private func isIntact(row: Int) -> Bool {
        let vector = UnsafeRawBufferPointer(start: vectors.row(row), count: vectors.rowSize)
        return Self.checksum(identifier: identifier(ofRow: row), vector: vector) == storedChecksum(ofRow: row)
    }

    /// The things closest to `query`, best first, each with its similarity: that of its
    /// closest row. Nothing is left out by its similarity; the order says how related each is.
    /// With `among`, only those things are ranked: the rows of others are passed over in
    /// the first pass, so the nearest of them are found however few they are.
    ///
    /// Ranged bytes are compared with the query one by one. For signed bytes a first pass
    /// picks the nearest rows by a cheap measure, and those get the exact score. While the
    /// vectors fit the scan budget the first pass is the dot product of the bytes with the
    /// query rounded to bytes; beyond it, the number of bits that differ (binary
    /// quantization with rescoring).
    /// - Parameter keepingTies: Whether every thing as near as the last one of the `limit` is
    ///   given too, so that the caller orders them, and not their identifiers. Two rows are as
    ///   near when their vectors are the same; a first pass can cut those apart, so the rows
    ///   the same as the last one's are then looked for in all of them.
    func nearest(
        to query: [Float], limit: Int, among allowedIdentifiers: IdentifierSet? = nil, keepingTies: Bool = false
    ) -> [(identifier: Int64, score: Float)] {
        guard truncatingTo == nil, query.count == dimension, count > 0, limit > 0 else { return [] }
        let allowed = allowedIdentifiers.map { allowedIdentifiers in
            (0..<count).map { allowedIdentifiers.contains(identifier(ofRow: $0)) ? UInt8(1) : 0 }
        }
        var best: [Int64: (score: Float, row: Int)] = [:]
        func consider(row: Int, score: Float) {
            let identifier = identifier(ofRow: row)
            // Rows that are not allowed come last by their bits when too few are, and are not wanted.
            if let allowedIdentifiers, !allowedIdentifiers.contains(identifier) { return }
            if score > best[identifier]?.score ?? -2 { best[identifier] = (score, row) }
        }
        switch format {
        case .rangedBytes:
            for found in allowed.withOptionalBuffer({ nearestByRangedDot(to: query, limit: limit, allowed: $0) }) {
                consider(row: found.row, score: found.score)
            }
        case .signedBytes:
            let candidates = allowed.withOptionalBuffer { allowed in
                count * dimension <= scanBudget
                    ? nearestByDot(to: query, limit: limit, allowed: allowed) : nearestByBits(to: query, limit: limit, allowed: allowed)
            }
            var floats = [Float](repeating: 0, count: dimension)
            for row in candidates {
                var product: Float = 0
                vDSP_vflt8(vectors.row(row).assumingMemoryBound(to: Int8.self), 1, &floats, 1, vDSP_Length(dimension))
                vDSP_dotpr(floats, 1, query, 1, &product, vDSP_Length(dimension))
                consider(row: row, score: product / 127)
            }
        }
        func ranked() -> [(key: Int64, value: (score: Float, row: Int))] {
            best.sorted { $0.value.score != $1.value.score ? $0.value.score > $1.value.score : $0.key > $1.key }
        }
        var order = ranked()
        if keepingTies, order.count >= limit {
            let last = order[limit - 1].value.score
            // Each vector once: the tied things most often have the same text, and one vector.
            var seen = Set<Data>()
            let tied = order.filter { $0.value.score == last }.map(\.value.row).filter {
                seen.insert(Data(bytes: vectors.row($0), count: vectors.rowSize)).inserted
            }
            // The rows of the same vectors are looked for in all of them, also when the last one
            // alone was passed on: the first pass orders such rows by their place, and can cut
            // them apart. The same vectors have the same bits, which are a tenth of the bytes.
            func isSame(_ row: Int, as other: Int) -> Bool {
                if let bits, memcmp(bits.row(row), bits.row(other), bits.rowSize) != 0 { return false }
                return memcmp(vectors.row(row), vectors.row(other), vectors.rowSize) == 0
            }
            for row in 0..<count where allowed.map({ $0[row] != 0 }) ?? true {
                if tied.contains(where: { isSame(row, as: $0) }) { consider(row: row, score: last) }
            }
            order = Array(ranked().prefix { $0.value.score >= last })
        } else {
            order = Array(order.prefix(limit))
        }
        return order
            .filter { found in
                // A row that is not what was written says nothing about what it names.
                if isIntact(row: found.value.row) { return true }
                hasDamage = true
                return false
            }
            .map { ($0.key, $0.value.score) }
    }

    /// The `limit` rows of ranged bytes whose vectors, as read back, have the highest dot
    /// product with `query`, with it.
    private func nearestByRangedDot(to query: [Float], limit: Int, allowed: UnsafePointer<UInt8>?) -> [(row: Int, score: Float)] {
        let (weights, offset) = ranges!.scoring(query)
        let threads = threadCount
        let limit = rowCount(holdingNearest: limit)
        let indices = UnsafeMutablePointer<UInt32>.allocate(capacity: threads * limit)
        let scores = UnsafeMutablePointer<Float>.allocate(capacity: threads * limit)
        let found = UnsafeMutablePointer<Int>.allocate(capacity: threads)
        defer {
            indices.deallocate()
            scores.deallocate()
            found.deallocate()
        }
        let rows = vectors.row(0).assumingMemoryBound(to: UInt8.self)
        let (count, dimension) = (count, dimension)
        weights.withUnsafeBufferPointer { weights in
            // Each thread writes only its own part of the buffers.
            nonisolated(unsafe) let (indices, scores, found, rows, weights, allowed) = (indices, scores, found, rows, weights.baseAddress!, allowed)
            DispatchQueue.concurrentPerform(iterations: threads) { thread in
                let first = count * thread / threads
                let last = count * (thread + 1) / threads
                found[thread] = vector_scan_nearest_by_ranged_dot(
                    rows + first * dimension, first, last - first, dimension, weights, offset, allowed, limit, indices + thread * limit,
                    scores + thread * limit
                )
            }
        }
        var nearest: [(row: Int, score: Float)] = []
        for thread in 0..<threads {
            for place in 0..<found[thread] { nearest.append((Int(indices[thread * limit + place]), scores[thread * limit + place])) }
        }
        return nearest
    }

    private var threadCount: Int {
        max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8, count / rowsPerThread))
    }

    private func nearestByDot(to query: [Float], limit wanted: Int, allowed: UnsafePointer<UInt8>?) -> [Int] {
        let rounded = query.map { Int8(max(-127, min(127, ($0 * 127).rounded()))) }
        let threads = threadCount
        let limit = rowCount(holdingNearest: max(scanCandidateCount, wanted))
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

    private func nearestByBits(to query: [Float], limit wanted: Int, allowed: UnsafePointer<UInt8>?) -> [Int] {
        var queryBits = [UInt64](repeating: 0, count: wordCount)
        for (index, value) in query.enumerated() where value > 0 { queryBits[index / 64] |= 1 << UInt64(index % 64) }
        let threads = threadCount
        let distances = UnsafeMutablePointer<UInt16>.allocate(capacity: count)
        let limit = rowCount(holdingNearest: max(bitCandidateCount, wanted))
        let indices = UnsafeMutablePointer<UInt32>.allocate(capacity: limit)
        defer {
            distances.deallocate()
            indices.deallocate()
        }
        let rows = bits!.row(0).assumingMemoryBound(to: UInt64.self)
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

    /// Adds vectors. They are found at once; `synchronize` brings them to the disk. A vector
    /// of another length is left out.
    func append(_ rows: [(identifier: Int64, vector: Data)]) throws {
        try finishTruncating()
        let rows = rows.filter { $0.vector.count == vectors.rowSize }
        guard !rows.isEmpty else { return }
        countRows(adding: rows.map(\.identifier))
        var vectorBytes = Data(capacity: rows.count * vectors.rowSize)
        var identifierBytes = Data(capacity: rows.count * Self.identifierRowSize)
        for row in rows {
            vectorBytes.append(row.vector)
            let checksum = row.vector.withUnsafeBytes { Self.checksum(identifier: row.identifier, vector: $0) }
            withUnsafeBytes(of: row.identifier.littleEndian) { identifierBytes.append(contentsOf: $0) }
            withUnsafeBytes(of: checksum.littleEndian) { identifierBytes.append(contentsOf: $0) }
            identifierBytes.append(contentsOf: [0, 0, 0, 0])
        }
        try vectorBytes.withUnsafeBytes { try vectors.write($0, atRow: count) }
        try identifierBytes.withUnsafeBytes { try identifiers.write($0, atRow: count) }
        if let bits {
            var bitWords = [UInt64](repeating: 0, count: rows.count * wordCount)
            vectorBytes.withUnsafeBytes { vector_scan_bits($0.bindMemory(to: Int8.self).baseAddress, rows.count, dimension, &bitWords) }
            try bitWords.withUnsafeBytes { try bits.write($0, atRow: count) }
        }
        state.count += rows.count
        hasUncountedRows = true
        try map()
    }

    /// Returns once every row added is on the disk itself and `state` counts it, and the
    /// files hold no more space than their rows.
    func synchronize() throws {
        try finishTruncating()
        guard hasUncountedRows else { return }
        try flush()
        try writeState()
        giveBackSetAsideSpace()
    }

    /// Gives back the space that the file system set aside for the files to grow into. An
    /// owner that adds rows without `synchronize` calls it at its own times.
    func giveBackSetAsideSpace() {
        for file in files { file.giveBackSetAsideSpace() }
    }

    /// Removes the vectors of the given identifiers.
    func remove(identifiers going: Set<Int64>) throws {
        try finishTruncating()
        if state.isChanging { try repair() }
        guard !going.isEmpty else { return }
        try remove(rows: (0..<count).filter { going.contains(identifier(ofRow: $0)) })
        for identifier in going { present?.remove(identifier) }
    }

    /// Checks every row against its checksum and removes the rows that are not what was
    /// written, and all but the first of rows that are the same (an identifier and a vector
    /// that stand twice, as an interrupted removal leaves them). The rows of one thing that
    /// differ in their vectors stay.
    /// - Returns: How many rows were removed.
    @discardableResult
    func verify() throws -> Int {
        var verification = try beginVerification()
        while !verify(&verification, rowCount: .max) {}
        return try endVerification(verification) ?? 0
    }

    /// A check of every row as `verify()` makes it, in parts, so that the store can be searched
    /// and added to between them: the rows there are at its beginning are checked.
    struct Verification {
        fileprivate struct Row: Hashable {
            let identifier: Int64
            let checksum: UInt32
        }
        fileprivate var seen: Set<Row>
        fileprivate var unsound: [Int] = []
        fileprivate var checked = 0
        fileprivate let rowCount: Int
        fileprivate let removals: Int
    }

    func beginVerification() throws -> Verification {
        try finishTruncating()
        return Verification(seen: Set(minimumCapacity: count), rowCount: count, removals: removals)
    }

    /// Checks up to `rowCount` more rows. Returns whether the check has ended: every row was
    /// checked, or rows were removed since it began, which cut the files and moved rows into
    /// places already checked, so that `endVerification` has it begin again.
    func verify(_ verification: inout Verification, rowCount: Int) -> Bool {
        guard verification.removals == removals else {
            verification.checked = verification.rowCount
            return true
        }
        let end = verification.checked + min(rowCount, verification.rowCount - verification.checked)
        for row in verification.checked..<end where !isIntact(row: row)
            || !verification.seen.insert(.init(identifier: identifier(ofRow: row), checksum: storedChecksum(ofRow: row))).inserted {
            verification.unsound.append(row)
        }
        verification.checked = end
        return end == verification.rowCount
    }

    /// Removes the rows the check found unsound. Returns how many, or `nil` when rows were
    /// removed since the check began, which moved rows into places already checked: the check
    /// must begin again.
    func endVerification(_ verification: Verification) throws -> Int? {
        precondition(verification.checked == verification.rowCount)
        guard verification.removals == removals else { return nil }
        try remove(rows: verification.unsound)
        hasDamage = false
        return verification.unsound.count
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
    /// A row moves in a write to each file, the identifier last: until then the place still
    /// names what is going, with a checksum that no longer holds. If the change is cut
    /// short, the rows moved so far stand twice and the rest of the going rows still
    /// stand; `repair` finds both.
    private func remove(rows: [Int]) throws {
        let going = Set(rows.filter { $0 < count })
        guard !going.isEmpty else { return }
        removals += 1
        state.isChanging = true
        try writeState()
        let remaining = count - going.count
        var moving = (remaining..<count).filter { !going.contains($0) }
        for hole in going.sorted() where hole < remaining {
            let row = moving.removeLast()
            for file in [vectors, bits, identifiers].compactMap(\.self) {
                // Copied out first: a write whose source is a mapped page of the same file does not return.
                let bytes = [UInt8](UnsafeRawBufferPointer(start: file.row(row), count: file.rowSize))
                try bytes.withUnsafeBytes { try file.write($0, atRow: hole) }
            }
        }
        truncatingTo = remaining
        try finishTruncating()
    }

    private func finishTruncating() throws {
        guard let remaining = truncatingTo else { return }
        // The moved rows must survive a crash before the original rows go.
        try flush()
        for file in files { try file.truncate(rowCount: remaining, using: truncateFile) }
        try flush()
        var finished = state
        finished.count = remaining
        finished.isChanging = false
        try writeState(finished)
        state = finished
        truncatingTo = nil
    }

    /// Makes the file of bits again from the vectors.
    private func makeBits() throws {
        guard let bits else { return }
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

    private var files: [RowFile] { [vectors, identifiers, bits].compactMap(\.self) }

    private func map() throws {
        for file in files { try file.map(rowCount: count) }
    }

    private func flush() throws {
        for file in files { try file.synchronize() }
    }

    /// Replaces `state` in one step: the new one is written beside it, reaches the disk,
    /// and takes its name.
    private func writeState(_ next: State? = nil) throws {
        let data = try JSONEncoder().encode(next ?? state)
        let new = directory.appending(path: "state.new")
        let descriptor = open(new.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw Failure("Could not write the state of the vectors") }
        let isWritten = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) == $0.count } && fcntl(descriptor, F_FULLFSYNC) == 0
        let code = errno
        close(descriptor)
        guard isWritten else { throw Failure("Could not write the state of the vectors", code: code) }
        guard rename(new.path, directory.appending(path: "state").path) == 0 else { throw Failure("Could not replace the state of the vectors") }
        hasUncountedRows = false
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
