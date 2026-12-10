import Foundation
import Testing
@testable import App

/// The store of the passages' vectors: what a search finds in it, and what it keeps.
@Suite(.temporaryFolder)
struct VectorStoreTests {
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
    private func scores(of stored: [(passageID: Int64, vector: Data)], against query: [Float]) -> [Int64: Float] {
        var scores: [Int64: Float] = [:]
        for row in stored {
            let product = zip(row.vector, query).reduce(Float(0)) { $0 + Float(Int8(bitPattern: $1.0)) * $1.1 }
            scores[row.passageID] = product / 127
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
        var stored: [(passageID: Int64, vector: Data)] = []
        for index in 0..<1800 {
            let near = vector(near: centers[index % centers.count], share: Float(index % 7 + 1) * 0.12, using: &generator)
            stored.append((Int64(index + 1), VectorStore.quantized(near)))
        }
        // Few rows to a thread here, so that the rows are scanned in several parts.
        let store = try VectorStore(directory: folder, dimension: dimension, rowsPerThread: 300)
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
                #expect(Set(found.map(\.passageID)) == Set(nearest(expected, limit: limit)))
                #expect(zip(found, found.dropFirst()).allSatisfy { $0.score >= $1.score })
                #expect(found.allSatisfy { abs($0.score - (expected[$0.passageID] ?? 2)) < 1e-4 })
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
        let store = try VectorStore(directory: folder, dimension: 8)
        try store.append([
            (40, VectorStore.quantized(vector(axis: 0, tilt: 0.6))), (10, VectorStore.quantized(vector(axis: 0, tilt: 0.1))),
            (20, VectorStore.quantized(vector(axis: 0, tilt: 0.3))), (30, VectorStore.quantized(vector(axis: 4))),
            (50, Data([1, 2, 3])),
        ])
        // A vector of another length is not kept.
        #expect(store.passageIDs == [40, 10, 20, 30])
        // Nothing is left out by its similarity: the nearest come first, as many as asked for.
        let hits = store.nearest(to: vector(axis: 0), limit: 10)
        #expect(hits.map(\.passageID) == [10, 20, 40, 30])
        #expect(abs(hits[0].score - 0.995) < 0.01)
        #expect(store.nearest(to: vector(axis: 0), limit: 2).map(\.passageID) == [10, 20])
    }

    @Test func aPassageWithSeveralRowsCountsOnceAtItsBestRow() throws {
        let folder = makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func vector(axis: Int) -> [Float] {
            var values = [Float](repeating: 0, count: 8)
            values[axis] = 1
            return values
        }
        let store = try VectorStore(directory: folder, dimension: 8)
        // Passage 1 is long: its windows are about different things.
        try store.append([(1, VectorStore.quantized(vector(axis: 0))), (1, VectorStore.quantized(vector(axis: 3))), (2, VectorStore.quantized(vector(axis: 3)))])
        #expect(store.passageIDs == [1, 2])
        let hits = store.nearest(to: vector(axis: 0), limit: 10)
        #expect(hits.map(\.passageID) == [1, 2])
        #expect(abs(hits[0].score - 1) < 0.01)
        #expect(store.nearest(to: vector(axis: 3), limit: 10).map(\.passageID) == [2, 1])
        // The first pass keeps enough rows for the nearest passages however many rows one has.
        func tilted(_ tilt: Float) -> Data {
            var values = [Float](repeating: 0, count: 8)
            values[5] = (1 - tilt * tilt).squareRoot()
            values[6] = tilt
            return VectorStore.quantized(values)
        }
        let narrow = try VectorStore(directory: folder.appending(path: "narrow"), dimension: 8, scanCandidateCount: 2)
        try narrow.append([(7, tilted(0)), (7, tilted(0.05)), (7, tilted(0.1)), (8, tilted(0.2)), (9, tilted(0.5))])
        #expect(narrow.nearest(to: vector(axis: 5), limit: 2).map(\.passageID) == [7, 8])
        // The windows of one passage are not taken for a removal that stopped halfway.
        #expect(try store.verify() == 0)
        #expect(store.count == 3)
        try store.remove(passageIDs: [1])
        #expect(store.count == 1)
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
        let byBytes = try VectorStore(directory: folder.appending(path: "bytes"), dimension: 64, scanCandidateCount: 2)
        let byBits = try VectorStore(directory: folder.appending(path: "bits"), dimension: 64, scanBudget: 0, bitCandidateCount: 2)
        for store in [byBytes, byBits] {
            try store.append(rows)
            #expect(store.nearest(to: query, limit: 2).map(\.passageID) == [1, 2])
            #expect(store.nearest(to: query, limit: 5, among: IdentifierSet([20, 18])).map(\.passageID) == [18, 20])
            #expect(store.nearest(to: query, limit: 5, among: IdentifierSet()).isEmpty)
        }
    }

    @Test func vectorsStayAcrossAdditionsRemovalsAndReopening() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0x9E37_79B9_7F4A_7C15)
        let vectors = (1...40).map { (passageID: Int64($0), vector: VectorStore.quantized(unitVector(dimension: 64, using: &generator))) }
        func nearestToEach(in store: VectorStore) -> [Int64] {
            vectors.compactMap { row in
                let query = row.vector.map { Float(Int8(bitPattern: $0)) / 127 }
                return store.nearest(to: query, limit: 1).first.flatMap { $0.score >= 0.9 ? $0.passageID : nil }
            }
        }
        do {
            let store = try VectorStore(directory: folder, dimension: 64)
            try store.append(Array(vectors.prefix(25)))
            try store.append(Array(vectors.dropFirst(25)))
            #expect(nearestToEach(in: store) == vectors.map(\.passageID))
            try store.remove(passageIDs: [1, 7, 38, 39, 40, 99])
            #expect(store.count == 35)
        }
        let kept = vectors.map(\.passageID).filter { ![1, 7, 38, 39, 40].contains($0) }
        let reopened = try VectorStore(directory: folder, dimension: 64)
        #expect(reopened.passageIDs.sorted() == kept)
        // Each vector is still its passage's, wherever its row went.
        #expect(nearestToEach(in: reopened) == kept)
        #expect(try reopened.verify() == 0)
        try reopened.append([vectors[0]])
        #expect(reopened.count == 36)
        // The scan of bits reads the same rows.
        let byBits = try VectorStore(directory: folder, dimension: 64, scanBudget: 0)
        #expect(nearestToEach(in: byBits) == vectors.map(\.passageID).filter { ![7, 38, 39, 40].contains($0) })
        try byBits.removeAll()
        #expect(try VectorStore(directory: folder, dimension: 64).count == 0)
    }

    @Test func aTornWriteCostsOnlyTheVectorsItTouched() throws {
        let folder = makeFolder()
        var generator = Generator(state: 0xD1B5_4A32_D192_ED03)
        let vectors = (1...30).map { (passageID: Int64($0), vector: VectorStore.quantized(unitVector(dimension: 64, using: &generator))) }
        func write(_ bytes: Data, to name: String, at offset: UInt64) throws {
            let file = try FileHandle(forWritingTo: folder.appending(path: name))
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: bytes)
        }
        func missing(from store: VectorStore) -> [Int64] {
            SemanticIndex.differences(between: vectors.map(\.passageID), and: store.passageIDs.sorted()).onlyFirst
        }
        try VectorStore(directory: folder, dimension: 64).append(vectors)

        // An addition that did not reach its end: rows in the files that were never counted.
        try write(Data(repeating: 9, count: 64 * 3), to: "vectors", at: 64 * 30)
        try write(Data(repeating: 9, count: 16 * 2), to: "passages", at: 16 * 30)
        var store = try VectorStore(directory: folder, dimension: 64)
        #expect(store.count == 30)
        #expect(try store.verify() == 0)

        // A row that is not what was written: found by its checksum, and only it is lost.
        try write(Data(repeating: 5, count: 10), to: "vectors", at: 64 * 11 + 20)
        store = try VectorStore(directory: folder, dimension: 64)
        let query = vectors[11].vector.map { Float(Int8(bitPattern: $0)) / 127 }
        #expect(store.nearest(to: query, limit: 30).contains { $0.passageID == 12 } == false)
        #expect(store.hasDamage)
        #expect(try store.verify() == 1)
        #expect(missing(from: store) == [12])

        // A removal that did not reach its end: the last row already stands in the place of
        // the row that was going, and nothing was cut yet.
        let state = folder.appending(path: "state")
        let interrupted = try String(contentsOf: state, encoding: .utf8).replacingOccurrences(of: "\"isChanging\":false", with: "\"isChanging\":true")
        #expect(interrupted.contains("\"isChanging\":true"))
        try write(try Data(contentsOf: folder.appending(path: "vectors")).suffix(64), to: "vectors", at: 64 * 2)
        try write(try Data(contentsOf: folder.appending(path: "passages")).suffix(16), to: "passages", at: 16 * 2)
        try interrupted.write(to: state, atomically: true, encoding: .utf8)
        // The passage of the last row, which stands in two places now.
        let moved = try Data(contentsOf: folder.appending(path: "passages")).suffix(16).withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
        store = try VectorStore(directory: folder, dimension: 64)
        #expect(store.count == 28)
        // Each passage here has one row, so the rows and the passages are as many.
        #expect(store.passageIDs.contains(moved) && store.passageIDs.count == store.count)
        #expect(missing(from: store) == [3, 12])
        // What is left is whole, and a later opening finds nothing to repair.
        #expect(try VectorStore(directory: folder, dimension: 64).verify() == 0)

        // Files too short for what was counted: the rows they do not hold are not there.
        try FileHandle(forWritingTo: folder.appending(path: "vectors")).truncate(atOffset: 64 * 20 + 7)
        store = try VectorStore(directory: folder, dimension: 64)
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
        var stored: [(passageID: Int64, vector: Data)] = []
        for index in 0..<rowCount {
            let near = vector(near: centers[index % centers.count], share: Float(index % 11 + 2) * 0.15, using: &generator)
            stored.append((Int64(index + 1), VectorStore.quantized(near)))
        }
        // Every twentieth row passes the first pass; the app passes on a smaller share of a larger store.
        let store = try VectorStore(directory: folder, dimension: dimension, scanBudget: 0, bitCandidateCount: rowCount / 20, rowsPerThread: 500)
        try store.append(stored)
        var foundCount = 0
        let queryCount = 4
        for number in 0..<queryCount {
            let query = vector(near: centers[number * 7], share: 0.4, using: &generator)
            let exact = scores(of: stored, against: query).sorted { $0.value > $1.value }.prefix(10).map(\.key)
            let found = store.nearest(to: query, limit: 10).map(\.passageID)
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
