import Foundation

/// The last check of the spans and events the tools give an agent while apps are excluded.
///
/// The library's queries leave out what shows an excluded app. They do not know what one can
/// have said on a track that names no app. The gate judges a whole item, such as a complete
/// sentence, whatever part of it the agent asked for. The tools describe only what it has
/// passed (`Passed`), which nothing else can make.
///
/// A sentence can be transcribed again at any time, and its row can then hold other words.
/// So what is given is read in the same visit to the library (`Library.read(_:)`) as what it
/// is judged by.
nonisolated struct AgentGate: Sendable {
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
    func pass(_ spans: [SpanRecord], in library: isolated Library) throws -> [Passed<SpanRecord>] {
        try pass(spans, of: { $0 }, in: library)
    }

    /// The items that may be given, each judged by the span it is of.
    func pass<Item: Sendable>(_ items: [Item], of span: (Item) -> SpanRecord, in library: isolated Library) throws -> [Passed<Item>] {
        guard excluded != .none else { return items.map(Passed.init) }
        let named = items.filter { item in
            let span = span(item)
            return !RecordedApp.mentionsExcluded(kind: span.kind, identifier: span.identifier, value: span.value, by: excluded)
        }
        // The complete sentences can reach beyond the time that was asked for.
        let sentences = named.map(span).filter(Self.mayBeOfAnyApp)
        var uses: [DateInterval] = []
        if let start = sentences.map(\.startDate).min(), let end = sentences.map({ $0.endDate ?? .distantFuture }).max() {
            uses = try excludedSoundTime(from: start, to: end, in: library)
        }
        return named.filter { item in
            let span = span(item)
            return !Self.mayBeOfAnyApp(span) || !Self.meets(uses, span)
        }.map(Passed.init)
    }

    /// Whether the span meets one of the stretches, which are in order and apart: the last
    /// one that begins before it ends is the only one it can meet.
    private static func meets(_ stretches: [DateInterval], _ span: SpanRecord) -> Bool {
        let end = span.endDate ?? .distantFuture
        var low = 0, high = stretches.count
        while low < high {
            let middle = (low + high) / 2
            if stretches[middle].start < end { low = middle + 1 } else { high = middle }
        }
        return low > 0 && stretches[low - 1].end > span.startDate
    }

    func pass(_ events: [EventRecord]) -> [Passed<EventRecord>] {
        events.filter { !RecordedApp.isExcluded(kind: $0.kind, identifier: $0.identifier, value: $0.value, by: excluded) }.map(Passed.init)
    }

    /// Whether a picture may be given: no excluded app was in front or had a window on
    /// screen as it was taken.
    func passes(_ frame: FrameReference, in library: isolated Library) throws -> Bool {
        guard !excluded.isExcluded(frame.bundleID) else { return false }
        return try library.excludedWindow(from: frame.date, to: frame.date, excluding: excluded.identifiers) == nil
    }

    /// What is held about a moment, as an agent may be given it.
    struct PassedMoment: Sendable {
        /// The moment's picture, also when it may not be given.
        let picture: MomentRecord.Frame?
        let isPictureHidden: Bool
        let windows: [Passed<(span: SpanRecord, value: WindowValue)>]
        let windowText: Passed<MomentRecord.WindowText>?
        let states: [Passed<SpanRecord>]
        let speech: [Passed<MomentRecord.Speech>]
        let events: [Passed<EventRecord>]
        let markers: [Date]
    }

    /// Only what names an excluded app is left out, and what one can have said. What names
    /// no app (a key, typed text, what was selected or copied) is given, also while an
    /// excluded app was on screen.
    func moment(at date: Date, in library: isolated Library) throws -> PassedMoment {
        let moment = try library.moment(at: date)
        // A still can be older than the moment. What was on screen when it was taken decides for it.
        var isHidden = moment.windows.contains { excluded.isExcluded($0.value.bundleID) }
        if let frame = moment.frame?.reference, !isHidden { isHidden = try !passes(frame, in: library) }
        return PassedMoment(
            picture: moment.frame, isPictureHidden: isHidden,
            windows: try pass(moment.windows, of: \.span, in: library),
            windowText: try pass([moment.windowText].compactMap(\.self), of: \.span, in: library).first,
            states: try pass(moment.spans.filter { $0.kind != SpanRecord.windowKind && $0.kind != WindowContentSource.kind }, in: library),
            speech: try pass(moment.speech, of: \.span, in: library), events: pass(moment.events), markers: moment.markers
        )
    }

    /// The results of a search that may be given, at most `limit`. Where the one that leads
    /// the moments of a visit may not be, the first of them that may takes its place, when
    /// there is room for more than the results that lead on their own.
    func pass(_ results: [SearchResult], limit: Int, in library: isolated Library) throws -> [Passed<SearchResult>] {
        var passed: [(place: Int, result: SearchResult)] = []
        var hidden: [Int] = []
        for (place, result) in results.enumerated() where passed.count < limit {
            if try passes(result, in: library) { passed.append((place, result)) } else { hidden.append(place) }
        }
        for place in hidden where passed.count < limit {
            if let other = try results[place].others.first(where: { try passes($0, in: library) }) { passed.append((place, other)) }
        }
        return passed.sorted { $0.place < $1.place }.map { Passed($0.result) }
    }

    /// The last of the moments of a passage at which an agent may be shown it, and whether
    /// it was ever spoken; `nil` when there is none. What was typed or shown is judged by the
    /// library's query, and a sentence here as well.
    func last(of moments: [SearchMoment], in library: isolated Library) throws -> (date: Date, isSpoken: Bool)? {
        guard excluded != .none else { return moments.map(\.date).max().map { ($0, false) } }
        let last = try moments.filter { moment in
            try moment.speechID.map { try sentence($0, at: moment.date, in: library) != nil } ?? true
        }.map(\.date).max()
        return last.map { ($0, moments.contains { $0.speechID != nil }) }
    }

    private func passes(_ result: SearchResult, in library: isolated Library) throws -> Bool {
        if excluded.isExcluded(result.interaction?.value.bundleID) { return false }
        if let frame = result.frame, try !passes(frame, in: library) { return false }
        guard case .speech(let id) = result.id, excluded != .none else { return true }
        guard let sentence = try sentence(id, at: result.date, in: library) else { return false }
        // The passage is given with the result, so it has to be what this sentence says now.
        guard let passage = result.passageID else { return true }
        let reading = (try? JSONDecoder().decode(SpeechValue.self, from: Data(sentence.item.value.utf8)))?.reading
        return try reading.map { try library.readings(ofPassage: passage).contains($0) } ?? false
    }

    /// The sentence `id`, when it is being said at `date` and may be given.
    private func sentence(_ id: Int64, at date: Date, in library: isolated Library) throws -> Passed<SpanRecord>? {
        try pass(library.spans(from: date, to: date, kinds: [SpanRecord.speechKind]).filter { $0.id == id }, in: library).first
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
    /// uncertainty, of what touches the time asked for, in order and apart. Playback keeps
    /// these tracks silent then, so no answer gives what was said on them.
    private func excludedSoundTime(from start: Date, to end: Date, in library: isolated Library) throws -> [DateInterval] {
        // No recorded start or end is less certain than a checkpoint of the log.
        let margin = ActivityRecorder.checkpointInterval
        let uses = try library.spans(
            from: start.addingTimeInterval(-margin), to: end.addingTimeInterval(margin),
            kinds: [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind]
        ).filter(isExcluded)
        return Library.merged(uses.map { use in
            let start = use.startDate.addingTimeInterval(-use.resolution)
            return DateInterval(start: start, end: max(start, use.endDate?.addingTimeInterval(use.resolution) ?? .distantFuture))
        })
    }
}
