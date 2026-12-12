import AppKit
import UniformTypeIdentifiers

/// What the moment's info shows, in words, in levels: what the moment is (the window, its site
/// or document, the time) and one line of what was happening then; then groups, each with a
/// summary of what is in it (what was said, what was done around it, the text there was, the
/// other windows, the states of the Mac, the rest of the record as details). A group with
/// nothing in it is left out. Unknown is said to be unknown, an approximate time is said to
/// be approximate, and a source that was not available is listed with its reason.
///
/// It holds what is shown and nothing else, so two descriptions are equal when the info of
/// one moment looks as the info of the other: times are held as the info writes them, to the
/// second, and how far something was from the moment only as the headline says it.
struct MomentDescription: Equatable {
    /// What the moment is: the window in front and when.
    struct Header: Equatable {
        /// `nil` when no window in front was recorded.
        let bundleID: String?
        let title: String
        /// The site or the document the window showed, or the app when the title names neither.
        let subtitle: String?
        /// The host of the page shown, whose icon stands beside the subtitle.
        let host: String?
        let time: String
        let hasMarker: Bool
    }

    /// A state of the Mac that changes what the moment was.
    struct StateLine: Equatable {
        /// The span the state was read from.
        let spanID: Int64
        let symbolName: String
        let text: String
        /// Whether the state says by itself what was happening: no one was at the screen.
        var isHeadline = false
        /// Whether the state means that nothing was recorded: the Mac was asleep.
        var meansNothingRecorded = false
    }

    /// The one line of what was happening at the moment: a state that says it, or what was
    /// said or done nearest to it.
    struct Headline: Equatable {
        let symbolName: String
        let text: String
        /// How far from the moment it was, such as "2 seconds before".
        let note: String?
        /// The group it is taken from, which then counts only the rest.
        var group: Group.Kind? = nil
        /// The whole text the line shows: what was said or done, or the state.
        let whole: FullText
        /// Whether the line is an excerpt of `whole`, which it then shows only in part even
        /// where it fits.
        var isInPart = false
        /// Whether it says that nothing at all was recorded then: recording paused, the app not
        /// running, the Mac asleep. A locked screen is recorded, and the displays asleep stop
        /// the screen alone.
        var saysNothingWasRecorded = false
    }

    /// A group of the info after the first lines, shown closed as one row with a summary.
    struct Group: Equatable {
        enum Kind: String, CaseIterable {
            case said, done, text, windows, states, reported, notRecorded, details

            var title: String {
                switch self {
                case .said: String(localized: "What Was Said", comment: "A group of a moment's info: what was said around the moment.")
                case .done: String(localized: "What Was Done", comment: "A group of a moment's info: what the user did around the moment, such as clicks and typing.")
                case .text: String(localized: "Text", comment: "A group of a moment's info: the text there was at the moment.")
                case .windows: String(localized: "Other Windows", comment: "A group of a moment's info: the windows on screen besides the one in front.")
                case .states: String(localized: "State of the Mac", comment: "A group of a moment's info: states of the Mac then, such as the screen locked or a microphone in use.")
                case .reported: String(localized: "Your Devices", comment: "A group of a moment's info: what macOS reported of the user's devices then.")
                case .notRecorded: String(localized: "Not Recorded", comment: "A group of a moment's info: what could not be recorded then, and why.")
                case .details: String(localized: "Details", comment: "A group of a moment's info: the rest of what was recorded, as labels and values.")
                }
            }
        }

        let kind: Kind
        /// What is in the group, in a few words.
        let summary: String
        /// Whether opening it shows more than the summary says.
        let canOpen: Bool
    }

    /// Something said around the moment.
    struct Quote: Equatable {
        let time: String
        let source: String
        let symbolName: String
        let text: String
        let fullText: FullText?
    }

    /// One thing done around the moment, a step of the timeline.
    struct Action: Equatable {
        let time: String
        let symbolName: String
        let text: String
        var detail: String? = nil
        var fullText: FullText? = nil
        /// Whether it happened after the moment; the timeline marks the moment between.
        let isAfter: Bool
        /// What it is one of, in a run of actions of its kind: the keys of a key press, the
        /// whole of a click; `nil` for an action that is never folded into a run.
        var item: String? = nil
        /// The kind of event it is, by which runs are made.
        var kind: String = ""
    }

    /// Actions of one kind one after the other, with nothing else and not the moment between,
    /// shown as one row that opens to them, as the system's log says that a message was
    /// repeated and Photos shows a burst as one photo.
    struct Run: Equatable {
        let actions: [Action]
        /// "Pressed ⌘W 9 times and ⌘⇥ 2 times".
        let text: String
        /// How many actions: "11 actions".
        let extent: String

        var time: String { actions[0].time }
        var symbolName: String { actions[0].symbolName }
        var isAfter: Bool { actions[0].isAfter }
    }

    /// A row of What Was Done: an action, or a run of them.
    enum Entry: Equatable {
        case action(Action)
        case run(Run)

        var isAfter: Bool {
            switch self {
            case .action(let action): action.isAfter
            case .run(let run): run.isAfter
            }
        }
    }

    /// A text recorded at the moment.
    struct Text: Equatable {
        let symbolName: String
        let title: String
        /// What the text is, for the group's summary ("Safari", "Picture"); `nil` when
        /// the row says only that it was not read.
        let name: String?
        let value: String
        var detail: String? = nil
        /// The whole text the value stands for: the text itself, or the value.
        let whole: FullText
        /// Whether the value shows `whole` only in part, as an excerpt or a count of its lines.
        var isInPart = false
    }

    /// Another window on screen.
    struct Window: Equatable {
        /// The span of the window.
        let spanID: Int64
        let bundleID: String
        let applicationName: String
        let title: String

        /// The window's title, in full under its app's name.
        var whole: FullText { FullText(source: .span(spanID), title: applicationName, text: title) }
    }

    /// A row of the details: a label and a value, with a quieter line under it.
    struct Detail: Equatable {
        let label: String
        let value: String
        var detail: String? = nil
        /// Whether the value is an identifier, such as an address or a path, which may break
        /// at any character; a value in words breaks between words.
        var isIdentifier = false
    }

    /// A source that was not available at the moment.
    struct Missing: Equatable {
        let source: String
        let symbolName: String
        let reason: String
        let since: String
    }

    /// What says, in one line, why the screen was not recorded: the first line of the info
    /// of such a moment, and the label on the picture the timeline shows there.
    struct NotRecordedLine: Equatable {
        let symbolName: String
        let text: String
    }

    /// A text that can be read in full on a page of its own.
    struct FullText: Equatable {
        /// What the text is of, by which the page finds the same text in the next moment's info:
        /// the record it was read from, or, for the text of the window in front and of the
        /// picture, which are another record at each moment, the kind of text.
        enum Source: Hashable {
            case event(Int64)
            case span(Int64)
            case windowText
            case pictureText
        }

        let source: Source
        let title: String
        let text: String
    }

    let header: Header
    let headline: Headline?
    /// The states of the Mac that change what the moment was, but the one in the headline.
    let stateLines: [StateLine]
    let quotes: [Quote]
    /// Whether the sound recorded then was transcribed, when it was not.
    let speechNote: String?
    /// Whether the picture's text was read, when it was not and no other text is there.
    let textNote: String?
    /// Every action, one by one; the group's summary counts these.
    let actions: [Action]
    /// The actions as What Was Done shows them, with runs folded.
    var entries: [Entry] { Self.entries(of: actions) }
    /// The time of the moment, where the timeline of actions marks it.
    let momentTime: String
    /// How far before and after the moment what was said and done is included, in seconds.
    let reachSeconds: Int
    let texts: [Text]
    let otherWindows: [Window]
    let details: [Detail]
    /// What macOS reported of the user's devices, this Mac among them, each with its device.
    let reported: [Detail]
    /// The sources that were not available at the moment, shown as a symbol by the header.
    let missing: [Missing]

    /// - Parameter displayNames: Names of displays by their identifier, for the displays
    ///   that the system can still name.
    /// - Parameter formatter: How times are written, with the present and calendar they count from.
    /// - Parameter appName: The name of an app by its bundle identifier (`AppCatalog`), for
    ///   the apps of what macOS reported, which are recorded by identifier alone.
    init(
        _ moment: MomentRecord, displayNames: [UInt32: String] = [:], formatter: MomentFormatter = MomentFormatter(),
        appName: (String) -> String = { $0 }
    ) {
        /// A time of the record, with its day when that is not the moment's.
        func time(_ date: Date) -> String { formatter.time(date, beside: moment.date) }
        /// A time of the record inside a sentence.
        func sentenceTime(_ date: Date) -> String { formatter.timeInSentence(date, beside: moment.date) }
        /// When a span began, saying so when the time is not exact.
        func since(_ span: SpanRecord) -> String {
            span.resolution > 1
                ? String(localized: "Since about \(sentenceTime(span.startDate))", comment: "When a state began, when the time is not exact. The time may have its day before it.")
                : String(localized: "Since \(sentenceTime(span.startDate))", comment: "When a state began. The time may have its day before it.")
        }

        // What the moment is.
        let windows = moment.windows
        let front = windows.first { $0.value.isFront }
        let host = front?.value.url.flatMap { URL(string: $0)?.host() }.map(SiteRecord.name(of:))
        if let front = front?.value, front.isPrivate == true {
            header = Header(
                bundleID: front.bundleID, title: Self.privateWindowTitle, subtitle: front.applicationName,
                host: nil, time: formatter.fullString(for: moment.date), hasMarker: !moment.markers.isEmpty
            )
        } else if let front = front?.value {
            let title = front.title.flatMap { $0.isEmpty ? nil : $0 }
            header = Header(
                bundleID: front.bundleID,
                title: title ?? front.applicationName,
                subtitle: host ?? front.document.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? (title == nil ? Self.noTitle : front.applicationName),
                host: host, time: formatter.fullString(for: moment.date), hasMarker: !moment.markers.isEmpty
            )
        } else {
            header = Header(
                bundleID: nil, title: String(localized: "Unknown Window", comment: "The title of a moment's info when no window in front was recorded."),
                subtitle: String(localized: "No window was recorded at this time", comment: "Under Unknown Window in a moment's info."),
                host: nil, time: formatter.fullString(for: moment.date), hasMarker: !moment.markers.isEmpty
            )
        }
        momentTime = time(moment.date)
        reachSeconds = Int((moment.surroundings.duration / 2).rounded())

        // The states that stand out, and the rest of the record as details.
        var stateLines: [StateLine] = []
        var details: [Detail] = []
        if let frame = moment.frame {
            details.append(Detail(
                label: Self.pictureLabel,
                value: String(localized: "Taken at \(sentenceTime(frame.reference.date))", comment: "In a moment's details: when the picture of the screen shown was taken. The time may have its day before it.")
            ))
            details.append(Detail(
                label: String(localized: "Display", comment: "A label in a moment's details: the display the picture is of."),
                value: displayNames[frame.displayID]
                    ?? String(localized: "Display \(String(frame.displayID))", comment: "A display the system no longer names, by the number the system gave it."),
                detail: String(localized: "\(frame.pixelWidth.formatted()) × \(frame.pixelHeight.formatted())", comment: "The size of a picture of the screen in pixels, as the Displays settings write a resolution: its width, then its height.")
            ))
        } else {
            details.append(Detail(label: Self.pictureLabel, value: String(localized: "None recorded", comment: "In a moment's details, beside Picture: no picture of the screen was recorded.")))
        }
        if let front {
            details.append(Detail(label: String(localized: "App", comment: "A label in a moment's details: the app in front."), value: front.value.applicationName, detail: front.value.bundleID))
            details.append(Detail(
                label: String(localized: "Window", comment: "A label in a moment's details: the window in front, by its title."), value: Self.windowTitle(of: front.value),
                detail: since(front.span)
            ))
            if let url = front.value.url {
                details.append(Detail(label: String(localized: "Address", comment: "A label in a moment's details: the address of the web page in front."), value: url, isIdentifier: true))
            }
            if let document = front.value.document {
                details.append(Detail(label: String(localized: "Document", comment: "A label in a moment's details: the file of the document in front."), value: document, isIdentifier: true))
            }
        }
        for span in moment.spans where !span.isImported {
            switch span.kind {
            case SpanRecord.windowKind, WindowContentSource.kind, SelectionStateSource.kind, SpanRecord.unavailableKind,
                 SystemStateSource.displayKind, SpanRecord.speechKind:
                continue
            default:
                if let line = Self.stateLine(for: span, since: since(span), appName: appName) {
                    stateLines.append(line)
                } else if let detail = Self.detail(for: span, since: since(span)) {
                    details.append(detail)
                } else {
                    details.append(Detail(label: span.kind, value: span.value, detail: since(span), isIdentifier: true))
                }
            }
        }

        // What was said around the moment, each with the seconds from the moment to when it
        // was said: 0 when it was being said then.
        let said = moment.speech.map { speech in
            let text = speech.text.passages.map(\.text).joined(separator: " ")
            let (source, symbolName) = switch speech.track {
            case .microphone: (String(localized: "Heard by the microphone", comment: "Where something said in a moment's info came from."), "mic")
            case .system: (String(localized: "Played by the Mac", comment: "Where something said in a moment's info came from: the sound the Mac played."), "speaker.wave.2")
            case nil: (String(localized: "Source unknown", comment: "Where something said in a moment's info came from, when that is not known."), "questionmark")
            }
            let end = speech.span.endDate ?? speech.span.startDate
            let offset = speech.span.startDate > moment.date ? speech.span.startDate.timeIntervalSince(moment.date)
                : end < moment.date ? end.timeIntervalSince(moment.date) : 0
            let whole = FullText(source: .span(speech.span.id), title: Group.Kind.said.title, text: text)
            return (offset: offset, whole: whole, quote: Quote(
                time: time(speech.span.startDate), source: source, symbolName: symbolName,
                text: LocalizedText.quoted(Self.excerpt(text, length: Self.quoteLength)),
                fullText: Self.fullText(whole, length: Self.quoteLength)
            ))
        }

        // Whether the sound recorded then was transcribed: while a sound is recorded, its
        // last minute or so is not yet.
        let states = Set(moment.sounds.map(\.textState))
        speechNote = if states.contains(.notRead) {
            String(localized: "Not transcribed yet", comment: "In a moment's info, for What Was Said: the sound recorded then is not yet turned into text.")
        } else if states.contains(.unreadable) {
            String(localized: "Could not be transcribed", comment: "In a moment's info, for What Was Said: the sound recorded then could not be turned into text.")
        } else {
            nil
        }
        for sound in moment.sounds {
            details.append(Detail(
                label: String(localized: "Sound", comment: "In a moment's info: sound, as a label of the details and as a source of recording that was not available."),
                value: String(localized: "Recorded from \(sentenceTime(sound.interval.start))", comment: "In a moment's details: when a recording of sound began. The time may have its day before it.")
            ))
        }

        // What was done around the moment, each with the seconds from the moment, negative
        // before it.
        let done = moment.events.filter { !$0.isImported }.compactMap { event in
            Self.action(for: event).map {
                (offset: event.date.timeIntervalSince(moment.date),
                 whole: $0.fullText ?? FullText(source: .event(event.id), title: Group.Kind.done.title, text: $0.text),
                 action: Action(
                    time: time(event.date), symbolName: $0.symbolName, text: $0.text, detail: $0.detail, fullText: $0.fullText,
                    isAfter: event.date > moment.date, item: Self.runItem(of: event, text: $0.text), kind: event.kind
                 ))
            }
        }

        // The text there was.
        var texts: [Text] = []
        var textNote: String?
        if let windowText = moment.windowText {
            let text = windowText.text.passages.map(\.text).joined(separator: "\n")
            let name = front?.value.applicationName
            texts.append(Text(
                symbolName: "macwindow",
                title: name.map { String(localized: "From \($0)", comment: "A row of a moment's Text: the text of the window in front, read from its app. The placeholder is the app's name.") }
                    ?? String(localized: "From the App", comment: "A row of a moment's Text: the text of the window in front, when the app's name is not known."),
                name: name ?? String(localized: "momentInfo.text.app", defaultValue: "App", comment: "In the summary of a moment's Text, a list: the text of the window in front, when the app's name is not known."),
                value: Self.lineCount(text),
                detail: windowText.isTruncated ? String(localized: "Read up to a limit, not to the end", comment: "Under a text of a moment's info: the app had more text than was read.") : nil,
                whole: FullText(
                    source: .windowText,
                    title: name.map { String(localized: "Text from \($0)", comment: "The title of a window that shows the whole text read from an app. The placeholder is the app's name.") }
                        ?? String(localized: "Text from the App", comment: "The title of a window that shows the whole text read from the app in front, when its name is not known."),
                    text: text
                ),
                isInPart: true
            ))
        }
        if let frame = moment.frame {
            let title = String(localized: "In the Picture", comment: "A row of a moment's Text: the text read in the picture of the screen.")
            let pictureText = { (text: String) in FullText(source: .pictureText, title: String(localized: "Text in the Picture", comment: "The title of a window that shows the whole text read in a picture of the screen."), text: text) }
            // A frame that waits to be read again keeps the text it was read with before.
            let text = frame.text?.passages.map(\.text).joined(separator: "\n") ?? ""
            if !text.isEmpty {
                texts.append(Text(
                    symbolName: "text.viewfinder", title: title, name: Self.pictureLabel, value: Self.lineCount(text), whole: pictureText(text), isInPart: true
                ))
            } else {
                switch frame.textState {
                case .notRead, .unfinished:
                    let value = String(localized: "Not read yet", comment: "Beside In the Picture in a moment's info: the picture's text is not yet read.")
                    texts.append(Text(symbolName: "text.viewfinder", title: title, name: nil, value: value, whole: pictureText(value)))
                    textNote = String(localized: "Picture not read yet", comment: "The summary of a moment's Text when its only text is that of the picture, which is not yet read.")
                case .unreadable:
                    let value = String(localized: "Could not be read", comment: "Beside In the Picture in a moment's info: the picture's text could not be read.")
                    texts.append(Text(symbolName: "text.viewfinder", title: title, name: nil, value: value, whole: pictureText(value)))
                    textNote = String(localized: "Picture could not be read", comment: "The summary of a moment's Text when its only text is that of the picture, which could not be read.")
                case .read:
                    break
                }
            }
        }
        for span in moment.spans where span.kind == SelectionStateSource.kind {
            guard let value = Self.object(span.value), let text = value["text"] as? String else { continue }
            texts.append(Text(
                symbolName: "selection.pin.in.out", title: String(localized: "Selected", comment: "A row of a moment's Text: the text the user had selected."),
                name: String(localized: "Selection", comment: "In the summary of a moment's Text, a list: the text the user had selected."),
                value: LocalizedText.quoted(Self.excerpt(text)), detail: since(span),
                whole: FullText(source: .span(span.id), title: String(localized: "Selected Text", comment: "The title of a window that shows the whole of the text the user had selected."), text: text),
                isInPart: Self.excerpt(text) != text
            ))
        }
        self.texts = texts
        self.textNote = texts.contains { $0.name != nil } ? nil : textNote

        otherWindows = windows.filter { !$0.value.isFront }.map {
            Window(spanID: $0.span.id, bundleID: $0.value.bundleID, applicationName: $0.value.applicationName, title: Self.windowTitle(of: $0.value))
        }

        self.details = details
        reported = Self.reported(in: moment, time: time, since: since, appName: appName)

        // What could not be recorded then.
        missing = moment.unavailableSources.map { span in
            let reason = Self.object(span.value)?["reason"] as? String
            return Missing(
                source: Self.sourceName(span.identifier), symbolName: Self.sourceSymbol(span.identifier), reason: Self.reasonText(reason, of: span.identifier),
                since: since(span)
            )
        }

        // The one line of what was happening: a state that says it by itself, or else what was
        // said or done nearest to the moment, what was said first when both are as near.
        let state = stateLines.first(where: \.isHeadline)
        self.stateLines = stateLines.filter { $0 != state }
        quotes = said.map(\.quote)
        actions = done.map(\.action)
        if let nothing = moment.unavailableSources.first(where: { $0.identifier == ActivityRecorder.logIdentifier }),
           let line = Self.notRecordedLine(for: [nothing]) {
            headline = Headline(
                symbolName: line.symbolName, text: line.text, note: since(nothing), group: .notRecorded,
                whole: FullText(source: .span(nothing.id), title: Group.Kind.notRecorded.title, text: line.text), saysNothingWasRecorded: true
            )
        } else if let state {
            headline = Headline(
                symbolName: state.symbolName, text: state.text, note: nil, group: .states,
                whole: FullText(source: .span(state.spanID), title: Group.Kind.states.title, text: state.text), saysNothingWasRecorded: state.meansNothingRecorded
            )
        } else {
            let nearestSaid = said.min { abs($0.offset) < abs($1.offset) }
            let nearestDone = done.min { abs($0.offset) < abs($1.offset) }
            if let (offset, whole, quote) = nearestSaid, nearestDone.map({ abs(offset) <= abs($0.offset) }) ?? true {
                headline = Headline(symbolName: quote.symbolName, text: quote.text, note: Self.distance(offset), group: .said, whole: whole, isInPart: quote.fullText != nil)
            } else if let (offset, whole, action) = nearestDone {
                headline = Headline(symbolName: action.symbolName, text: action.text, note: Self.distance(offset), group: .done, whole: whole, isInPart: action.fullText != nil)
            } else {
                headline = nil
            }
        }
    }

    /// The groups after the first lines, in order, each only when it holds something more
    /// than the headline shows. A group the headline is taken from counts only the rest.
    var groups: [Group] {
        var groups: [Group] = []
        let reach = Self.length(seconds: reachSeconds)
        // A group the headline is taken from counts only the rest, and calls them more.
        let said = quotes.count - (headline?.group == .said ? 1 : 0)
        if said > 0 {
            let summary = headline?.group == .said
                ? String(localized: "\(said) more quotes within \(reach)", comment: "The summary of a moment's What Was Said: how many more things were said, besides the one in the first line, that long or less from the moment. The second placeholder is a length of time, such as 30 seconds.")
                : String(localized: "\(said) quotes within \(reach)", comment: "The summary of a moment's What Was Said: how many things were said that long or less from the moment. The second placeholder is a length of time, such as 30 seconds.")
            groups.append(Group(kind: .said, summary: summary, canOpen: true))
        } else if let speechNote {
            groups.append(Group(kind: .said, summary: speechNote, canOpen: false))
        }
        let done = actions.count - (headline?.group == .done ? 1 : 0)
        if done > 0 {
            let summary = headline?.group == .done
                ? String(localized: "\(done) more actions within \(reach)", comment: "The summary of a moment's What Was Done: how many more actions, besides the one in the first line, that long or less from the moment. The second placeholder is a length of time, such as 30 seconds.")
                : String(localized: "\(done) actions within \(reach)", comment: "The summary of a moment's What Was Done: how many actions that long or less from the moment. The second placeholder is a length of time, such as 30 seconds.")
            groups.append(Group(kind: .done, summary: summary, canOpen: true))
        }
        let names = texts.compactMap(\.name)
        if !names.isEmpty {
            groups.append(Group(kind: .text, summary: names.formatted(.list(type: .and)), canOpen: true))
        } else if let textNote {
            groups.append(Group(kind: .text, summary: textNote, canOpen: false))
        }
        if !otherWindows.isEmpty {
            groups.append(Group(kind: .windows, summary: LocalizedText.someOf(Self.unique(otherWindows.map(\.applicationName)), shown: 2), canOpen: true))
        }
        if !stateLines.isEmpty {
            groups.append(Group(kind: .states, summary: LocalizedText.someOf(stateLines.map(\.text), shown: 1), canOpen: stateLines.count > 1))
        }
        if !reported.isEmpty {
            groups.append(Group(kind: .reported, summary: LocalizedText.someOf(Self.unique(reported.map(\.label)), shown: 2), canOpen: true))
        }
        // When nothing at all was recorded the first line says so, and what else was missing
        // says nothing more.
        if !missing.isEmpty, headline?.saysNothingWasRecorded != true {
            groups.append(Group(kind: .notRecorded, summary: LocalizedText.names(Self.unique(missing.map(\.source))), canOpen: true))
        }
        if !details.isEmpty {
            groups.append(Group(kind: .details, summary: LocalizedText.someOf(Self.unique(details.map(\.label)), shown: 3), canOpen: true))
        }
        return groups
    }

    /// What a window without a title is called.
    private static var noTitle: String {
        String(localized: "No title given", comment: "In place of a window's title, when the window had none.")
    }

    /// The label of the picture of the screen, in the details and in the summary of Text.
    private static var pictureLabel: String {
        String(localized: "Picture", comment: "A label in a moment's details, and an item of the summary of its Text: the picture of the screen.")
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    /// How far from the moment something was, in whole seconds.
    static func distance(_ offset: TimeInterval) -> String {
        let seconds = Int(abs(offset).rounded())
        guard seconds > 0 else { return String(localized: "At this moment", comment: "Under the first line of a moment's info: what it says happened at the moment itself.") }
        let length = length(seconds: seconds)
        return offset < 0
            ? String(localized: "\(length) before", comment: "Under the first line of a moment's info: how long before the moment what it says happened. The placeholder is a length of time, such as 12 seconds or 1 minute, 5 seconds.")
            : String(localized: "\(length) after", comment: "Under the first line of a moment's info: how long after the moment what it says happened. The placeholder is a length of time, such as 12 seconds or 1 minute, 5 seconds.")
    }

    /// A length of time in whole seconds, in the locale's words: "12 seconds", "1 minute, 5 seconds".
    static func length(seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2))
    }

    /// How long a quote is shown before it offers the rest.
    static let quoteLength = 240

    // MARK: Events

    /// What an action is one of in a run: the keys of a key press, the whole of a click.
    /// Typing, copies and apps opened each say something of their own and are never folded.
    private static func runItem(of event: EventRecord, text: String) -> String? {
        switch event.kind {
        case InputEventRecorder.keyPressKind: object(event.value)?["keys"] as? String
        case InputEventRecorder.clickKind: text
        default: nil
        }
    }

    /// The actions with every run of two or more of one kind folded into one entry.
    static func entries(of actions: [Action]) -> [Entry] {
        var entries: [Entry] = []
        var index = actions.startIndex
        while index < actions.endIndex {
            let first = actions[index]
            var end = index + 1
            if first.item != nil {
                while end < actions.endIndex, actions[end].kind == first.kind, actions[end].item != nil, actions[end].isAfter == first.isAfter {
                    end += 1
                }
            }
            let run = Array(actions[index..<end])
            entries.append(run.count == 1 ? .action(first) : .run(Self.run(of: run)))
            index = end
        }
        return entries
    }

    private static func run(of actions: [Action]) -> Run {
        // Each item once, in the order it first came, with how many times.
        var items: [(item: String, count: Int)] = []
        for item in actions.compactMap(\.item) {
            if let index = items.firstIndex(where: { $0.item == item }) { items[index].count += 1 } else { items.append((item, 1)) }
        }
        func times(_ item: String, _ count: Int) -> String {
            count == 1 ? item : String(localized: "\(item) \(count) times", comment: "A key press or a click that was repeated, and how many times, as in “⌘W 9 times”.")
        }
        let text: String = if actions[0].kind == InputEventRecorder.keyPressKind {
            String(
                localized: "Pressed \(items.map { times(LocalizedText.keys($0.item), $0.count) }.formatted(.list(type: .and)))",
                comment: "A row of a moment's What Was Done: the keys the user pressed, as key symbols such as ⌘W, each with how many times when more than once, as in “Pressed ⌘W 9 times and ⌘⇥ 2 times”."
            )
        } else if items.count == 1 {
            times(items[0].item, items[0].count)
        } else {
            String(localized: "Clicked \(actions.count) times", comment: "A row of a moment's What Was Done: clicks one after the other, more than two.")
        }
        return Run(
            actions: actions, text: text,
            extent: String(localized: "\(actions.count) actions", comment: "How many actions a row of a moment's What Was Done holds.")
        )
    }

    private static func action(for event: EventRecord) -> (symbolName: String, text: String, detail: String?, fullText: FullText?)? {
        let value = object(event.value) ?? [:]
        switch event.kind {
        case InputEventRecorder.clickKind:
            let modifiers = InputEvent.Modifier.symbols((value["modifiers"] as? [String] ?? []).compactMap(InputEvent.Modifier.init))
            // Isolated as a run of key symbols, as "Pressed ⌘W" holds them, so that a language
            // written from right to left keeps their order.
            let click = Click(
                count: value["clickCount"] as? Int ?? 1, isRight: value["button"] as? String == "right",
                modifiers: modifiers.isEmpty ? nil : LocalizedText.keys(modifiers)
            )
            let symbol = "cursorarrow.click"
            guard let target = value["target"] as? [String: Any] else { return (symbol, click.text(.nothing), nil, nil) }
            if let title = target["title"] as? String, !title.isEmpty {
                let role = roleDescription(target["role"] as? String, subrole: target["subrole"] as? String)
                return (symbol, click.text(.element(title)), role, nil)
            }
            // What has no name is said by where it is: its app, and its window when it has
            // a title. The kind of element ("group", "text entry area") says little to anyone.
            guard let application = target["applicationName"] as? String else { return (symbol, click.text(.nothing), nil, nil) }
            return (symbol, click.text(.app(application)), target["window"] as? String, nil)
        case InputEventRecorder.dragKind:
            return ("hand.draw", String(localized: "Dragged", comment: "A row of a moment's What Was Done: the user dragged with the pointer."), nil, nil)
        case InputEventRecorder.keyPressKind:
            let text = (value["keys"] as? String).map { String(localized: "Pressed \(LocalizedText.keys($0))", comment: "A row of a moment's What Was Done: the keys the user pressed, as key symbols such as ⌘W, each with how many times when more than once, as in “Pressed ⌘W 9 times and ⌘⇥ 2 times”.") }
                ?? String(localized: "Pressed a key", comment: "A row of a moment's What Was Done: the user pressed a key that was not recorded.")
            return ("command", text, nil, nil)
        case InputEventRecorder.typedTextKind:
            let text = value["text"] as? String ?? ""
            let deleted = value["deletedBefore"] as? Int ?? 0
            return (
                "keyboard", String(localized: "Typed \(LocalizedText.quoted(excerpt(text)))", comment: "A row of a moment's What Was Done: the text the user typed, quoted."),
                deleted > 0 ? String(localized: "Deleted \(deleted) characters before", comment: "Under a text the user typed: how many characters they deleted before typing it.") : nil,
                fullText(FullText(source: .event(event.id), title: String(localized: "Typed Text", comment: "The title of a window that shows the whole of a text the user typed."), text: text))
            )
        case InputEventRecorder.clipboardKind:
            if let text = value["text"] as? String {
                return (
                    "doc.on.clipboard", String(localized: "Copied \(LocalizedText.quoted(excerpt(text)))", comment: "A row of a moment's What Was Done: the text or the file the user copied, quoted."),
                    (value["isTruncated"] as? Bool ?? false) ? String(localized: "Kept up to a limit", comment: "Under a text the user copied: it was longer than what was kept.") : nil,
                    fullText(FullText(source: .event(event.id), title: String(localized: "Copied Text", comment: "The title of a window that shows the whole of a text the user copied."), text: text))
                )
            }
            // Files by their names; anything else by the kind of content, in the system's words.
            if let files = value["files"] as? [[String: Any]], let first = files.first?["name"] as? String {
                let text = files.count == 1
                    ? String(localized: "Copied \(LocalizedText.quoted(first))", comment: "A row of a moment's What Was Done: the text or the file the user copied, quoted.")
                    : String(localized: "Copied \(LocalizedText.quoted(first)) and \(files.count - 1) more files", comment: "A row of a moment's What Was Done: the files the user copied, the first by its name, quoted, and how many more.")
                return ("doc.on.clipboard", text, nil, nil)
            }
            let types = value["types"] as? [String] ?? []
            if types.contains(UTType.fileURL.identifier) {
                return ("doc.on.clipboard", String(localized: "Copied a file", comment: "A row of a moment's What Was Done: the user copied a file whose name is not known."), nil, nil)
            }
            let kind = types.lazy.compactMap { UTType($0) }.first { !$0.isDynamic && $0.localizedDescription != nil }?.localizedDescription
            let text = kind.map { String(localized: "momentInfo.copied.kind", defaultValue: "Copied: \($0)", comment: "A row of a moment's What Was Done: what the user copied, by the system's name for its kind of content, such as “Copied: PNG image”.") }
                ?? String(localized: "Copied", comment: "A row of a moment's What Was Done: the user copied something of no known kind.")
            return ("doc.on.clipboard", text, nil, nil)
        case ActivityController.applicationLaunchedKind:
            let text = (value["name"] as? String ?? event.identifier).map { String(localized: "Opened \($0)", comment: "A row of a moment's What Was Done: the app the user opened, by its name.") }
                ?? String(localized: "Opened an app", comment: "A row of a moment's What Was Done: the user opened an app whose name is not known.")
            return ("arrow.up.forward.app", text, nil, nil)
        case ActivityController.applicationQuitKind:
            let text = (value["name"] as? String ?? event.identifier).map { String(localized: "momentInfo.quit.app", defaultValue: "Quit \($0)", comment: "A row of a moment's What Was Done: the app the user quit, by its name.") }
                ?? String(localized: "Quit an app", comment: "A row of a moment's What Was Done: the user quit an app whose name is not known.")
            return ("xmark.app", text, nil, nil)
        case AudioOffer.eventKind:
            let name = value["name"] as? String ?? event.identifier
            func chose(_ title: String) -> String {
                String(localized: "Chose \(LocalizedText.quoted(title))", comment: "A row of a moment's What Was Done: the button or action the user chose in the offer to record audio, quoted.")
            }
            let text = switch AudioOffer.Event.Step(rawValue: value["step"] as? String ?? "") {
            case .offered: String(localized: "Offered to record audio", comment: "A row of a moment's What Was Done: the app offered to record audio while an app used the microphone.")
            case .recordThisTimeOnly: chose(AudioOffer.recordThisTimeOnlyTitle)
            case .keepRecordingOn: chose(AudioOffer.keepRecordingOnTitle)
            case .dontSuggest: name.map { chose(AudioOffer.dontSuggestTitle($0)) }
                ?? String(localized: "Chose not to be offered audio recording for an app", comment: "A row of a moment's What Was Done: the user chose not to be offered audio recording again for an app whose name is not known.")
            case .notNow: chose(SystemString.notNow.text)
            case .closed: String(localized: "Closed the offer to record audio", comment: "A row of a moment's What Was Done: the user closed the offer to record audio without choosing.")
            case .withdrawn: String(localized: "Offer to record audio taken back", comment: "A row of a moment's What Was Done: the app took back its offer to record audio once the microphone was no longer in use.")
            case nil: String(localized: "Offer to record audio", comment: "A row of a moment's What Was Done: an offer to record audio, when what came of it is not known.")
            }
            let detail = name.map { String(localized: "\($0) was using the microphone", comment: "Under a row of a moment's What Was Done about the offer to record audio: the app that used the microphone.") }
                ?? String(localized: "An app was using the microphone", comment: "Under a row of a moment's What Was Done about the offer to record audio, when the app's name is not known.")
            return ("waveform", text, detail, nil)
        default:
            return ("circle.dotted", event.kind, event.value, nil)
        }
    }

    /// A click, as a row of What Was Done says it: each kind of click with each kind of
    /// target is a sentence of its own, so that each language words it whole.
    private struct Click {
        enum Target {
            /// Nothing is known of what was clicked.
            case nothing
            /// An element, by its title.
            case element(String)
            /// Something without a title, by its app.
            case app(String)
        }

        let count: Int
        let isRight: Bool
        /// The modifier keys held, as symbols such as ⌘⇧; `nil` when none.
        let modifiers: String?

        func text(_ target: Target) -> String {
            switch (target, modifiers) {
            case (.nothing, nil):
                if isRight { return String(localized: "Right-clicked", comment: "A row of a moment's What Was Done.") }
                if count == 2 { return String(localized: "Double-clicked", comment: "A row of a moment's What Was Done.") }
                if count > 2 { return String(localized: "Clicked \(count) times", comment: "A row of a moment's What Was Done: clicks one after the other, more than two.") }
                return String(localized: "Clicked", comment: "A row of a moment's What Was Done.")
            case (.nothing, let keys?):
                if isRight { return String(localized: "\(keys)-right-clicked", comment: "A row of a moment's What Was Done: a right click with modifier keys held, given as symbols such as ⌘⇧.") }
                if count == 2 { return String(localized: "\(keys)-double-clicked", comment: "A row of a moment's What Was Done: a double click with modifier keys held, given as symbols such as ⌘⇧.") }
                if count > 2 { return String(localized: "\(keys)-clicked \(count) times", comment: "A row of a moment's What Was Done: clicks in quick succession with modifier keys held, given as symbols such as ⌘⇧.") }
                return String(localized: "\(keys)-clicked", comment: "A row of a moment's What Was Done: a click with modifier keys held, given as symbols such as ⌘⇧.")
            case (.element(let title), nil):
                let title = LocalizedText.quoted(title)
                if isRight { return String(localized: "Right-clicked \(title)", comment: "A row of a moment's What Was Done: what was clicked, by its title, quoted.") }
                if count == 2 { return String(localized: "Double-clicked \(title)", comment: "A row of a moment's What Was Done: what was clicked, by its title, quoted.") }
                if count > 2 { return String(localized: "Clicked \(title) \(count) times", comment: "A row of a moment's What Was Done: what was clicked in quick succession, by its title, quoted.") }
                return String(localized: "Clicked \(title)", comment: "A row of a moment's What Was Done: what was clicked, by its title, quoted.")
            case (.element(let title), let keys?):
                let title = LocalizedText.quoted(title)
                if isRight { return String(localized: "\(keys)-right-clicked \(title)", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and what was clicked, by its title, quoted.") }
                if count == 2 { return String(localized: "\(keys)-double-clicked \(title)", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and what was clicked, by its title, quoted.") }
                if count > 2 { return String(localized: "\(keys)-clicked \(title) \(count) times", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and what was clicked in quick succession, by its title, quoted.") }
                return String(localized: "\(keys)-clicked \(title)", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and what was clicked, by its title, quoted.")
            case (.app(let app), nil):
                if isRight { return String(localized: "Right-clicked in \(app)", comment: "A row of a moment's What Was Done: the app clicked in, by its name, when what was clicked had no title.") }
                if count == 2 { return String(localized: "Double-clicked in \(app)", comment: "A row of a moment's What Was Done: the app clicked in, by its name, when what was clicked had no title.") }
                if count > 2 { return String(localized: "Clicked in \(app) \(count) times", comment: "A row of a moment's What Was Done: the app clicked in quick succession, by its name, when what was clicked had no title.") }
                return String(localized: "Clicked in \(app)", comment: "A row of a moment's What Was Done: the app clicked in, by its name, when what was clicked had no title.")
            case (.app(let app), let keys?):
                if isRight { return String(localized: "\(keys)-right-clicked in \(app)", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and the app clicked in, by its name.") }
                if count == 2 { return String(localized: "\(keys)-double-clicked in \(app)", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and the app clicked in, by its name.") }
                if count > 2 { return String(localized: "\(keys)-clicked in \(app) \(count) times", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and the app clicked in quick succession, by its name.") }
                return String(localized: "\(keys)-clicked in \(app)", comment: "A row of a moment's What Was Done: the modifier keys held, as symbols such as ⌘⇧, and the app clicked in, by its name.")
            }
        }
    }

    /// The system's own words for what an element is, such as "button".
    private static func roleDescription(_ role: String?, subrole: String?) -> String? {
        guard let role else { return nil }
        let subrole = subrole.map(NSAccessibility.Subrole.init(rawValue:))
        let description: String? = NSAccessibility.Role(rawValue: role).description(with: subrole)
        return description.flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: States

    /// A state worth seeing at a glance: one that changes what the moment was.
    private static func stateLine(for span: SpanRecord, since: String, appName: (String) -> String) -> StateLine? {
        if span.kind == SpanRecord.nowPlayingKind {
            return decode(NowPlayingValue.self, span.value).map { StateLine(spanID: span.id, symbolName: "music.note", text: $0.summary(appName: appName)) }
        }
        let value = object(span.value) ?? [:]
        // Sound in use is named by the app the process worked for, and by the process where it worked for none.
        let name = (value["bundleID"] as? String).map(appName) ?? value["processName"] as? String ?? value["name"] as? String
        switch span.kind {
        case SessionStateSource.screenLockedKind:
            return StateLine(spanID: span.id, symbolName: "lock", text: String(localized: "Screen locked", comment: "A state of the Mac in a moment's info."), isHeadline: true)
        case SessionStateSource.displaysAsleepKind, SessionStateSource.asleepKind:
            return notRecordedLine(for: [span]).map {
                StateLine(spanID: span.id, symbolName: $0.symbolName, text: $0.text, isHeadline: true, meansNothingRecorded: span.kind == SessionStateSource.asleepKind)
            }
        case InputIdleSource.kind:
            return StateLine(spanID: span.id, symbolName: "hourglass", text: LocalizedText.facts([String(localized: "No input", comment: "A state of the Mac in a moment's info: the user had not used the keyboard or pointer for a while."), since]))
        case AudioStateSource.inputUseKind:
            let text = (name ?? span.identifier).map { String(localized: "Microphone in use by \($0)", comment: "A state of the Mac in a moment's info: the app or process that used a microphone.") }
                ?? String(localized: "Microphone in use by an app", comment: "A state of the Mac in a moment's info: an app not known by name used a microphone.")
            return StateLine(spanID: span.id, symbolName: "mic", text: text)
        case AudioStateSource.outputUseKind:
            let text = (name ?? span.identifier).map { String(localized: "Sound playing from \($0)", comment: "A state of the Mac in a moment's info: the app or process that played sound.") }
                ?? String(localized: "Sound playing from an app", comment: "A state of the Mac in a moment's info: an app not known by name played sound.")
            return StateLine(spanID: span.id, symbolName: "speaker.wave.2", text: text)
        case CameraStateSource.kind:
            let text = name.map { String(localized: "Camera in use by \($0)", comment: "A state of the Mac in a moment's info: the app that used a camera.") }
                ?? String(localized: "Camera in use", comment: "A state of the Mac in a moment's info: a camera was in use.")
            return StateLine(spanID: span.id, symbolName: "web.camera", text: text)
        case SystemStateSource.powerKind where value["isLowPowerModeEnabled"] as? Bool == true:
            return StateLine(spanID: span.id, symbolName: "bolt.badge.automatic", text: String(localized: "Low Power Mode", comment: "A state of the Mac in a moment's info, by the name System Settings gives the setting."))
        default: return nil
        }
    }

    /// A state for the details.
    private static func detail(for span: SpanRecord, since: String) -> Detail? {
        let value = object(span.value) ?? [:]
        let name = value["name"] as? String
        let unknown = String(localized: "Unknown", comment: "In a moment's info: a value or a source that is not known.")
        switch span.kind {
        case SoundStateSource.recordedMicrophoneKind:
            return Detail(label: String(localized: "Recorded From", comment: "A label in a moment's details: the microphone sound was recorded from."), value: name ?? unknown, detail: since)
        case AudioStateSource.deviceKind:
            let label = value["role"] as? String == "input"
                ? String(localized: "Sound Input", comment: "A label in a moment's details: the device sound came in by, as System Settings, Sound, names it.")
                : String(localized: "Sound Output", comment: "A label in a moment's details: the device sound went out by, as System Settings, Sound, names it.")
            return Detail(label: label, value: name ?? unknown)
        case SystemStateSource.powerKind:
            // The power source as macOS names it in its own words, which are not shown.
            let sourceName = switch value["source"] as? String {
            case "Battery Power": String(localized: "Battery", comment: "In a moment's details, beside Power: the Mac ran on its battery.")
            case "AC Power": String(localized: "Power Adapter", comment: "In a moment's details, beside Power: the Mac ran on its power adapter.")
            case let source?: source
            case nil: unknown
            }
            return Detail(label: String(localized: "Power", comment: "A label in a moment's details: where the Mac's power came from."), value: sourceName)
        case SystemStateSource.inputSourceKind:
            return Detail(label: String(localized: "Input Source", comment: "A label in a moment's details: the keyboard input source, as macOS names it."), value: name ?? unknown)
        case SystemStateSource.systemKind:
            let appearance = (value["appearance"] as? String).map {
                $0.localizedCaseInsensitiveContains("dark")
                    ? String(localized: "Dark appearance", comment: "In a moment's details, under Computer: the Mac's appearance was dark.")
                    : String(localized: "Light appearance", comment: "In a moment's details, under Computer: the Mac's appearance was light.")
            }
            return Detail(
                label: String(localized: "Computer", comment: "A label in a moment's details: the Mac, by its name."), value: value["computerName"] as? String ?? unknown,
                detail: LocalizedText.facts([value["systemVersion"] as? String, appearance, value["timeZone"] as? String].compactMap { $0 })
            )
        default: return nil
        }
    }

    /// Why the screen was not recorded, from the spans that say so at a moment
    /// (`ActivityController.isUnrecorded`), in the words of the info: the reason that covers
    /// the most, that nothing was recorded before that the Mac slept, that the Mac slept before
    /// that its displays did, and that before that the screen alone was not available.
    static func notRecordedLine(for spans: [SpanRecord]) -> NotRecordedLine? {
        func rank(_ span: SpanRecord) -> Int? {
            switch (span.kind, span.identifier) {
            case (SpanRecord.unavailableKind, ActivityRecorder.logIdentifier): 0
            case (SessionStateSource.asleepKind, _): 1
            case (SessionStateSource.displaysAsleepKind, _): 2
            case (SpanRecord.unavailableKind, Permission.screenRecording.identifier): 3
            default: nil
            }
        }
        guard let span = spans.compactMap({ span in rank(span).map { (rank: $0, span: span) } }).min(by: { $0.rank < $1.rank })?.span
        else { return nil }
        let reason = object(span.value)?["reason"] as? String
        switch span.kind {
        case SessionStateSource.asleepKind:
            return NotRecordedLine(symbolName: "moon.zzz", text: String(localized: "Mac asleep", comment: "Why the screen was not recorded at a moment: the Mac was asleep."))
        case SessionStateSource.displaysAsleepKind:
            return NotRecordedLine(symbolName: "display", text: String(localized: "Displays asleep", comment: "Why the screen was not recorded at a moment: the displays were asleep."))
        default:
            let symbolName = sourceSymbol(span.identifier)
            if span.identifier == ActivityRecorder.logIdentifier {
                return NotRecordedLine(
                    symbolName: symbolName,
                    text: reason == "paused" ? String(localized: "Recording paused", comment: "Why nothing was recorded at a moment: the user paused recording.") : reasonText(reason, of: span.identifier)
                )
            }
            return NotRecordedLine(symbolName: symbolName, text: screenReasonText(reason))
        }
    }

    /// Why the screen alone was not recorded, as one sentence: "Screen could not be captured".
    private static func screenReasonText(_ reason: String?) -> String {
        switch reason {
        case "permissionMissing":
            String(localized: "Screen not allowed in \(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings)", comment: "Why the screen was not recorded at a moment: the app was not allowed to record it. The placeholder is the name of System Settings' Privacy & Security, or of System Settings.")
        case "captureFailed": String(localized: "Screen could not be captured", comment: "Why the screen was not recorded at a moment.")
        case RecordingSwitch.turnedOffReason: String(localized: "Screen turned off in Settings", comment: "Why the screen was not recorded at a moment: the user had turned off recording the screen in the app's Settings.")
        default: LocalizedText.facts([sourceName(Permission.screenRecording.identifier), reasonText(reason, of: Permission.screenRecording.identifier)])
        }
    }

    /// What the label on a picture shown where the screen was not recorded says of the
    /// picture: when it was taken, which is before the moment, written as the info writes a
    /// time around the moment.
    static func pictureNote(_ picture: Date, beside moment: Date, formatter: MomentFormatter = MomentFormatter()) -> String {
        String(localized: "Picture from \(formatter.timeInSentence(picture, beside: moment))", comment: "On a picture of the screen shown where the screen was not recorded: when the picture was taken. The time may have its day before it.")
    }

    /// What a source that was not available is, by the identifier its span carries.
    private static func sourceName(_ identifier: String?) -> String {
        switch identifier {
        case Permission.screenRecording.identifier: String(localized: "Screen", comment: "A source of recording that was not available at a moment: the screen.")
        case Permission.accessibility.identifier: String(localized: "Input and Window Text", comment: "A source of recording that was not available at a moment: typing, clicks and the text of windows.")
        case SoundStateSource.soundIdentifier: String(localized: "Sound", comment: "In a moment's info: sound, as a label of the details and as a source of recording that was not available.")
        case Permission.microphone.identifier: String(localized: "Microphone", comment: "A source of recording that was not available at a moment: the microphone.")
        case Permission.systemAudio.identifier: String(localized: "System Audio", comment: "A source of recording that was not available at a moment: the sound the Mac played.")
        case ActivityRecorder.logIdentifier: String(localized: "momentInfo.source.recording", defaultValue: "Recording", comment: "A source of recording that was not available at a moment: all of the app's recording.")
        case NowPlayingSource.identifier: String(localized: "Now Playing", comment: "What was playing on the Mac, by the name macOS gives it in Control Center: a kind of activity that could not be recorded or read for a stretch, and the name of the pane of Settings that holds its switch.")
        case RecordingSwitch.windowText.logIdentifier: String(localized: "Window Text", comment: "A source of recording: the text of the window in front and what is selected in it. A switch in Settings, and in a moment's info a source that was not recorded at a moment.")
        case RecordingSwitch.typedText.logIdentifier: String(localized: "recording.source.typedText", defaultValue: "Typed Text", comment: "A source of recording: what the user typed. A switch in Settings, and in a moment's info a source that was not recorded at a moment.")
        case RecordingSwitch.clipboard.logIdentifier: String(localized: "Clipboard", comment: "A source of recording: what the user copied. A page and a switch in Settings, and in a moment's info a source that was not recorded at a moment.")
        case let identifier?: reportedSourceName(identifier) ?? identifier
        case nil: String(localized: "Unknown", comment: "In a moment's info: a value or a source that is not known.")
        }
    }

    private static func sourceSymbol(_ identifier: String?) -> String {
        switch identifier {
        case Permission.screenRecording.identifier: "display"
        case Permission.accessibility.identifier: "keyboard"
        case SoundStateSource.soundIdentifier: "waveform"
        case Permission.microphone.identifier: "mic"
        case Permission.systemAudio.identifier: "speaker.wave.2"
        case ActivityRecorder.logIdentifier: "pause.circle"
        case NowPlayingSource.identifier: "music.note"
        case RecordingSwitch.windowText.logIdentifier: "text.alignleft"
        case RecordingSwitch.typedText.logIdentifier: "keyboard"
        case RecordingSwitch.clipboard.logIdentifier: "list.clipboard"
        case let identifier? where reportedSourceName(identifier) != nil: "laptopcomputer.and.iphone"
        default: "questionmark.circle"
        }
    }

    /// What a private browser window is called where its title would be: what it showed is
    /// not recorded.
    static var privateWindowTitle: String {
        String(localized: "Private Window", comment: "Where a window's title would be in a moment's info: a private browsing window, whose title and content were not recorded.")
    }

    private static func windowTitle(of window: WindowValue) -> String {
        window.isPrivate == true ? privateWindowTitle : window.title ?? noTitle
    }

    /// Why a source was not recorded, as a few words; `identifier` names the source.
    private static func reasonText(_ reason: String?, of identifier: String?) -> String {
        switch reason {
        case "permissionMissing":
            String(localized: "Not allowed in \(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings)", comment: "Why something was not recorded at a moment: the app was not allowed to record it. The placeholder is the name of System Settings' Privacy & Security, or of System Settings.")
        case "paused": String(localized: "Recording paused", comment: "Why nothing was recorded at a moment: the user paused recording.")
        case "notRunning": String(localized: "\(LocalizedText.appName) was not running", comment: "Why nothing was recorded at a moment. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
        case RecordingSwitch.turnedOffReason where identifier == SoundStateSource.soundIdentifier:
            String(localized: "Audio was off", comment: "Why sound was not recorded at a moment: the user had turned Audio off.")
        case RecordingSwitch.turnedOffReason: String(localized: "Turned off in Settings", comment: "Why something was not recorded at a moment: the user had turned it off in the app's Settings.")
        case "excludedApp": String(localized: "An excluded app was using a microphone", comment: "Why the microphone was not recorded at a moment: an app the user excluded from recording used it.")
        case "noInputDevice": String(localized: "No microphone", comment: "Why the microphone was not recorded at a moment: the Mac had none.")
        case "captureFailed": String(localized: "Could not be captured", comment: "Why something was not recorded at a moment: recording it failed.")
        case "formatChanged", NowPlayingSource.notAnsweringReason:
            String(localized: "Can’t be read on this version of macOS", comment: "Why something macOS reports was not recorded at a moment: this version of macOS keeps it in a way the app cannot read.")
        case NowPlayingSource.privateWindowReason:
            String(localized: "A private window was open in the app that played", comment: "Why what played on the Mac was not recorded at a moment: the browser that played had a private browsing window open.")
        case NowPlayingSource.privateWindowUnknownReason:
            String(localized: "Can’t tell whether a private window was open in the app that played", comment: "Why what played on the Mac was not recorded at a moment: the browser that played did not say whether it had a private browsing window open.")
        case let reason?: reason
        case nil: String(localized: "Reason unknown", comment: "Why something was not recorded at a moment, when it is not known.")
        }
    }

    // MARK: Text

    private static func object(_ json: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    /// A text to offer in full, when its row shows only the start of it.
    private static func fullText(_ fullText: FullText, length: Int = 80) -> FullText? {
        excerpt(fullText.text, length: length) == fullText.text ? nil : fullText
    }

    /// The start of a text on one line, for a row.
    static func excerpt(_ text: String, length: Int = 80) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > length ? line.prefix(length) + "…" : line
    }

    private static func lineCount(_ text: String) -> String {
        let count = text.split(whereSeparator: \.isNewline).count
        return String(localized: "\(count) lines", comment: "How many lines a text of a moment's info has.")
    }
}
