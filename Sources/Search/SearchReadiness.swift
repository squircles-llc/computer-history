import Foundation

/// What Settings says about whether everything recorded can be searched yet, in the words
/// of someone who uses the app: whether search is complete, what is still being prepared,
/// about how long that takes, and what waits for a model to be installed.
nonisolated struct SearchReadiness: Equatable {
    /// One line: whether everything can be searched, or that recordings are being prepared.
    let headline: String
    /// How much of the preparing is done, 0 to 1; `nil` when nothing is left to do.
    let fraction: Double?
    /// What is still being prepared, one line each.
    let work: [String]
    /// About how long the preparing takes still; `nil` when there is nothing left, or
    /// when it cannot be told.
    let timeRemaining: String?
    /// What search leaves out until a model is installed; `nil` when nothing.
    let needsDownload: String?

    /// - Parameters:
    ///   - secondsRemaining: The estimate of `SearchReadinessEstimate`; `nil` while there is none.
    ///   - isEstimating: Whether an estimate may still come.
    init(_ progress: IndexingProgress, secondsRemaining: TimeInterval? = nil, isEstimating: Bool = false) {
        var work: [String] = []
        var fractions: [Double] = []
        func left(_ count: IndexingProgress.Count) -> Int? {
            let left = count.total - min(count.done, count.total)
            return left > 0 ? left : nil
        }
        // Each stage the user can tell apart, by what it means for their searches.
        let text = progress.text
        if let left = left(text) {
            work.append(String(localized: "Reading the text in \(left) pictures of the screen", comment: "In Settings, a line of what is still being prepared for search: how many pictures of the screen still have their text read."))
        }
        fractions.append(text.fraction)
        var missing = Missing()
        if case .counted(let speech) = progress.speech {
            if let left = left(speech) {
                work.append(String(localized: "Transcribing \(left) audio recordings", comment: "In Settings, a line of what is still being prepared for search: how many recordings of sound are still to be turned into text."))
            }
            fractions.append(speech.fraction)
        } else if progress.speech == .needsModel {
            missing.insert(.speech)
        }
        // The index of words lacks text only while it is being made again.
        if let left = left(progress.words), left > 0 {
            work.append(String(localized: "Updating the search index", comment: "In Settings, a line of what is still being prepared for search."))
            fractions.append(progress.words.fraction)
        }
        if case .counted(let meaning) = progress.meaning {
            if let left = left(meaning) {
                work.append(String(localized: "Preparing \(left) pieces of text so search can find similar wording", comment: "In Settings, a line of what is still being prepared for search: how many pieces of text are still to be prepared for finding text by meaning."))
            }
            fractions.append(meaning.fraction)
        } else if progress.meaning == .needsModel {
            missing.insert(.meaning)
        }
        if case .counted(let pictures) = progress.pictures {
            if let left = left(pictures) {
                work.append(String(localized: "Looking at \(left) pictures of the screen to find what they show", comment: "In Settings, a line of what is still being prepared for search: how many pictures of the screen are still to be looked at for what they show."))
            }
            fractions.append(pictures.fraction)
        } else if progress.pictures == .needsModel {
            missing.insert(.pictures)
        }

        self.work = work
        if work.isEmpty {
            headline = String(localized: "Everything recorded can be searched.", comment: "In Settings: nothing is left to prepare for search.")
            fraction = nil
            timeRemaining = nil
        } else {
            headline = String(localized: "Preparing recordings for search…", comment: "In Settings, over the lines of what is still being prepared for search.")
            fraction = fractions.reduce(0, +) / Double(fractions.count)
            timeRemaining = secondsRemaining.map(Self.duration)
                ?? (isEstimating ? String(localized: "Estimating time remaining…", comment: "In Settings, until the app can tell how long preparing for search takes.") : nil)
        }
        needsDownload = Self.sentence(missing)
    }

    /// What search leaves out until a model is installed.
    private struct Missing: OptionSet {
        let rawValue: Int
        static let speech = Missing(rawValue: 1)
        static let meaning = Missing(rawValue: 2)
        static let pictures = Missing(rawValue: 4)
    }

    /// What search leaves out until its models are installed, each combination a sentence of
    /// its own, so that each language words it whole.
    private static func sentence(_ missing: Missing) -> String? {
        switch missing {
        case []: nil
        case .speech: String(localized: "Search doesn’t include what was said until its model is installed.", comment: "In Settings: what search leaves out until the transcription model is downloaded.")
        case .meaning: String(localized: "Search doesn’t include similar wording until its model is installed.", comment: "In Settings: what search leaves out until the search model is downloaded.")
        case .pictures: String(localized: "Search doesn’t include what pictures show until its model is installed.", comment: "In Settings: what search leaves out until the picture model is downloaded.")
        case [.speech, .meaning]: String(localized: "Search doesn’t include what was said or similar wording until their models are installed.", comment: "In Settings: what search leaves out until the transcription and search models are downloaded.")
        case [.speech, .pictures]: String(localized: "Search doesn’t include what was said or what pictures show until their models are installed.", comment: "In Settings: what search leaves out until the transcription and picture models are downloaded.")
        case [.meaning, .pictures]: String(localized: "Search doesn’t include similar wording or what pictures show until their models are installed.", comment: "In Settings: what search leaves out until the search and picture models are downloaded.")
        default: String(localized: "Search doesn’t include what was said, similar wording, or what pictures show until their models are installed.", comment: "In Settings: what search leaves out until the transcription, search and picture models are downloaded.")
        }
    }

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
