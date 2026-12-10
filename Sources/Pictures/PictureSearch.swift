import Foundation
import OSLog

/// Finds recorded pictures by a description in words: compares the query's vector with
/// the vector of every picture.
///
/// It works only while the picture models are installed. Without them it finds nothing.
actor PictureSearch {
    private let library: Library
    private var encoder: PictureQueryEncoder?
    private var index: PictureIndex?
    private var updating: Task<PictureIndex, any Error>?
    private let logger = Logger(subsystem: "Pictures", category: "PictureSearch")
    private static let signposter = OSSignposter(subsystem: "Search", category: .pointsOfInterest)

    init(library: Library, encoder: PictureQueryEncoder? = nil) {
        self.library = library
        self.encoder = encoder
    }

    /// Starts using installed models, or stops when `encoder` is `nil`.
    func setEncoder(_ encoder: PictureQueryEncoder?) {
        self.encoder = encoder
        index = nil
        updating = nil
    }

    /// Loads the model for queries and the pictures' vectors, so that the first query typed
    /// waits for neither.
    func prepare() async {
        guard let encoder else { return }
        do {
            try await encoder.prepare()
            _ = try await currentIndex(dimension: encoder.model.dimension)
        } catch {
            logger.error("Could not prepare picture search: \(error.localizedDescription)")
        }
    }

    /// Forgets the vectors in memory, after the library's were deleted.
    func reset() {
        index = nil
        updating = nil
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
            let index = try await currentIndex(dimension: encoder.model.dimension)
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

    /// The index with every picture the library holds. Queries that come while it is being
    /// brought up to date wait for that one update.
    private func currentIndex(dimension: Int) async throws -> PictureIndex {
        if let updating { return try await updating.value }
        let task = Task { try await updatedIndex(dimension: dimension) }
        updating = task
        defer { if updating == task { updating = nil } }
        return try await task.value
    }

    private func updatedIndex(dimension: Int) async throws -> PictureIndex {
        var index = self.index ?? PictureIndex(dimension: dimension)
        for picture in try await library.pictureVectors(after: index.lastPictureID) {
            index.append(pictureID: picture.id, vector: picture.vector)
        }
        // Fewer pictures in the library than in memory: some were deleted with their frames.
        if try await library.pictureCount() < index.count {
            index = PictureIndex(dimension: dimension)
            for picture in try await library.pictureVectors(after: 0) { index.append(pictureID: picture.id, vector: picture.vector) }
        }
        self.index = index
        return index
    }
}
