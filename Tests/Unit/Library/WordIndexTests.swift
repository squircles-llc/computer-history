import CWordIndex
import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import App

extension LibraryLocation {
    /// Whether the dictionaries in the files of the index of words hold a word, or the
    /// beginning of it that the index keeps for a word being typed. A search does not tell,
    /// and the files do not hold the word as plain text. Throws when a file goes while the
    /// folder is read, as at the end of a merge.
    func wordIndexFilesHold(_ word: String, withPrefix: Bool = true) throws -> Bool {
        struct NotRead: Error {}
        let path = wordIndexDirectory.path(percentEncoded: false)
        return try (withPrefix ? [word, String(word.prefix(5))] : [word]).contains { term in
            let answer = word_index_files_hold(path, Array(term.utf8), term.utf8.count)
            guard answer >= 0 else { throw NotRead() }
            return answer == 1
        }
    }

    /// Gives every part of the index of words a date. A deletion of old recordings writes only
    /// parts again that are at least seven days old.
    func setWordIndexAge(days: Double) throws {
        let files = try FileManager.default.contentsOfDirectory(at: wordIndexDirectory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "term" {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86_400)], ofItemAtPath: file.path)
        }
    }
}

/// The index of the entries' words: what it finds, and how it follows the library.
@Suite(.temporaryFolder)
struct WordIndexTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLibrary(in directory: URL) async throws -> Library {
        let library = try Library(location: LibraryLocation(directory: directory))
        if try await library.frame(id: 1) == nil, try library.unsealedChunks().isEmpty, try await library.identifierSeeds().chunk == 0 {
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
            try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        }
        return library
    }

    /// Records one frame whose recognized text is `lines`, `minutes` after the start.
    private func record(
        _ id: Int64, in library: Library, minutes: Double, lines: [String], width: CGFloat? = nil, chunk: Int64 = 1, app: String = "a", title: String? = nil
    ) async throws {
        let date = start.addingTimeInterval(minutes * 60)
        try await library.insert(frontWindow(
            id: id, bundleID: app, appName: app, windowTitle: title, url: nil, displayID: 1, startDate: date, endDate: date
        ))
        try await library.insert(FrameRecord(id: id, date: date, chunkID: chunk, chunkIndex: Int(id), windowSpanID: id))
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
        var opening = WordIndexOpening.failed
        let path = library.location.wordIndexDirectory.path(percentEncoded: false)
        let opened = word_index_open(path, &opening)
        let index = try #require(opened)
        defer { word_index_close(index) }
        #expect(word_index_count(index) == 0)
    }

    /// Records an old movie whose text holds "zyzzyva" and a newer one, and brings the index
    /// up to date, so that the entries of both are in one segment.
    private func recordOldAndNew(in library: Library) async throws {
        try await record(1, in: library, minutes: 1, lines: ["zyzzyva harbor"])
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(600)))
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 0)
        try await record(2, in: library, minutes: 10, lines: ["quokka harbor"], chunk: 2)
        #expect(try await found("zyzzyva", in: library) == [1])
        #expect(try library.location.wordIndexFilesHold("zyzzyva") && library.location.wordIndexFilesHold("quokka"))
        try library.location.setWordIndexAge(days: 8)
    }

    /// A deletion of old recordings takes a few entries from a large part of the index each
    /// day, so a part is written again only when it is seven days old, or when its date is
    /// still to come. No search finds the deleted words meanwhile. The recordings of an app
    /// leave a young part too.
    @Test(.timeLimit(.minutes(1)), arguments: [(6.9, false, true), (7.1, false, false), (-1, false, false), (0, true, false)])
    func anOldPartIsWrittenAgain(days: Double, ofApp: Bool, keepsWords: Bool) async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)"))
        let library = try await makeLibrary(in: location.directory)
        try await record(1, in: library, minutes: 1, lines: ["zyzzyva harbor"], app: "excluded")
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(600)))
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 0)
        try await record(2, in: library, minutes: 10, lines: ["quokka harbor"], chunk: 2)
        try await library.indexWords()
        try location.setWordIndexAge(days: days)
        if ofApp {
            try await library.deleteRecordings(ofApps: ["excluded"]).requireComplete()
        } else {
            try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
        }
        #expect(try location.wordIndexFilesHold("zyzzyva") == keepsWords)
        #expect(try await found("zyzzyva", in: library).isEmpty)
        #expect(try await found("harbor", in: library) == [2])
        try await library.close()
        // The look at opening has the same rule.
        if keepsWords {
            let young = try Library(location: location)
            try await young.indexWords()
            try await young.close()
            #expect(try location.wordIndexFilesHold("zyzzyva"))
            try location.setWordIndexAge(days: 7.1)
            let old = try Library(location: location)
            try await old.indexWords()
            try await wait(until: "the files are without the deleted words") { (try? !location.wordIndexFilesHold("zyzzyva")) == true }
            #expect(try await found("zyzzyva", in: old).isEmpty)
            #expect(try await found("harbor", in: old) == [2])
            try await old.close()
        }
    }

    /// An entry that is removed stays in the files, marked, until its segment is written
    /// again. Searches before and during the deletion have the old files open, and those
    /// go too.
    @Test(.timeLimit(.minutes(1))) func theWordsOfDeletedRecordingsLeaveTheFiles() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let library = try await makeLibrary(in: directory)
        try await recordOldAndNew(in: library)
        let isDeleted = Atomic(false)
        async let answers = {
            var answers: Set<[Int64]> = []
            repeat { answers.insert(try await found("quokka", in: library)) } while !isDeleted.load(ordering: .relaxed)
            return answers
        }()
        let deletion = await library.purge(before: start.addingTimeInterval(300))
        isDeleted.store(true, ordering: .relaxed)
        #expect(try await answers == [[2]])
        try deletion.requireComplete()
        #expect(try !library.location.wordIndexFilesHold("zyzzyva"))
        #expect(try library.location.wordIndexFilesHold("quokka") && library.location.wordIndexFilesHold("harbor"))
        // Nothing of a replaced segment is left: the one segment has one dictionary.
        let dictionaries = try segmentFiles(in: library.location).filter { $0.pathExtension == "term" }
        #expect(dictionaries.count == 1)
        #expect(try await found("harbor", in: library) == [2])
        try await library.close()
    }

    /// A first deletion after the period for keeping recordings was made shorter removes very
    /// many entries in one call. The engine gets them in batches, and each of them goes with
    /// its words, and no other, also once the index is written again and opened again.
    @Test(.timeLimit(.minutes(1))) func everyEntryOfALargeRemovalGoes() async throws {
        let location = makeLocation()
        let path = location.wordIndexDirectory.path(percentEncoded: false)
        let count: UInt64 = 110_000
        let kept = (1...count).filter { $0.isMultiple(of: 10_000) }
        // Words from every batch, and those at the ends of the batches.
        let asked = Set([1, 49_999, 50_001, 50_005, 50_006, 99_999, 100_001, 100_011, count - 1] + stride(from: 777, to: count, by: 1_009)).subtracting(kept)
        let checkWords: @Sendable () throws -> Void = {
            let held = try asked.union(kept).filter { try location.wordIndexFilesHold("harbor\($0)", withPrefix: false) }
            #expect(held == Set(kept))
        }
        try await Self.thread.run {
            var opening = WordIndexOpening.failed
            let index = try #require(word_index_open(path, &opening))
            defer { word_index_close(index) }
            for identifier in 1...count {
                let text = Array("harbor harbor\(identifier)".utf8)
                try #require(word_index_add(index, identifier, text, text.count, [], 0) == 0)
            }
            #expect(word_index_commit(index) == 0)
            let removed = (1...count).filter { !$0.isMultiple(of: 10_000) }
            #expect(word_index_remove(index, removed, removed.count) == 0 && word_index_commit(index) == 0)
            #expect(try Self.identifiers(in: index) == kept)
            while true {
                var merge: OpaquePointer?
                #expect(word_index_next_merge(index, .all, &merge) == 0)
                guard let merge else { break }
                #expect(word_index_finish_merge(merge) == .merged)
            }
            #expect(word_index_remove_replaced_files(index) == 0)
            #expect(try Self.identifiers(in: index) == kept)
            // Before the folder is opened again, which would tidy it.
            try checkWords()
        }
        #expect(try await identifiers(in: location) == kept)
        try checkWords()
    }

    /// The mark is written with a commit, kept through merges, and read as the index opens
    /// again; one set and not committed is lost with what was queued beside it.
    @Test(.timeLimit(.minutes(1))) func theMarkGoesWithTheCommitAndOutlivesMerges() async throws {
        let location = makeLocation()
        let path = location.wordIndexDirectory.path(percentEncoded: false)
        try await Self.thread.run {
            var opening = WordIndexOpening.failed
            let index = try #require(word_index_open(path, &opening))
            #expect(word_index_mark(index) == -1)
            for identifier in UInt64(1)...3 {
                let text = Array("harbor\(identifier)".utf8)
                try #require(word_index_add(index, identifier, text, text.count, [], 0) == 0)
                word_index_set_mark(index, Int64(identifier) * 10)
                #expect(word_index_commit(index) == 0)
            }
            while true {
                var merge: OpaquePointer?
                #expect(word_index_next_merge(index, .all, &merge) == 0)
                guard let merge else { break }
                #expect(word_index_finish_merge(merge) == .merged)
            }
            word_index_set_mark(index, 99)
            word_index_close(index)
        }
        try await Self.thread.run {
            var opening = WordIndexOpening.failed
            let index = try #require(word_index_open(path, &opening))
            defer { word_index_close(index) }
            #expect(word_index_mark(index) == 30)
        }
    }

    /// The engine refuses the end of a merge when a commit took one of its segments away.
    /// That is told apart from a failure, and the index is whole after it.
    @Test(.timeLimit(.minutes(1))) func aMergeOfARemovedSegmentIsObsolete() async throws {
        let location = makeLocation()
        let segmentCount = Atomic(0)
        let path = location.wordIndexDirectory.path(percentEncoded: false)
        try await Self.thread.run {
            var opening = WordIndexOpening.failed
            let index = try #require(word_index_open(path, &opening))
            defer { word_index_close(index) }
            // One segment of one entry, and seven that take far longer to merge than a commit takes.
            for segment in UInt64(0)..<8 {
                for number in 0..<(segment == 0 ? 1 : UInt64(6_000)) {
                    let text = Array((0..<20).map { "w\(segment)x\(number)y\($0)" }.joined(separator: " ").utf8)
                    try #require(word_index_add(index, segment * 10_000 + number, text, text.count, [], 0) == 0)
                }
                #expect(word_index_commit(index) == 0)
            }
            segmentCount.store(try self.segmentFiles(in: location).count { $0.pathExtension == "term" }, ordering: .relaxed)
            var merge: OpaquePointer?
            #expect(word_index_next_merge(index, .none, &merge) == 0)
            #expect(word_index_remove(index, [0], 1) == 0 && word_index_commit(index) == 0)
            #expect(word_index_finish_merge(try #require(merge)) == .obsolete)
            #expect(!word_index_is_damaged(index))
            #expect(word_index_remove_replaced_files(index) == 0)
            #expect(word_index_count(index) == 42_000)
        }
        // The output of the merge that was given up is gone, and so is the removed segment.
        #expect(try segmentFiles(in: location).count { $0.pathExtension == "term" } == segmentCount.load(ordering: .relaxed) - 1)
        #expect(try !location.wordIndexFilesHold("w0x0y7", withPrefix: false) && location.wordIndexFilesHold("w7x5999y19", withPrefix: false))
    }

    // MARK: Failures

    private func makeLocation() -> LibraryLocation {
        LibraryLocation(directory: TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)"))
    }

    /// A chunk and a frame of its own, `minutes` after the start, with a text of one passage
    /// for each line.
    private func recordMovie(_ id: Int64, in library: Library, minutes: Double, lines: [String]) async throws {
        try await library.insert(ChunkRecord(
            id: id, relativePath: "\(id).mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(minutes * 60)
        ))
        try await library.sealChunk(id: id, frameCount: 1, byteCount: 0)
        let date = start.addingTimeInterval(minutes * 60)
        try await library.insert(FrameRecord(id: id, date: date, chunkID: id, chunkIndex: 0, windowSpanID: nil))
        try await library.setReading(
            TextReading(source: .accessibility, passages: lines.map { .init(part: .frontWindow, text: $0) }), forFrame: id
        )
        try await library.commit()
    }

    /// What tells one making of the index's folder from the next: it is removed with the
    /// folder when the index is made again.
    private func making(of location: LibraryLocation) throws -> NSObject {
        try #require(try FileManager.default.attributesOfItem(atPath: location.wordIndexDirectory.path)[.systemFileNumber] as? NSNumber)
    }

    /// The identifiers in the index of a closed library, each as often as it is there.
    private func identifiers(in location: LibraryLocation) async throws -> [UInt64] {
        let path = location.wordIndexDirectory.path(percentEncoded: false)
        return try await Self.thread.run {
            var opening = WordIndexOpening.failed
            let index = try #require(word_index_open(path, &opening))
            defer { word_index_close(index) }
            return try Self.identifiers(in: index)
        }
    }

    private static func identifiers(in index: OpaquePointer) throws -> [UInt64] {
        var found = [UInt64](repeating: 0, count: Int(word_index_count(index)))
        try #require(word_index_identifiers(index, &found, found.count) == Int64(found.count))
        return found.sorted()
    }

    /// The engine is used from a thread at the class of its own threads, as by the app.
    private static let thread = EngineThread(name: "Word index of a test", qualityOfService: .default)

    /// Takes the text of the newest passage out of the database, so that the entries cannot
    /// all be read, and returns what puts it back.
    private func damageNewestText(of library: Library) throws -> () throws -> Void {
        let database = try SQLiteDatabase.beside(library)
        let (id, text) = try #require(try database.query("SELECT id, text FROM passageText ORDER BY id DESC LIMIT 1") { ($0.integer(0), $0.text(1)) }.first)
        try database.run("DELETE FROM passageText WHERE id = ?", id)
        return { try database.run("INSERT INTO passageText (id, text) VALUES (?, ?)", id, text) }
    }

    /// More entries than are read at a time, so that some are with the engine when reading fails.
    private static let manyLines = (0..<1_100).map { "line number\($0) zyzzyva" }

    /// Entries given to the engine before an update failed are not in the index after all
    /// recordings are deleted.
    @Test(.timeLimit(.minutes(1))) func aFailedUpdateLeavesNothingToBeAddedLater() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: .zero)
        try await library.indexWords()
        try await recordMovie(1, in: library, minutes: 1, lines: Self.manyLines)
        let repair = try damageNewestText(of: library)
        await #expect(throws: (any Error).self) { try await library.indexWords() }
        try repair()
        try await library.deleteAll().requireComplete()
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        try await library.close()
        #expect(try await identifiers(in: location).isEmpty)
    }

    /// Entries given to the engine before an update failed are in the index once after the
    /// next update.
    @Test(.timeLimit(.minutes(1))) func aFailedUpdateAddsNoEntryTwice() async throws {
        let location = makeLocation()
        let library = try Library(location: location, commitInterval: .zero)
        try await library.indexWords()
        try await recordMovie(1, in: library, minutes: 1, lines: Self.manyLines)
        let repair = try damageNewestText(of: library)
        await #expect(throws: (any Error).self) { try await library.indexWords() }
        try repair()
        try await library.indexWords()
        let database = try SQLiteDatabase.beside(library)
        let entries = try database.query("SELECT id FROM entry ORDER BY id") { UInt64($0.integer(0)) }
        try await library.close()
        #expect(entries.count == Self.manyLines.count)
        #expect(try await identifiers(in: location) == entries)
    }

    /// An entry that an index holds twice is in it once after it is compared with the library.
    @Test(.timeLimit(.minutes(1))) func anEntryFoundTwiceIsKeptOnce() async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva", "quokka"])
            try await library.indexWords()
            try await library.close()
        }
        let path = location.wordIndexDirectory.path(percentEncoded: false)
        try await Self.thread.run {
            var opening = WordIndexOpening.failed
            let index = try #require(word_index_open(path, &opening))
            defer { word_index_close(index) }
            let words = Array("zyzzyva".utf8)
            #expect(word_index_add(index, 1, words, words.count, [], 0) == 0 && word_index_commit(index) == 0)
        }
        #expect(try await identifiers(in: location) == [1, 1, 2])
        let library = try Library(location: location)
        #expect(try await found("zyzzyva", in: library) == [1])
        #expect(try await found("quokka", in: library) == [1])
        try await library.close()
        #expect(try await identifiers(in: location) == [1, 2])
    }

    /// The engine keeps a list of the files it made and removes only those on it. A replaced
    /// file goes without it too.
    @Test(.timeLimit(.minutes(1))) func aReplacedFileTheEngineDoesNotListGoes() async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
            try await recordMovie(2, in: library, minutes: 10, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        try FileManager.default.removeItem(at: location.wordIndexDirectory.appending(path: ".managed.json"))
        try location.setWordIndexAge(days: 8)
        // What is not the engine's is not touched.
        let other = location.wordIndexDirectory.appending(path: "0123456789abcdef0123456789abcdef.txt")
        try Data("other".utf8).write(to: other)
        let library = try Library(location: location)
        try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(try await found("quokka", in: library) == [2])
        try await library.close()
    }

    /// A file that the index does not name cannot be removed. The index answers, a deletion
    /// says that it could not finish, and the file goes once it can.
    @Test(.timeLimit(.minutes(1))) func aFileThatCannotGoDoesNotStopTheIndex() async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
            try await recordMovie(2, in: library, minutes: 10, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        try location.setWordIndexAge(days: 8)
        let file = try #require(try segmentFiles(in: location).first { $0.pathExtension == "term" })
        let stuck = location.wordIndexDirectory.appending(path: UUID().uuidString.replacing("-", with: "").lowercased() + ".term")
        try FileManager.default.copyItem(at: file, to: stuck)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: stuck.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path) }

        let library = try Library(location: location)
        #expect(try await found("quokka", in: library) == [2])
        let deletion = await library.purge(before: start.addingTimeInterval(300))
        #expect(deletion.problem == .searchIndexNotUpdated)
        #expect(try await found("zyzzyva", in: library).isEmpty)
        #expect(try await found("quokka", in: library) == [2])
        #expect(FileManager.default.fileExists(atPath: stuck.path))
        try await library.close()

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path)
        let reopened = try Library(location: location)
        #expect(try await found("quokka", in: reopened) == [2])
        #expect(!FileManager.default.fileExists(atPath: stuck.path))
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        try await reopened.close()
    }

    /// The app ends while a deletion is committed: the marks of the removed entries are in a
    /// file, and the index does not name it yet. The same deletion is made again after, also
    /// when that file cannot be removed and the engine would give its name again.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aDeletionInterruptedInItsCommitIsMadeAgain(staysInTheFolder: Bool) async throws {
        let location = makeLocation(), twin = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
            try await recordMovie(2, in: library, minutes: 10, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        // The same deletion in a copy of the library writes the file that the commit writes. The
        // copy's files are new, so no rewrite is due there: the engine runs a merge on its own once
        // it is started, and would remove the file of marks when the merge ends.
        try FileManager.default.copyItem(at: location.directory, to: twin.directory)
        try location.setWordIndexAge(days: 8)
        let stuck: URL
        do {
            let merged = Atomic(false)
            let library = try Library(location: twin, indexAfterDeletion: { library, _ in try await library.indexWords() }, duringWordIndexMerge: { _ in
                merged.store(true, ordering: .relaxed)
            })
            try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
            let hasMerged = merged.load(ordering: .relaxed)
            #expect(!hasMerged)
            let marks = try #require(try segmentFiles(in: twin).first { $0.pathExtension == "del" })
            let data = try Data(contentsOf: marks)
            stuck = location.wordIndexDirectory.appending(path: marks.lastPathComponent)
            try await library.close()
            try data.write(to: stuck)
        }
        try FileManager.default.setAttributes([.immutable: staysInTheFolder], ofItemAtPath: stuck.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path) }
        let making = try making(of: location)
        let library = try Library(location: location)
        let deletion = await library.purge(before: start.addingTimeInterval(300))
        #expect(deletion.problem == (staysInTheFolder ? .searchIndexNotUpdated : nil))
        #expect(FileManager.default.fileExists(atPath: stuck.path) == staysInTheFolder)
        #expect(try self.making(of: location) == making)
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        #expect(try await found("quokka", in: library) == [2])
        // A second deletion, while the file is still there.
        try await recordMovie(3, in: library, minutes: 20, lines: ["harbor"])
        try location.setWordIndexAge(days: 8)
        _ = await library.purge(before: start.addingTimeInterval(900))
        #expect(try await found("harbor", in: library) == [3])
        #expect(try !location.wordIndexFilesHold("quokka"))
        if staysInTheFolder { try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path) }
        try await library.purge(before: start.addingTimeInterval(900)).requireComplete()
        #expect(!FileManager.default.fileExists(atPath: stuck.path))
        try await library.close()
        #expect(try await identifiers(in: location) == [3])
    }

    /// On a volume that takes no account of letter case, a file of the index whose name is in
    /// other letters is still that file, and one that the index does not name still goes.
    @Test(.timeLimit(.minutes(1)), .enabled(if: namesIgnoreCase)) func namesInOtherLettersAreTheSameFiles() async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
            try await recordMovie(2, in: library, minutes: 10, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        try location.setWordIndexAge(days: 8)
        let folder = location.wordIndexDirectory
        let file = try #require(try segmentFiles(in: location).first { $0.pathExtension == "term" })
        let other = folder.appending(path: UUID().uuidString.replacing("-", with: "") + ".TERM")
        try FileManager.default.copyItem(at: file, to: other)
        let parts = file.lastPathComponent.split(separator: ".")
        #expect(rename(file.path, folder.appending(path: parts[0].uppercased() + "." + parts[1]).path) == 0)
        let making = try making(of: location)
        let library = try Library(location: location)
        try await library.indexWords()
        #expect(try self.making(of: location) == making)
        #expect(FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: other.path))
        #expect(try await found("quokka", in: library) == [2])
        #expect(try self.making(of: location) == making)
        try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        try await library.close()
    }

    private static let namesIgnoreCase = (try? FileManager.default.temporaryDirectory
        .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == false

    /// The engine's identifiers have one bit more than the library's. One that no entry can
    /// have is damage, and the index is made again.
    @Test(.timeLimit(.minutes(1)), arguments: [UInt64(Int64.max) + 1, .max])
    func anIdentifierNoEntryCanHaveIsDamage(_ identifier: UInt64) async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        let path = location.wordIndexDirectory.path(percentEncoded: false)
        try await Self.thread.run {
            var opening = WordIndexOpening.failed
            let index = try #require(word_index_open(path, &opening))
            defer { word_index_close(index) }
            let words = Array("quokka".utf8)
            #expect(word_index_add(index, identifier, words, words.count, [], 0) == 0 && word_index_commit(index) == 0)
        }
        let making = try making(of: location)
        let library = try Library(location: location)
        // The search that finds the damage may fail.
        _ = try? await found("quokka", in: library)
        #expect(try await found("quokka", in: library) == [1])
        #expect(try self.making(of: location) != making)
        try await library.close()
        #expect(try await identifiers(in: location) == [1])
    }

    /// A deletion can take away a whole segment while it is merged with others by size.
    @Test(.timeLimit(.minutes(1))) func aMergeWhoseSegmentWasDeletedLeavesTheIndex() async throws {
        let location = makeLocation()
        let (merges, merge) = AsyncStream.makeStream(of: Void.self)
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let library = try Library(location: location, indexAfterDeletion: { library, _ in try await library.indexWords() }, duringWordIndexMerge: { _ in
            merge.yield()
            for await _ in ends { break }
        })
        // Eight segments, which the engine's policy merges. The merge of all these words takes
        // longer than the deletion of the first.
        try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
        try await library.indexWords()
        for id in Int64(2)...8 {
            try await recordMovie(id, in: library, minutes: Double(id) * 10, lines: ["quokka"] + (0..<20).map { line in
                (0..<4_000).map { "w\(id)x\(line)y\($0)" }.joined(separator: " ")
            })
            try await library.indexWords()
        }
        for await _ in merges { break }
        let making = try making(of: location)
        try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
        end.finish()
        merge.finish()
        try await library.removeDeletedWords(rewriting: .all)
        #expect(try await Set(found("quokka", in: library)) == Set(2...8))
        #expect(try self.making(of: location) == making)
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        try await library.close()
    }

    /// While the engine merges, a search and a recording are done. The merge is held as it
    /// begins to write until they are, so that they surely go on beside its work.
    @Test(.timeLimit(.minutes(1))) func searchingAndRecordingGoOnWhileTheEngineMerges() async throws {
        let location = makeLocation()
        let (merges, merge) = AsyncStream.makeStream(of: Bool.self)
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let library = try Library(location: location, duringWordIndexMerge: { isHeld in
            merge.yield(isHeld)
            for await _ in ends { break }
        })
        try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
        try await recordLongText(2, in: library, minutes: 10)
        try await library.indexWords()
        try location.setWordIndexAge(days: 8)
        let isDeleted = Atomic(false)
        async let deletion = {
            let deletion = await library.purge(before: start.addingTimeInterval(300))
            isDeleted.store(true, ordering: .sequentiallyConsistent)
            return deletion
        }()
        var isHeld = false
        for await held in merges {
            isHeld = held
            break
        }
        #expect(isHeld)
        #expect(try await found("quokka", in: library) == [2])
        #expect(try await found("zyzzyva", in: library).isEmpty)
        try await recordMovie(3, in: library, minutes: 20, lines: ["numbat"])
        #expect(try await found("numbat", in: library) == [3])
        let wasDeleted = isDeleted.load(ordering: .sequentiallyConsistent)
        #expect(!wasDeleted)
        end.finish()
        merge.finish()
        try await deletion.requireComplete()
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        #expect(try await found("numbat", in: library) == [3])
        let entries = try SQLiteDatabase.beside(library).query("SELECT id FROM entry ORDER BY id") { UInt64($0.integer(0)) }
        try await library.close()
        #expect(try await identifiers(in: location) == entries)
    }

    /// The folder is free only when no merge writes in it any more.
    @Test(.timeLimit(.minutes(1))) func closingWaitsForTheMerge() async throws {
        let location = makeLocation()
        let (merges, merge) = AsyncStream.makeStream(of: Void.self)
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let library = try Library(location: location, duringWordIndexMerge: { _ in
            merge.yield()
            for await _ in ends { break }
        })
        try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
        try await recordMovie(2, in: library, minutes: 10, lines: ["quokka"])
        try await library.indexWords()
        try location.setWordIndexAge(days: 8)
        async let deletion = library.purge(before: start.addingTimeInterval(300))
        for await _ in merges { break }
        let isClosed = Atomic(false)
        async let closing: Void = {
            try await library.close()
            isClosed.store(true, ordering: .sequentiallyConsistent)
        }()
        // Long enough for a closing that does not wait to be done.
        try await Task.sleep(for: .milliseconds(300))
        let wasClosed = isClosed.load(ordering: .sequentiallyConsistent)
        #expect(!wasClosed)
        end.finish()
        merge.finish()
        try await closing
        #expect(await !deletion.isComplete)
        let again = try Library(location: location)
        try await again.purge(before: start.addingTimeInterval(300)).requireComplete()
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        try await again.close()
        #expect(try await identifiers(in: location) == [2])
    }

    /// An index that cannot be read now is not damaged, and is not made again.
    @Test(.timeLimit(.minutes(1))) func aFolderThatCannotBeReadIsKept() async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        let making = try making(of: location)
        let meta = location.wordIndexDirectory.appending(path: "meta.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: meta)
        let library = try Library(location: location)
        await #expect(throws: (any Error).self) { try await library.indexWords() }
        #expect(try self.making(of: location) == making)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: meta)
        #expect(try await found("quokka", in: library) == [1])
        #expect(try self.making(of: location) == making)
        try await library.close()
    }

    /// A rewrite that fails for want of a place to write leaves the index as it is, says that
    /// the deletion is not complete, and is done by the next deletion.
    @Test(.timeLimit(.minutes(1))) func aRewriteThatFailsKeepsTheIndex() async throws {
        let location = makeLocation()
        let folder = location.wordIndexDirectory.path
        let isFull = Atomic(true)
        let library = try Library(location: location, indexAfterDeletion: { library, _ in
            try await library.indexWords()
            if isFull.load(ordering: .relaxed) { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder) }
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
            try await library.removeDeletedWords(rewriting: .all)
        })
        try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
        try await recordMovie(2, in: library, minutes: 10, lines: ["quokka"])
        // Opened and looked at once, so that the deletion's own rewrite is the first.
        try await library.indexWords()
        let making = try making(of: location)
        let deletion = await library.purge(before: start.addingTimeInterval(300))
        #expect(deletion.problem == .searchIndexNotUpdated)
        #expect(try await found("quokka", in: library) == [2])
        #expect(try self.making(of: location) == making)
        isFull.store(false, ordering: .relaxed)
        try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        #expect(try self.making(of: location) == making)
        try await library.close()
        #expect(try await identifiers(in: location) == [2])
    }

    /// The engine opens a segment without its file of positions, and then no search can read
    /// its words. The index is made again.
    @Test(.timeLimit(.minutes(1)), arguments: ["idx", "pos", "term", "store", "fast", "fieldnorm"])
    func aSegmentWithoutOneOfItsFilesIsMadeAgain(_ part: String) async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        try FileManager.default.removeItem(at: try #require(try segmentFiles(in: location).first { $0.pathExtension == part }))
        let library = try Library(location: location)
        // The search that finds the damage may fail.
        _ = try? await found("quokka", in: library)
        #expect(try await found("quokka", in: library) == [1])
        try await library.close()
        #expect(try await identifiers(in: location) == [1])
    }

    /// A merge can fail in its last step, when the segments are exchanged in memory and the
    /// file that names them cannot be written. The next deletion starts from the files.
    @Test(.timeLimit(.minutes(1))) func aRewriteThatFailsInItsLastStepIsMadeAgain() async throws {
        let location = makeLocation()
        let meta = location.wordIndexDirectory.appending(path: "meta.json").path
        let isFull = Atomic(true)
        let library = try Library(location: location, indexAfterDeletion: { library, _ in
            try await library.indexWords()
            // Other files can be written, and this one cannot be replaced.
            if isFull.load(ordering: .relaxed) { try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: meta) }
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: meta) }
            try await library.removeDeletedWords(rewriting: .all)
        })
        try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
        try await recordMovie(2, in: library, minutes: 10, lines: ["quokka"])
        try await library.indexWords()
        let making = try making(of: location)
        #expect(await !library.purge(before: start.addingTimeInterval(300)).isComplete)
        #expect(try location.wordIndexFilesHold("zyzzyva"))
        isFull.store(false, ordering: .relaxed)
        // Nothing was recorded since.
        try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
        #expect(try !location.wordIndexFilesHold("zyzzyva"))
        #expect(try self.making(of: location) == making)
        #expect(try await found("quokka", in: library) == [2])
        try await library.close()
    }

    /// A search finds the index damaged while the last entries of an update are committed.
    /// What the update says of the index is not said of the next one.
    @Test(.timeLimit(.minutes(1))) func anIndexGivenUpDuringAnUpdateIsMadeAgainWhole() async throws {
        let location = makeLocation()
        do {
            let library = try Library(location: location)
            try await recordMovie(1, in: library, minutes: 1, lines: ["quokka"])
            try await library.indexWords()
            try await library.close()
        }
        try FileManager.default.removeItem(at: try #require(try segmentFiles(in: location).first { $0.pathExtension == "pos" }))
        let library = try Library(location: location)
        try await library.indexWords()
        try await recordMovie(2, in: library, minutes: 10, lines: Self.manyLines)
        let update = Task { try await library.indexWords() }
        try await wait(until: "entries are added") { await library.wordIndexProgress() != nil }
        _ = try? await found("quokka", in: library)
        _ = await update.result
        #expect(try await found("quokka", in: library) == [1])
        try await library.close()
        #expect(try await identifiers(in: location).count == 1 + Self.manyLines.count)
    }

    /// Records "quokka" and very many words, so that writing the part of the index that holds
    /// them again takes the engine far longer than a search.
    private func recordLongText(_ id: Int64, in library: Library, minutes: Double) async throws {
        try await recordMovie(id, in: library, minutes: minutes, lines: ["quokka"] + (0..<60).map { line in
            (0..<4_000).map { "w\(line)y\($0)" }.joined(separator: " ")
        })
    }

    /// The library is closed when a merge was asked for and has not started.
    @Test(.timeLimit(.minutes(1))) func closingWaitsForAMergeThatIsAboutToStart() async throws {
        let location = makeLocation()
        let library = try Library(location: location, indexAfterDeletion: { library, _ in try await library.indexWords() })
        try await recordMovie(1, in: library, minutes: 1, lines: ["zyzzyva"])
        try await recordLongText(2, in: library, minutes: 10)
        try await library.indexWords()
        try await library.purge(before: start.addingTimeInterval(300)).requireComplete()
        let held = DispatchSemaphore(value: 0)
        WordIndex.engineThread.submit { held.wait() }
        let words = Task { try await library.removeDeletedWords(rewriting: .all) }
        // Time for the merge to be asked for, and then for the closing to begin.
        try await Task.sleep(for: .milliseconds(200))
        async let closing: Void = library.close()
        try await Task.sleep(for: .milliseconds(200))
        held.signal()
        try await closing
        func files() throws -> [String] { try segmentFiles(in: location).map(\.lastPathComponent).sorted() }
        let left = try files()
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(try files() == left)
        _ = await words.result
    }

    private func segmentFiles(in location: LibraryLocation) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: location.wordIndexDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.prefix { $0 != "." }.count == 32 }
    }

    /// How far a deletion came in the index before the app ended.
    enum Stop: CaseIterable {
        /// The index still holds the deleted entries.
        case beforeTheIndex
        /// The deleted entries are marked as removed, and their words are in the files.
        case beforeTheRewrite
        /// As before the rewrite, and a segment that the index does not name is in the folder.
        case amongTheFiles
    }

    /// What a deletion left in the files when the app ended goes once the index is opened
    /// again, as a launch does, without another deletion.
    @Test(.timeLimit(.minutes(1)), arguments: Stop.allCases) func theWordsLeaveTheFilesAfterTheAppEndedInADeletion(_ stop: Stop) async throws {
        struct Stopped: Error {}
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)"))
        do {
            let library = try Library(location: location, indexAfterDeletion: { library, _ in
                if stop != .beforeTheIndex { try await library.indexWords() }
                throw Stopped()
            })
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
            try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
            try await recordOldAndNew(in: library)
            let deletion = await library.purge(before: start.addingTimeInterval(300))
            #expect(deletion.problem == .searchIndexNotUpdated)
            try await library.close()
        }
        #expect(try location.wordIndexFilesHold("zyzzyva"))
        var leftOver: [URL] = []
        if stop == .amongTheFiles {
            let unnamed = UUID().uuidString.replacing("-", with: "").lowercased()
            for file in try segmentFiles(in: location) {
                let copy = location.wordIndexDirectory.appending(path: unnamed + file.lastPathComponent.dropFirst(unnamed.count))
                try FileManager.default.copyItem(at: file, to: copy)
                leftOver.append(copy)
            }
            #expect(!leftOver.isEmpty)
        }

        let library = try Library(location: location)
        try await library.indexWords()
        try await wait(until: "the files are without the deleted words") { (try? !location.wordIndexFilesHold("zyzzyva")) == true }
        #expect(!leftOver.contains { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) })
        #expect(try await found("harbor", in: library) == [2])
        #expect(try location.wordIndexFilesHold("quokka"))
        try await library.close()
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

    /// A word is the same word however Unicode writes it: with its accents as characters of
    /// their own, with any apostrophe, with digits of any script, and in Arabic, Persian and
    /// Urdu with or without the forms and marks that a search does not tell apart.
    @Test(.timeLimit(.minutes(1))) func aWordIsFoundHoweverItsCharactersAreWritten() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "Words"))
        try await record(1, in: library, minutes: 0, lines: ["Cafe\u{0301} Menu.pdf"])
        try await record(2, in: library, minutes: 10, lines: ["свіже мʼясо на ринку"])
        try await record(3, in: library, minutes: 20, lines: ["l'homme qui rit", "don't panic"])
        try await record(4, in: library, minutes: 30, lines: ["كتب أحمد مُحَمَّد في المدرسة", "معك مجالا واسعا"])
        try await record(5, in: library, minutes: 40, lines: ["یہ کتاب ہے", "سال ۲۰۲۶"])
        try await record(6, in: library, minutes: 50, lines: ["नमस्ते दुनिया", "ﬁnal ｒｅｐｏｒｔ"])

        // Accents typed as characters of their own, or composed, or left off.
        #expect(try await found("café", in: library) == [1])
        #expect(try await found("cafe\u{0301}", in: library) == [1])
        #expect(try await found("cafe menu", in: library) == [1])
        // Ukrainian writes the apostrophe as a letter; the one typed is the same.
        #expect(try await found("м'ясо", in: library) == [2])
        #expect(try await found("мʼясо", in: library) == [2])
        #expect(try await found("м’ясо", in: library) == [2])
        // French and English words with an apostrophe are found as before: whole, and by their parts.
        #expect(try await found("l'homme", in: library) == [3])
        #expect(try await found("l’homme", in: library) == [3])
        #expect(try await found("homme", in: library) == [3])
        #expect(try await found("don't", in: library) == [3])
        #expect(try await found("don’t", in: library) == [3])
        // Arabic with or without hamza and short vowels; Persian and Urdu letters as Arabic ones.
        #expect(try await found("احمد", in: library) == [4])
        #expect(try await found("محمد", in: library) == [4])
        #expect(try await found("المدرسه", in: library) == [4])
        // Vowel marks typed in the search, and not in the text, are left out too.
        #expect(try await found("مَعَك", in: library) == [4])
        #expect(try await found("مجالًا", in: library) == [4])
        #expect(try await found("كتاب", in: library) == [5])
        #expect(try await found("يه", in: library) == [5])
        // Digits of every script are the same digits.
        #expect(try await found("2026", in: library) == [5])
        // A mark stays inside its word: the Devanagari word is one word, not two.
        #expect(try await found("नमस्ते", in: library) == [6])
        #expect(try await found("ते", in: library).isEmpty)
        // Ligatures and full-width letters are the plain letters.
        #expect(try await found("final report", in: library) == [6])
    }

    /// The words need not occur together. A long prefix must match beyond
    /// the five characters stored for scoring, and only in the last position.
    @Test(.timeLimit(.minutes(1))) func heldWordsKeepTheirSpellingWithoutAskingTheChecker() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "HeldWords"))
        try await record(1, in: library, minutes: 0, lines: ["Café raw-output"], app: "editor")
        try await record(2, in: library, minutes: 10, lines: ["Lighthouse keeper"], app: "notes")
        let silent = SearchSpelling { word in
            Issue.record("Asked about a word when all are held: \(word)")
            return nil
        }
        for text in ["CAFE raw_output", "café light", "cafe lighthou", "LIGHTHOUSE"] {
            let typed = SearchQuery(text: text, bundleIDs: ["editor"])
            let query = try await library.queryForSearch(typed, spelling: silent, asTyped: false, withPictures: false)
            #expect(query == typed)
        }
        let spelling = SearchSpelling { word in
            switch word {
            case "lighthou": .init(correction: "lighthouse")
            case "lightxyz": .init(correction: "lightning", guesses: ["lightship", "lighthou", "keeper"])
            default: nil
            }
        }
        for (text, expected) in [("lighthou keeper", "lighthouse keeper"), ("cafe lightxyz", "cafe lighthou"), ("lightxyz missing", "lightxyz missing")] {
            let query = try await library.queryForSearch(SearchQuery(text: text), spelling: spelling, asTyped: false, withPictures: false)
            #expect(query.text == expected)
        }
    }

    /// A hidden name cannot keep a misspelling. The same word in the passage
    /// or in another app's name still counts, also outside the search's period.
    @Test(.timeLimit(.minutes(1))) func aSharedDocumentKeepsItsPermittedWords() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "SharedDocument"))
        try await record(1, in: library, minutes: 0, lines: ["secret"], app: "Vault", title: "Budget")
        try await record(2, in: library, minutes: 10, lines: ["rent"], app: "Editor", title: "Budget")
        #expect(try await library.search(SearchQuery(text: "vault"), hiding: ["vault"]).isEmpty)
        let spelling = SearchSpelling { word in
            switch word {
            case "vault": .init(correction: "rent")
            case "vualt": .init(correction: "vault")
            case "keper": .init(correction: "keeper")
            default: nil
            }
        }
        func corrected(_ text: String) async throws -> String {
            let query = SearchQuery(text: text, period: DateInterval(start: start, duration: 1))
            return try await Library.$hiddenApps.withValue(ExcludedApps(["vault"])) {
                try await library.queryForSearch(query, spelling: spelling, asTyped: false, withPictures: false).text
            }
        }
        #expect(try await corrected("vault budget") == "rent budget")
        #expect(try await corrected("vualt") == "vualt")
        try await record(3, in: library, minutes: 20, lines: ["vault key"], app: "Editor", title: "Budget")
        #expect(try await corrected("vault budget") == "vault budget")
        #expect(try await corrected("vualt") == "vault")
        #expect(try await library.search(SearchQuery(text: "vault"), hiding: ["vault"]).compactMap(\.frame?.id) == [3])
        try await record(4, in: library, minutes: 30, lines: ["savings"], app: "Vault Keeper", title: "Budget")
        #expect(try await corrected("keper") == "keeper")
        #expect(try await library.search(SearchQuery(text: "vault rent"), hiding: ["vault"]).compactMap(\.frame?.id) == [2])
    }

    /// The last excluded window can go while another app still shows the document.
    @Test(.timeLimit(.minutes(1))) func aDeletedWindowLeavesNoNameForAnAgent() async throws {
        let directory = TemporaryFolder.current.appending(path: "DeletedWindow")
        let library = try await makeLibrary(in: directory)
        try await record(1, in: library, minutes: 0, lines: ["rent"], app: "Editor", title: "Budget")
        try await library.insert(frontWindow(
            id: 2, bundleID: "Vault", appName: "Vault", windowTitle: "Budget", url: nil, displayID: 1,
            startDate: start + 10, endDate: start + 20
        ))
        #expect(try await found("vault", in: library).contains(1))
        try await library.deleteRecordings(ofApps: ["vault"]).requireComplete()
        try await library.close()
        let reopened = try Library(location: LibraryLocation(directory: directory))
        #expect(try await reopened.search(SearchQuery(text: "vault"), hiding: ["vault"]).isEmpty)
        #expect(try await reopened.search(SearchQuery(text: "rent"), hiding: ["vault"]).first?.frame?.id == 1)
        // Another app can have the same name.
        try await reopened.insert(frontWindow(
            id: 3, bundleID: "other", appName: "Vault", windowTitle: "Budget", url: nil, displayID: 1,
            startDate: start + 30, endDate: start + 40
        ))
        #expect(try await reopened.search(SearchQuery(text: "vault"), hiding: ["vault"]).contains { $0.frame?.id == 1 })
    }

    @Test(.timeLimit(.minutes(1))) func aCorrectionUsesTheFirstSpellingHeldAndSearchesItsWords() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "Correction"))
        try await record(1, in: library, minutes: 0, lines: ["Café", "lighthouse keeper"])
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start.addingTimeInterval(600)))
        try await library.sealChunk(id: 2, frameCount: 3, byteCount: 0)
        try await record(2, in: library, minutes: 10, lines: ["Lightship"], chunk: 2)
        let spelling = SearchSpelling { word in
            switch word {
            case "caffee": .init(correction: "cafe")
            case "liite": .init(correction: "lighthouse", guesses: ["lightship"])
            case "lyght": .init(correction: "light", guesses: ["lighthouse"])
            default: nil
            }
        }
        let typed = SearchQuery(text: "caffee liite")
        let corrected = try await library.queryForSearch(typed, spelling: spelling, asTyped: false, withPictures: false)
        #expect(corrected.text == "cafe lighthouse")
        let results = try await library.search(corrected)
        #expect(results.compactMap(\.frame?.id) == [1])
        #expect(results.first?.matches.count == 2)
        let original = try await library.queryForSearch(typed, spelling: spelling, asTyped: true, withPictures: false)
        #expect(original == typed)
        #expect(try await library.search(original).isEmpty)
        // Skipping correction leaves the index's own one-letter match in place.
        let oneEdit = try await library.queryForSearch(
            SearchQuery(text: "lighthose keeper"), spelling: SearchSpelling { _ in
                Issue.record("Checking spelling during a search as typed")
                return nil
            }, asTyped: true, withPictures: false
        )
        let edited = try await library.search(oneEdit)
        #expect(edited.first?.frame?.id == 1)
        #expect(edited.first?.matches.count == 1)
        let prefix = try await library.queryForSearch(SearchQuery(text: "lyght keeper"), spelling: spelling, asTyped: false, withPictures: false)
        #expect(prefix.text == "lighthouse keeper")

        // The old segment can still have the term in its dictionary after a deletion.
        try await library.purge(before: start.addingTimeInterval(60)).requireComplete()
        let after = try await library.queryForSearch(SearchQuery(text: "liite"), spelling: spelling, asTyped: false, withPictures: false)
        #expect(after.text == "lightship")
    }

    /// A word misread or mistyped by one letter is found when nothing holds the words as
    /// typed, and marked where it stands; numbers are never taken for others.
    @Test(.timeLimit(.minutes(1))) func aWordOneLetterAwayIsFoundWhenNothingElseIs() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "Forgiving"))
        try await record(1, in: library, minutes: 0, lines: ["the lighthouse keeper", "tea at four"])
        try await record(2, in: library, minutes: 10, lines: ["invoice 2025"])

        #expect(try await found("lighthose", in: library) == [1])
        #expect(try await found("lighthose kepeer", in: library) == [1])
        #expect(try await found("lightho", in: library) == [1])
        #expect(try await library.search(SearchQuery(text: "lighthose")).first?.matches.count == 1)
        #expect(try await found("2026", in: library).isEmpty)
        #expect(try await found("tae", in: library) == [1])

        // Once a moment holds the word as typed, only it is found.
        try await record(3, in: library, minutes: 20, lines: ["lighthose cafe"])
        #expect(try await found("lighthose", in: library) == [3])
    }

    /// The words of a text as the index splits them: each once, in lower case, folded to
    /// ASCII, and a name by its parts.
    @Test func aTextsWordsAreSplitAsTheIndexSplitsThem() {
        let words = Set(WordIndex.words(of: "Café cafe\nbom_sniffing, Zeppelin! zeppelin"))
        #expect(words.isSuperset(of: WordIndex.words(of: "cafe bom sniffing zeppelin")), "\(words)")
        #expect(WordIndex.words(of: "CAFÉ") == WordIndex.words(of: "cafe"))
        #expect(Set(WordIndex.words(of: "harbor")).isDisjoint(with: WordIndex.words(of: "harbour")))
        #expect(WordIndex.words(of: "zeppelin Zeppelin ZEPPELIN").count == 1)
        #expect(WordIndex.words(of: "").isEmpty)
    }

    /// Either word can be missing, even when another result holds that word exactly.
    /// Only lines for the missing word and the ordinary words are marked.
    @Test(.timeLimit(.minutes(1))) func oneEditedWordLeadsPartialMatchesWithinTheScope() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "OneEdit"))
        try await record(1, in: library, minutes: 0, lines: ["harbour", "keeper", "keener"])
        try await record(2, in: library, minutes: 10, lines: ["harbor", "keper"])
        try await record(3, in: library, minutes: 20, lines: ["keeper keeper keeper"])
        try await record(4, in: library, minutes: 30, lines: ["harbour keper"])
        let query = SearchQuery(text: "harbor keeper")
        let partial = try await library.search(query)
        #expect(Set(partial.prefix(2).compactMap(\.frame?.id)) == [1, 2])
        #expect(partial.last?.frame?.id == 3)
        #expect(partial.map { $0.matches.count } == [2, 2, 0])
        #expect(WordIndex.lines(holdingAnyOf: query.terms, among: ["harbour", "keeper", "keener"]) == [0, 1])

        // An ordinary prefix completes the whole query. The app filter removes
        // that match and brings the partial order back.
        try await record(5, in: library, minutes: 40, lines: ["harbor", "keepers", "harbour"], app: "b")
        let complete = try await library.search(query)
        #expect(complete.compactMap(\.frame?.id) == [5])
        #expect(complete.first?.matches.count == 2)
        let scoped = try await library.search(SearchQuery(text: query.text, bundleIDs: ["a"]))
        #expect(Set(scoped.prefix(2).compactMap(\.frame?.id)) == [1, 2])
        #expect(scoped.last?.frame?.id == 3)
        #expect(scoped.map { $0.matches.count } == [2, 2, 0])

        // A separate order can still find the edited entry by meaning.
        let entry = try #require(partial.first?.entryID)
        let merged = try await library.search(query, related: { @concurrent _, _ in [RelatedEntry(entryID: entry, score: 1)] })
        let related = try #require(merged.first { $0.entryID == entry })
        #expect(related.reasons == [.similarWording])
        #expect(related.matches.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anEditMustSupplyTheOnlyMissingWord() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "MissingWord"))
        try await record(1, in: library, minutes: 0, lines: ["voyage", "harbur", "keepers"])
        try await record(2, in: library, minutes: 10, lines: ["voyage harbor", "harbour"])
        try await record(3, in: library, minutes: 20, lines: ["voyage", "harbour", "keper"])
        let results = try await library.search(SearchQuery(text: "voyage harbor keep"))
        #expect(results.first?.frame?.id == 1)
        #expect(results.map { $0.matches.count } == [3, 0, 0])
    }

    /// The common word alone scores much higher in the short passage. Scoring
    /// the moments must preserve the promotion the index made before the cut.
    @Test(.timeLimit(.minutes(1))) func anEditLeadsEvenAStrongPartialMatch() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "EditScores"))
        try await record(1, in: library, minutes: 0, lines: ["lighthouse keeper " + String(repeating: "sea ", count: 100)])
        try await record(2, in: library, minutes: 10, lines: [String(repeating: "keeper ", count: 8)])
        for id in 3...Int64(12) {
            try await record(id, in: library, minutes: Double(id) * 10, lines: ["lighthouse \(id)"], width: 0.2)
        }
        #expect(try await found("keeper", in: library).first == 2)
        #expect(try await found("lighthose keeper", in: library) == [1, 2])
    }

    /// The title supplies the ordinary word. A spelling close to it in the
    /// picture must not be marked along with the edit of the other word.
    @Test(.timeLimit(.minutes(1))) func aWordInTheTitleSupportsAnEditOnScreen() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "Title"))
        try await record(1, in: library, minutes: 0, lines: ["harbour", "keper"], title: "Harbor")
        let result = try #require(try await library.search(SearchQuery(text: "harbor keeper")).first)
        #expect(result.matches.count == 1)
        let box = try #require(result.matches.first)
        #expect(abs(box.minY - 0.15) < 0.001)
    }

    /// The frames share their last passage. A match there cannot bring back a
    /// frame that lacked the first word when deciding which lines to mark.
    @Test(.timeLimit(.minutes(1))) func aSharedPassageCannotSupplyAnEarlierMissingWord() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "SharedPassage"))
        let first = "voyage harbor " + String(repeating: "x", count: TextPassages.maximumLength)
        try await record(1, in: library, minutes: 0, lines: [first, "harbor"])
        try await record(2, in: library, minutes: 10, lines: ["harbor"])
        let ordinary = try await library.search(SearchQuery(text: "harbor"))
        let shared = try #require(ordinary.first { $0.frame?.id == 2 }?.entryID)
        let results = try await library.search(SearchQuery(text: "voyage harbor"), related: { @concurrent _, _ in
            [RelatedEntry(entryID: shared, score: 1)]
        })
        let second = try #require(results.first { $0.frame?.id == 2 })
        #expect(second.matches.isEmpty)
    }

    /// An edited prefix, a swap, a digit on either side or a short word cannot
    /// turn an ordinary partial match into a complete one.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("planet", "planxtarium"), ("planet", "plnaet"), ("planet", "pla7et"), ("٢٠٢٦", "2025"), ("at", "it"), ("東京", "東海"),
    ])
    func aPartialMatchAllowsOnlyAWholeWordEdit(asked: String, held: String) async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "Partial"))
        try await record(1, in: library, minutes: 0, lines: ["delta", held])
        let result = try #require(try await library.search(SearchQuery(text: "delta \(asked)")).first)
        #expect(result.matches.isEmpty)
    }

    /// A long passage can be absent from the first hundred matches of the one
    /// ordinary word. The edit is checked against the index before that cut.
    @Test(.timeLimit(.minutes(1))) func anEditCanReachPastTheCutOnPartialMatches() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "PartialCut"))
        try await record(1, in: library, minutes: 0, lines: ["the lighthouse keeper by the sea"])
        for id in 2...Int64(101) {
            try await record(id, in: library, minutes: Double(id) * 10, lines: ["keeper \(id)"], width: 0.2)
        }
        let ordinary = try await found("keeper", in: library)
        #expect(!ordinary.contains(1))
        let results = try await library.search(SearchQuery(text: "lighthose keeper"))
        #expect(results.count == 100)
        #expect(results.first?.frame?.id == 1)
        #expect(results.first?.matches.count == 1)
        #expect(results.dropFirst().allSatisfy { $0.matches.isEmpty })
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

    @Test(.timeLimit(.minutes(1))) func exactMatchOutranksPrefixOnlyMatchAndAccentedMatchOutranksFoldedCollision() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let library = try await makeLibrary(in: directory)
        try await record(1, in: library, minutes: 0, lines: ["foo notes"], width: 0.1)
        try await record(2, in: library, minutes: 10, lines: ["footer notes"], width: 0.2)
        try await record(3, in: library, minutes: 20, lines: ["savings notes"], width: 0.3)
        try await record(4, in: library, minutes: 30, lines: ["savingsbank notes"], width: 0.4)
        try await record(5, in: library, minutes: 40, lines: ["Thư mục"], width: 0.5)
        try await record(6, in: library, minutes: 50, lines: ["Thu muc"], width: 0.6)

        // Exact words rank above newer prefix-only expansions, both within and past the 5-character prefix length.
        #expect(try await found("foo", in: library) == [1, 2])
        #expect(try await found("savings", in: library) == [3, 4])
        // An accented query prefers the exact accented form while still finding folded text;
        // an unaccented query still finds both.
        #expect(try await found("Thư", in: library) == [5, 6])
        #expect(Set(try await found("Thu", in: library)) == [5, 6])

        // On a disjunctive query, the last word (prefix-matched) keeps unit weight so a rarer
        // earlier word still outranks a more common trailing word.
        let disjunctive = try await makeLibrary(in: TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)"))
        try await record(1, in: disjunctive, minutes: 0, lines: ["quokka alpha"], width: 0.1)
        try await record(2, in: disjunctive, minutes: 10, lines: ["quokka beta"], width: 0.2)
        try await record(3, in: disjunctive, minutes: 20, lines: ["common gamma"], width: 0.3)
        try await record(4, in: disjunctive, minutes: 30, lines: ["common delta"], width: 0.4)
        try await record(5, in: disjunctive, minutes: 40, lines: ["common epsilon"], width: 0.5)
        let partial = try await found("quokka common", in: disjunctive)
        #expect(Set(partial.prefix(2)) == [1, 2])
    }

    @Test(.timeLimit(.minutes(1))) func multiWordSearchMatchesAcrossFrontWindowPassagesWithoutJoiningElsewhere() async throws {
        let directory = TemporaryFolder.current.appending(path: "WordIndexTests-\(UUID().uuidString)")
        let library = try await makeLibrary(in: directory)
        for id in [Int64(1), 2, 3] {
            let date = start.addingTimeInterval(Double(id) * 600)
            try await library.insert(frontWindow(
                id: id, bundleID: "app\(id)", appName: "App\(id)", windowTitle: "Window \(id)", url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id))
        }
        try await library.setReading(TextReading(source: .recognition, passages: [
            .init(part: .frontWindow, text: "albatross opening paragraph"),
            .init(part: .frontWindow, text: "cormorant closing paragraph"),
        ]), forFrame: 1)
        try await library.setReading(TextReading(source: .recognition, passages: [
            .init(part: .frontWindow, text: "albatross opening paragraph"),
            .init(part: .elsewhere, text: "cormorant behind the front window"),
        ]), forFrame: 2)
        try await library.setReading(TextReading(source: .recognition, passages: [
            .init(part: .frontWindow, text: "albatross alone"),
        ]), forFrame: 3)

        let results = try await library.search(SearchQuery(text: "albatross cormorant"))
        #expect(results.first?.frame?.id == 1)
        #expect(results.first?.crossPassageEntryIDs.count == 2)
        #expect(results.first { $0.frame?.id == 2 }?.crossPassageEntryIDs.isEmpty == true)

        // For long scrolled accessibility readings, terms must co-occur within a local viewport
        // window of consecutive passages rather than across distant sections.
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        for (id, far) in [(Int64(4), false), (Int64(5), true)] {
            let date = start.addingTimeInterval(Double(id) * 600)
            let windowID = id * 10
            try await library.insert(frontWindow(
                id: windowID, bundleID: "ax\(id)", appName: "Ax\(id)", windowTitle: "Doc \(id)", url: nil,
                displayID: 1, startDate: date, endDate: date.addingTimeInterval(50)
            ))
            let passages: [TextReading.Passage] = far
                ? [
                    .init(part: .frontWindow, text: "narwhal section zero"),
                    .init(part: .frontWindow, text: "filler section one"),
                    .init(part: .frontWindow, text: "filler section two"),
                    .init(part: .frontWindow, text: "filler section three"),
                    .init(part: .frontWindow, text: "filler section four"),
                    .init(part: .frontWindow, text: "beluga section five"),
                ]
                : [
                    .init(part: .frontWindow, text: "narwhal nearby zero"),
                    .init(part: .frontWindow, text: "filler nearby one"),
                    .init(part: .frontWindow, text: "beluga nearby two"),
                ]
            _ = try await library.insert(SpanRecord(
                kind: WindowContentSource.kind, deviceID: device,
                startDate: date.addingTimeInterval(0.5), endDate: date.addingTimeInterval(50),
                resolution: 0, identifier: nil,
                value: StateReading.encoded(WindowContentValue(bundleID: "ax\(id)", reading: nil, elementCount: passages.count, isTruncated: nil)),
                source: "test"
            ), text: TextReading(source: .accessibility, passages: passages))
            try await library.insert(FrameRecord(id: id, date: date.addingTimeInterval(1), chunkID: 1, chunkIndex: Int(id), windowSpanID: windowID))
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "unrelated visible")]), forFrame: id)
        }
        let axResults = try await library.search(SearchQuery(text: "narwhal beluga"))
        #expect(axResults.first?.frame?.id == 4)
        #expect(axResults.first?.crossPassageEntryIDs.count == 2)
        #expect(axResults.first { $0.frame?.id == 5 }?.crossPassageEntryIDs.isEmpty == true)
    }

    /// All 257 readings share the rare word. The latest is the best match, but the
    /// excluded app gave it the lowest reading number before the cut at 256.
    @Test(.timeLimit(.minutes(1))) func theCutAcrossPassagesUsesTheLastPermittedShowing() async throws {
        let library = try await makeLibrary(in: TemporaryFolder.current.appending(path: "PassageCut"))
        try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for (id, app, first, last) in [(Int64(1), "Vault", 0.0, 1.0), (2, "Editor", 1.0, 258.0)] {
            try await library.insert(frontWindow(
                id: id, bundleID: app, appName: app, windowTitle: nil, url: nil, displayID: 1,
                startDate: start + first, endDate: start + last
            ))
        }
        for index in 0..<258 {
            let id = Int64(index + 1)
            try await library.insert(FrameRecord(id: id, date: start + Double(index), chunkID: 2, chunkIndex: index, windowSpanID: index == 0 ? 1 : 2))
            let last = index == 0 || index == 257 ? "cormorant" : "cormorant at sea \(index)"
            try await library.setReading(TextReading(source: .recognition, passages: [
                .init(part: .frontWindow, text: "albatross"), .init(part: .frontWindow, text: last),
            ]), forFrame: id)
        }
        try await library.sealChunk(id: 2, frameCount: 258, byteCount: 1)
        let query = SearchQuery(text: "albatross cormorant")
        let results = try await library.search(query, hiding: ["Vault"])
        #expect(results.first?.frame?.id == 258)
        #expect(results.first?.crossPassageEntryIDs.count == 2)
        let panel = try await library.search(query)
        #expect(!panel.contains { $0.frame?.id == 258 && !$0.crossPassageEntryIDs.isEmpty })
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
