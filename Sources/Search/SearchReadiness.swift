import Foundation

/// What Settings says about whether everything recorded can be searched yet, in the words
/// of someone who uses the app: for each kind of work that prepares recordings for search,
/// how much is left, and for all of it how far it has come. No time is said: the work that
/// catches up runs when the system's background scheduler lets it, so a rate seen for a
/// while does not tell when it ends.
nonisolated struct SearchReadiness: Equatable {
    /// A kind of work that prepares recordings for search, by what search finds with it.
    enum Kind: String, CaseIterable, Sendable {
        /// The text read in pictures of the screen.
        case text
        /// What was said in recorded sound.
        case speech
        /// The index of words.
        case words
        /// Text found by its meaning.
        case meaning
        /// What pictures show.
        case pictures
        /// The order of results by relevance.
        case ranking
    }

    /// Where a kind of work stands.
    enum Work: Equatable, Sendable {
        /// This many things are still to be done.
        enum Unit: Sendable { case pictures, recordings, passages }
        case left(Int, Unit)
        /// Being made again; this much of it is done, 0 to 1.
        case rebuilding(Double)
        case upToDate
        /// Not counted yet.
        case checking
        /// Its model is not installed, so nothing is done.
        case needsModel
    }

    /// Where each kind stands.
    let work: [Kind: Work]
    let fraction: Double?

    static let checking = SearchReadiness(nil)

    init(_ progress: IndexingProgress?, missing: Set<Kind> = []) {
        guard let progress else {
            fraction = nil
            work = Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, missing.contains($0) ? Work.needsModel : .checking) })
            return
        }
        var work: [Kind: Work] = [:]
        var done = 0, total = 0
        func counted(_ count: IndexingProgress.Count, _ unit: Work.Unit) -> Work {
            done += min(count.done, count.total)
            total += count.total
            let left = count.total - min(count.done, count.total)
            return left > 0 ? .left(left, unit) : .upToDate
        }
        func stage(_ stage: IndexingProgress.Stage, _ kind: Kind, _ unit: Work.Unit) -> Work {
            if missing.contains(kind) { return .needsModel }
            return switch stage {
            case .counted(let count): counted(count, unit)
            case .checking: .checking
            }
        }
        work[.text] = counted(progress.text, .pictures)
        work[.speech] = stage(progress.speech, .speech, .recordings)
        // The index of words lacks text only while it is being made again.
        if progress.words.done < progress.words.total {
            done += progress.words.done
            total += progress.words.total
            work[.words] = .rebuilding(progress.words.fraction)
        } else {
            work[.words] = .upToDate
        }
        work[.meaning] = stage(progress.meaning, .meaning, .passages)
        work[.pictures] = stage(progress.pictures, .pictures, .pictures)
        work[.ranking] = missing.contains(.ranking) ? .needsModel : .upToDate
        self.work = work
        let isWorking = work.values.contains { if case .left = $0 { true } else if case .rebuilding = $0 { true } else { false } }
        fraction = isWorking && total > 0 ? Double(done) / Double(total) : nil
    }

    /// A missing capability has a status even when no indexing work can run.
    var showsStatus: Bool { value != nil }

    /// What the whole is doing, said over its bar while there is work (`fraction`); the
    /// kinds' rows say how much is left.
    var value: String? {
        if fraction == nil {
            if work.values.contains(.needsModel) { return Self.needsModelText }
            return work.values.contains(.checking) ? Self.checkingText : nil
        }
        return String(localized: "Preparing recordings for search…", comment: "In Settings, Search: over the bar of the row that shows how far the recordings are prepared for search, while they are.")
    }

    /// Where a kind stands, in words: how much is left, counted in what the kind works on.
    func value(of kind: Kind) -> String {
        switch work[kind] ?? .checking {
        case .left(let left, let unit):
            switch unit {
            case .pictures: String(localized: "\(left) pictures left", comment: "In Settings, Search: how many pictures of the screen are still to be read for their text, or to be looked at for what they show.")
            case .recordings: String(localized: "\(left) recordings left", comment: "In Settings, Search: how many recordings of sound are still to be turned into text.")
            case .passages: String(localized: "\(left) passages left", comment: "In Settings, Search: how many pieces of recorded text are still to be prepared for search.")
            }
        case .rebuilding(let fraction): fraction.formatted(.percent.precision(.fractionLength(0)))
        case .upToDate: Self.upToDateText
        case .checking: Self.checkingText
        case .needsModel: Self.needsModelText
        }
    }

    private static var needsModelText: String { String(localized: "Model Not Downloaded", comment: "In Settings, Search: the status when a model needed for search is missing.") }
    private static var checkingText: String { String(localized: "Checking…", comment: "While waiting for a permission or checking the progress of search preparation.") }
    private static var upToDateText: String { String(localized: "Up to Date", comment: "In Settings, Search: the state of one kind of the work that prepares recordings for search, when nothing of it is left to do.") }
}
