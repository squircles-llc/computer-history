import Foundation
import OSLog

/// Finds recorded pictures by a description in words: the library compares the query's
/// vector with the vector of every picture.
///
/// It works only while the picture models are installed. Without them it finds nothing.
actor PictureSearch {
    private let library: Library
    private var encoder: PictureQueryEncoder?
    private let logger = Logger(subsystem: "Pictures", category: "PictureSearch")
    private static let signposter = OSSignposter(subsystem: "Search", category: .pointsOfInterest)

    init(library: Library, encoder: PictureQueryEncoder? = nil) {
        self.library = library
        self.encoder = encoder
    }

    /// Starts using installed models, or stops when `encoder` is `nil`.
    func setEncoder(_ encoder: PictureQueryEncoder?) {
        self.encoder = encoder
    }

    /// Loads the model for queries, so that the first query typed does not wait for it.
    func prepare() async {
        guard let encoder else { return }
        do {
            try await encoder.prepare()
        } catch {
            logger.error("Could not prepare picture search: \(error.localizedDescription)")
        }
    }

    /// The pictures most like what `text` describes, best first, each with where it was seen.
    /// Nothing is left out by its score: the caller decides what counts as a match.
    /// - Parameters:
    ///   - limit: How many pictures at most.
    ///   - scope: Gives the search's scope, or `nil` for the whole library: only the pictures
    ///     that its frames showed are ranked, and only its frames count as places a picture
    ///     was seen. It is asked once the query's vector is made, so that what it waits for
    ///     is worked out in the meantime.
    ///   - appearanceLimit: How many of the frames that show a picture are given, the latest first.
    func matches(
        for text: String, in scope: Library.Scope = { nil }, limit: Int, appearanceLimit: Int = 1
    ) async throws -> [PictureMatch] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let encoder, !text.isEmpty else { return [] }
        let signpost = Self.signposter.beginInterval("Pictures")
        defer { Self.signposter.endInterval("Pictures", signpost) }
        let query: [Float]
        do {
            query = try await encoder.vector(forQuery: text)
        } catch {
            logger.error("Picture search failed: \(error.localizedDescription)")
            return []
        }
        let scope = try await scope()
        do {
            let nearest = try await library.pictures(nearestTo: query, limit: limit, among: scope?.pictures)
            let appearances = try await library.appearances(
                ofPictures: nearest.map(\.pictureID), windows: scope?.windows ?? WindowCondition(), periods: scope?.periods, limit: appearanceLimit
            )
            // A picture all of whose frames are in a chunk still being written cannot be shown yet.
            return nearest.compactMap { found in
                guard let seen = appearances[found.pictureID], !seen.isEmpty else { return nil }
                return PictureMatch(
                    pictureID: found.pictureID, cosine: found.cosine, probability: encoder.model.probability(cosine: found.cosine), appearances: seen
                )
            }
        } catch {
            logger.error("Picture search failed: \(error.localizedDescription)")
            return []
        }
    }
}
