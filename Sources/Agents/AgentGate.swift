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
    /// screen as it was taken, and the log can still say so.
    func passes(_ frame: FrameReference, in library: isolated Library) throws -> Bool {
        guard !excluded.isExcluded(frame.bundleID), try frame.date >= beginningOfCompleteLog(in: library) else { return false }
        return try library.excludedWindow(from: frame.date, to: frame.date, excluding: excluded.identifiers) == nil
    }

    /// When the log begins to tell everything about the excluded apps. Deleting old recordings
    /// takes their windows and their uses of sound along up to a time, while a picture or a
    /// sentence from just before it can stay. No recorded end is less certain than a
    /// checkpoint of the log, so one that went can have lasted that much longer.
    private func beginningOfCompleteLog(in library: isolated Library) throws -> Date {
        guard excluded != .none, let end = try library.deletedPeriods().map(\.end).max() else { return .distantPast }
        return end.addingTimeInterval(ActivityRecorder.checkpointInterval)
    }

    /// What is held about a moment, as an agent may be given it.
    struct PassedMoment: Sendable {
        /// The moment's picture, also when an excluded app hides it. There is none where the
        /// log no longer says who was on screen.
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
        var picture = moment.frame
        if let frame = picture?.reference, try frame.date < beginningOfCompleteLog(in: library) { picture = nil }
        if let frame = picture?.reference, !isHidden { isHidden = try !passes(frame, in: library) }
        return PassedMoment(
            picture: picture, isPictureHidden: isHidden,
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

    /// The last of the moments of a passage at which an agent may be shown it, and whether the
    /// passage's own times may be given with it; `nil` when there is none. What was typed or
    /// shown is judged by the library's query, and a sentence and a picture's text here as well.
    /// The passage's times count every sentence and picture, also those that are not given.
    func last(
        of passage: PassageRecord, at moments: [SearchMoment], in library: isolated Library
    ) throws -> (date: Date, givesPassageTimes: Bool)? {
        guard excluded != .none else { return moments.map(\.date).max().map { ($0, true) } }
        let beginning = try beginningOfCompleteLog(in: library)
        let last = try moments.filter { moment in
            if let id = moment.speechID { return try sentence(id, at: moment.date, in: library) != nil }
            return moment.source != .recognition || moment.date >= beginning
        }.map(\.date).max()
        let isWhole = moments.allSatisfy { $0.speechID == nil } && passage.firstDate.map { $0 >= beginning } != false
        return last.map { ($0, isWhole) }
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
        ).filter(isExcluded).map { use in
            let start = use.startDate.addingTimeInterval(-use.resolution)
            return DateInterval(start: start, end: max(start, use.endDate?.addingTimeInterval(use.resolution) ?? .distantFuture))
        }
        // Where the log no longer says who used sound, any excluded app can have.
        return Library.merged(try uses + [DateInterval(start: .distantPast, end: beginningOfCompleteLog(in: library))])
    }
}
