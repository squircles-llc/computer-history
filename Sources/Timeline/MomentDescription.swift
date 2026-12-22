import AppKit
import UniformTypeIdentifiers

/// What the moment's info shows, in words, in levels: what the moment is (the window, its site
/// or document, the time) and one line of what was happening then; then groups (what was
/// said, what was done around it, the text there was, the other windows, the states of the
/// Mac, what the user's devices reported, what was not recorded, the rest of the record as
/// details). A group with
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
        /// Full web host used for the icon. The title can omit the www prefix.
        let iconHost: String?
        let time: String
        let hasMarker: Bool

        /// A displayed name can represent several sites. Only the exact host owns the icon.
        func icon(in site: SiteRecord?) -> Data? {
            site?.host == iconHost ? site?.icon : nil
        }

        /// Both the site and its app may have changed while a request was waiting.
        func acceptsIcon(from host: String, app: String, excluding apps: Set<String>) -> Bool {
            iconHost == host && bundleID == app && !apps.contains(app)
        }
    }

    /// A state of the Mac that changes what the moment was.
    struct StateLine: Equatable {
        /// The span the state was read from.
        let spanID: Int64
        let symbolName: String
        let text: String
        /// Since when, for a state that says little without it.
        var detail: String?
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

    /// What played on this Mac at the moment, as Control Center's Now Playing shows it: the
    /// item's picture, its title, its artist and album, and the app that played it.
    struct Play: Equatable {
        /// The span the play was read from.
        let spanID: Int64
        /// The app that played, by the bundle identifier the user knows it by.
        let bundleID: String
        /// The title the app gave, when it gave one.
        let title: String?
        /// The artist and the album, as far as the app gave them.
        let subtitle: String?
        let applicationName: String
        /// What else is said of the play: that macOS reported it rather than the app recording it.
        let note: String?
        /// The name of the item's picture in the library (`Artwork.name`).
        let artwork: String?
    }

    /// A group of the info after the first lines, shown closed as one row with its title.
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
    }

    /// Something said around the moment.
    struct Quote: Equatable {
        let time: String
        let source: String
        let symbolName: String
        let text: String
        /// The whole of what was said.
        let whole: FullText
        /// Whether `text` shows only the start of it.
        let isInPart: Bool
    }

    /// One thing done around the moment, a step of the timeline.
    struct Action: Equatable {
        let time: String
        let symbolName: String
        let text: String
        var detail: String? = nil
        /// The whole of the action's text, which a text typed or copied is titled by.
        let whole: FullText
        /// Whether `text` shows only the start of a text typed or copied.
        var isInPart = false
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
        /// Who or what the text is of, and when, under the title on its page.
        var subtitle: String? = nil
    }

    let header: Header
    let headline: Headline?
    /// What played on this Mac at the moment: the app's own record of it, else macOS's report.
    let plays: [Play]
    /// The states of the Mac that change what the moment was, but the one in the headline.
    let stateLines: [StateLine]
    let quotes: [Quote]
    /// Whether the sound recorded then was transcribed, when it was not.
    let speechNote: String?
    /// Every action, one by one.
    let actions: [Action]
    /// The actions as What Was Done shows them, with runs folded.
    var entries: [Entry] { Self.entries(of: actions) }
    /// The time of the moment, where the timeline of actions marks it.
    let momentTime: String
    let texts: [Text]
    let otherWindows: [Window]
    let details: [Detail]
    /// What macOS reported of the user's devices, each with its device. What played on this
    /// Mac is in `plays`.
    let reported: [DeviceReport]
    /// The sources that were not available at the moment, which Not Recorded lists.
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
        if let front = front?.value {
            let title = front.title.flatMap { $0.isEmpty ? nil : $0 }
            header = Header(
                bundleID: front.bundleID,
                title: title ?? front.applicationName,
                subtitle: host ?? front.document.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? (title == nil ? Self.noTitle : front.applicationName),
                host: host, iconHost: front.url.flatMap(SiteRecord.host(of:)),
                time: formatter.fullString(for: moment.date), hasMarker: !moment.markers.isEmpty
            )
        } else {
            header = Header(
                bundleID: nil, title: String(localized: "Unknown Window", comment: "The title of a moment's info when no window in front was recorded."),
                subtitle: String(localized: "No window was recorded at this time", comment: "Under Unknown Window in a moment's info."),
                host: nil, iconHost: nil, time: formatter.fullString(for: moment.date), hasMarker: !moment.markers.isEmpty
            )
        }
        momentTime = time(moment.date)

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
            // The header names the window by its title, and the app by its name where the title
            // does not; the details add what the header does not say: the app's identifier, and
            // since when the window was in front.
            let appLabel = String(localized: "App", comment: "A label in a moment's details: the app in front, by its name, or by its identifier when the info's header names it.")
            if [header.title, header.subtitle].contains(front.value.applicationName) {
                details.append(Detail(label: appLabel, value: front.value.bundleID, isIdentifier: true))
            } else {
                details.append(Detail(label: appLabel, value: front.value.applicationName, detail: front.value.bundleID))
            }
            details.append(Detail(
                label: String(localized: "Window", comment: "A label in a moment's details: since when the window in front, which the info's header names, was in front."), value: since(front.span)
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
                 SystemStateSource.displayKind, SpanRecord.speechKind, SpanRecord.nowPlayingKind:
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
            case .application(let bundleID):
                (String(localized: "Played by \(appName(bundleID))", comment: "Where something said in a moment's info came from: the sound one app played. The placeholder is the app's name."), "speaker.wave.2")
            case .system, .mixed: (String(localized: "Played by the Mac", comment: "Where something said in a moment's info came from: the sound the Mac played."), "speaker.wave.2")
            case .played, nil: (String(localized: "Source unknown", comment: "Where something said in a moment's info came from, when that is not known."), "questionmark")
            }
            let end = speech.span.endDate ?? speech.span.startDate
            let offset = speech.span.startDate > moment.date ? speech.span.startDate.timeIntervalSince(moment.date)
                : end < moment.date ? end.timeIntervalSince(moment.date) : 0
            let whole = FullText(
                source: .span(speech.span.id), title: Group.Kind.said.title, text: text, subtitle: LocalizedText.facts([source, time(speech.span.startDate)])
            )
            return (offset: offset, whole: whole, quote: Quote(
                time: time(speech.span.startDate), source: source, symbolName: symbolName,
                text: LocalizedText.quoted(Self.excerpt(text, length: Self.quoteLength)),
                whole: whole, isInPart: Self.excerpt(text, length: Self.quoteLength) != text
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
        // Each app's sound and the microphones' are recorded apart, and begin and end on their
        // own; the details say when the sound recorded then began, the earliest of them.
        if let start = moment.sounds.map(\.interval.start).min() {
            details.append(Detail(
                label: String(localized: "Sound", comment: "In a moment's info: sound, as a label of the details and as a source of recording that was not available."),
                value: String(localized: "Recorded from \(sentenceTime(start))", comment: "In a moment's details: when a recording of sound began. The time may have its day before it.")
            ))
        }

        // What was done around the moment, each with the seconds from the moment, negative
        // before it.
        let done = moment.events.filter { !$0.isImported }.compactMap { event in
            Self.action(for: event).map { action in
                // A text in full says when it was typed or copied.
                let whole = FullText(
                    source: .event(event.id), title: action.typed?.title ?? Group.Kind.done.title, text: action.typed?.text ?? action.text, subtitle: time(event.date)
                )
                return (offset: event.date.timeIntervalSince(moment.date), whole: whole, action: Action(
                    time: time(event.date), symbolName: action.symbolName, text: action.text, detail: action.detail, whole: whole,
                    isInPart: action.typed.map { Self.excerpt($0.text) != $0.text } ?? false,
                    isAfter: event.date > moment.date, item: Self.runItem(of: event, text: action.text), kind: event.kind
                ))
            }
        }

        // The text there was.
        var texts: [Text] = []
        if let windowText = moment.windowText {
            let text = windowText.text.passages.map(\.text).joined(separator: "\n")
            let name = front?.value.applicationName
            texts.append(Text(
                symbolName: "macwindow",
                title: name.map { String(localized: "From \($0)", comment: "A row of a moment's Text: the text of the window in front, read from its app. The placeholder is the app's name.") }
                    ?? String(localized: "From the App", comment: "A row of a moment's Text: the text of the window in front, when the app's name is not known."),
                value: Self.lineCount(text),
                detail: windowText.isTruncated ? String(localized: "Read up to a limit, not to the end", comment: "Under a text of a moment's info: the app had more text than was read.") : nil,
                whole: FullText(
                    source: .windowText,
                    title: name.map { String(localized: "Text from \($0)", comment: "The title of a window that shows the whole text read from an app. The placeholder is the app's name.") }
                        ?? String(localized: "Text from the App", comment: "The title of a window that shows the whole text read from the app in front, when its name is not known."),
                    text: text, subtitle: front?.value.title
                ),
                isInPart: true
            ))
        }
        if let frame = moment.frame {
            let title = String(localized: "In the Picture", comment: "A row of a moment's Text: the text read in the picture of the screen.")
            let pictureText = { (text: String) in FullText(source: .pictureText, title: String(localized: "Text in the Picture", comment: "The title of a window that shows the whole text read in a picture of the screen."), text: text, subtitle: String(localized: "Picture from \(sentenceTime(frame.reference.date))", comment: "Subtitle of the full text read in a picture. The time may have its day before it.")) }
            // A frame that waits to be read again keeps the text it was read with before.
            let text = frame.text?.passages.map(\.text).joined(separator: "\n") ?? ""
            if !text.isEmpty {
                texts.append(Text(
                    symbolName: "text.viewfinder", title: title, value: Self.lineCount(text), whole: pictureText(text), isInPart: true
                ))
            } else {
                switch frame.textState {
                case .notRead, .unfinished:
                    let value = String(localized: "Not read for search yet", comment: "Beside In the Picture in a moment's info: the picture's text is not yet read for search. Highlight Text reads the picture on its own, so its text may be selectable already.")
                    texts.append(Text(symbolName: "text.viewfinder", title: title, value: value, whole: pictureText(value)))
                case .unreadable:
                    let value = String(localized: "Could not be read", comment: "Beside In the Picture in a moment's info: the picture's text could not be read.")
                    texts.append(Text(symbolName: "text.viewfinder", title: title, value: value, whole: pictureText(value)))
                case .read:
                    break
                }
            }
        }
        for span in moment.spans where span.kind == SelectionStateSource.kind {
            guard let value = Self.object(span.value), let text = value["text"] as? String else { continue }
            texts.append(Text(
                symbolName: "selection.pin.in.out", title: String(localized: "Selected", comment: "A row of a moment's Text: the text the user had selected."),
                value: LocalizedText.quoted(Self.excerpt(text)), detail: since(span),
                whole: FullText(source: .span(span.id), title: String(localized: "Selected Text", comment: "The title of a window that shows the whole of the text the user had selected."), text: text, subtitle: since(span)),
                isInPart: Self.excerpt(text) != text
            ))
        }
        self.texts = texts

        otherWindows = windows.filter { !$0.value.isFront }.map {
            Window(spanID: $0.span.id, bundleID: $0.value.bundleID, applicationName: $0.value.applicationName, title: $0.value.title ?? Self.noTitle)
        }

        self.details = details
        plays = Self.plays(in: moment, appName: appName)
        reported = Self.reported(in: moment, time: time, since: since, appName: appName)

        // What could not be recorded then.
        missing = moment.unavailableSources.map { span in
            let reason = Self.object(span.value)?["reason"] as? String
            return Missing(
                source: Self.sourceName(span.identifier), symbolName: Self.sourceSymbol(span.identifier), reason: Self.reasonText(reason, of: span.identifier, value: Self.object(span.value)),
                since: since(span)
            )
        }

        // The one line of what was happening: a state that says it by itself, or else what was
        // said or done nearest to the moment, what was said first when both are as near.
        let state = stateLines.first(where: \.isHeadline)
        self.stateLines = stateLines.filter { $0 != state }
        quotes = said.map(\.quote)
        actions = done.map(\.action)
        let unrecorded = moment.unavailableSources.filter { $0.identifier == ActivityRecorder.logIdentifier }
        if let nothing = unrecorded.first(where: TimelineLayout.isDeleted) ?? unrecorded.first,
           let line = Self.notRecordedLine(for: [nothing]) {
            headline = Headline(
                symbolName: line.symbolName, text: line.text, note: since(nothing), group: .notRecorded,
                whole: FullText(source: .span(nothing.id), title: Group.Kind.notRecorded.title, text: line.text, subtitle: since(nothing)), saysNothingWasRecorded: true
            )
        } else if let state {
            headline = Headline(
                symbolName: state.symbolName, text: state.text, note: nil, group: .states,
                whole: FullText(
                    source: .span(state.spanID), title: Group.Kind.states.title, text: state.text, subtitle: moment.spans.first { $0.id == state.spanID }.map(since)
                ), saysNothingWasRecorded: state.meansNothingRecorded
            )
        } else {
            let nearestSaid = said.min { abs($0.offset) < abs($1.offset) }
            let nearestDone = done.min { abs($0.offset) < abs($1.offset) }
            if let (offset, whole, quote) = nearestSaid, nearestDone.map({ abs(offset) <= abs($0.offset) }) ?? true {
                headline = Headline(symbolName: quote.symbolName, text: quote.text, note: Self.distance(offset), group: .said, whole: whole, isInPart: quote.isInPart)
            } else if let (offset, whole, action) = nearestDone {
                headline = Headline(symbolName: action.symbolName, text: action.text, note: Self.distance(offset), group: .done, whole: whole, isInPart: action.isInPart)
            } else {
                headline = nil
            }
        }
    }

    /// The groups after the first lines, in order, each only when it holds something more
    /// than the headline shows. A group the headline is taken from counts only the rest.
    var groups: [Group] {
        var kinds: [Group.Kind] = []
        // A group the headline is taken from holds more only when there is more of it.
        if quotes.count > (headline?.group == .said ? 1 : 0) || speechNote != nil { kinds.append(.said) }
        if actions.count > (headline?.group == .done ? 1 : 0) { kinds.append(.done) }
        if !texts.isEmpty { kinds.append(.text) }
        if !otherWindows.isEmpty { kinds.append(.windows) }
        if !stateLines.isEmpty { kinds.append(.states) }
        if !reported.isEmpty { kinds.append(.reported) }
        // When nothing at all was recorded the first line says so, and what else was missing
        // says nothing more.
        if !missing.isEmpty, headline?.saysNothingWasRecorded != true { kinds.append(.notRecorded) }
        if !details.isEmpty { kinds.append(.details) }
        return kinds.map(Group.init)
    }

    /// What a window without a title is called.
    private static var noTitle: String {
        String(localized: "No title given", comment: "In place of a window's title, when the window had none.")
    }

    /// The label of the picture of the screen in the details.
    private static var pictureLabel: String {
        String(localized: "Picture", comment: "A label in a moment's details: the picture of the screen.")
    }

    static func unique<Item: Hashable>(_ items: [Item]) -> [Item] {
        var seen = Set<Item>()
        return items.filter { seen.insert($0).inserted }
    }

    /// How far from the moment something was, in whole seconds.
    static func distance(_ offset: TimeInterval) -> String {
        let seconds = Int(abs(offset).rounded())
        guard seconds > 0 else { return String(localized: "At this moment", comment: "Before the first line of a moment's info: what it says happened at the moment itself.") }
        let length = length(seconds: seconds)
        return offset < 0
            ? String(localized: "\(length) before", comment: "Before the first line of a moment's info: how long before the moment what it says happened. The placeholder is a length of time, such as 12 seconds or 1 minute, 5 seconds.")
            : String(localized: "\(length) after", comment: "Before the first line of a moment's info: how long after the moment what it says happened. The placeholder is a length of time, such as 12 seconds or 1 minute, 5 seconds.")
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

    /// - Returns: The action's symbol and words, and for a text typed or copied, the text and
    ///   the title it has in full.
    private static func action(for event: EventRecord) -> (symbolName: String, text: String, detail: String?, typed: (title: String, text: String)?)? {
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
                (String(localized: "Typed Text", comment: "The title of a window that shows the whole of a text the user typed."), text)
            )
        case InputEventRecorder.clipboardKind:
            if let text = value["text"] as? String {
                return (
                    "doc.on.clipboard", String(localized: "Copied \(LocalizedText.quoted(excerpt(text)))", comment: "A row of a moment's What Was Done: the text or the file the user copied, quoted."),
                    (value["isTruncated"] as? Bool ?? false) ? String(localized: "Kept up to a limit", comment: "Under a text the user copied: it was longer than what was kept.") : nil,
                    (String(localized: "Copied Text", comment: "The title of a window that shows the whole of a text the user copied."), text)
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

    /// What played on this Mac at the moment, the app's own record of a play first: macOS
    /// reports the same play, and the app's record holds its picture.
    private static func plays(in moment: MomentRecord, appName: (String) -> String) -> [Play] {
        let spans = moment.spans.filter { $0.kind == SpanRecord.nowPlayingKind && isThisMac($0, in: moment) }
        var values: [NowPlayingValue] = []
        var plays: [Play] = []
        for span in spans.filter({ !$0.isImported }) + spans.filter(\.isImported) {
            guard let value = decode(NowPlayingValue.self, span.value), !values.contains(where: { $0.isSameItem(as: value) }) else { continue }
            values.append(value)
            let name = appName(value.applicationBundleID)
            let subtitle: String? = switch (value.artist, value.album) {
            case let (artist?, album?): LocalizedText.artistAndAlbum(artist, album)
            case let (artist, album): artist ?? album
            }
            plays.append(Play(
                spanID: span.id, bundleID: value.applicationBundleID, title: value.title, subtitle: subtitle, applicationName: name,
                note: span.isImported ? reportedSource : nil, artwork: value.artwork
            ))
        }
        return plays
    }

    /// Whether a span is of this Mac: the app's own record, or what macOS reported of the Mac
    /// the app records on.
    static func isThisMac(_ span: SpanRecord, in moment: MomentRecord) -> Bool {
        !span.isImported || moment.devices[span.deviceID]?.identifier != nil
    }

    /// A state worth seeing at a glance: one that changes what the moment was.
    private static func stateLine(for span: SpanRecord, since: String, appName: (String) -> String) -> StateLine? {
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
            return StateLine(spanID: span.id, symbolName: "hourglass", text: String(localized: "No keyboard or pointer activity", comment: "A state of the Mac in a moment's info: no key was pressed and the pointer was not moved or clicked for a while. Since when is under it. It does not say that no one was at the Mac."), detail: since)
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
            return StateLine(spanID: span.id, symbolName: "bolt.badge.automatic", text: SystemString.lowPowerMode.text)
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
                ? String(localized: "Sound Input", comment: "A label in a moment's details: the device sound came in by. The app’s own label: System Settings, Sound, calls the same list Input, which alone would not say what came in.")
                : String(localized: "Sound Output", comment: "A label in a moment's details: the device sound went out by. The app’s own label: System Settings, Sound, calls the same list Output, which alone would not say what went out.")
            return Detail(label: label, value: name ?? unknown)
        case SystemStateSource.powerKind:
            // The power source as macOS names it in its own words, which are not shown.
            let sourceName = switch value["source"] as? String {
            case "Battery Power": SystemString.battery.text
            case "AC Power": SystemString.powerAdapter.text
            case let source?: source
            case nil: unknown
            }
            return Detail(label: String(localized: "Power", comment: "A label in a moment's details: where the Mac's power came from."), value: sourceName)
        case SystemStateSource.inputSourceKind:
            return Detail(label: String(localized: "Input Source", comment: "A label in a moment's details: the keyboard input source that was in use. The app’s own label for one source: System Settings, Keyboard, heads the list of them Input Sources."), value: name ?? unknown)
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
    /// (`ActivityController.isUnrecorded`). Use the reason that covers
    /// the most, that recordings were deleted first, that nothing was recorded before that the Mac slept, that the Mac slept before
    /// that its displays did, and that before that the screen alone was not available.
    static func notRecordedLine(for spans: [SpanRecord]) -> NotRecordedLine? {
        func rank(_ span: SpanRecord) -> Int? {
            switch (span.kind, span.identifier) {
            case (SpanRecord.unavailableKind, ActivityRecorder.logIdentifier): TimelineLayout.isDeleted(span) ? -1 : 0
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
                    text: reason == "paused" ? String(localized: "Recording paused", comment: "Why nothing was recorded at a moment: the user paused recording.") : reasonText(reason, of: span.identifier, value: object(span.value))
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
        case RecordingSwitch.turnedOffReason: screenRecordingWasOff
        default: LocalizedText.facts([sourceName(Permission.screenRecording.identifier), reasonText(reason, of: Permission.screenRecording.identifier)])
        }
    }

    /// What a source that was not available is, by the identifier its span carries.
    private static func sourceName(_ identifier: String?) -> String {
        switch identifier {
        case RecordingSwitch.screen.logIdentifier: RecordingSwitch.screen.name
        case Permission.accessibility.identifier: String(localized: "Input and Window Text", comment: "A source of recording that was not available at a moment: typing, clicks and the text of windows.")
        case SoundStateSource.soundIdentifier: String(localized: "Sound", comment: "In a moment's info: sound, as a label of the details and as a source of recording that was not available.")
        case Permission.microphone.identifier: String(localized: "Microphone", comment: "A source of recording that was not available at a moment: the microphone.")
        case Permission.systemAudio.identifier: String(localized: "System Audio", comment: "A source of recording that was not available at a moment: the sound the Mac played.")
        case ActivityRecorder.logIdentifier: String(localized: "momentInfo.source.recording", defaultValue: "Recording", comment: "A source of recording that was not available at a moment: all of the app's recording.")
        case RecordingSwitch.nowPlaying.logIdentifier: RecordingSwitch.nowPlaying.name
        case RecordingSwitch.windowText.logIdentifier: RecordingSwitch.windowText.name
        case RecordingSwitch.typedText.logIdentifier: RecordingSwitch.typedText.name
        case RecordingSwitch.clipboard.logIdentifier: RecordingSwitch.clipboard.name
        case let identifier?: reportedSourceName(identifier) ?? identifier
        case nil: String(localized: "Unknown", comment: "In a moment's info: a value or a source that is not known.")
        }
    }

    private static func sourceSymbol(_ identifier: String?) -> String {
        switch identifier {
        case RecordingSwitch.screen.logIdentifier: RecordingSwitch.screen.symbolName
        case Permission.accessibility.identifier: "keyboard"
        case SoundStateSource.soundIdentifier: SoundStateSource.symbolName
        case Permission.microphone.identifier: "mic"
        case Permission.systemAudio.identifier: "speaker.wave.2"
        case ActivityRecorder.logIdentifier: "pause.circle"
        case RecordingSwitch.nowPlaying.logIdentifier: RecordingSwitch.nowPlaying.symbolName
        case RecordingSwitch.windowText.logIdentifier: RecordingSwitch.windowText.symbolName
        case RecordingSwitch.typedText.logIdentifier: RecordingSwitch.typedText.symbolName
        case RecordingSwitch.clipboard.logIdentifier: RecordingSwitch.clipboard.symbolName
        case let identifier? where reportedSourceName(identifier) != nil: RecordingSwitch.reportedActivity.symbolName
        default: "questionmark.circle"
        }
    }

    private static var screenRecordingWasOff: String {
        String(localized: "Screen recording was off", comment: "On the timeline and in a moment’s info. The screen recording switch was off in the menu or Settings. The display could still be on.")
    }

    /// Why a source was not recorded, as a few words; `identifier` names the source, and
    /// `value`, the value of the span that says so, names the app for the time it did not run.
    private static func reasonText(_ reason: String?, of identifier: String?, value: [String: Any]? = nil) -> String {
        switch reason {
        case "permissionMissing":
            String(localized: "Not allowed in \(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings)", comment: "Why something was not recorded at a moment: the app was not allowed to record it. The placeholder is the name of System Settings' Privacy & Security, or of System Settings.")
        case "paused": String(localized: "Recording paused", comment: "Why nothing was recorded at a moment: the user paused recording.")
        case ActivityRecorder.deletedReason: String(localized: "Recordings deleted", comment: "Why there is nothing at a moment: the user deleted what was recorded then.")
        case ActivityRecorder.notRunningReason:
            String(localized: "\(notRunningName(value)) was not running", comment: "Why nothing was recorded at a moment. The placeholder is the name of the app that was not running: this app’s name as translated for the Finder, or another app’s name as it gives it; where your language gives this app’s name another form in this sentence, write that form instead of the placeholder.")
        case RecordingSwitch.turnedOffReason where identifier == RecordingSwitch.screen.logIdentifier:
            screenRecordingWasOff
        case RecordingSwitch.turnedOffReason where identifier == SoundStateSource.soundIdentifier:
            String(localized: "Audio was off", comment: "Why sound was not recorded at a moment: the user had turned Audio off.")
        case RecordingSwitch.turnedOffReason: String(localized: "Turned off", comment: "Why something was not recorded at a moment: the user had turned it off, in the app's menu or Settings.")
        case SoundStateSource.excludedAppReason: String(localized: "An excluded app was using a microphone", comment: "Why the microphone was not recorded at a moment: an app the user excluded from recording used it.")
        case "noInputDevice": String(localized: "No microphone", comment: "Why the microphone was not recorded at a moment: the Mac had none.")
        case "captureFailed": String(localized: "Could not be captured", comment: "Why something was not recorded at a moment: recording it failed.")
        case "formatChanged", NowPlayingSource.notAnsweringReason:
            String(localized: "Can’t be read on this version of macOS", comment: "Why something macOS reports was not recorded at a moment: this version of macOS keeps it in a way the app cannot read.")
        case let reason?: reason
        case nil: String(localized: "Reason unknown", comment: "Why something was not recorded at a moment, when it is not known.")
        }
    }

    /// The name of the app that a span of the time it did not run names: this app's name in the
    /// language it runs in when the span names this app, else the name the span holds. A
    /// library may be read by a build other than the one that keeps it.
    static func notRunningName(_ value: [String: Any]?) -> String {
        let bundleID = value?["bundleID"] as? String
        guard let name = value?["applicationName"] as? String, bundleID != Bundle.main.bundleIdentifier else { return LocalizedText.appName }
        return name
    }

    // MARK: Text

    private static func object(_ json: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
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
