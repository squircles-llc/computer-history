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
            work.append("Reading the text in \(Self.count(left, "picture", "pictures")) of the screen")
        }
        fractions.append(text.fraction)
        var missing: [String] = []
        if case .counted(let speech) = progress.speech {
            if let left = left(speech) { work.append("Transcribing \(Self.count(left, "audio recording", "audio recordings"))") }
            fractions.append(speech.fraction)
        } else if progress.speech == .needsModel {
            missing.append("what was said")
        }
        // The index of words lacks text only while it is being made again.
        if let left = left(progress.words), left > 0 {
            work.append("Updating the search index")
            fractions.append(progress.words.fraction)
        }
        if case .counted(let meaning) = progress.meaning {
            if let left = left(meaning) {
                work.append("Preparing \(Self.count(left, "piece", "pieces")) of text so search can find similar wording")
            }
            fractions.append(meaning.fraction)
        } else if progress.meaning == .needsModel {
            missing.append("similar wording")
        }
        if case .counted(let pictures) = progress.pictures {
            if let left = left(pictures) {
                work.append("Looking at \(Self.count(left, "picture", "pictures")) of the screen to find what they show")
            }
            fractions.append(pictures.fraction)
        } else if progress.pictures == .needsModel {
            missing.append("what pictures show")
        }

        self.work = work
        if work.isEmpty {
            headline = "Everything recorded can be searched."
            fraction = nil
            timeRemaining = nil
        } else {
            headline = "Preparing recordings for search…"
            fraction = fractions.reduce(0, +) / Double(fractions.count)
            timeRemaining = secondsRemaining.map(Self.duration) ?? (isEstimating ? "Estimating time remaining…" : nil)
        }
        needsDownload = missing.isEmpty ? nil
            : "Search doesn’t include \(Self.list(missing)) until \(missing.count == 1 ? "its model is" : "their models are") installed."
    }

    private static func count(_ value: Int, _ one: String, _ many: String) -> String {
        value == 1 ? "1 \(one)" : "\(value.formatted()) \(many)"
    }

    /// "a", "a or b", "a, b, or c", as the Apple Style Guide writes a series.
    private static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) or \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", or " + items[items.count - 1]
        }
    }

    /// "Less than a minute remaining", "About 12 minutes remaining", "About 3 hours remaining",
    /// the way the Finder says how long a copy takes.
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return "Less than a minute remaining" }
        if minutes == 1 { return "About 1 minute remaining" }
        if minutes < 90 { return "About \(minutes) minutes remaining" }
        let hours = Int((seconds / 3600).rounded())
        return hours == 1 ? "About 1 hour remaining" : "About \(hours) hours remaining"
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
