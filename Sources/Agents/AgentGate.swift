import Foundation

/// The last check of the spans and events the tools give an agent while apps are excluded.
///
/// The library's queries leave out what shows an excluded app. They do not know what one can
/// have said on a track that names no app. The gate judges a whole item, such as a complete
/// sentence, whatever part of it the agent asked for. The tools describe only what it has
/// passed (`Passed`), which nothing else can make.
nonisolated struct AgentGate: Sendable {
    let library: Library
    let excluded: ExcludedApps

    /// An item an agent may be given.
    struct Passed<Item: Sendable>: Sendable {
        let item: Item

        fileprivate init(_ item: Item) { self.item = item }

        /// What an item holds may be given with it.
        func part<Part: Sendable>(_ part: (Item) -> Part) -> Passed<Part> { Passed<Part>(part(item)) }
    }

    /// The spans that may be given: those that name no excluded app (`RecordedApp`) and, of
    /// what was said, those that no excluded app can have said.
    func pass(_ spans: [SpanRecord]) async throws -> [Passed<SpanRecord>] {
        try await pass(spans) { $0 }
    }

    /// The items that may be given, each judged by the span it is of.
    func pass<Item: Sendable>(_ items: [Item], of span: (Item) -> SpanRecord) async throws -> [Passed<Item>] {
        guard excluded != .none else { return items.map(Passed.init) }
        let named = items.filter { !isExcluded(span($0)) }
        // The complete sentences can reach beyond the time that was asked for.
        let sentences = named.map(span).filter(Self.mayBeOfAnyApp)
        var uses: [DateInterval] = []
        if let start = sentences.map(\.startDate).min(), let end = sentences.map({ $0.endDate ?? .distantFuture }).max() {
            uses = try await excludedSoundTime(from: start, to: end)
        }
        return named.filter { item in
            let span = span(item)
            return !Self.mayBeOfAnyApp(span) || !uses.contains { $0.start < span.endDate ?? .distantFuture && $0.end > span.startDate }
        }.map(Passed.init)
    }

    func pass(_ events: [EventRecord]) -> [Passed<EventRecord>] {
        events.filter { !RecordedApp.isExcluded(kind: $0.kind, identifier: $0.identifier, value: $0.value, by: excluded) }.map(Passed.init)
    }

    /// Whether a picture may be given: no excluded app was in front or had a window on
    /// screen as it was taken.
    func passes(_ frame: FrameReference) async throws -> Bool {
        guard !excluded.isExcluded(frame.bundleID) else { return false }
        return try await library.excludedWindow(from: frame.date, to: frame.date, excluding: excluded.identifiers) == nil
    }

    /// The results of a search that may be given, at most `limit`. Where the one that leads
    /// the moments of a visit may not be, the first of them that may takes its place.
    func pass(_ results: [SearchResult], limit: Int) async throws -> [Passed<SearchResult>] {
        var passed: [Passed<SearchResult>] = []
        for result in results where passed.count < limit {
            for moment in [result] + result.others {
                guard try await passes(moment) else { continue }
                passed.append(Passed(moment))
                break
            }
        }
        return passed
    }

    /// The last time at which an agent may be shown a passage, and whether it was ever
    /// spoken; `nil` when there is no such time. What was typed or shown is judged by the
    /// library's query, and a sentence here as well.
    func lastMoment(of passage: PassageRecord) async throws -> (date: Date, isSpoken: Bool)? {
        guard excluded != .none else { return passage.lastDate.map { ($0, false) } }
        var last: Date?, isSpoken = false
        for moment in try await library.moments(ofPassage: passage.id, excluding: excluded) {
            if let sentence = moment.speechID {
                isSpoken = true
                guard try await passes(sentence: sentence, at: moment.date) else { continue }
            }
            last = max(last ?? moment.date, moment.date)
        }
        return last.map { ($0, isSpoken) }
    }

    private func passes(_ result: SearchResult) async throws -> Bool {
        if excluded.isExcluded(result.interaction?.value.bundleID) { return false }
        if let frame = result.frame, try await !passes(frame) { return false }
        guard case .speech(let id) = result.id else { return true }
        return try await passes(sentence: id, at: result.date)
    }

    /// Whether the sentence `id`, which was being said at `date`, may be given.
    private func passes(sentence id: Int64, at date: Date) async throws -> Bool {
        guard excluded != .none else { return true }
        let sentences = try await library.spans(from: date, to: date, kinds: [SpanRecord.speechKind]).filter { $0.id == id }
        return try await !pass(sentences).isEmpty
    }

    private func isExcluded(_ span: SpanRecord) -> Bool {
        RecordedApp.isExcluded(kind: span.kind, identifier: span.identifier, value: span.value, by: excluded)
    }

    /// Whether the span is speech on a track that can hold any app's sound with nothing to
    /// say which: what the microphones heard, and what the Mac played with every app together.
    private static func mayBeOfAnyApp(_ span: SpanRecord) -> Bool {
        span.kind == SpanRecord.speechKind && [SoundTrack.microphone.kind, SoundTrack.mixed.kind].contains(span.identifier)
    }

    /// The times when an excluded app used a microphone or played sound, each with its full
    /// uncertainty, of what touches the time asked for. Playback keeps these tracks silent
    /// then, so no answer gives what was said on them.
    private func excludedSoundTime(from start: Date, to end: Date) async throws -> [DateInterval] {
        // No recorded start or end is less certain than a checkpoint of the log.
        let margin = ActivityRecorder.checkpointInterval
        let uses = try await library.spans(
            from: start.addingTimeInterval(-margin), to: end.addingTimeInterval(margin),
            kinds: [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind]
        ).filter(isExcluded)
        return uses.map { use in
            let start = use.startDate.addingTimeInterval(-use.resolution)
            return DateInterval(start: start, end: max(start, use.endDate?.addingTimeInterval(use.resolution) ?? .distantFuture))
        }
    }
}
