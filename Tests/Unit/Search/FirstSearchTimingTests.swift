import Darwin
import Foundation
import Testing
@testable import App

/// Times the first search of a new process and the first search after the models were let go,
/// step by step, on a copy of a library with the real models. Skipped unless
/// `TEST_RUNNER_FIRST_SEARCH_LIBRARY` names a library's folder, which is cloned and never
/// opened in place, and `TEST_RUNNER_FIRST_SEARCH_MODELS` the folder that holds the installed
/// models' folders. `TEST_RUNNER_FIRST_SEARCH_OUTPUT` names a file to add the table to;
/// `TEST_RUNNER_FIRST_SEARCH_PAUSE` the seconds without a search before the last one (70 by default).
/// Its times mean something only in a Release build.
@Suite(.serialized, .temporaryFolder) struct FirstSearchTimingTests {
    static let environment = ProcessInfo.processInfo.environment
    static let isEnabled = environment["FIRST_SEARCH_LIBRARY"] != nil && environment["FIRST_SEARCH_MODELS"] != nil
    static let queries = ["Savings Expenses", "Google Email", "location", "Qiita users", "Forecast Search", "deport Maduro", "Pack travel"]

    /// The parts of search as the app makes them, on a clone of the library.
    struct Parts {
        let library: Library
        let semanticIndex: SemanticIndex
        let pictureSearch: PictureSearch
        let reranker: Reranker
        let spelling = SearchSpelling.real

        /// The search the panel runs for `text`: words chosen, both stages.
        func search(_ text: String, timing: inout Timing, name: String) async throws {
            let query = SearchQuery(text: text)
            let start = ContinuousClock.now
            let chosen = try await library.queryForSearch(query, spelling: spelling, asTyped: false, withPictures: true)
            let found = try await SearchResults.find(query, using: chosen, in: library, semanticIndex: semanticIndex, pictureSearch: pictureSearch)
            let first = ContinuousClock.now - start
            _ = try await found.reranked(by: reranker, in: library)
            timing.add("\(name): first results", first)
            timing.add("\(name): ranked results", ContinuousClock.now - start)
        }
    }

    /// Rows of a table: a step, how long it took, what it read from disk and the footprint after it.
    struct Timing {
        var rows: [String] = []
        var lastRead = Self.bytesRead()

        mutating func add(_ name: String, _ elapsed: Duration) {
            let read = Self.bytesRead()
            let milliseconds = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
            rows.append("| \(name) | \(Int(milliseconds.rounded())) ms | \(Int((Double(read - lastRead) / 1e6).rounded())) MB | \(Int((Double(Self.footprint()) / 1e6).rounded())) MB |")
            lastRead = read
        }

        mutating func time<T>(_ name: String, _ work: () async throws -> T) async rethrows -> T {
            let start = ContinuousClock.now
            let result = try await work()
            add(name, ContinuousClock.now - start)
            return result
        }

        func write(title: String) throws {
            let table = (["## \(title)", "| Step | Elapsed | Read from disk | Footprint after |", "| --- | ---: | ---: | ---: |"] + rows).joined(separator: "\n") + "\n\n"
            print(table)
            guard let output = FirstSearchTimingTests.environment["FIRST_SEARCH_OUTPUT"] else { return }
            let url = URL(fileURLWithPath: output)
            if let handle = try? FileHandle(forWritingTo: url) {
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(table.utf8))
                try handle.close()
            } else {
                try Data(table.utf8).write(to: url)
            }
        }

        static func bytesRead() -> UInt64 {
            var info = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            return result == 0 ? info.ri_diskio_bytesread : 0
        }

        static func footprint() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
        }
    }

    /// Opens a clone of the library and gives every model to the parts, as the app does at launch.
    static func open(timing: inout Timing) async throws -> Parts {
        let source = URL(fileURLWithPath: try #require(environment["FIRST_SEARCH_LIBRARY"]))
        let models = URL(fileURLWithPath: try #require(environment["FIRST_SEARCH_MODELS"]))
        let copy = TemporaryFolder.current.appending(path: "Library")
        try FileManager.default.createDirectory(at: TemporaryFolder.current, withIntermediateDirectories: true)
        // A clone shares the blocks but none of the system's cached pages, so what the search reads comes from the disk.
        try FileManager.default.copyItem(at: source, to: copy)
        let library = try await timing.time("Open the library") { try Library(location: LibraryLocation(directory: copy)) }
        let semanticIndex = SemanticIndex(library: library)
        let text = models.appending(path: EmbeddingModel.standard.identifier)
        try await timing.time("Give the text model to the index") {
            await semanticIndex.setModel(.standard, installed: (text, try await EmbeddingModel.standard.provenance(in: text)))
        }
        let pictureSearch = PictureSearch(library: library)
        let pictures = models.appending(path: PictureModel.standard.identifier)
        try await timing.time("Give the picture model to search") {
            try await library.preparePictures(for: try await PictureModel.standard.provenance(in: pictures), ranges: PictureModel.standard.vectorRanges)
            await pictureSearch.setEncoder(PictureQueryEncoder(model: .standard, directory: pictures))
        }
        let reranker = Reranker(model: .standard)
        await timing.time("Give the ranking model to the reranker") {
            await reranker.setModel(directory: models.appending(path: RerankerModel.standard.identifier))
        }
        // A model being specialized for this Mac is not what is timed.
        await reranker.waitForSpecialization()
        return Parts(library: library, semanticIndex: semanticIndex, pictureSearch: pictureSearch, reranker: reranker)
    }

    /// With `TEST_RUNNER_FIRST_SEARCH_PREPARED` naming a new folder: migrates a clone of the
    /// library, makes its word index and compares its vectors, and moves the clone there, so
    /// that the timed runs start from a library the app has already opened.
    @Test(.enabled(if: isEnabled && environment["FIRST_SEARCH_PREPARED"] != nil), .timeLimit(.minutes(60)))
    func prepareTheLibrary() async throws {
        var timing = Timing()
        do {
            let parts = try await Self.open(timing: &timing)
            try await timing.time("Make the word index") { try await parts.library.indexWords() }
            await timing.time("Compare the vectors with the entries") { await parts.semanticIndex.indexRecent() }
            try await parts.library.commit()
        }
        try timing.write(title: "Prepared")
        try FileManager.default.moveItem(
            at: TemporaryFolder.current.appending(path: "Library"), to: URL(fileURLWithPath: try #require(Self.environment["FIRST_SEARCH_PREPARED"]))
        )
    }

    /// Each step of the first search alone, one after another, so that each one's cost is its own;
    /// then the same search warm, and again after a pause without searches.
    @Test(.enabled(if: isEnabled), .timeLimit(.minutes(30))) func eachStepOfTheFirstSearch() async throws {
        var timing = Timing()
        let parts = try await Self.open(timing: &timing)
        let library = parts.library
        await timing.time("Compare the vectors with the entries (launch)") { await parts.semanticIndex.indexRecent() }
        try await timing.time("Bring the word index up to date (launch)") { try await library.indexWords() }
        for round in ["First", "Second", "After a pause"] {
            if round == "After a pause" {
                let pause = Double(Self.environment["FIRST_SEARCH_PAUSE"] ?? "") ?? 70
                try await Task.sleep(for: .seconds(pause))
                timing.rows.append("| (\(Int(pause)) s without a search) | | | |")
            }
            let text = round == "First" ? Self.queries[0] : round == "Second" ? Self.queries[1] : Self.queries[2]
            await timing.time("\(round): load the text model for queries") { await parts.semanticIndex.holdModelForQueries() }
            await timing.time("\(round): load the picture model for queries") { await parts.pictureSearch.holdModel() }
            await timing.time("\(round): load the ranking model") { await parts.reranker.hold() }
            let query = SearchQuery(text: text)
            let chosen = try await timing.time("\(round): choose the words (spelling)") {
                try await library.queryForSearch(query, spelling: parts.spelling, asTyped: false, withPictures: true)
            }
            _ = try await timing.time("\(round): words alone") { try await library.search(chosen) }
            _ = try await timing.time("\(round): meaning alone") { try await parts.semanticIndex.related(to: chosen.text, limit: 300) }
            _ = try await timing.time("\(round): pictures alone") { try await parts.pictureSearch.matches(for: chosen.text, limit: 300) }
            let found = try await timing.time("\(round): first stage") {
                try await SearchResults.find(query, using: chosen, in: library, semanticIndex: parts.semanticIndex, pictureSearch: parts.pictureSearch)
            }
            _ = try await timing.time("\(round): second stage") { try await found.reranked(by: parts.reranker, in: library) }
            // The panel closes.
            await parts.semanticIndex.letGoOfModelForQueries()
            await parts.pictureSearch.letGoOfModel()
            await parts.reranker.letGo()
        }
        try timing.write(title: "Each step alone")
    }

    /// The search panel's own order of events: the app launches and indexes at background
    /// priority, the panel opens some seconds later and loads the models, and the search
    /// starts once typing pauses. The times are from the start of the search, which is what
    /// the person waits for. Then later searches, a search after the panel was closed for a
    /// while, and one after it was left open for as long without a search.
    @Test(.enabled(if: isEnabled), .timeLimit(.minutes(30))) func searchesAsThePanelRunsThem() async throws {
        var timing = Timing()
        let parts = try await Self.open(timing: &timing)
        let library = parts.library
        let opened = ContinuousClock.now
        // What the app starts at launch (`AppDelegate.indexRecordedText(atLaunch:)`).
        Task(priority: .background) { try? await library.indexWords() }
        Task(priority: .background) { await parts.semanticIndex.indexRecent() }
        let launchWait = Double(Self.environment["FIRST_SEARCH_LAUNCH_WAIT"] ?? "") ?? 3
        // With `TEST_RUNNER_FIRST_SEARCH_BUSY`, the picture models look at screens all along, at utility priority,
        // as the app does with the frames that wait after a launch.
        let busy = Self.environment["FIRST_SEARCH_BUSY"] == nil ? nil : Task(priority: .utility) {
            let models = URL(fileURLWithPath: try #require(Self.environment["FIRST_SEARCH_MODELS"])).appending(path: PictureModel.standard.identifier)
            let encoder = PictureEncoder(model: .standard, directory: models, loader: .coreML)
            var generator = SystemRandomNumberGenerator()
            let screen = PixelImage(width: 1_440, height: 900, bytes: (0..<1_440 * 900 * 4).map { _ in UInt8.random(in: 0...255, using: &generator) })
            var looked = 0
            while !Task.isCancelled {
                do {
                    let regions = try await encoder.regions(of: LayoutFinder.Input(screen))
                    _ = try await encoder.vectors(for: encoder.cuts(of: screen, in: Array(regions.prefix(8))).map(\.input))
                    looked += 1
                } catch {
                    break
                }
            }
            return looked
        }
        defer { busy?.cancel() }

        // `SearchPanelView.focusQuery()` and `willClose()`.
        func openThePanel() {
            Task(priority: .userInitiated) { await parts.semanticIndex.holdModelForQueries() }
            Task(priority: .userInitiated) { await parts.pictureSearch.holdModel() }
            Task(priority: .userInitiated) { await parts.reranker.hold() }
            Task(priority: .utility) { await parts.semanticIndex.indexRecent() }
            Task(priority: .userInitiated) { try? await library.indexWords() }
        }
        func closeThePanel() {
            Task(priority: .userInitiated) { await parts.semanticIndex.letGoOfModelForQueries() }
            Task(priority: .userInitiated) { await parts.pictureSearch.letGoOfModel() }
            Task(priority: .userInitiated) { await parts.reranker.letGo() }
        }
        // `SearchPanelView.queryDidChange(debounced:)`: the first key a moment after the panel opens, typing for a second,
        // then the search once typing pauses.
        func typeAndSearch(_ text: String, name: String) async throws {
            try await Task.sleep(for: .milliseconds(300))
            try await Task.sleep(for: .milliseconds(900))
            try await Task(priority: .userInitiated) { [timing] in
                var timing = timing
                try await parts.search(text, timing: &timing, name: name)
                return timing
            }.value.rows.suffix(2).forEach { timing.rows.append($0) }
        }

        try await Task.sleep(until: opened + .seconds(launchWait))
        openThePanel()
        try await typeAndSearch(Self.queries[0], name: "First search, \(Int(launchWait)) s after launch")
        for (index, text) in Self.queries[1...3].enumerated() {
            try await Task.sleep(for: .seconds(2))
            try await typeAndSearch(text, name: "Search \(index + 2)")
        }
        closeThePanel()
        let pause = Double(Self.environment["FIRST_SEARCH_PAUSE"] ?? "") ?? 70
        try await Task.sleep(for: .seconds(pause))
        openThePanel()
        try await typeAndSearch(Self.queries[4], name: "Panel opened after \(Int(pause)) s closed")
        try await Task.sleep(for: .seconds(2))
        try await typeAndSearch(Self.queries[5], name: "The search after it")
        try await Task.sleep(for: .seconds(pause))
        try await typeAndSearch(Self.queries[6], name: "Panel left open \(Int(pause)) s without a search")
        closeThePanel()
        busy?.cancel()
        let looked = try await busy?.value
        try timing.write(title: "As the panel runs them" + (looked.map { ", with the picture models looking at \($0) screens meanwhile" } ?? ""))
    }
}
