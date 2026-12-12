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
    }

    /// Where a kind of work stands.
    enum Work: Equatable, Sendable {
        /// This many things are still to be done.
        case left(Int)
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
    /// How many things of every kind that is counted are done, and how many there are:
    /// the bar's fraction.
    private let done: Int
    private let total: Int
    /// How much of the preparing is done, 0 to 1; `nil` when nothing is left to do.
    let fraction: Double?

    /// Before the first reading: nothing is counted yet.
    static let checking = SearchReadiness(work: Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, Work.checking) }), done: 0, total: 0, fraction: nil)

    private init(work: [Kind: Work], done: Int, total: Int, fraction: Double?) {
        self.work = work
        self.done = done
        self.total = total
        self.fraction = fraction
    }

    init(_ progress: IndexingProgress) {
        var work: [Kind: Work] = [:]
        var done = 0, total = 0
        func counted(_ count: IndexingProgress.Count) -> Work {
            done += min(count.done, count.total)
            total += count.total
            let left = count.total - min(count.done, count.total)
            return left > 0 ? .left(left) : .upToDate
        }
        func stage(_ stage: IndexingProgress.Stage) -> Work {
            switch stage {
            case .counted(let count): counted(count)
            case .checking: .checking
            case .needsModel: .needsModel
            }
        }
        work[.text] = counted(progress.text)
        work[.speech] = stage(progress.speech)
        // The index of words lacks text only while it is being made again.
        if progress.words.done < progress.words.total {
            done += progress.words.done
            total += progress.words.total
            work[.words] = .rebuilding(progress.words.fraction)
        } else {
            work[.words] = .upToDate
        }
        work[.meaning] = stage(progress.meaning)
        work[.pictures] = stage(progress.pictures)
        self.work = work
        let isWorking = work.values.contains { if case .left = $0 { true } else if case .rebuilding = $0 { true } else { false } }
        self.done = done
        self.total = total
        fraction = isWorking && total > 0 ? Double(done) / Double(total) : nil
    }

    /// Whether any kind is still being counted.
    private var isChecking: Bool { work.values.contains(.checking) }

    /// The state of the whole in a word or two.
    var value: String {
        if fraction != nil { return String(localized: "Preparing recordings for search…", comment: "In Settings, Search: over the bar of the row that shows how far the recordings are prepared for search, while they are.") }
        return isChecking ? Self.checkingText : Self.upToDateText
    }

    /// What is said under the state of the whole once nothing is left; `nil` otherwise:
    /// while there is work, the bar says how far it came and the kinds' rows how much is left.
    var note: String? {
        work.values.allSatisfy { $0 == .upToDate } ? String(localized: "Everything recorded can be searched.", comment: "In Settings: nothing is left to prepare for search.") : nil
    }

    /// Where a kind stands, in words: how much is left, counted in what the kind works on.
    func value(of kind: Kind) -> String {
        switch work[kind] ?? .checking {
        case .left(let left):
            switch kind {
            case .text, .pictures: String(localized: "\(left) pictures left", comment: "In Settings, Search: how many pictures of the screen are still to be read for their text, or to be looked at for what they show.")
            case .speech: String(localized: "\(left) recordings left", comment: "In Settings, Search: how many recordings of sound are still to be turned into text.")
            case .words, .meaning: String(localized: "\(left) passages left", comment: "In Settings, Search: how many pieces of recorded text are still to be prepared for search.")
            }
        case .rebuilding(let fraction): fraction.formatted(.percent.precision(.fractionLength(0)))
        case .upToDate: Self.upToDateText
        case .checking: Self.checkingText
        case .needsModel: String(localized: "Model Not Downloaded", comment: "In Settings, Search: the state of a kind of work that prepares recordings for search, when the model it needs is not on this Mac.")
        }
    }

    private static var checkingText: String { String(localized: "Checking…", comment: "In Settings, while the app counts what is still to be prepared for search.") }
    private static var upToDateText: String { String(localized: "Up to Date", comment: "In Settings, Search: the state of the work that prepares recordings for search, or of one kind of it, when nothing is left to do.") }
}
