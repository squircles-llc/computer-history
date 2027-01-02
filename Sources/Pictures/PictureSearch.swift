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

    /// Whether the models are installed, without which nothing is found.
    var canSearch: Bool { encoder != nil }

    /// Whether the model for queries is kept loaded, while search is open.
    private var holdsModel = false
    /// The encoder that holds one hold for this search, which `settleHold()` brings in line
    /// with `holdsModel` and `encoder`.
    private var heldEncoder: PictureQueryEncoder?
    private var isSettlingHold = false

    /// Starts using installed models, or stops when `encoder` is `nil`. Models set while the
    /// model for queries is held are held too, and loaded without being waited for: a load
    /// that hangs must not hold the installation of the models.
    func setEncoder(_ encoder: PictureQueryEncoder?) {
        self.encoder = encoder
        Task { await self.settleHoldAndLoad() }
    }

    /// Loads the model for queries, so that the first query typed does not wait for it, and
    /// keeps it loaded until `letGoOfModel()`, however long no query comes.
    func holdModel() async {
        guard !holdsModel else { return }
        holdsModel = true
        await settleHoldAndLoad()
    }

    /// Lets the model for queries go a minute after its last use.
    func letGoOfModel() async {
        guard holdsModel else { return }
        holdsModel = false
        await settleHold()
    }

    /// Holds the model for queries while search is open and loads it.
    private func settleHoldAndLoad() async {
        await settleHold()
        guard holdsModel, let encoder else { return }
        do {
            try await encoder.prepare()
        } catch {
            logger.error("Could not prepare picture search: \(error.localizedDescription)")
        }
    }

    /// Brings the one hold of this search to the encoder it should hold: the encoder while
    /// search is open, none otherwise. One settling runs at a time and goes on until nothing
    /// changed while it waited, so that every hold it takes is let go once, whatever opens,
    /// closes or replaces meanwhile.
    private func settleHold() async {
        guard !isSettlingHold else { return }
        isSettlingHold = true
        defer { isSettlingHold = false }
        while true {
            let wanted = holdsModel ? encoder : nil
            if heldEncoder === wanted { return }
            if let held = heldEncoder {
                heldEncoder = nil
                await held.letGo()
            } else if let wanted {
                heldEncoder = wanted
                await wanted.hold()
            }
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
            let nearest = try await library.pictures(nearestTo: query, limit: limit, in: scope, appearanceLimit: appearanceLimit)
            // A picture all of whose frames are in a chunk still being written cannot be shown yet.
            let matches = nearest.compactMap { found -> PictureMatch? in
                guard !found.appearances.isEmpty else { return nil }
                return PictureMatch(
                    pictureID: found.pictureID, cosine: found.cosine, probability: encoder.model.probability(cosine: found.cosine), appearances: found.appearances
                )
            }
            return Library.hiddenApps == nil ? matches : Self.agentsOrder(of: matches)
        } catch {
            logger.error("Picture search failed: \(error.localizedDescription)")
            return []
        }
    }

    /// The order of pictures for an agent. Of pictures that are as near, the one seen last
    /// comes first, then the one higher and further left in that frame: the identifiers of
    /// pictures can say where a hidden frame showed one first.
    static func agentsOrder(of matches: [PictureMatch]) -> [PictureMatch] {
        func seen(_ match: PictureMatch) -> (Date, Int64, CGFloat, CGFloat) {
            let last = match.appearances[0]
            return (last.frame.date, last.frame.id, -last.box.minY, -last.box.minX)
        }
        return matches.sorted { $0.cosine != $1.cosine ? $0.cosine > $1.cosine : seen($0) > seen($1) }
    }
}
