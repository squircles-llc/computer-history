import Foundation

/// What Settings says about whether everything recorded can be searched yet, in the words
/// of someone who uses the app: for each kind of work that prepares recordings for search,
/// how much is left, and for all of it how far it has come and about how long it takes.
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
    /// How much of the preparing is done, 0 to 1; `nil` when nothing is left to do.
    let fraction: Double?
    /// About how long the preparing takes still; `nil` when there is nothing left, or
    /// when it cannot be told.
    let timeRemaining: String?

    /// Before the first reading: nothing is counted yet.
    static let checking = SearchReadiness(work: Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, Work.checking) }), fraction: nil, timeRemaining: nil)

    private init(work: [Kind: Work], fraction: Double?, timeRemaining: String?) {
        self.work = work
        self.fraction = fraction
        self.timeRemaining = timeRemaining
    }

    /// - Parameters:
    ///   - secondsRemaining: The estimate of `SearchReadinessEstimate`; `nil` while there is none.
    ///   - isEstimating: Whether an estimate may still come.
    init(_ progress: IndexingProgress, secondsRemaining: TimeInterval? = nil, isEstimating: Bool = false) {
        var work: [Kind: Work] = [:]
        var fractions: [Double] = []
        func counted(_ count: IndexingProgress.Count) -> Work {
            fractions.append(count.fraction)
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
            fractions.append(progress.words.fraction)
            work[.words] = .rebuilding(progress.words.fraction)
        } else {
            work[.words] = .upToDate
        }
        work[.meaning] = stage(progress.meaning)
        work[.pictures] = stage(progress.pictures)
        self.work = work
        let isWorking = work.values.contains { if case .left = $0 { true } else if case .rebuilding = $0 { true } else { false } }
        if isWorking {
            fraction = fractions.reduce(0, +) / Double(fractions.count)
            timeRemaining = secondsRemaining.map(Self.duration)
                ?? (isEstimating ? String(localized: "Estimating time remaining…", comment: "In Settings, until the app can tell how long preparing for search takes.") : nil)
        } else {
            fraction = nil
            timeRemaining = nil
        }
    }

    /// Whether any kind is still being counted.
    private var isChecking: Bool { work.values.contains(.checking) }

    /// The state of the whole in a word or two.
    var value: String {
        if fraction != nil { return String(localized: "search.status.preparing", defaultValue: "Preparing…", comment: "In Settings, Search: the state of the row Status while recordings are being prepared for search.") }
        return isChecking ? Self.checkingText : Self.upToDateText
    }

    /// What is said under the state of the whole: about how long the preparing takes, or
    /// that nothing is left; `nil` while a kind waits for its model or is being counted.
    var note: String? {
        if fraction != nil { return timeRemaining }
        return work.values.allSatisfy { $0 == .upToDate } ? String(localized: "Everything recorded can be searched.", comment: "In Settings: nothing is left to prepare for search.") : nil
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

    /// "Less than a minute remaining", "About 12 minutes remaining", "About 3 hours remaining",
    /// the way the Finder says how long a copy takes.
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return String(localized: "Less than a minute remaining", comment: "In Settings: how long preparing for search still takes.") }
        // Whole minutes under an hour and a half, then whole hours, in the locale's words.
        let rounded: Duration = minutes < 90 ? .seconds(minutes * 60) : .seconds(Int((seconds / 3600).rounded()) * 3600)
        let length = rounded.formatted(.units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 1))
        return String(localized: "About \(length) remaining", comment: "In Settings: about how long preparing for search still takes. The placeholder is a length of time, such as 12 minutes or 3 hours.")
    }
}

/// Estimates how long the preparing still takes from how fast it went while Settings
/// showed it. The stages run side by side, so the longest of them is the estimate.
nonisolated struct SearchReadinessEstimate {
    private struct Sample {
        let date: Date
        let done: [Int]
    }

    private var first: Sample?
    /// How long a rate is watched before it is trusted.
    static let settling: TimeInterval = 10

    /// The counts of the stages that are counted, each as (done, total).
    private static func counts(_ progress: IndexingProgress) -> [(done: Int, total: Int)] {
        var counts = [(progress.text.done, progress.text.total), (progress.words.done, progress.words.total)]
        for stage in [progress.speech, progress.meaning, progress.pictures] {
            if case .counted(let count) = stage { counts.append((count.done, count.total)) } else { counts.append((0, 0)) }
        }
        return counts
    }

    /// Takes a reading, and gives the seconds left when they can be told, and whether an
    /// estimate may still come.
    mutating func update(_ progress: IndexingProgress, at date: Date = .now) -> (seconds: TimeInterval?, isEstimating: Bool) {
        let counts = Self.counts(progress)
        guard let first, first.done.count == counts.count else {
            first = Sample(date: date, done: counts.map(\.done))
            return (nil, true)
        }
        let elapsed = date.timeIntervalSince(first.date)
        guard elapsed >= Self.settling else { return (nil, true) }
        var longest: TimeInterval = 0
        for (index, count) in counts.enumerated() where count.total > count.done {
            let rate = Double(count.done - first.done[index]) / elapsed
            // A stage that did not move cannot be told; nor, then, can the whole.
            guard rate > 0 else { return (nil, false) }
            longest = max(longest, Double(count.total - count.done) / rate)
        }
        return (longest, false)
    }
}
