import Foundation
import Testing
@testable import App

/// A store of vectors: what a search finds in it, and what it keeps.
@Suite(.temporaryFolder)
struct VectorStoreTests {
    @Test func aFailedTruncationIsRepeatedEvenWhenTheIdentifiersAlreadyMoved() throws {
        let folder = makeFolder()
        var calls = 0
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64, truncateFile: { descriptor, length in
            calls += 1
            if calls == 2 { return -1 }
            return ftruncate(descriptor, length)
        })
        let bytes = Data(repeating: 1, count: 64)
        try store.append([(1, bytes), (2, bytes)])
        try store.synchronize()
        #expect(throws: VectorStore.Failure.self) { try store.remove(identifiers: [1]) }
        #expect(store.count == 2)
        try store.remove(identifiers: store.storedIdentifiers.subtracting([2]))
        #expect(store.count == 1 && store.storedIdentifiers == [2] && calls > 2)
        for (name, size) in [("vectors", 64), ("identifiers", 16), ("bits", 8)] {
            #expect(try Data(contentsOf: folder.appending(path: name)).count == size)
        }
    }

    /// Vectors of ranged bytes are compared with the query one by one: the order and the
    /// cosines are those of the vectors as read back.
    @Test func rangedBytesAreSearchedExactly() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x2545_F491_4F6C_DD1D)
        let dimension = 96
        let vectors = (1...2_000).map { _ in unitVector(dimension: dimension, using: &generator) }
        let ranges = VectorRanges(
            lower: (0..<dimension).map { index in vectors.map { $0[index] }.min()! }, upper: (0..<dimension).map { index in vectors.map { $0[index] }.max()! }
        )
        let store = try VectorStore(directory: folder, format: .rangedBytes, dimension: dimension, ranges: ranges, rowsPerThread: 300)
        try store.append(vectors.enumerated().map { (identifier: Int64($0.offset + 1), vector: ranges.coded($0.element)) })
        // A vector of another size is left out.
        try store.append([(identifier: 9_999, vector: Data([1, 2, 3]))])
        #expect(store.count == 2_000)
        func readBack(_ vector: [Float]) -> [Float] {
            zip(ranges.coded(vector), zip(ranges.lower, ranges.upper)).map { code, range in range.0 + (Float(code) + 0.5) / 255 * (range.1 - range.0) }
        }
        func cosine(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        for _ in 0..<5 {
            let query = unitVector(dimension: dimension, using: &generator)
            let expected = vectors.enumerated().map { (identifier: Int64($0.offset + 1), score: cosine(readBack($0.element), query)) }
                .sorted { $0.score > $1.score }
            let found = store.nearest(to: query, limit: 10)
            #expect(found.map(\.identifier) == expected.prefix(10).map(\.identifier))
            #expect(zip(found, expected).allSatisfy { abs($0.score - $1.score) < 1e-4 })
            // Read back, a vector is within half a step of each of its components.
            #expect(zip(found, expected).allSatisfy { abs($0.score - cosine(vectors[Int($1.identifier) - 1], query)) < 0.02 })
            let allowed = IdentifierSet(expected.suffix(3).map(\.identifier))
            #expect(store.nearest(to: query, limit: 10, among: allowed).map(\.identifier) == expected.suffix(3).map(\.identifier))
        }
        try store.remove(identifiers: [1, 2_000])
        #expect(store.count == 1_998 && !store.storedIdentifiers.contains(1))
        #expect(try store.verify() == 0)
        // A store of ranged bytes has no rows of bits.
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "bits").path))
        // Rows coded with other ranges are not these vectors: the store begins empty.
        let other = VectorRanges(lower: [Float](repeating: -1, count: dimension), upper: [Float](repeating: 1, count: dimension))
        #expect(try VectorStore(directory: folder, format: .rangedBytes, dimension: dimension, ranges: other).count == 0)
    }

    /// The files hold the space of their rows and no more once the rows are brought to the
    /// disk: what the file system set aside for appends goes back.
    @Test func theFilesHoldNoMoreSpaceThanTheirRows() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x1234_5678_9ABC_DEF1)
        let dimension = 256
        let ranges = VectorRanges(lower: [Float](repeating: -1, count: dimension), upper: [Float](repeating: 1, count: dimension))
        let store = try VectorStore(directory: folder, format: .rangedBytes, dimension: dimension, ranges: ranges)
        for batch in 0..<40 {
            try store.append((0..<100).map { row in (identifier: Int64(batch * 100 + row + 1), vector: ranges.coded(unitVector(dimension: dimension, using: &generator))) })
        }
        try store.synchronize()
        let block = 4_096
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            var information = stat()
            guard stat(folder.appending(path: name).path, &information) == 0, information.st_size > 0 else { continue }
            let held = Int(information.st_blocks) * 512
            #expect(held <= (Int(information.st_size) + block - 1) / block * block, "\(name): \(held) bytes for \(information.st_size)")
        }
    }

    /// A value outside its dimension's range is stored as the end of the range it is beyond.
    @Test func valuesOutsideTheirRangeAreKeptToIt() {
        let ranges = VectorRanges(lower: [-0.5, 0], upper: [0.5, 1])
        #expect(ranges.coded([-0.9, 1.5]) == Data([0, 255]))
        #expect(ranges.coded([0, 0.5]) == Data([127, 127]))
    }

    /// Rows are counted in `state` when they are brought to the disk; rows written before the
    /// app stopped count too, while each is what its checksum says.
    @Test func rowsWrittenAreKeptWhetherOrNotTheyWereCounted() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x9E37_79B9_7F4A_7C15)
        let ranges = VectorRanges(lower: [Float](repeating: -1, count: 16), upper: [Float](repeating: 1, count: 16))
        let vectors = (1...12).map { (identifier: Int64($0), vector: ranges.coded(unitVector(dimension: 16, using: &generator))) }
        do {
            let store = try VectorStore(directory: folder, format: .rangedBytes, dimension: 16, ranges: ranges)
            try store.append(Array(vectors.prefix(8)))
            try store.synchronize()
            try store.append(Array(vectors.suffix(4)))
        }
        // The last of the rows that were not counted was half written.
        let file = try FileHandle(forWritingTo: folder.appending(path: "vectors"))
        try file.seek(toOffset: 16 * 11 + 4)
        try file.write(contentsOf: Data(repeating: 7, count: 8))
        try file.close()
        let store = try VectorStore(directory: folder, format: .rangedBytes, dimension: 16, ranges: ranges)
        #expect(store.storedIdentifiers == Set(1...11))
        #expect(try store.verify() == 0)
        // A store of another format or size in the folder is not these vectors: it begins empty.
        #expect(try VectorStore(directory: folder, format: .signedBytes, dimension: 16).count == 0)
    }

    /// Opening a store writes nothing to its files of rows: a file whose time of change moves
    /// is taken for one that was written, by backups and by whoever measures the writes.
    @Test func openingAStoreLeavesItsFilesAsTheyAre() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0xBF58_476D_1CE4_E5B9)
        let vectors = (1...20).map { (identifier: Int64($0), vector: VectorStore.quantized(unitVector(dimension: 64, using: &generator))) }
        do {
            let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
            try store.append(vectors)
            try store.synchronize()
        }
        func changeDates() throws -> [Date?] {
            try ["vectors", "identifiers", "bits", "state"].map {
                try folder.appending(path: $0).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
        }
        let before = try changeDates()
        Thread.sleep(forTimeInterval: 0.05)
        #expect(try VectorStore(directory: folder, format: .signedBytes, dimension: 64).count == 20)
        #expect(try changeDates() == before)
    }

    /// Things as near as the last of those asked for are all given when asked, also those that
    /// the first pass left out, in each way it is made; otherwise the limit holds.
    @Test(arguments: [false, true]) func thingsAsNearAsTheLastAreAllKept(byBits: Bool) throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x5DEE_CE66_D1CE_4E5B)
        let dimension = 64
        let store = try VectorStore(
            directory: folder, format: .signedBytes, dimension: dimension, scanBudget: byBits ? 0 : 1 << 30, scanCandidateCount: 20, bitCandidateCount: 20
        )
        let query = unitVector(dimension: dimension, using: &generator)
        let same = VectorStore.quantized(query)
        let others = (0..<500).map { _ in VectorStore.quantized(unitVector(dimension: dimension, using: &generator)) }
        // The same vector as the query, under identifiers spread among the others.
        try store.append(others.enumerated().map { (Int64($0.offset * 2 + 1), $0.element) } + (0..<300).map { (Int64($0 * 3 + 2), same) })
        let tied = Set((0..<300).map { Int64($0 * 3 + 2) })
        let kept = store.nearest(to: query, limit: 10, keepingTies: true)
        #expect(Set(kept.map(\.identifier)) == tied)
        #expect(store.nearest(to: query, limit: 10).count == 10)
        // Among some of them.
        let among = IdentifierSet(Array(tied.sorted().prefix(50)) + [1, 3])
        #expect(Set(store.nearest(to: query, limit: 5, among: among, keepingTies: true).map(\.identifier)) == Set(tied.sorted().prefix(50)))
        // The first pass passed on only one of five rows of the same vector, the last one asked for.
        let other = try VectorStore(
            directory: makeFolder(), format: .signedBytes, dimension: dimension, scanBudget: byBits ? 0 : 1 << 30, scanCandidateCount: 20, bitCandidateCount: 20
        )
        let near = (0..<19).map { _ in VectorStore.quantized(vector(near: query, share: 0.05, using: &generator)) }
        let fives = VectorStore.quantized(vector(near: query, share: 0.3, using: &generator))
        try other.append(
            others.enumerated().map { (Int64($0.offset + 100), $0.element) } + near.enumerated().map { (Int64($0.offset + 1), $0.element) }
                + (0..<5).map { (Int64(1_000 + $0), fives) }
        )
        #expect(Set(other.nearest(to: query, limit: 20, keepingTies: true).map(\.identifier)) == Set(Array(1...19) + Array(1_000..<1_005)))
        // No tie at the last one: nothing more.
        #expect(store.nearest(to: query, limit: 400, keepingTies: true).map(\.identifier) == store.nearest(to: query, limit: 400).map(\.identifier))
    }

    @Test(arguments: [false, true]) func asManyAreGivenAsAskedForBeyondTheFirstPassCount(byBits: Bool) throws {
        var generator = Generator(state: 0x9E37_79B9_7F4A_7C15)
        let dimension = 64
        let store = try VectorStore(
            directory: makeFolder(), format: .signedBytes, dimension: dimension, scanBudget: byBits ? 0 : 1 << 30, scanCandidateCount: 20, bitCandidateCount: 30
        )
        try store.append((1...600).map { (Int64($0), VectorStore.quantized(unitVector(dimension: dimension, using: &generator))) })
        let query = unitVector(dimension: dimension, using: &generator)
        #expect(store.nearest(to: query, limit: 300).count == 300)
        #expect(Set(store.nearest(to: query, limit: 600).map(\.identifier)) == Set((1...600).map(Int64.init)))
    }

    /// Numbers that are the same at every run.
    private struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    private func makeFolder() -> URL {
        TemporaryFolder.current.appending(path: "VectorStoreTests-\(UUID().uuidString)")
    }

    private func unitVector(dimension: Int, using generator: inout Generator) -> [Float] {
        let values = (0..<dimension).map { _ in Float.random(in: -1...1, using: &generator) }
        let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return values.map { $0 / length }
    }

    /// A vector near `center`: the center with a share of another direction mixed in.
    private func vector(near center: [Float], share: Float, using generator: inout Generator) -> [Float] {
        let other = unitVector(dimension: center.count, using: &generator)
        let mixed = zip(center, other).map { $0 + share * $1 }
        let length = mixed.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return mixed.map { $0 / length }
    }

    /// The score of every stored vector, as a scan of all of them gives it: the bytes as
    /// floating-point numbers times the query, over 127.
    private func scores(of stored: [(identifier: Int64, vector: Data)], against query: [Float]) -> [Int64: Float] {
        var scores: [Int64: Float] = [:]
        for row in stored {
            let product = zip(row.vector, query).reduce(Float(0)) { $0 + Float(Int8(bitPattern: $1.0)) * $1.1 }
            scores[row.identifier] = product / 127
        }
        return scores
    }

    private func nearest(_ scores: [Int64: Float], limit: Int) -> [Int64] {
        scores
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key > $1.key }.prefix(limit).map(\.key)
    }

    @Test func theScanFindsWhatAComparisonWithEveryVectorFinds() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x2545_F491_4F6C_DD1D)
        let dimension = 768
        let centers = (0..<12).map { _ in unitVector(dimension: dimension, using: &generator) }
        var stored: [(identifier: Int64, vector: Data)] = []
        for index in 0..<1800 {
            let near = vector(near: centers[index % centers.count], share: Float(index % 7 + 1) * 0.12, using: &generator)
            stored.append((Int64(index + 1), VectorStore.quantized(near)))
        }
        // Few rows to a thread here, so that the rows are scanned in several parts.
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: dimension, rowsPerThread: 300)
        try store.append(Array(stored.prefix(1000)))
        try store.append(Array(stored.dropFirst(1000)))
        #expect(store.count == 1800)
        for center in centers.prefix(4) {
            let query = vector(near: center, share: 0.2, using: &generator)
            let expected = scores(of: stored, against: query)
            for limit in [100, 10] {
                let found = store.nearest(to: query, limit: limit)
                // Sums of the same products in another order differ in the last digit, so
                // two vectors a digit apart may change places.
                #expect(Set(found.map(\.identifier)) == Set(nearest(expected, limit: limit)))
                #expect(zip(found, found.dropFirst()).allSatisfy { $0.score >= $1.score })
                #expect(found.allSatisfy { abs($0.score - (expected[$0.identifier] ?? 2)) < 1e-4 })
            }
        }
    }

    @Test func aSmallDimensionAndTheOrderOfTheNearest() throws {
        let folder = makeFolder()
        /// A unit vector along one axis, tilted toward the next by `tilt`.
        func vector(axis: Int, tilt: Float = 0) -> [Float] {
            var values = [Float](repeating: 0, count: 8)
            values[axis] = (1 - tilt * tilt).squareRoot()
            values[(axis + 1) % 8] = tilt
            return values
        }
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 8)
        try store.append([
            (40, VectorStore.quantized(vector(axis: 0, tilt: 0.6))), (10, VectorStore.quantized(vector(axis: 0, tilt: 0.1))),
            (20, VectorStore.quantized(vector(axis: 0, tilt: 0.3))), (30, VectorStore.quantized(vector(axis: 4))),
            (50, Data([1, 2, 3])),
        ])
        // A vector of another length is not kept.
        #expect(store.storedIdentifiers == [40, 10, 20, 30])
        // Nothing is left out by its similarity: the nearest come first, as many as asked for.
        let hits = store.nearest(to: vector(axis: 0), limit: 10)
        #expect(hits.map(\.identifier) == [10, 20, 40, 30])
        #expect(abs(hits[0].score - 0.995) < 0.01)
        #expect(store.nearest(to: vector(axis: 0), limit: 2).map(\.identifier) == [10, 20])
    }

    @Test func aPassageWithSeveralRowsCountsOnceAtItsBestRow() throws {
        let folder = makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func vector(axis: Int) -> [Float] {
            var values = [Float](repeating: 0, count: 8)
            values[axis] = 1
            return values
        }
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 8)
        // Passage 1 is long: its windows are about different things.
        try store.append([(1, VectorStore.quantized(vector(axis: 0))), (1, VectorStore.quantized(vector(axis: 3))), (2, VectorStore.quantized(vector(axis: 3)))])
        #expect(store.storedIdentifiers == [1, 2])
        let hits = store.nearest(to: vector(axis: 0), limit: 10)
        #expect(hits.map(\.identifier) == [1, 2])
        #expect(abs(hits[0].score - 1) < 0.01)
        #expect(store.nearest(to: vector(axis: 3), limit: 10).map(\.identifier) == [2, 1])
        // The first pass keeps enough rows for the nearest passages however many rows one has.
        func tilted(_ tilt: Float) -> Data {
            var values = [Float](repeating: 0, count: 8)
            values[5] = (1 - tilt * tilt).squareRoot()
            values[6] = tilt
            return VectorStore.quantized(values)
        }
        let narrow = try VectorStore(directory: folder.appending(path: "narrow"), format: .signedBytes, dimension: 8, scanCandidateCount: 2)
        try narrow.append([(7, tilted(0)), (7, tilted(0.05)), (7, tilted(0.1)), (8, tilted(0.2)), (9, tilted(0.5))])
        #expect(narrow.nearest(to: vector(axis: 5), limit: 2).map(\.identifier) == [7, 8])
        // The windows of one passage are not taken for a removal that stopped halfway.
        #expect(try store.verify() == 0)
        #expect(store.count == 3)
        try store.remove(identifiers: [1])
        #expect(store.count == 1)
    }

    @Test func theMostRowsOfOnePassageAreKeptAcrossAdditionsRemovalsAndReopening() throws {
        let folder = makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func tilted(_ tilt: Float) -> Data {
            var values = [Float](repeating: 0, count: 8)
            values[5] = (1 - tilt * tilt).squareRoot()
            values[6] = tilt
            return VectorStore.quantized(values)
        }
        var query = [Float](repeating: 0, count: 8)
        query[5] = 1
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 8, scanCandidateCount: 2)
        #expect(store.mostRowsOfOne == 1)
        try store.append([(7, tilted(0)), (8, tilted(0.2)), (9, tilted(0.5))])
        #expect(store.mostRowsOfOne == 1)
        // More rows for a passage the store holds, in a later addition: its rows are counted.
        try store.append([(7, tilted(0.05)), (7, tilted(0.1))])
        #expect(store.mostRowsOfOne == 3)
        #expect(store.nearest(to: query, limit: 2).map(\.identifier) == [7, 8])
        try store.append([(10, tilted(0.6)), (10, tilted(0.7))])
        #expect(store.mostRowsOfOne == 3)
        try store.synchronize()
        // A removal leaves it at least as large as any passage's rows.
        try store.remove(identifiers: [7])
        #expect(store.mostRowsOfOne >= 2)
        #expect(store.nearest(to: query, limit: 2).map(\.identifier) == [8, 9])
        // A passage removed and added again counts only its new rows.
        try store.append([(7, tilted(0.3))])
        #expect(store.nearest(to: query, limit: 2).map(\.identifier) == [8, 7])
        try store.synchronize()
        let reopened = try VectorStore(directory: folder, format: .signedBytes, dimension: 8, scanCandidateCount: 2)
        #expect(reopened.mostRowsOfOne >= 2)
        try reopened.append([(10, tilted(0.8))])
        #expect(reopened.mostRowsOfOne >= 3)
        #expect(reopened.nearest(to: query, limit: 3).map(\.identifier) == [8, 7, 9])
    }

    @Test func aStoreThatDoesNotKeepTheMostRowsOfOneCountsThemOnce() throws {
        let folder = makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var generator = Generator(state: 0x51)
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        try store.append((0..<4).map { _ in (Int64(3), VectorStore.quantized(unitVector(dimension: 64, using: &generator))) })
        try store.append([(Int64(4), VectorStore.quantized(unitVector(dimension: 64, using: &generator)))])
        try store.synchronize()
        // The state as a store written before the count was kept.
        let stateURL = folder.appending(path: "state")
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as! [String: Any]
        #expect(state["mostRowsOfOne"] as? Int == 4)
        state.removeValue(forKey: "mostRowsOfOne")
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL)
        #expect(try VectorStore(directory: folder, format: .signedBytes, dimension: 64).mostRowsOfOne == 4)
    }

    @Test func onlyThePassagesAllowedAreRankedHoweverFarTheyAre() throws {
        let folder = makeFolder()
        /// A unit vector along the first axis, tilted toward the second by `tilt`.
        func tilted(_ tilt: Float) -> [Float] {
            var values = [Float](repeating: 0, count: 64)
            values[0] = (1 - tilt * tilt).squareRoot()
            values[1] = tilt
            return values
        }
        let rows = (1...20).map { (Int64($0), VectorStore.quantized(tilted(Float($0) / 21))) }
        let query = tilted(0)
        // The first passes keep two rows; the allowed passages are the farthest.
        let byBytes = try VectorStore(directory: folder.appending(path: "bytes"), format: .signedBytes, dimension: 64, scanCandidateCount: 2)
        let byBits = try VectorStore(directory: folder.appending(path: "bits"), format: .signedBytes, dimension: 64, scanBudget: 0, bitCandidateCount: 2)
        for store in [byBytes, byBits] {
            try store.append(rows)
            #expect(store.nearest(to: query, limit: 2).map(\.identifier) == [1, 2])
            #expect(store.nearest(to: query, limit: 5, among: IdentifierSet([20, 18])).map(\.identifier) == [18, 20])
            #expect(store.nearest(to: query, limit: 5, among: IdentifierSet()).isEmpty)
        }
    }

    @Test func vectorsStayAcrossAdditionsRemovalsAndReopening() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x9E37_79B9_7F4A_7C15)
        let vectors = (1...40).map { (identifier: Int64($0), vector: VectorStore.quantized(unitVector(dimension: 64, using: &generator))) }
        func nearestToEach(in store: VectorStore) -> [Int64] {
            vectors.compactMap { row in
                let query = row.vector.map { Float(Int8(bitPattern: $0)) / 127 }
                return store.nearest(to: query, limit: 1).first.flatMap { $0.score >= 0.9 ? $0.identifier : nil }
            }
        }
        do {
            let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
            try store.append(Array(vectors.prefix(25)))
            try store.append(Array(vectors.dropFirst(25)))
            #expect(nearestToEach(in: store) == vectors.map(\.identifier))
            try store.remove(identifiers: [1, 7, 38, 39, 40, 99])
            #expect(store.count == 35)
        }
        let kept = vectors.map(\.identifier).filter { ![1, 7, 38, 39, 40].contains($0) }
        let reopened = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        #expect(reopened.storedIdentifiers.sorted() == kept)
        // Each vector is still its passage's, wherever its row went.
        #expect(nearestToEach(in: reopened) == kept)
        #expect(try reopened.verify() == 0)
        try reopened.append([vectors[0]])
        #expect(reopened.count == 36)
        // The scan of bits reads the same rows.
        let byBits = try VectorStore(directory: folder, format: .signedBytes, dimension: 64, scanBudget: 0)
        #expect(nearestToEach(in: byBits) == vectors.map(\.identifier).filter { ![7, 38, 39, 40].contains($0) })
        try byBits.remove(identifiers: byBits.storedIdentifiers)
        #expect(try VectorStore(directory: folder, format: .signedBytes, dimension: 64).count == 0)
    }

    /// A check in parts finds what the whole check finds, lets the store be searched and added
    /// to between its parts, and begins again when rows were removed meanwhile.
    @Test func aCheckInPartsLetsTheStoreBeUsedBetweenThem() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x9E37_79B9_7F4A_7C15)
        let vectors = (1...30).map { (identifier: Int64($0), vector: VectorStore.quantized(unitVector(dimension: 64, using: &generator))) }
        do {
            let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
            try store.append(vectors)
            try store.synchronize()
        }
        let file = try FileHandle(forWritingTo: folder.appending(path: "vectors"))
        try file.seek(toOffset: 64 * 11 + 20)
        try file.write(contentsOf: Data(repeating: 5, count: 10))
        try file.close()
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)

        var verification = try store.beginVerification()
        #expect(!store.verify(&verification, rowCount: 8))
        // Between parts: a search, and rows added, which the check leaves alone.
        let query = vectors[3].vector.map { Float(Int8(bitPattern: $0)) / 127 }
        #expect(store.nearest(to: query, limit: 1).first?.identifier == 4)
        try store.append([(31, VectorStore.quantized(unitVector(dimension: 64, using: &generator)))])
        while !store.verify(&verification, rowCount: 8) {}
        #expect(try store.endVerification(verification) == 1)
        #expect(store.count == 30 && !store.storedIdentifiers.contains(12) && store.storedIdentifiers.contains(31))

        // Rows removed between parts move rows into places already checked: it begins again.
        verification = try store.beginVerification()
        #expect(!store.verify(&verification, rowCount: 8))
        try store.remove(identifiers: [1])
        while !store.verify(&verification, rowCount: 8) {}
        #expect(try store.endVerification(verification) == nil)
        #expect(try store.verify() == 0)
    }

    /// Rows removed between two parts of a check shorten the files: the next part reads no row
    /// that is gone, and the check begins again.
    @Test func aCheckStopsAtItsNextPartOnceRowsAreRemoved() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x2545_F491_4F6C_DD1D)
        // Each file spans many pages, so that the rows that go take whole pages with them.
        let vectors = (1...5_000).map { (identifier: Int64($0), vector: VectorStore.quantized(unitVector(dimension: 64, using: &generator))) }
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        try store.append(vectors)
        try store.synchronize()

        var verification = try store.beginVerification()
        #expect(!store.verify(&verification, rowCount: 8))
        try store.remove(identifiers: Set(101...5_000))
        #expect(store.count == 100)
        // Reading on with the count from its beginning would read past the ends of the files.
        #expect(store.verify(&verification, rowCount: .max))
        #expect(try store.endVerification(verification) == nil)
        #expect(try store.verify() == 0)
        #expect(store.storedIdentifiers == Set(1...100))
    }

    @Test func aTornWriteCostsOnlyTheVectorsItTouched() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0xD1B5_4A32_D192_ED03)
        let vectors = (1...30).map { (identifier: Int64($0), vector: VectorStore.quantized(unitVector(dimension: 64, using: &generator))) }
        func write(_ bytes: Data, to name: String, at offset: UInt64) throws {
            let file = try FileHandle(forWritingTo: folder.appending(path: name))
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: bytes)
        }
        func missing(from store: VectorStore) -> [Int64] {
            SemanticIndex.differences(between: vectors.map(\.identifier), and: store.storedIdentifiers.sorted()).onlyFirst
        }
        try VectorStore(directory: folder, format: .signedBytes, dimension: 64).append(vectors)

        // An addition that did not reach its end: rows in the files that were never counted.
        try write(Data(repeating: 9, count: 64 * 3), to: "vectors", at: 64 * 30)
        try write(Data(repeating: 9, count: 16 * 2), to: "identifiers", at: 16 * 30)
        var store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        #expect(store.count == 30)
        #expect(try store.verify() == 0)

        // A row that is not what was written: found by its checksum, and only it is lost.
        try write(Data(repeating: 5, count: 10), to: "vectors", at: 64 * 11 + 20)
        store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        let query = vectors[11].vector.map { Float(Int8(bitPattern: $0)) / 127 }
        #expect(store.nearest(to: query, limit: 30).contains { $0.identifier == 12 } == false)
        #expect(store.hasDamage)
        #expect(try store.verify() == 1)
        #expect(missing(from: store) == [12])

        // A removal that did not reach its end: the last row already stands in the place of
        // the row that was going, and nothing was cut yet.
        let state = folder.appending(path: "state")
        let interrupted = try String(contentsOf: state, encoding: .utf8).replacingOccurrences(of: "\"isChanging\":false", with: "\"isChanging\":true")
        #expect(interrupted.contains("\"isChanging\":true"))
        try write(try Data(contentsOf: folder.appending(path: "vectors")).suffix(64), to: "vectors", at: 64 * 2)
        try write(try Data(contentsOf: folder.appending(path: "identifiers")).suffix(16), to: "identifiers", at: 16 * 2)
        try interrupted.write(to: state, atomically: true, encoding: .utf8)
        // The passage of the last row, which stands in two places now.
        let moved = try Data(contentsOf: folder.appending(path: "identifiers")).suffix(16).withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
        store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        #expect(store.count == 28)
        // Each passage here has one row, so the rows and the passages are as many.
        #expect(store.storedIdentifiers.contains(moved) && store.storedIdentifiers.count == store.count)
        #expect(missing(from: store) == [3, 12])
        // What is left is whole, and a later opening finds nothing to repair.
        #expect(try VectorStore(directory: folder, format: .signedBytes, dimension: 64).verify() == 0)

        // Files too short for what was counted: the rows they do not hold are not there.
        try FileHandle(forWritingTo: folder.appending(path: "vectors")).truncate(atOffset: 64 * 20 + 7)
        store = try VectorStore(directory: folder, format: .signedBytes, dimension: 64)
        #expect(store.count == 20)
        #expect(try store.verify() == 0)
    }

    @Test func theScanOfBitsFindsNearlyAllOfTheNearest() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x94D0_49BB_1331_11EB)
        let dimension = 768
        let rowCount = 3000
        // Text gathers around subjects, and so do the made vectors: thirty groups, each
        // around a direction of its own, some rows nearer to it than others.
        let centers = (0..<30).map { _ in unitVector(dimension: dimension, using: &generator) }
        var stored: [(identifier: Int64, vector: Data)] = []
        for index in 0..<rowCount {
            let near = vector(near: centers[index % centers.count], share: Float(index % 11 + 2) * 0.15, using: &generator)
            stored.append((Int64(index + 1), VectorStore.quantized(near)))
        }
        // Every twentieth row passes the first pass; the app passes on a smaller share of a larger store.
        let store = try VectorStore(directory: folder, format: .signedBytes, dimension: dimension, scanBudget: 0, bitCandidateCount: rowCount / 20, rowsPerThread: 500)
        try store.append(stored)
        var foundCount = 0
        let queryCount = 4
        for number in 0..<queryCount {
            let query = vector(near: centers[number * 7], share: 0.4, using: &generator)
            let exact = scores(of: stored, against: query).sorted { $0.value > $1.value }.prefix(10).map(\.key)
            let found = store.nearest(to: query, limit: 10).map(\.identifier)
            foundCount += Set(found).intersection(exact).count
        }
        #expect(Double(foundCount) / Double(queryCount * 10) >= 0.9)
    }

    @Test func listsAreComparedInOnePass() {
        let differences = SemanticIndex.differences(between: [1, 2, 4, 6, 9], and: [2, 3, 6, 7, 8])
        #expect(differences.onlyFirst == [1, 4, 9])
        #expect(differences.onlySecond == [3, 7, 8])
        #expect(SemanticIndex.differences(between: [], and: [5]).onlySecond == [5])
    }
}
