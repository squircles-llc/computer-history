import CoreGraphics
import Foundation
import Testing
@testable import App

/// Pictures in the library: each kept once, where each frame shows it, and what goes when
/// frames go.
@Suite(.temporaryFolder)
struct PictureStorageTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    private func makeLibrary() async throws -> (Library, URL) {
        let directory = TemporaryFolder.current.appending(path: "PictureStorageTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        for chunk in [Int64(1), 2] {
            let date = start.addingTimeInterval(Double(chunk - 1) * 3600)
            try await library.insert(ChunkRecord(id: chunk, relativePath: "\(chunk).mov", displayID: 1, width: 10, height: 10, startDate: date))
            try await library.sealChunk(id: chunk, frameCount: 100, byteCount: 0)
        }
        return (library, directory)
    }

    private func insertFrame(_ id: Int64, chunk: Int64, window: Int64? = nil, in library: Library) async throws {
        let date = start.addingTimeInterval(Double(chunk - 1) * 3600 + Double(id))
        try await library.insert(FrameRecord(id: id, date: date, chunkID: chunk, chunkIndex: Int(id), windowSpanID: window))
    }

    private func vector(_ values: [Float]) -> Data { VectorRanges.exact(dimension: 2).coded(values) }

    /// The stored pictures, the one most like `query` first.
    private func pictures(in library: Library, nearestTo query: [Float] = [1, 0]) async throws -> [Int64] {
        try await library.pictures(nearestTo: query, limit: 100).map(\.pictureID)
    }

    /// The provenance of model files that differ by their bytes alone, run by code of a version.
    private func files(_ digest: String, processingVersion: Int = 1) -> Provenance {
        Provenance(identifier: "pictures", digest: digest, processingVersion: processingVersion)
    }

    @Test(arguments: [false, true])
    func unfinishedPictureRemovalIsRepairedOnLaunchWithoutTheModel(deletingApp: Bool) async throws {
        let (library, directory) = try await makeLibrary()
        let provenance = files("a")
        try await library.preparePictures(for: provenance, ranges: .exact(dimension: 2))
        try await library.insert(frontWindow(
            id: 1, bundleID: "notes", appName: "Notes", windowTitle: nil, url: nil, displayID: 1,
            startDate: start, endDate: start.addingTimeInterval(60)
        ))
        for id in [Int64(1), 2] {
            try await insertFrame(id, chunk: id, window: id == 1 ? 1 : nil, in: library)
            try await library.setPictures([FramePicture(hash: Data([UInt8(id)]), vector: vector([1, 0]), box: whole)], forFrame: id)
        }
        try await library.close()
        let location = LibraryLocation(directory: directory)
        let folder = location.pictureVectorsDirectory.appending(path: provenance.description)
        let state = folder.appending(path: "state")
        let saved = folder.appending(path: "saved")
        try FileManager.default.moveItem(at: state, to: saved)
        let deleting = try Library(location: location)
        let result = deletingApp
            ? await deleting.deleteRecordings(ofApps: ["notes"])
            : await deleting.purge(before: start.addingTimeInterval(1800))
        #expect(result.deleted.frames == 1 && result.problem == .pictureDataNotRemoved)
        try await deleting.close()
        try FileManager.default.moveItem(at: saved, to: state)
        let reopened = try Library(location: location)
        await reopened.sealFinishedChunks()
        // The pass of retention at launch goes on with the requests and finishes what is left.
        _ = try await reopened.runDeletions()
        _ = await reopened.purge(before: .distantPast)
        #expect(try Data(contentsOf: folder.appending(path: "identifiers")).count == 16)
        try await reopened.preparePictures(for: provenance, ranges: .exact(dimension: 2))
        #expect(try await pictures(in: reopened).count == 1)
        try await reopened.close()
    }

    @Test(.timeLimit(.minutes(1))) func aPictureIsStoredOnceForTheFramesThatShowIt() async throws {
        let (library, _) = try await makeLibrary()
        try await library.preparePictures(for: files("a"), ranges: .exact(dimension: 2))
        for id in [Int64(1), 2] { try await insertFrame(id, chunk: 1, in: library) }
        try await insertFrame(3, chunk: 2, in: library)
        // A chunk at a time, the chunk of the newest frame first, its frames in the order it
        // holds them.
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [3])
        try await library.setPictureState(.unreadable, forFrame: 3)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [1, 2])
        try await library.setPictureState(.notLookedAt, forFrame: 3)

        let pear = Data([1]), screenOne = Data([2]), screenTwo = Data([3])
        let pearBox = CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.25)
        try await library.setPictures([
            FramePicture(hash: screenOne, vector: vector([0, 1]), box: whole), FramePicture(hash: pear, vector: vector([1, 0]), box: pearBox),
        ], forFrame: 1)
        // The second frame shows the same pear: it is known, and comes without a vector.
        #expect(try await library.knownPictures(amongHashes: [pear, screenTwo]) == Set([pear]))
        try await library.setPictures([
            FramePicture(hash: screenTwo, vector: vector([0, 1]), box: whole), FramePicture(hash: pear, vector: nil, box: pearBox),
        ], forFrame: 2)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [3])
        #expect(try await library.pictureProgress().lookedAt == 2)

        let stored = try await pictures(in: library)
        #expect(stored.count == 3)
        let pearID = stored[0]
        #expect(try await library.pictures(nearestTo: [1, 0], limit: 100).map(\.cosine) == [1, 0, 0])
        #expect(try await library.pictures(nearestTo: [1, 0], limit: 100, among: IdentifierSet(Array(stored.dropFirst()))).map(\.cosine) == [0, 0])
        let seen = try #require(try await library.appearances(ofPictures: [pearID], limit: 5)[pearID])
        #expect(seen.map(\.frame.id) == [2, 1])
        #expect(abs(seen[0].box.minX - 0.5) < 0.001 && abs(seen[0].box.width - 0.25) < 0.001)
        let latest = try await library.appearances(ofPictures: [pearID], limit: 1)[pearID] ?? []
        #expect(latest.map(\.frame.id) == [2])

        // A picture named without a vector that is not stored leaves its frame waiting.
        try await library.setPictures([FramePicture(hash: Data([9]), vector: nil, box: whole)], forFrame: 3)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [3])
    }

    @Test(.timeLimit(.minutes(1))) func picturesGoWithTheirLastFrameAndWithTheFilesAndCodeThatMadeThem() async throws {
        let (library, directory) = try await makeLibrary()
        let location = LibraryLocation(directory: directory)
        try await library.preparePictures(for: files("a"), ranges: .exact(dimension: 2))
        try await insertFrame(1, chunk: 1, in: library)
        try await insertFrame(2, chunk: 2, in: library)
        let pear = Data([1])
        try await library.setPictures([
            FramePicture(hash: Data([2]), vector: vector([0, 1]), box: whole), FramePicture(hash: pear, vector: vector([1, 0]), box: whole),
        ], forFrame: 1)
        try await library.setPictures([FramePicture(hash: pear, vector: nil, box: whole)], forFrame: 2)

        // The first chunk goes: its screen goes with it, the pear stays for the frame left.
        try await library.purge(before: start.addingTimeInterval(1800)).requireComplete()
        let left = try await library.pictures(nearestTo: [1, 0], limit: 100)
        #expect(left.map(\.cosine) == [1])
        let remaining = try await library.appearances(ofPictures: left.map(\.pictureID), limit: 5)[left[0].pictureID] ?? []
        #expect(remaining.map(\.frame.id) == [2])

        // The same files again change nothing; vectors made by other files cannot be traced
        // to these, so they go and every frame waits again.
        try await library.preparePictures(for: files("a"), ranges: .exact(dimension: 2))
        #expect(try await pictures(in: library).count == 1)
        try await library.preparePictures(for: files("b"), ranges: .exact(dimension: 2))
        #expect(try await pictures(in: library).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: location.pictureVectorsDirectory.path) == [files("b").description])
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [2])

        try await library.setPictures([FramePicture(hash: pear, vector: vector([1, 0]), box: whole)], forFrame: 2)
        // An identifier is not given to another picture.
        #expect(try await pictures(in: library).allSatisfy { $0 > left[0].pictureID })

        // The same files run by new code: the pictures go as well.
        try await library.preparePictures(for: files("b", processingVersion: 2), ranges: .exact(dimension: 2))
        #expect(try await pictures(in: library).isEmpty)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [2])
        try await library.setPictures([FramePicture(hash: pear, vector: vector([1, 0]), box: whole)], forFrame: 2)
        try await library.deleteAll().requireComplete()
        #expect(try await pictures(in: library).isEmpty)
    }

    /// A picture that is undone does not give its number to the next one: a search under way
    /// can still hold it, and the next one must not be found by the vector of the first.
    @Test(.timeLimit(.minutes(1))) func thePictureAfterAnUndoneOneGetsANumberOfItsOwn() async throws {
        let directory = TemporaryFolder.current.appending(path: "PictureStorageTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory), commitInterval: nil)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        try await library.preparePictures(for: files("a"), ranges: .exact(dimension: 2))
        try await insertFrame(1, chunk: 1, in: library)
        try await library.commit()
        try SQLiteDatabase.beside(library).execute("CREATE TRIGGER stop BEFORE INSERT ON event BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")

        try await library.setPictures([FramePicture(hash: Data([1]), vector: vector([1, 0]), box: whole)], forFrame: 1)
        let undone = try #require(try await library.pictures(nearestTo: [1, 0], limit: 100).first).pictureID
        await #expect(throws: SQLiteError.self) {
            try await library.insert(EventRecord(kind: "test", deviceID: 1, date: start, identifier: nil, value: "{}", source: "Tests"))
        }
        try await library.setPictures([FramePicture(hash: Data([2]), vector: vector([0, 1]), box: whole)], forFrame: 1)
        let found = try await library.pictures(nearestTo: [1, 0], limit: 100)
        let next = try #require(found.first).pictureID
        #expect(next != undone)
        #expect(found.map(\.cosine) == [0])
        let shown = try await library.appearances(ofPictures: [undone, next], limit: 10)
        #expect(shown[undone]?.isEmpty == true && shown[next]?.map(\.frame.id) == [1])
        try await library.close()
    }

    /// The vectors are in files beside the database, and the app can stop between a write
    /// to one and a write to the other.
    @Test(.timeLimit(.minutes(1))) func picturesAndTheirVectorsAreThoseOfEachOtherAfterTheAppStopped() async throws {
        let directory = TemporaryFolder.current.appending(path: "PictureStorageTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let folder = location.pictureVectorsDirectory.appending(path: files("a").description)
        var keptID: Int64 = 0
        do {
            let library = try Library(location: location)
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
            try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
            try await library.preparePictures(for: files("a"), ranges: .exact(dimension: 2))
            for id in [Int64(1), 2] { try await insertFrame(id, chunk: 1, in: library) }
            try await library.setPictures([FramePicture(hash: Data([1]), vector: vector([1, 0]), box: whole)], forFrame: 1)
            try await library.setPictures([FramePicture(hash: Data([2]), vector: vector([0, 1]), box: whole)], forFrame: 2)
            keptID = try #require(try await pictures(in: library).first)
            try await library.close()
        }
        // A vector whose picture the database lost, and a picture whose vector the files lost.
        do {
            let store = try VectorStore(directory: folder, format: .rangedBytes, dimension: 2, ranges: .exact(dimension: 2))
            #expect(store.count == 2)
            try store.remove(identifiers: store.storedIdentifiers.subtracting([keptID]))
            try store.append([(identifier: 99, vector: vector([0, 1]))])
            try store.synchronize()
        }
        let library = try Library(location: location)
        try await library.preparePictures(for: files("a"), ranges: .exact(dimension: 2))
        #expect(try await pictures(in: library) == [keptID])
        // The frame that showed the picture without a vector waits to be looked at again.
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [2])
        #expect(try VectorStore(directory: folder, format: .rangedBytes, dimension: 2, ranges: .exact(dimension: 2)).storedIdentifiers == [keptID])
    }

    // MARK: A new version of the finder

    /// The encoder "encoder" with a finder, and the earlier finders that find the same.
    private func finder(_ digest: String, sameAs earlier: String...) -> PictureProvenance {
        PictureProvenance(vectors: files("encoder"), regions: files(digest), sameRegions: Set(earlier.map { files($0).description }))
    }

    private func picture(_ hash: UInt8, _ values: [Float]? = nil) -> FramePicture {
        FramePicture(hash: Data([hash]), vector: values.map(vector), box: whole)
    }

    /// The frames that show the pictures found, those most like `query` first.
    private func framesFound(in library: Library, nearestTo query: [Float] = [1, 0], limit: Int = 100, scope: SearchScope? = nil) async throws -> [[Int64]] {
        try await library.pictures(nearestTo: query, limit: limit, in: scope, appearanceLimit: 10).map { $0.appearances.map(\.frame.id) }
    }

    @Test(.timeLimit(.minutes(1))) func picturesOfAnEarlierFinderAreFoundUntilTheirFrameIsLookedAtAgain() async throws {
        let (library, directory) = try await makeLibrary()
        try await library.preparePictures(for: finder("a"), ranges: .exact(dimension: 2))
        for id in [Int64(1), 2, 3] { try await insertFrame(id, chunk: 1, in: library) }
        for id in [Int64(4), 5] { try await insertFrame(id, chunk: 2, in: library) }
        try await library.setPictures([picture(1, [1, 0]), picture(2, [0.8, 0.6])], forFrame: 1)
        try await library.setPictures([picture(1)], forFrame: 2)
        try await library.setPictureState(.unreadable, forFrame: 4)
        try await library.setPictures([picture(5, [0, 1])], forFrame: 5)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [3])

        try await library.preparePictures(for: finder("b"), ranges: .exact(dimension: 2))
        #expect(try await framesFound(in: library) == [[2, 1], [1], [5]])
        // They are found, and there is work left all the same.
        #expect(try await library.pictureProgress() == (lookedAt: 0, total: 5))
        // Frames nobody looked at come first, also those in an older chunk, and alone when what was just recorded is asked for.
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [1, 2, 3])
        #expect(try await library.framesAwaitingPictures(limit: 10, since: start).map(\.id) == [3])
        #expect(try await library.framesAwaiting(since: start).pictures == 1)
        try await library.setPictures([], forFrame: 3)
        // A frame that could not be read is tried again too.
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [4, 5])
        try await library.setPictureState(.unreadable, forFrame: 4)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [5])
        #expect(try await library.framesAwaitingPictures(limit: 10, since: start).isEmpty)

        // The first frame loses both its pictures: one is still another frame's, the other goes and takes no place.
        try await library.setPictures([picture(3, [0.6, 0.8])], forFrame: 1)
        #expect(try await framesFound(in: library) == [[2], [1], [5]])
        #expect(try await framesFound(in: library, limit: 2) == [[2], [1]])
        #expect(try await library.knownPictures(amongHashes: [Data([1]), Data([2]), Data([3])]) == [Data([1]), Data([3])])
        try await library.commit()
        #expect(try await framesFound(in: library, limit: 2) == [[2], [1]])
        // A picture that went can come again, and a picture whose vector is missing changes nothing.
        try await library.setPictures([picture(2, [0.8, 0.6])], forFrame: 2)
        try await library.setPictures([picture(9)], forFrame: 5)
        #expect(try await framesFound(in: library) == [[2], [1], [5]])
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [5])
        try await library.setPictures([picture(5)], forFrame: 5)
        #expect(try await library.framesAwaitingPictures(limit: 10).isEmpty)
        try await library.close()

        // The vectors of what was replaced are gone once the library is opened again.
        let reopened = try Library(location: LibraryLocation(directory: directory))
        try await reopened.preparePictures(for: finder("b"), ranges: .exact(dimension: 2))
        #expect(try await framesFound(in: reopened) == [[2], [1], [5]])
        #expect(try await reopened.framesAwaitingPictures(limit: 10).isEmpty)
        let folder = reopened.location.pictureVectorsDirectory.appending(path: files("encoder").description)
        #expect(try Data(contentsOf: folder.appending(path: "identifiers")).count == 3 * 16)
        try await reopened.close()
    }

    @Test(.timeLimit(.minutes(1))) func aFinderShownToFindTheSameLeavesNoFrameWaiting() async throws {
        let (library, _) = try await makeLibrary()
        try await library.preparePictures(for: finder("a"), ranges: .exact(dimension: 2))
        for id in [Int64(1), 2] { try await insertFrame(id, chunk: 1, in: library) }
        try await library.setPictures([picture(1, [1, 0])], forFrame: 1)
        try await library.preparePictures(for: finder("b", sameAs: "a"), ranges: .exact(dimension: 2))
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [2])
        #expect(try await framesFound(in: library) == [[1]])
        // The pictures are those of the second finder now: a third that finds the same as it is enough.
        try await library.preparePictures(for: finder("c", sameAs: "b"), ranges: .exact(dimension: 2))
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [2])
        // Vectors of another encoder cannot be ranked with these, whatever the finder.
        try await library.preparePictures(for: PictureProvenance(vectors: files("other"), regions: files("c")), ranges: .exact(dimension: 2))
        #expect(try await framesFound(in: library).isEmpty)
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [1, 2])
    }

    /// The app stops after a frame got other pictures and before they were committed: the frame has the former ones, with
    /// their vectors, and waits.
    @Test(.timeLimit(.minutes(1))) func picturesReplacedWhenTheAppStopsAreThoseBefore() async throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PictureStorageTests-\(UUID().uuidString)"))
        do {
            let library = try Library(location: location, commitInterval: nil)
            try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
            try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
            try await library.preparePictures(for: finder("a"), ranges: .exact(dimension: 2))
            for id in [Int64(1), 2] {
                try await insertFrame(id, chunk: 1, in: library)
                try await library.setPictures([picture(UInt8(id), id == 1 ? [1, 0] : [0, 1])], forFrame: id)
            }
            try await library.preparePictures(for: finder("b"), ranges: .exact(dimension: 2))
            try await library.setPictures([picture(3, [0.6, 0.8])], forFrame: 2)
            try await library.commit()
            try SQLiteDatabase.beside(library).execute("CREATE TRIGGER stop BEFORE INSERT ON event BEGIN SELECT RAISE(ROLLBACK, 'stopped'); END")
            try await library.setPictures([picture(4, [0.8, 0.6])], forFrame: 1)
            // A change that is undone while the app runs brings the former picture back.
            let period = DateInterval(start: start.addingTimeInterval(1), end: start.addingTimeInterval(1.5))
            let scope = try #require(try await library.scope(of: SearchQuery(text: "pear"), periods: [period], withPictures: true))
            await #expect(throws: SQLiteError.self) {
                try await library.insert(EventRecord(kind: "test", deviceID: 1, date: start, identifier: nil, value: "{}", source: "Tests"))
            }
            #expect(try await framesFound(in: library, scope: scope) == [[1]])
            #expect(try await framesFound(in: library) == [[1], [2]])
            #expect(try await library.pictures(nearestTo: [1, 0], limit: 10).map(\.cosine).first == 1)
            try await library.setPictures([picture(4, [0.8, 0.6])], forFrame: 1)
            // Vectors without a picture are removed in between, but not those that can come back.
            try await library.preparePictures(for: finder("b"), ranges: .exact(dimension: 2))
            #expect(try await framesFound(in: library) == [[1], [2]])
        }
        let library = try Library(location: location)
        try await library.preparePictures(for: finder("b"), ranges: .exact(dimension: 2))
        #expect(try await library.pictures(nearestTo: [1, 0], limit: 10).map(\.cosine).first == 1)
        #expect(try await framesFound(in: library) == [[1], [2]])
        #expect(try await library.framesAwaitingPictures(limit: 10).map(\.id) == [1])
        try await library.close()
    }

    /// A frame gets other pictures after a search worked out what it is kept to, and before it ranks the pictures.
    @Test(.timeLimit(.minutes(1))) func aSearchUnderWayFindsAFrameThatGotOtherPictures() async throws {
        let (library, _) = try await makeLibrary()
        try await library.preparePictures(for: finder("a"), ranges: .exact(dimension: 2))
        for id in [Int64(1), 2, 3] {
            try await insertFrame(id, chunk: 1, in: library)
            try await library.setPictures([picture(UInt8(id), [1, 0])], forFrame: id)
        }
        try await library.preparePictures(for: finder("b"), ranges: .exact(dimension: 2))
        let period = DateInterval(start: start.addingTimeInterval(1), end: start.addingTimeInterval(2))
        let scope = try #require(try await library.scope(of: SearchQuery(text: "pear"), periods: [period], withPictures: true))
        for id in [Int64(2), 3] { try await library.setPictures([picture(UInt8(10 + id), [0.8, 0.6])], forFrame: id) }
        // The third frame is outside the period, so its new picture takes no place.
        #expect(try await framesFound(in: library, limit: 2, scope: scope) == [[1], [2]])
        let next = try #require(try await library.scope(of: SearchQuery(text: "pear"), periods: [period], withPictures: true))
        #expect(next.pictures?.count == 2)
        // The frame gets a picture that was stored before the scope was made, of a frame outside the period.
        try await library.setPictures([picture(13)], forFrame: 2)
        #expect(try await framesFound(in: library, limit: 2, scope: next) == [[1], [2]])
        // The scope is kept while only frames outside change, and takes nothing of theirs.
        let kept = try #require(try await library.scope(of: SearchQuery(text: "pear"), periods: [period], withPictures: true))
        try await library.setPictures([picture(20, [1, 0])], forFrame: 3)
        let keptAgain = try #require(try await library.scope(of: SearchQuery(text: "pears"), periods: [period], withPictures: true))
        #expect(keptAgain.pictures?.identifiers == kept.pictures?.identifiers)
        #expect(try await framesFound(in: library, limit: 2, scope: kept) == [[1], [2]])
        #expect(try await framesFound(in: library, limit: 2, scope: keptAgain) == [[1], [2]])
    }

    /// Enough pictures are replaced that their vectors are removed while the library is in use.
    @Test(.timeLimit(.minutes(1))) func vectorsOfManyReplacedPicturesAreRemovedWithACommit() async throws {
        let (library, _) = try await makeLibrary()
        try await library.preparePictures(for: finder("a"), ranges: .exact(dimension: 2))
        for id in [Int64(1), 2] { try await insertFrame(id, chunk: 1, in: library) }
        func many(_ first: Int) -> [FramePicture] {
            (first..<first + 1000).map { number in
                FramePicture(hash: withUnsafeBytes(of: number) { Data($0) }, vector: vector([1, 0]), box: whole)
            }
        }
        try await library.setPictures(many(0), forFrame: 1)
        try await library.setPictures([picture(1, [0, 1])], forFrame: 2)
        try await library.setPictures([picture(2, [0.6, 0.8])], forFrame: 1)
        #expect(try await framesFound(in: library, limit: 1) == [[1]])
        try await library.commit()
        let folder = library.location.pictureVectorsDirectory.appending(path: files("encoder").description)
        #expect(try Data(contentsOf: folder.appending(path: "identifiers")).count == 2 * 16)
        #expect(try await framesFound(in: library) == [[1], [2]])
    }
}
