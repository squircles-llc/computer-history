import CoreGraphics
import Foundation
import Testing
@testable import App

/// How pictures that match a query join the results found by text.
@Suite(.temporaryFolder)
struct PictureResultTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let box = CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3)

    private func moment(_ id: Int64, picture: Bool = false) -> SearchMoment {
        let frame = FrameReference(
            id: id, date: start.addingTimeInterval(Double(id)), chunkRelativePath: "1.mov", chunkIndex: Int(id),
            bundleID: "a", appName: "a", windowTitle: nil, url: nil
        )
        return SearchMoment(place: .frame(frame), date: frame.date, picture: picture ? FoundPicture(box: box, probability: 1) : nil, isFoundByPicture: picture)
    }

    @Test func textAloneKeepsItsOrder() {
        // The third moment's passage has more votes than the second's, which stands
        // lower as one more reading of the first passage.
        let text = [(moment(1), 0.03), (moment(2), 0.03), (moment(3), 0.02), (moment(4), 0.025)]
            .map { (moment: $0.0, votes: $0.1) }
        #expect(Library.fusing(text: text, pictures: []).map(\.moment.frame?.id) == [1, 2, 3, 4])
    }

    @Test func aPictureVotesLikeAnOrderOfPassages() {
        let both = Library.vote(at: 0) + Library.vote(at: 0)
        let text = [(moment: moment(1), votes: both), (moment: moment(2), votes: Library.vote(at: 1)), (moment: moment(3), votes: Library.vote(at: 5))]
        let fused = Library.fusing(text: text, pictures: [moment(10, picture: true), moment(3, picture: true), moment(11, picture: true)]).map(\.moment)
        // What two orders of text found stays first; the best picture stands above text
        // that one order found lower down; the moment that text and a picture both
        // found rises.
        #expect(fused.map(\.frame?.id) == [1, 3, 10, 2, 11])
        #expect(fused.first { $0.frame?.id == 3 }.map { $0.isFoundByPicture ? $0.picture?.box : nil } == box)
        #expect(fused.first { $0.frame?.id == 2 }?.isFoundByPicture == false)
    }

    @Test func aMomentHasOneVoteFromThePicturesItShows() {
        // Three regions of one screen match: the screen itself, a picture and a part of it.
        let other = CGRect(x: 0, y: 0, width: 1, height: 1)
        var whole = moment(10, picture: true)
        whole.picture = FoundPicture(box: other, probability: 1)
        let text = [(moment: moment(1), votes: Library.vote(at: 0) + Library.vote(at: 0)), (moment: moment(2), votes: Library.vote(at: 0))]
        let fused = Library.fusing(text: text, pictures: [moment(10, picture: true), whole, whole, moment(11, picture: true)]).map(\.moment)
        // Three votes would lift the screen above what both orders of text found. With
        // one it stands where its best picture does, and the next moment takes the
        // second place among the pictures, not the fourth.
        #expect(fused.map(\.frame?.id) == [1, 2, 10, 11])
        #expect(fused.first { $0.frame?.id == 10 }.map { $0.isFoundByPicture ? $0.picture?.box : nil } == box)
        // Places among the pictures count moments: the second moment has the second
        // vote, which is more than text at the third place of one order has.
        let pictures = [moment(2, picture: true), moment(2, picture: true), moment(2, picture: true), moment(3, picture: true)]
        let placed = Library.fusing(text: [(moment: moment(1), votes: Library.vote(at: 2))], pictures: pictures).map(\.moment)
        #expect(placed.map(\.frame?.id) == [2, 3, 1])
    }

    @Test func uncertainPicturesFollowWithoutRepeating() {
        let fused = [moment(1), moment(2, picture: true)]
        let others = [moment(2, picture: true), moment(5, picture: true), moment(5, picture: true), moment(6, picture: true), moment(7, picture: true)]
        #expect(Library.following(fused, with: others).map(\.frame?.id) == [5, 6, 7])
    }

    /// A library with three screens; the first two mention "harbor".
    private func makeLibrary() async throws -> (Library, URL) {
        let directory = TemporaryFolder.current.appending(path: "PictureResultTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        let screens: [(String, String, CGFloat)] = [
            ("a", "harbor at dawn", 0.1), ("b", "the harbor ferry timetable", 0.3), ("c", "quarterly figures", 0.5), ("c", "release notes", 0.7),
        ]
        for (offset, (app, text, width)) in screens.enumerated() {
            let id = Int64(offset + 1)
            let date = start.addingTimeInterval(Double(offset) * 3600)
            try await library.insert(frontWindow(
                id: id, bundleID: app, appName: app, windowTitle: "Window \(id)", url: nil, displayID: 1, startDate: date, endDate: date
            ))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id), windowSpanID: id))
            let content = FrameContent(lines: [
                FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1, width: width, height: 0.02)),
            ]).partitioned(byFrontWindow: CGRect(x: 0, y: 0, width: 1, height: 1))
            try await library.setReading(content.reading, forFrame: id)
        }
        return (library, directory)
    }

    @Test(.timeLimit(.minutes(1))) func surePicturesJoinTheResultsAndUncertainOnesFollow() async throws {
        let (library, _) = try await makeLibrary()
        func match(_ id: Int64, frame frameID: Int64, probability: Float) async throws -> PictureMatch {
            let frame = try #require(try await library.frame(id: frameID))
            return PictureMatch(pictureID: id, cosine: probability, probability: probability, appearances: [PictureAppearance(frame: frame, box: box)])
        }
        let matches = [
            try await match(1, frame: 3, probability: 0.9), try await match(2, frame: 2, probability: 0.6),
            try await match(3, frame: 4, probability: 0.2), try await match(4, frame: 1, probability: 0.1),
        ]
        let query = SearchQuery(text: "harbor")
        #expect(Set(try await library.search(query).map(\.frame?.id)) == [1, 2])
        let results = try await library.search(query, pictures: { _, _ in matches })
        // The screen that words and a sure picture both found is first; the sure picture
        // without the word is among the results; the uncertain picture comes last, and the
        // uncertain one of a screen already found is not repeated.
        #expect(results.map(\.frame?.id).first == 2)
        #expect(Set(results.prefix(3).map(\.frame?.id)) == [1, 2, 3])
        #expect(results.map(\.frame?.id).last == 4)
        #expect(results.count == 4)
        #expect(results.first { $0.frame?.id == 3 }?.pictureBox == box)
        #expect(results.first { $0.frame?.id == 2 }?.matches.isEmpty == false)
        #expect(results.first { $0.frame?.id == 1 }?.pictureBox == nil)

        // With apps chosen, the picture search is asked for the pictures inside them, and
        // the words for the passages inside them.
        let inside: @concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [PictureMatch] = { _, scope in
            let scope = try await scope()
            return matches.filter { scope?.windows.bundleIDs.contains($0.appearances[0].frame.bundleID) != false }
        }
        let filtered = try await library.search(SearchQuery(text: "harbor", bundleIDs: ["c"]), pictures: inside)
        #expect(filtered.map(\.frame?.id) == [3, 4])
        // The place a picture was last seen in an app is found however many later frames of
        // other apps show it.
        let hash = Data(repeating: 7, count: 32)
        try await library.preparePictures(for: Provenance(identifier: "pictures", digest: "a", processingVersion: 1), ranges: .exact(dimension: 2))
        for frameID in [Int64(1), 2, 3, 4] {
            try await library.setPictures(
                [FramePicture(hash: hash, vector: frameID == 1 ? VectorRanges.exact(dimension: 2).coded([1, 0]) : nil, box: box)], forFrame: frameID
            )
        }
        let pictureID = try #require(try await library.pictures(nearestTo: [1, 0], limit: 1).first?.pictureID)
        #expect(try await library.appearances(ofPictures: [pictureID], windows: WindowCondition(bundleIDs: ["a"]), limit: 1)[pictureID]?.map(\.frame.id) == [1])
        #expect(try await library.appearances(ofPictures: [pictureID], windows: WindowCondition(bundleIDs: ["a", "b"]), limit: 1)[pictureID]?.map(\.frame.id) == [2])
        #expect(try await library.appearances(ofPictures: [pictureID], windows: WindowCondition(bundleIDs: ["z"]), limit: 1)[pictureID]?.isEmpty == true)
        let beforeTheLast = DateInterval(start: start, end: start.addingTimeInterval(2.5 * 3600))
        #expect(try await library.appearances(ofPictures: [pictureID], periods: [beforeTheLast], limit: 1)[pictureID]?.map(\.frame.id) == [3])
        // The scope holds the pictures that the frames inside it show.
        let inApp = try await library.scope(of: SearchQuery(text: "harbor", bundleIDs: ["a"]), periods: nil, withPictures: true)
        #expect(inApp?.pictures?.contains(pictureID) == true)
        let elsewhere = try await library.scope(of: SearchQuery(text: "harbor", bundleIDs: ["z"]), periods: nil, withPictures: true)
        #expect(elsewhere?.pictures?.contains(pictureID) == false)
        let later = DateInterval(start: start.addingTimeInterval(4 * 3600), end: start.addingTimeInterval(5 * 3600))
        #expect(try await library.scope(of: SearchQuery(text: "harbor"), periods: [later], withPictures: true)?.pictures?.isEmpty == true)
        // Pictures do not join a search among the markers or by app alone.
        #expect(try await library.search(SearchQuery(bundleIDs: ["a"]), pictures: { _, _ in matches }).map(\.frame?.id) == [1])
    }
}
