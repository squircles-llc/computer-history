import Foundation

/// The last check of what the tools give an agent.
///
/// The library's queries choose among the permitted rows alone (`PermittedRows`). The gate
/// judges each item once more, by another way: in Swift, and by the records of the excluded
/// apps themselves, which it reads as the user does. The tools describe only what it has
/// passed (`Passed`), which nothing else can make.
///
/// A sentence can be transcribed again at any time, and its row can then hold other words.
/// So what is given is read in the same visit to the library (`Library.read(_:)`) as what it
/// is judged by.
nonisolated struct AgentGate: Sendable {
    /// The apps hidden from whoever asks.
    let excluded = Library.hiddenApps ?? .none

    /// An item an agent may be given.
    struct Passed<Item: Sendable>: Sendable {
        let item: Item

        fileprivate init(_ item: Item) { self.item = item }

        /// What an item holds may be given with it.
        func part<Part: Sendable>(_ part: (Item) -> Part) -> Passed<Part> { Passed<Part>(part(item)) }
    }

    /// The spans that may be given: those that name no excluded app and do not say when one
    /// was left out (`RecordedApp`) and, of what was said, those that no excluded app can have said.
    func pass(_ spans: [SpanRecord], in library: isolated Library) throws -> [Passed<SpanRecord>] {
        try pass(spans, of: { $0 }, in: library)
    }

    /// The items that may be given, each judged by the span it is of.
    func pass<Item: Sendable>(_ items: [Item], of span: (Item) -> SpanRecord, in library: isolated Library) throws -> [Passed<Item>] {
        // Judged the same way whether any app is excluded or none, which an agent cannot tell apart.
        let items = items.filter { !RecordedApp.tellsOfExclusion(kind: span($0).kind, value: span($0).value) }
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

    /// The stretches of recorded sound that touch the time from `start` to `end` and may be
    /// told of, oldest first. They are those of a library that never recorded an excluded
    /// app: none of its own track, and of a track that can hold any app's sound only what lies
    /// outside the times when an excluded app used sound, as if recording had stopped there.
    func sounds(from start: Date, to end: Date, in library: isolated Library) throws -> [Passed<SoundStretch>] {
        let named = try library.soundStretches(from: start, to: end).filter { !excluded.isExcluded($0.track.bundleID) }
        let shared = named.filter { Self.mayBeOfAnyApp($0.track) }
        var uses: [DateInterval] = []
        if let start = shared.map(\.startDate).min(), let end = shared.map({ $0.endDate ?? .distantFuture }).max() {
            uses = try excludedSoundTime(from: start, to: end, in: library)
        }
        return named.flatMap { Self.mayBeOfAnyApp($0.track) ? Self.parts(of: $0, outside: uses) : [$0] }
            .filter { $0.startDate <= end && $0.endDate ?? .distantFuture > start }
            .sorted { $0.startDate < $1.startDate }
            .map(Passed.init)
    }

    /// What is left of a sound without the stretches, which are in order and apart.
    private static func parts(of sound: SoundStretch, outside stretches: [DateInterval]) -> [SoundStretch] {
        let end = sound.endDate ?? .distantFuture
        var parts: [SoundStretch] = []
        var rest = sound
        for stretch in stretches where stretch.end > rest.startDate && stretch.start < end {
            if stretch.start > rest.startDate {
                var part = rest
                part.endDate = stretch.start
                parts.append(part)
            }
            guard stretch.end < end else { return parts }
            rest.startDate = stretch.end
        }
        return parts + [rest]
    }

    func pass(_ events: [EventRecord]) -> [Passed<EventRecord>] {
        events.filter { !RecordedApp.isExcluded(kind: $0.kind, identifier: $0.identifier, value: $0.value, by: excluded) }.map(Passed.init)
    }

    /// Whether a picture may be given: no excluded app was in front or had a window on
    /// screen as it was taken, and the log can still say so.
    func passes(_ frame: FrameReference, in library: isolated Library) throws -> Bool {
        guard !excluded.isExcluded(frame.bundleID),
              try !incompleteLog(in: library).contains(where: { $0.start <= frame.date && frame.date < $0.end }) else { return false }
        return try !Library.$hiddenApps.withValue(nil) {
            try library.spans(from: frame.date, to: frame.date, kinds: [SpanRecord.windowKind])
        }.contains(where: isExcluded)
    }

    /// The pictures taken from `start` to `end` that may be given, each with the displays connected then.
    func pictures(from start: Date, to end: Date, in library: isolated Library) throws -> [Passed<(frame: FrameReference, displays: ConnectedDisplays)>] {
        try library.frames(from: start, to: end).filter { try passes($0, in: library) }.map { Passed((frame: $0, displays: try library.connectedDisplays(at: $0.date))) }
    }

    /// When the log does not tell everything about the excluded apps. Deleting recordings
    /// takes their windows and their uses of sound along up to a time, while a picture or a
    /// sentence from just before it can stay. No recorded end is less certain than a
    /// checkpoint of the log, so one that went can have lasted that much longer.
    private func incompleteLog(in library: isolated Library) throws -> [DateInterval] {
        try library.deletedPeriods().map { DateInterval(start: $0.start, end: $0.end.addingTimeInterval(ActivityRecorder.checkpointInterval)) }
    }

    /// What is held about a moment, as an agent may be given it.
    struct PassedMoment: Sendable {
        /// The picture of each display, that of the display in use first.
        let pictures: [Passed<MomentRecord.Frame>]
        let displays: ConnectedDisplays
        let windows: [Passed<(span: SpanRecord, value: WindowValue)>]
        let windowText: Passed<MomentRecord.WindowText>?
        let states: [Passed<SpanRecord>]
        let speech: [Passed<MomentRecord.Speech>]
        let sounds: [Passed<SoundStretch>]
        let events: [Passed<EventRecord>]
        let markers: [Date]
    }

    /// What names no app (a key, typed text, what was selected or copied) is given, also
    /// while an excluded app was on screen.
    /// - Parameter reach: How far before and after the moment what was said and done is given, in seconds.
    func moment(at date: Date, reach: TimeInterval, in library: isolated Library) throws -> PassedMoment {
        let moment = try library.moment(at: date, reach: reach)
        let active = moment.frame?.displayID ?? moment.windows.first { $0.value.isFront }?.value.displayID
        // While the display in use is not known, its last picture would pass for one of another display.
        let others = try active.map { try library.framesOnOtherDisplays(than: $0, at: date) } ?? []
        let frames = [moment.frame].compactMap(\.self) + others
        return PassedMoment(
            pictures: try frames.filter { try passes($0.reference, in: library) }.map(Passed.init),
            displays: try library.connectedDisplays(at: date),
            windows: try pass(moment.windows, of: \.span, in: library),
            windowText: try pass([moment.windowText].compactMap(\.self), of: \.span, in: library).first,
            states: try pass(states(of: moment, in: library), in: library),
            speech: try pass(moment.speech, of: \.span, in: library),
            sounds: try sounds(from: moment.surroundings.start, to: moment.surroundings.end, in: library),
            events: pass(try library.typing(underWayAt: moment.surroundings.start) + moment.events), markers: moment.markers
        )
    }

    /// The states that held at a moment, and those that began or ended near it. What was in
    /// front, what was said and why nothing was recorded are told of the time around apart.
    private func states(of moment: MomentRecord, in library: isolated Library) throws -> [SpanRecord] {
        let held = moment.spans.filter { $0.kind != SpanRecord.windowKind && $0.kind != WindowContentSource.kind }
        let toldApart: Set<String> = [
            SpanRecord.windowKind, WindowContentSource.kind, SpanRecord.speechKind, SpanRecord.unavailableKind,
            SessionStateSource.screenLockedKind, SessionStateSource.asleepKind, SessionStateSource.displaysAsleepKind,
        ]
        let known = Set(moment.spans.map(\.id))
        return held + (try library.spans(from: moment.surroundings.start, to: moment.surroundings.end).filter {
            !known.contains($0.id) && !toldApart.contains($0.kind)
        })
    }

    /// The results of a search that may be given, at most `limit`.
    func pass(_ results: [SearchResult], limit: Int, in library: isolated Library) throws -> [Passed<SearchResult>] {
        var passed: [Passed<SearchResult>] = []
        for result in results where passed.count < limit {
            if try passes(result, in: library) { passed.append(Passed(result)) }
        }
        return passed
    }

    private func passes(_ result: SearchResult, in library: isolated Library) throws -> Bool {
        if excluded.isExcluded(result.interaction?.value.bundleID) { return false }
        if let frame = result.frame, try !passes(frame, in: library) { return false }
        if excluded.isExcluded(result.bundleID) { return false }
        if case .span(let id) = result.id {
            return try !pass(library.spans(from: result.date, to: result.date).filter { $0.id == id }, in: library).isEmpty
        }
        guard case .speech(let id) = result.id else { return true }
        let sentences = try library.spans(from: result.date, to: result.date, kinds: [SpanRecord.speechKind]).filter { $0.id == id }
        guard let sentence = try pass(sentences, in: library).first else { return false }
        // The passage is given with the result, so it has to be what this sentence says now.
        guard let passage = result.passageID else { return true }
        let reading = (try? JSONDecoder().decode(SpeechValue.self, from: Data(sentence.item.value.utf8)))?.reading
        return try reading.map { try library.readings(ofPassage: passage).contains($0) } ?? false
    }

    private func isExcluded(_ span: SpanRecord) -> Bool {
        RecordedApp.isExcluded(kind: span.kind, identifier: span.identifier, value: span.value, by: excluded)
    }

    /// Whether the span is speech on a track that can hold any app's sound with nothing to
    /// say which: what the microphones heard, and what the Mac played with every app together.
    private static func mayBeOfAnyApp(_ span: SpanRecord) -> Bool {
        span.kind == SpanRecord.speechKind && span.identifier.flatMap { SoundTrack(kind: $0, bundleID: nil) }.map(mayBeOfAnyApp) == true
    }

    private static func mayBeOfAnyApp(_ track: SoundTrack) -> Bool { track == .microphone || track == .mixed }

    /// The times when an excluded app used a microphone or played sound, each with its full
    /// uncertainty, of what touches the time asked for, in order and apart. Playback keeps
    /// these tracks silent then, so no answer gives what was said on them.
    private func excludedSoundTime(from start: Date, to end: Date, in library: isolated Library) throws -> [DateInterval] {
        // No recorded start or end is less certain than a checkpoint of the log.
        let margin = ActivityRecorder.checkpointInterval
        let uses = try Library.$hiddenApps.withValue(nil) {
            try library.spans(
                from: start.addingTimeInterval(-margin), to: end.addingTimeInterval(margin),
                kinds: [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind]
            )
        }.filter(isExcluded).map { use in
            let start = use.startDate.addingTimeInterval(-use.resolution)
            return DateInterval(start: start, end: max(start, use.endDate?.addingTimeInterval(use.resolution) ?? .distantFuture))
        }
        // Where the log no longer says who used sound, any excluded app can have.
        return Library.merged(try uses + incompleteLog(in: library))
    }
}
