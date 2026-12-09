import Foundation

/// How far each index has come over what was recorded: the text read from frames, what
/// was said in recorded sound, the index of words, the vectors that find text by meaning,
/// and the pictures found in frames.
nonisolated struct IndexingProgress: Sendable, Equatable {
    /// How much of what there is has been indexed.
    struct Count: Sendable, Equatable {
        let done: Int
        let total: Int

        var fraction: Double { total > 0 ? Double(min(done, total)) / Double(total) : 1 }
    }

    /// Where one index stands.
    enum Stage: Sendable, Equatable {
        case counted(Count)
        /// Being compared with the library; the count is not known yet.
        case checking
        /// The model this index needs is not installed, so nothing is indexed.
        case needsModel
    }

    /// Frames read for their text.
    var text: Count
    /// Complete recordings of sound written down.
    var speech: Stage
    /// Passages of text in the index of words.
    var words: Count
    /// Passages of text with a vector.
    var meaning: Stage
    /// Frames looked at for pictures.
    var pictures: Stage
}

extension AppServices {
    /// Reads where every index stands.
    func indexingProgress() async throws -> IndexingProgress {
        let text = try await library.textProgress()
        let passageCount = try await library.passageCount(after: 0)
        // The index of words lacks passages only while it is being made again; otherwise
        // each search brings it up to date first.
        let wordsMissing = await library.wordIndexProgress().map { $0.totalCount - $0.addedCount } ?? 0
        var speech = IndexingProgress.Stage.needsModel
        if transcriptionModel.state == .installed {
            let progress = try await library.speechProgress()
            speech = .counted(.init(done: progress.read, total: progress.total))
        }
        var pictures = IndexingProgress.Stage.needsModel
        if pictureModel.state == .installed {
            let progress = try await library.pictureProgress()
            pictures = .counted(.init(done: progress.lookedAt, total: progress.total))
        }
        return IndexingProgress(
            text: .init(done: text.read, total: text.total),
            speech: speech,
            words: .init(done: max(passageCount - wordsMissing, 0), total: passageCount),
            meaning: try await semanticIndex.stage(),
            pictures: pictures
        )
    }
}
