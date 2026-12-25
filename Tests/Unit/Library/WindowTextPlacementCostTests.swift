import CoreGraphics
import Foundation
import Testing
@testable import App

/// Measures what searches found by meaning cost on a library shaped like a real one: many
/// short visits to pages whose windows held their text, some visits of hundreds of readings
/// and a few of thousands of pictures. Runs only when `TEST_RUNNER_PLACEMENT_MEASUREMENT_RUNS`
/// says how many times to open the library. After each opening one search is timed first;
/// then, `TEST_RUNNER_PLACEMENT_MEASUREMENT_REPEATS` times (4 when not given), another search
/// is timed warm and the same search again, as when it is typed again. It prints how long the
/// word index took to take in the library's text, and the median, the 95th percentile and the
/// slowest of each kind of search, in milliseconds, with the pages of the database each search
/// asked for and read from the file.
///
/// With `TEST_RUNNER_PICTURE_MODEL_DIRECTORY` naming the folder of installed picture models,
/// each picture shows its screen and two of three images of its visit, each a picture with a
/// vector, and each search asks the picture model as the app does; it prints how long that
/// takes alone. With `TEST_RUNNER_EMBEDDING_MODEL_DIRECTORY` naming the folder of an installed
/// text model, each search makes the query's vector with it, as the app does, before the
/// passages found by meaning are given.
@Suite(.temporaryFolder, .enabled(if: ProcessInfo.processInfo.environment["PLACEMENT_MEASUREMENT_RUNS"] != nil))
struct WindowTextPlacementCostTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let wholeWindow = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// A generator of the same numbers each run, so that each build measures the same library.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    /// The visits: how many pictures each has, and how many lines its page holds.
    private func visits(using random: inout Seeded) -> [(pictures: Int, lines: Int)] {
        var visits: [(pictures: Int, lines: Int)] = []
        for _ in 0..<2_150 { visits.append((Int.random(in: 3...40, using: &random), Int.random(in: 20...80, using: &random))) }
        for _ in 0..<55 { visits.append((Int.random(in: 220...800, using: &random), 300)) }
        for pictures in [1_200, 2_500, 3_900] { visits.append((pictures, 400)) }
        visits.shuffle(using: &random)
        return visits
    }

    @Test(.timeLimit(.minutes(60))) func searchesFoundByMeaning() async throws {
        let runs = Int(ProcessInfo.processInfo.environment["PLACEMENT_MEASUREMENT_RUNS"] ?? "") ?? 20
        let repeats = Int(ProcessInfo.processInfo.environment["PLACEMENT_MEASUREMENT_REPEATS"] ?? "") ?? 4
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Placement"))
        var library = try Library(location: location)
        var random = Seeded(state: 20_261_225)
        let vocabulary = (0..<20_000).map { "w\(String($0, radix: 36))" }
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let environment = ProcessInfo.processInfo.environment
        let pictureModel = PictureModel.standard
        let pictureDirectory = environment["PICTURE_MODEL_DIRECTORY"].map { URL(fileURLWithPath: $0) }
        if let pictureDirectory {
            try await library.preparePictures(for: try await pictureModel.provenance(in: pictureDirectory), ranges: pictureModel.vectorRanges)
        }
        func picture(_ name: String) -> FramePicture {
            var generator = Seeded(state: name.utf8.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0100_0000_01b3 })
            var vector = (0..<pictureModel.dimension).map { _ in Float.random(in: -1...1, using: &generator) }
            let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
            vector = vector.map { $0 / length }
            return FramePicture(hash: Data(name.utf8), vector: pictureModel.vectorRanges.coded(vector), box: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3))
        }
        var date = start
        var frameID: Int64 = 0
        var chunkID: Int64 = 0
        let building = ContinuousClock.now
        for (number, visit) in visits(using: &random).enumerated() {
            let page = (0..<visit.lines).map { _ in
                "StaticText: " + (0..<16).map { _ in vocabulary.randomElement(using: &random)! }.joined(separator: " ")
            }
            let windowID = Int64(2 * number + 1) // The span of its text takes the next identifier.
            let visitStart = date
            let visitEnd = date.addingTimeInterval(Double(visit.pictures) * 2 + 2)
            try await library.insert(frontWindow(
                id: windowID, bundleID: "com.example.browser", appName: "Browser", windowTitle: "Page \(number)", url: nil,
                displayID: 1, startDate: visitStart, endDate: visitEnd
            ))
            chunkID += 1
            try await library.insert(ChunkRecord(id: chunkID, relativePath: "\(chunkID).mov", displayID: 1, width: 10, height: 10, startDate: visitStart))
            // The page is scrolled now and then: about every other picture shows another part.
            var top = 0
            for index in 0..<visit.pictures {
                if Bool.random(using: &random) { top = min(max(0, top + Int.random(in: -4...8, using: &random)), max(0, visit.lines - 12)) }
                frameID += 1
                let lines = (top..<min(top + 12, visit.lines)).enumerated().map { row, line in
                    FrameContent.Line(text: String(page[line].dropFirst(12)), box: CGRect(x: 0.1, y: 0.05 + Double(row) * 0.06, width: 0.7, height: 0.02))
                }
                try await library.insert(FrameRecord(id: frameID, date: visitStart.addingTimeInterval(Double(index) * 2 + 1), chunkID: chunkID, chunkIndex: index, windowSpanID: windowID))
                _ = try await library.setReading(FrameContent(lines: lines).partitioned(byFrontWindow: wholeWindow).reading, forFrame: frameID)
                if pictureDirectory != nil {
                    let images = [0, 1, 2].shuffled(using: &random).prefix(2).map { picture("image \(number) \($0)") }
                    try await library.setPictures([picture("screen \(number) \(top)")] + images, forFrame: frameID)
                }
            }
            try await library.sealChunk(id: chunkID, frameCount: visit.pictures, byteCount: 0)
            try await library.insert(SpanRecord(
                kind: WindowContentSource.kind, deviceID: device, startDate: visitStart, endDate: visitEnd, resolution: 5, identifier: nil,
                value: StateReading.encoded(WindowContentValue(bundleID: "com.example.browser", reading: nil, elementCount: page.count, isTruncated: nil)),
                source: "test"
            ), text: TextReading(windowLines: page))
            date = visitEnd.addingTimeInterval(60)
        }
        try await library.commit()
        let windowEntries = try await library.entryTexts(after: 0, upTo: .max, limit: 1_000_000).filter { $0.passage?.hasPrefix("StaticText") == true }.map(\.id)
        print("PLACEMENT built \(frameID) pictures, \(windowEntries.count) passages of window text in \(ContinuousClock.now - building)")
        // The word index takes in the new text at the first search; it is timed apart.
        let indexing = ContinuousClock.now
        _ = try await library.search(SearchQuery(text: "warm up"), related: { @concurrent _, _ in [] })
        print("PLACEMENT indexed in \(ContinuousClock.now - indexing)")

        var first: [(Double, Int, Int)] = []
        var warm: [(Double, Int, Int)] = []
        var again: [(Double, Int, Int)] = []
        // A hundred passages of window text found by meaning, and a query no text holds.
        func search(_ text: String) -> (query: SearchQuery, related: [RelatedEntry]) {
            let related = (0..<100).map { place in
                RelatedEntry(entryID: windowEntries.randomElement(using: &random)!, score: 0.9 - Float(place) * 0.004)
            }
            return (SearchQuery(text: text), related)
        }
        let queryEmbedder = environment["EMBEDDING_MODEL_DIRECTORY"].map {
            TextEmbedder(directory: URL(fileURLWithPath: $0), inputLengths: EmbeddingModel.standard.inputLengths, computeUnits: .cpuOnly)
        }
        func pictureSearch() -> PictureSearch? {
            pictureDirectory.map { PictureSearch(library: library, encoder: PictureQueryEncoder(model: pictureModel, directory: $0)) }
        }
        // The models are loaded before searches, as the app loads them when search opens.
        _ = try await queryEmbedder?.embed(query: "warm up")
        var pictures = pictureSearch()
        await pictures?.holdModel()
        func measure(_ search: (query: SearchQuery, related: [RelatedEntry])) async throws -> (Double, Int, Int) {
            let pages = await library.readPageCounts()
            let began = ContinuousClock.now
            let text = search.query.text
            let found: (@concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [PictureMatch])? = pictures.map { pictures in
                { @concurrent @Sendable limit, scope in try await pictures.matches(for: text, in: scope, limit: limit) }
            }
            _ = try await library.search(
                search.query,
                related: { @concurrent _, _ in
                    _ = try await queryEmbedder?.embed(query: text)
                    return search.related
                },
                pictures: found
            )
            let took = ContinuousClock.now - began
            let after = await library.readPageCounts()
            let milliseconds = Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000
            return (milliseconds, after.asked - pages.asked, after.fromFile - pages.fromFile)
        }
        for run in 0..<runs {
            try await library.close()
            library = try Library(location: location)
            pictures = pictureSearch()
            await pictures?.holdModel()
            first.append(try await measure(search("how was that page about zq\(run)")))
            print("PLACEMENT run \(run): first \(String(format: "%.1f", first.last!.0)) ms, \(first.last!.1) pages")
            for round in 0..<repeats {
                let next = search("how was that page about zq\(run) \(round)")
                warm.append(try await measure(next))
                again.append(try await measure(next))
            }
        }
        func line(_ name: String, _ samples: [(Double, Int, Int)]) -> String {
            let times = samples.map(\.0).sorted()
            let pages = samples.map(\.1).sorted()
            let read = samples.map(\.2).sorted()
            func at(_ values: [Double], _ share: Double) -> Double { values[min(values.count - 1, Int((Double(values.count - 1) * share).rounded()))] }
            func atInt(_ values: [Int], _ share: Double) -> Int { values[min(values.count - 1, Int((Double(values.count - 1) * share).rounded()))] }
            return "PLACEMENT \(name): \(samples.count) searches; ms median \(String(format: "%.1f", at(times, 0.5))), p95 \(String(format: "%.1f", at(times, 0.95))), slowest \(String(format: "%.1f", times.last ?? 0)); pages asked median \(atInt(pages, 0.5)), p95 \(atInt(pages, 0.95)); read from file median \(atInt(read, 0.5)), p95 \(atInt(read, 0.95))"
        }
        print(line("first", first))
        print(line("warm", warm))
        print(line("again", again))
        if let pictures {
            var alone: [(Double, Int, Int)] = []
            for round in 0..<20 {
                let began = ContinuousClock.now
                _ = try await pictures.matches(for: "how was that page about zq\(round)", limit: Library.orderLength)
                let took = ContinuousClock.now - began
                alone.append((Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000, 0, 0))
            }
            print(line("pictures alone", alone))
        }
        try await library.close()
    }
}
