import Foundation
import OSLog

/// Finds recorded pictures by a description in words: compares the query's vector with
/// the vector of every picture.
///
/// It works only while the picture models are installed. Without them it finds nothing.
actor PictureSearch {
    private let library: Library
    private var encoder: PictureEncoder?
    private var index: PictureIndex?
    private let logger = Logger(subsystem: "Pictures", category: "PictureSearch")

    init(library: Library, encoder: PictureEncoder? = nil) {
        self.library = library
        self.encoder = encoder
    }

    /// Starts using installed models, or stops when `encoder` is `nil`.
    func setEncoder(_ encoder: PictureEncoder?) {
        self.encoder = encoder
        index = nil
    }

    /// Forgets the vectors in memory, after the library's were deleted.
    func reset() {
        index = nil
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
        let query: [Float]
        do {
            query = try await encoder.vector(forQuery: text)
        } catch {
            logger.error("Picture search failed: \(error.localizedDescription)")
            return []
        }
        let scope = try await scope()
        do {
            var index = self.index ?? PictureIndex(dimension: encoder.model.dimension)
            for picture in try await library.pictureVectors(after: index.lastPictureID) {
                index.append(pictureID: picture.id, vector: picture.vector)
            }
            // Fewer pictures in the library than in memory: some were deleted with their frames.
            if try await library.pictureCount() < index.count {
                index = PictureIndex(dimension: encoder.model.dimension)
                for picture in try await library.pictureVectors(after: 0) { index.append(pictureID: picture.id, vector: picture.vector) }
            }
            self.index = index
            let nearest = index.nearest(to: query, limit: limit, among: scope?.pictures)
            let appearances = try await library.appearances(
                ofPictures: nearest.map(\.pictureID), bundleIDs: scope?.bundleIDs ?? [], period: scope?.period, limit: appearanceLimit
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
