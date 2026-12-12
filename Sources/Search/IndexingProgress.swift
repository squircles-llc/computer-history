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
    }

    /// Frames read for their text.
    var text: Count
    /// Complete recordings of sound transcribed.
    var speech: Stage
    /// Entries in the index of words.
    var words: Count
    /// Entries with a vector.
    var meaning: Stage
    /// Frames looked at for pictures.
    var pictures: Stage
}

extension AppServices {
    /// Ranking runs at query time and has no work to count.
    var missingSearchModels: Set<SearchReadiness.Kind> {
        #if DEBUG
        if stageIndexingProgress != nil { return stageMissingModels }
        #endif
        var missing = Set<SearchReadiness.Kind>()
        if transcriptionModel.state != .installed { missing.insert(.speech) }
        if searchModel.state != .installed { missing.insert(.meaning) }
        if pictureModel.state != .installed { missing.insert(.pictures) }
        if rerankerModel.state != .installed { missing.insert(.ranking) }
        return missing
    }

    /// Reads where every index stands.
    func indexingProgress() async throws -> IndexingProgress {
        #if DEBUG
        if let stageIndexingProgress { return stageIndexingProgress }
        #endif
        let text = try await library.textProgress()
        let entryCount = try await library.entryCount(after: 0)
        // The index of words lacks entries only while it is being made again; otherwise
        // each search brings it up to date first.
        let wordsMissing = await library.wordIndexProgress().map { $0.totalCount - $0.addedCount } ?? 0
        var speech = IndexingProgress.Stage.checking
        if transcriptionModel.state == .installed {
            let progress = try await library.speechProgress()
            speech = .counted(.init(done: progress.read, total: progress.total))
        }
        var pictures = IndexingProgress.Stage.checking
        if pictureModel.state == .installed {
            let progress = try await library.pictureProgress()
            pictures = .counted(.init(done: progress.lookedAt, total: progress.total))
        }
        return IndexingProgress(
            text: .init(done: text.read, total: text.total),
            speech: speech,
            words: .init(done: max(entryCount - wordsMissing, 0), total: entryCount),
            meaning: try await semanticIndex.stage(),
            pictures: pictures
        )
    }
}
