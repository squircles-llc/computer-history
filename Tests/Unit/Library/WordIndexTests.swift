import CWordIndex
import CoreGraphics
import Foundation
import Testing
@testable import App

/// The index of the entries' words: what it finds, and how it follows the library.
@Suite(.temporaryFolder)
struct WordIndexTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLibrary(in directory: URL) async throws -> Library {
        let library = try Library(location: LibraryLocation(directory: directory))
        if try await library.frame(id: 1) == nil, try await library.unsealedChunks().isEmpty, try await library.identifierSeeds().chunk == 0 {
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
            try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        }
        return library
    }

    /// Records one frame whose recognized text is `lines`, `minutes` after the start.
    private func record(_ id: Int64, in library: Library, minutes: Double, lines: [String], width: CGFloat? = nil) async throws {
        let date = start.addingTimeInterval(minutes * 60)
        try await library.insert(frontWindow(
            id: id, bundleID: "a", appName: "a", windowTitle: nil, url: nil, displayID: 1, startDate: date, endDate: date
        ))
        try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id))
        let content = FrameContent(lines: lines.enumerated().map { index, text in
            FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1 + 0.05 * CGFloat(index), width: width ?? 0.1 * CGFloat(id), height: 0.02))
        })
        try await library.setReading(content.partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1)).reading, forFrame: id)
    }

    private func found(_ text: String, in library: Library) async throws -> [Int64] {
        try await library.search(SearchQuery(text: text)).compactMap(\.frame?.id)
    }

    /// Searching brings the index up to date itself. Read its committed count before
    /// another search or launch can repair a stale index.
    @Test(arguments: [false, true]) func deletionCommitsTheWordIndexBeforeReturning(all: Bool) async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let library = try await makeLibrary(in: directory)
        try await record(1, in: library, minutes: 1, lines: ["lighthouse"])
        #expect(try await found("lighthouse", in: library) == [1])
        if all { try await library.deleteAll().requireComplete() } else { try await library.purge(before: start.addingTimeInterval(120)).requireComplete() }
        try await library.close()
        var busy = false
        let path = library.location.wordIndexDirectory.path(percentEncoded: false)
        let opened = word_index_open(path, &busy)
        let index = try #require(opened)
        defer { word_index_close(index) }
        #expect(word_index_count(index) == 0)
    }

    @Test(.timeLimit(.minutes(1))) func wordsAreFoundWithoutAccentsAndWhileTyped() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let library = try await makeLibrary(in: directory)
        try await record(1, in: library, minutes: 0, lines: ["Three zeppelins were moored", "over the harbour"])
        try await record(2, in: library, minutes: 10, lines: ["Café menu", "Crème brûlée"])

        #expect(try await found("zeppelins", in: library) == [1])
        #expect(try await found("moored", in: library) == [1])
        #expect(try await found("zepp", in: library) == [1])
        #expect(try await found("creme brulee", in: library) == [2])
        #expect(try await found("CAFE", in: library) == [2])
        // Only the last word stands for the words that begin with it.
        #expect(try await found("zepp harbour", in: library) == [1])
        #expect(try await found("submarine", in: library).isEmpty)
        // Words are not stemmed: another form of a word is found by meaning, not by words.
        #expect(try await found("mooring", in: library).isEmpty)

        // A line is marked by the same rules: by the word, and by a word still being typed.
        let moored = try await library.search(SearchQuery(text: "moored"))
        #expect(moored.first?.matches.count == 1)
        let both = try await library.search(SearchQuery(text: "zeppelins harb"))
        #expect(both.first?.matches.count == 2)
        // No line is marked when the frame's text does not hold every word.
        let some = try await library.search(SearchQuery(text: "zeppelins submarine"))
        #expect(some.map(\.frame?.id) == [1])
        #expect(some.first?.matches.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1))) func theCutAmongEqualScoresKeepsTheNewestEntriesWhateverTheSegments() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let count = 150
        do {
            let library = try await makeLibrary(in: directory)
            // More entries than a search takes, all with the same score, in three segments. Each
            // line is of its own size, so that no result is taken for a look-alike of another.
            for id in 1...Int64(count) {
                try await record(id, in: library, minutes: Double(id) * 10, lines: [String(format: "harbor q%03d", id)], width: 0.01 + 0.011 * CGFloat(id % 40))
                if id.isMultiple(of: 50) { try await library.indexWords() }
            }
            let first = try await found("harbor", in: library)
            #expect(first == Array((Int64(count) - 99...Int64(count)).reversed()))
            try await library.close()
        }
        // The index opened again, as by another process, keeps the same ones.
        let library = try await makeLibrary(in: directory)
        let again = try await found("harbor", in: library)
        #expect(again == Array((Int64(count) - 99...Int64(count)).reversed()))
    }

    @Test(.timeLimit(.minutes(1))) func textWithoutSpacesAndPartsOfIdentifiersAreFound() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let library = try await makeLibrary(in: directory)
        try await record(1, in: library, minutes: 0, lines: ["天鹅座分子云复合体是银河系中的巨大分子云"])
        try await record(2, in: library, minutes: 10, lines: ["東京タワーの近くに住んでいます"])
        try await record(3, in: library, minutes: 20, lines: ["한국어 형태소 분석기", "document.getElementById(name)"])
        try await record(4, in: library, minutes: 30, lines: ["The HTTPServer listens on utf8Port", "Swift言語のガイド"])
        try await record(5, in: library, minutes: 40, lines: ["set bom_sniffing and raw-output0"])
        try await record(6, in: library, minutes: 50, lines: ["set bom-sniffing and raw_output0"])

        // Chinese, Japanese and Korean have no spaces between words: a part of a line is found.
        #expect(try await found("分子云", in: library) == [1])
        #expect(try await found("银河系", in: library) == [1])
        #expect(try await found("タワー", in: library) == [2])
        #expect(try await found("形态", in: library).isEmpty)
        #expect(try await found("분석", in: library) == [3])
        // The character being typed stands for the pairs it begins, and a change of script separates words.
        #expect(try await found("東", in: library) == [2])
        #expect(try await found("swift", in: library) == [4])
        #expect(try await found("言語", in: library) == [4])
        // A part of an identifier is found, and the whole of it.
        #expect(try await found("ElementById", in: library) == [3])
        #expect(try await found("getelementbyid", in: library) == [3])
        #expect(try await found("server", in: library) == [4])
        #expect(try await found("utf8port", in: library) == [4])
        #expect(try await found("port", in: library) == [4])
        // A name joined by other characters is found whole, as typed, and by its parts.
        #expect(try await found("bom_sniffing", in: library) == [5, 6])
        #expect(try await found("bom-sniffing", in: library) == [6, 5])
        #expect(try await found("raw-output0", in: library) == [5, 6])
        #expect(try await found("sniffing", in: library).sorted() == [5, 6])
        // While a name is typed, its whole and its last part are what is being typed.
        #expect(try await found("getElem", in: library) == [3])
        #expect(try await found("bom_sni", in: library) == [5, 6])
        let typing = try await library.search(SearchQuery(text: "raw-outp"))
        #expect(typing.first?.matches.count == 1)

        // The line is marked where the frame holds the whole of the query.
        let marked = try await library.search(SearchQuery(text: "分子云"))
        #expect(marked.first?.matches.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func theIndexFollowsNewTextDeletionsAndItsOwnLoss() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        do {
            let library = try await makeLibrary(in: directory)
            try await record(1, in: library, minutes: 0, lines: ["ancient amphora"])
            #expect(try await found("amphora", in: library) == [1])
            // Text stored after a search is found by the next one.
            try await record(2, in: library, minutes: 10, lines: ["modern lighthouse"])
            #expect(try await found("lighthouse", in: library) == [2])
            try await library.close()
        }
        // Text stored and never indexed, as after a crash, is found once the library is open again.
        do {
            let library = try await makeLibrary(in: directory)
            try await record(3, in: library, minutes: 20, lines: ["quiet estuary"])
            try await library.close()
        }
        do {
            let library = try await makeLibrary(in: directory)
            #expect(try await found("estuary", in: library) == [3])
            #expect(try await found("amphora", in: library) == [1])
            try await library.close()
        }
        // A lost index, and one that cannot be read, are made again from the entries.
        try FileManager.default.removeItem(at: location.wordIndexDirectory)
        do {
            let library = try await makeLibrary(in: directory)
            #expect(try await found("lighthouse", in: library) == [2])
            try await library.close()
        }
        for file in try FileManager.default.contentsOfDirectory(at: location.wordIndexDirectory, includingPropertiesForKeys: nil) {
            try Data("damaged".utf8).write(to: file)
        }
        let library = try await makeLibrary(in: directory)
        #expect(try await found("lighthouse", in: library) == [2])
        #expect(try await found("amphora", in: library) == [1])

        // Deleted text is no longer found, and does not take the place of text that is there.
        try await library.deleteAll().requireComplete()
        #expect(try await found("lighthouse", in: library).isEmpty)
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 2, frameCount: 100, byteCount: 0)
        try await library.insert(frontWindow(
            id: 9, bundleID: "a", appName: "a", windowTitle: nil, url: nil, displayID: 1, startDate: start, endDate: start
        ))
        try await library.insert(FrameRecord(id: 9, date: start, chunkID: 2, chunkIndex: 0, windowSpanID: 9))
        try await library.setReading(
            FrameContent(lines: [FrameContent.Line(text: "new lighthouse", box: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.02))])
                .partitioned(byFrontWindow: nil).reading,
            forFrame: 9
        )
        #expect(try await found("lighthouse", in: library) == [9])
    }

    @Test(.timeLimit(.minutes(1))) func aLongAdditionDoesNotHoldSearchesAndEndsComplete() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        do {
            let library = try await makeLibrary(in: directory)
            for id in 1...Int64(2_500) {
                try await record(id, in: library, minutes: Double(id), lines: ["passage number \(id)", id == 2_500 ? "last gazebo" : "filler"])
            }
            try await library.close()
        }
        // No search was made, so the index holds none of the entries yet.
        let library = try await makeLibrary(in: directory)
        let build = Task { try await library.indexWords() }
        // Searches asked while the index is made are answered, with or without all entries.
        var sawProgress = false
        while await library.wordIndexProgress() != nil || !sawProgress {
            if let progress = await library.wordIndexProgress() {
                sawProgress = true
                #expect(progress.addedCount <= progress.totalCount)
                _ = try await found("gazebo", in: library)
            } else if build.isCancelled { break }
            await Task.yield()
            if sawProgress == false, await isFinished(build) { break }
        }
        try await build.value
        #expect(await library.wordIndexProgress() == nil)
        #expect(try await found("gazebo", in: library) == [2_500])
    }

    private func isFinished(_ task: Task<Void, any Error>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { _ = await task.result; return true }
            group.addTask { await Task.yield(); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}
