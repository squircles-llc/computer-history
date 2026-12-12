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
        let symbolName: String
        let text: String
        /// Whether the state says by itself what was happening: no one was at the screen.
        var isHeadline = false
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
    }

    /// A group of the info after the first lines, shown closed as one row with a summary.
    struct Group: Equatable {
        enum Kind: String, CaseIterable {
            case said, done, text, windows, states, reported, notRecorded, details

            var title: String {
                switch self {
                case .said: "What Was Said"
                case .done: "What Was Done"
                case .text: "Text"
                case .windows: "Other Windows"
                case .states: "State of the Mac"
                case .reported: "Your Devices"
                case .notRecorded: "Not Recorded"
                case .details: "Details"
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
        /// What the text is, for the group's summary ("Safari", "the picture"); `nil` when
        /// the row says only that it was not read.
        let name: String?
        let value: String
        var detail: String? = nil
        var fullText: FullText? = nil
    }

    /// Another window on screen.
    struct Window: Equatable {
        let bundleID: String
        let applicationName: String
        let title: String
    }

    /// A row of the details: a label and a value, with a quieter line under it.
    struct Detail: Equatable {
        let label: String
        let value: String
        var detail: String? = nil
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

    struct FullText: Equatable {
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
        /// When a span began, saying so when the time is not exact.
        func since(_ span: SpanRecord) -> String {
            span.resolution > 1 ? "Since about \(time(span.startDate))" : "Since \(time(span.startDate))"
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
                    ?? (title == nil ? "No title given" : front.applicationName),
                host: host, time: formatter.fullString(for: moment.date), hasMarker: !moment.markers.isEmpty
            )
        } else {
            header = Header(
                bundleID: nil, title: "Unknown Window", subtitle: "No window was recorded at this time",
                host: nil, time: formatter.fullString(for: moment.date), hasMarker: !moment.markers.isEmpty
            )
        }
        momentTime = time(moment.date)
        reachSeconds = Int((moment.surroundings.duration / 2).rounded())

        // The states that stand out, and the rest of the record as details.
        var stateLines: [StateLine] = []
        var details: [Detail] = []
        if let frame = moment.frame {
            details.append(Detail(label: "Picture", value: "Taken at \(time(frame.reference.date))"))
            details.append(Detail(
                label: "Display", value: displayNames[frame.displayID] ?? "Display \(frame.displayID)",
                detail: "\(frame.pixelWidth) × \(frame.pixelHeight) pixels"
            ))
        } else {
            details.append(Detail(label: "Picture", value: "None recorded"))
        }
        if let front {
            details.append(Detail(label: "App", value: front.value.applicationName, detail: front.value.bundleID))
            details.append(Detail(label: "Window", value: front.value.title ?? "No title given", detail: since(front.span)))
            if let url = front.value.url { details.append(Detail(label: "Address", value: url)) }
            if let document = front.value.document { details.append(Detail(label: "Document", value: document)) }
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
                    details.append(Detail(label: span.kind, value: span.value, detail: since(span)))
                }
            }
        }

        // What was said around the moment, each with the seconds from the moment to when it
        // was said: 0 when it was being said then.
        let said = moment.speech.map { speech in
            let text = speech.text.passages.map(\.text).joined(separator: " ")
            let (source, symbolName) = switch speech.track {
            case .microphone: ("Heard by the microphone", "mic")
            case .system: ("Played by the Mac", "speaker.wave.2")
            case nil: ("Source unknown", "questionmark")
            }
            let end = speech.span.endDate ?? speech.span.startDate
            let offset = speech.span.startDate > moment.date ? speech.span.startDate.timeIntervalSince(moment.date)
                : end < moment.date ? end.timeIntervalSince(moment.date) : 0
            return (offset: offset, quote: Quote(
                time: time(speech.span.startDate), source: source, symbolName: symbolName,
                text: "“\(Self.excerpt(text, length: Self.quoteLength))”",
                fullText: Self.fullText("What Was Said", text, length: Self.quoteLength)
            ))
        }

        // Whether the sound recorded then was transcribed: while a sound is recorded, its
        // last minute or so is not yet.
        let states = Set(moment.sounds.map(\.textState))
        speechNote = if states.contains(.notRead) {
            "Not transcribed yet"
        } else if states.contains(.unreadable) {
            "Could not be transcribed"
        } else {
            nil
        }
        for sound in moment.sounds {
            details.append(Detail(label: "Sound", value: "Recorded from \(time(sound.interval.start))"))
        }

        // What was done around the moment, each with the seconds from the moment, negative
        // before it.
        let done = moment.events.filter { !$0.isImported }.compactMap { event in
            Self.action(for: event).map {
                (offset: event.date.timeIntervalSince(moment.date), action: Action(
                    time: time(event.date), symbolName: $0.symbolName, text: $0.text, detail: $0.detail, fullText: $0.fullText,
                    isAfter: event.date > moment.date, item: Self.runItem(of: event, text: $0.text), kind: event.kind
                ))
            }
        }

        // The text there was.
        var texts: [Text] = []
        let applicationName = front?.value.applicationName ?? "the App"
        if let windowText = moment.windowText {
            let text = windowText.text.passages.map(\.text).joined(separator: "\n")
            texts.append(Text(
                symbolName: "macwindow", title: "From \(applicationName)", name: applicationName, value: Self.lineCount(text),
                detail: windowText.isTruncated ? "Read up to a limit, not to the end" : nil,
                fullText: FullText(title: "Text from \(applicationName)", text: text)
            ))
        }
        if let frame = moment.frame {
            let title = "In the Picture"
            // A frame that waits to be read again keeps the text it was read with before.
            let text = frame.text?.passages.map(\.text).joined(separator: "\n") ?? ""
            if !text.isEmpty {
                texts.append(Text(
                    symbolName: "text.viewfinder", title: title, name: "the picture", value: Self.lineCount(text),
                    fullText: FullText(title: "Text in the Picture", text: text)
                ))
            } else {
                switch frame.textState {
                case .notRead, .unfinished:
                    texts.append(Text(symbolName: "text.viewfinder", title: title, name: nil, value: "Not read yet"))
                case .unreadable:
                    texts.append(Text(symbolName: "text.viewfinder", title: title, name: nil, value: "Could not be read"))
                case .read:
                    break
                }
            }
        }
        for span in moment.spans where span.kind == SelectionStateSource.kind {
            guard let value = Self.object(span.value), let text = value["text"] as? String else { continue }
            texts.append(Text(
                symbolName: "selection.pin.in.out", title: "Selected", name: "a selection", value: "“\(Self.excerpt(text))”", detail: since(span),
                fullText: Self.fullText("Selected Text", text)
            ))
        }
        self.texts = texts

        otherWindows = windows.filter { !$0.value.isFront }.map {
            Window(bundleID: $0.value.bundleID, applicationName: $0.value.applicationName, title: $0.value.title ?? "No title given")
        }

        self.details = details
        reported = Self.reported(in: moment, time: time, since: since, appName: appName)

        // What could not be recorded then.
        missing = moment.unavailableSources.map { span in
            let reason = Self.object(span.value)?["reason"] as? String
            return Missing(
                source: Self.sourceName(span.identifier), symbolName: Self.sourceSymbol(span.identifier), reason: Self.reasonText(reason),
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
            headline = Headline(symbolName: line.symbolName, text: line.text, note: since(nothing), group: .notRecorded)
        } else if let state {
            headline = Headline(symbolName: state.symbolName, text: state.text, note: nil, group: .states)
        } else {
            let nearestSaid = said.min { abs($0.offset) < abs($1.offset) }
            let nearestDone = done.min { abs($0.offset) < abs($1.offset) }
            if let (offset, quote) = nearestSaid, nearestDone.map({ abs(offset) <= abs($0.offset) }) ?? true {
                headline = Headline(symbolName: quote.symbolName, text: quote.text, note: Self.distance(offset), group: .said)
            } else if let (offset, action) = nearestDone {
                headline = Headline(symbolName: action.symbolName, text: action.text, note: Self.distance(offset), group: .done)
            } else {
                headline = nil
            }
        }
    }

    /// The groups after the first lines, in order, each only when it holds something more
    /// than the headline shows. A group the headline is taken from counts only the rest.
    var groups: [Group] {
        var groups: [Group] = []
        let within = "within \(reachSeconds) seconds"
        /// How many of a group's items to count, and whether to call them more.
        func rest(_ count: Int, of kind: Group.Kind) -> (count: Int, more: String) {
            headline?.group == kind ? (count - 1, "more ") : (count, "")
        }
        let said = rest(quotes.count, of: .said)
        if said.count > 0 {
            groups.append(Group(kind: .said, summary: "\(Self.count(said.count, said.more + "quote")) \(within)", canOpen: true))
        } else if let speechNote {
            groups.append(Group(kind: .said, summary: speechNote, canOpen: false))
        }
        let done = rest(actions.count, of: .done)
        if done.count > 0 {
            groups.append(Group(kind: .done, summary: "\(Self.count(done.count, done.more + "action")) \(within)", canOpen: true))
        }
        let names = texts.compactMap(\.name)
        if !names.isEmpty {
            groups.append(Group(kind: .text, summary: "From \(names.formatted(.list(type: .and)))", canOpen: true))
        } else if let text = texts.first {
            groups.append(Group(kind: .text, summary: "Picture \(text.value.lowercased())", canOpen: false))
        }
        if !otherWindows.isEmpty {
            groups.append(Group(kind: .windows, summary: Self.someOf(Self.unique(otherWindows.map(\.applicationName))), canOpen: true))
        }
        if !stateLines.isEmpty {
            groups.append(Group(kind: .states, summary: Self.someOf(stateLines.map(\.text), shown: 1), canOpen: stateLines.count > 1))
        }
        if !reported.isEmpty {
            groups.append(Group(kind: .reported, summary: Self.someOf(Self.unique(reported.map(\.label))), canOpen: true))
        }
        // When nothing was recorded, or the Mac was locked or asleep, the first line says so
        // and what else was missing says nothing more.
        let nothingRecorded = headline.map { $0.group == .notRecorded || $0.group == .states } ?? false
        if !missing.isEmpty, !nothingRecorded {
            let sources = Self.unique(missing.map(\.source))
            // In sentence case, as a list of the sources: "Input and window text, sound".
            let list = sources.map { $0.lowercased() }.joined(separator: ", ")
            let summary = list.prefix(1).uppercased() + list.dropFirst()
            groups.append(Group(kind: .notRecorded, summary: summary, canOpen: true))
        }
        if !details.isEmpty {
            groups.append(Group(kind: .details, summary: Self.someOf(Self.unique(details.map(\.label)), shown: 3), canOpen: true))
        }
        return groups
    }

    /// "a" or "an" before a word, by its first letter.
    private static func article(_ word: String) -> String {
        "AEIOUaeiou".contains(word.first ?? "x") ? "an" : "a"
    }

        /// "1 quote", "4 more actions".
    private static func count(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count.formatted()) \(noun)s"
    }

    /// The first few of a list, and how many more there are.
    private static func someOf(_ items: [String], shown: Int = 2) -> String {
        items.count <= shown + 1 ? items.formatted(.list(type: .and)) : (items.prefix(shown) + ["\(items.count - shown) more"]).formatted(.list(type: .and))
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    /// How far from the moment something was, in whole seconds.
    static func distance(_ offset: TimeInterval) -> String {
        let seconds = Int(abs(offset).rounded())
        guard seconds > 0 else { return "At this moment" }
        return "\(seconds == 1 ? "1 second" : "\(seconds) seconds") \(offset < 0 ? "before" : "after")"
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
        func times(_ count: Int) -> String { count == 1 ? "" : " \(count.formatted()) times" }
        let text: String = if actions[0].kind == InputEventRecorder.keyPressKind {
            "Pressed " + items.map { "\($0.item)\(times($0.count))" }.formatted(.list(type: .and))
        } else if items.count == 1 {
            items[0].item + times(items[0].count)
        } else {
            "Clicked" + times(actions.count)
        }
        return Run(actions: actions, text: text, extent: count(actions.count, "action"))
    }

    private static func action(for event: EventRecord) -> (symbolName: String, text: String, detail: String?, fullText: FullText?)? {
        let value = object(event.value) ?? [:]
        switch event.kind {
        case InputEventRecorder.clickKind:
            let count = value["clickCount"] as? Int ?? 1
            var verb = count == 2 ? "Double-clicked" : count > 2 ? "Clicked \(count) times" : "Clicked"
            if value["button"] as? String == "right" { verb = "Right-clicked" }
            let modifiers = InputEvent.Modifier.symbols((value["modifiers"] as? [String] ?? []).compactMap(InputEvent.Modifier.init))
            if !modifiers.isEmpty { verb = "\(modifiers)-\(verb.lowercased())" }
            let symbol = "cursorarrow.click"
            guard let target = value["target"] as? [String: Any] else { return (symbol, verb, nil, nil) }
            if let title = target["title"] as? String, !title.isEmpty {
                let role = roleDescription(target["role"] as? String, subrole: target["subrole"] as? String)
                return (symbol, "\(verb) “\(title)”", role, nil)
            }
            // What has no name is said by where it is: its app, and its window when it has
            // a title. The kind of element ("group", "text entry area") says little to anyone.
            guard let application = target["applicationName"] as? String else { return (symbol, verb, nil, nil) }
            return (symbol, "\(verb) in \(application)", target["window"] as? String, nil)
        case InputEventRecorder.dragKind:
            return ("hand.draw", "Dragged", nil, nil)
        case InputEventRecorder.keyPressKind:
            return ("command", "Pressed \(value["keys"] as? String ?? "a key")", nil, nil)
        case InputEventRecorder.typedTextKind:
            let text = value["text"] as? String ?? ""
            let deleted = value["deletedBefore"] as? Int ?? 0
            return ("keyboard", "Typed “\(excerpt(text))”", deleted > 0 ? "Deleted \(deleted) characters before" : nil, fullText("Typed Text", text))
        case InputEventRecorder.clipboardKind:
            if let text = value["text"] as? String {
                return (
                    "doc.on.clipboard", "Copied “\(excerpt(text))”", (value["isTruncated"] as? Bool ?? false) ? "Kept up to a limit" : nil,
                    fullText("Copied Text", text)
                )
            }
            // Files by their names; anything else by the kind of content, in the system's words.
            if let files = value["files"] as? [[String: Any]], let first = files.first?["name"] as? String {
                let text = files.count == 1 ? "Copied “\(first)”" : "Copied “\(first)” and \(Self.count(files.count - 1, "more file"))"
                return ("doc.on.clipboard", text, nil, nil)
            }
            let types = value["types"] as? [String] ?? []
            if types.contains(UTType.fileURL.identifier) { return ("doc.on.clipboard", "Copied a file", nil, nil) }
            let kind = types.lazy.compactMap { UTType($0) }.first { !$0.isDynamic && $0.localizedDescription != nil }?.localizedDescription
            return ("doc.on.clipboard", kind.map { "Copied \(Self.article($0)) \($0)" } ?? "Copied", nil, nil)
        case ActivityController.applicationLaunchedKind:
            return ("arrow.up.forward.app", "Opened \(value["name"] as? String ?? event.identifier ?? "an app")", nil, nil)
        case ActivityController.applicationQuitKind:
            return ("xmark.app", "Quit \(value["name"] as? String ?? event.identifier ?? "an app")", nil, nil)
        case AudioOffer.eventKind:
            let name = value["name"] as? String ?? event.identifier ?? "an app"
            let text = switch AudioOffer.Event.Step(rawValue: value["step"] as? String ?? "") {
            case .offered: "Offered to record audio"
            case .recordThisTimeOnly: "Chose “Record This Time Only”"
            case .keepRecordingOn: "Chose “Keep Audio Recording On”"
            case .dontSuggest: "Chose “Don’t Suggest for \(name)”"
            case .notNow: "Chose “Not Now”"
            case .closed: "Closed the offer to record audio"
            case .withdrawn: "Offer to record audio taken back"
            case nil: "Offer to record audio"
            }
            return ("waveform", text, "\(name) was using the microphone", nil)
        default:
            return ("circle.dotted", event.kind, event.value, nil)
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
            return decode(NowPlayingValue.self, span.value).map { StateLine(symbolName: "music.note", text: $0.summary(appName: appName)) }
        }
        let value = object(span.value) ?? [:]
        // Sound in use is named by the app the process worked for, and by the process where it worked for none.
        let name = (value["bundleID"] as? String).map(appName) ?? value["processName"] as? String ?? value["name"] as? String
        switch span.kind {
        case SessionStateSource.screenLockedKind: return StateLine(symbolName: "lock", text: "Screen locked", isHeadline: true)
        case SessionStateSource.displaysAsleepKind, SessionStateSource.asleepKind:
            return notRecordedLine(for: [span]).map { StateLine(symbolName: $0.symbolName, text: $0.text, isHeadline: true) }
        case InputIdleSource.kind: return StateLine(symbolName: "hourglass", text: "No input · \(since)")
        case AudioStateSource.inputUseKind: return StateLine(symbolName: "mic", text: "Microphone in use by \(name ?? span.identifier ?? "an app")")
        case AudioStateSource.outputUseKind: return StateLine(symbolName: "speaker.wave.2", text: "Sound playing from \(name ?? span.identifier ?? "an app")")
        case CameraStateSource.kind: return StateLine(symbolName: "web.camera", text: name.map { "Camera in use by \($0)" } ?? "Camera in use")
        case SystemStateSource.powerKind where value["isLowPowerModeEnabled"] as? Bool == true:
            return StateLine(symbolName: "bolt.badge.automatic", text: "Low Power Mode")
        default: return nil
        }
    }

    /// A state for the details.
    private static func detail(for span: SpanRecord, since: String) -> Detail? {
        let value = object(span.value) ?? [:]
        let name = value["name"] as? String
        switch span.kind {
        case SoundStateSource.recordedMicrophoneKind: return Detail(label: "Recorded From", value: name ?? "Unknown", detail: since)
        case AudioStateSource.deviceKind:
            let isInput = value["role"] as? String == "input"
            return Detail(label: isInput ? "Sound Input" : "Sound Output", value: name ?? "Unknown")
        case SystemStateSource.powerKind:
            let source = value["source"] as? String
            let sourceName = source == "Battery Power" ? "Battery" : source == "AC Power" ? "Power Adapter" : source ?? "Unknown"
            return Detail(label: "Power", value: sourceName)
        case SystemStateSource.inputSourceKind: return Detail(label: "Input Source", value: name ?? "Unknown")
        case SystemStateSource.systemKind:
            let appearance = (value["appearance"] as? String).map { $0.localizedCaseInsensitiveContains("dark") ? "Dark" : "Light" }
            return Detail(
                label: "Computer", value: value["computerName"] as? String ?? "Unknown",
                detail: [value["systemVersion"] as? String, appearance.map { "\($0) appearance" }, value["timeZone"] as? String]
                    .compactMap { $0 }.joined(separator: " · ")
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
        case SessionStateSource.asleepKind: return NotRecordedLine(symbolName: "moon.zzz", text: "Mac asleep")
        case SessionStateSource.displaysAsleepKind: return NotRecordedLine(symbolName: "display", text: "Displays asleep")
        default:
            let symbolName = sourceSymbol(span.identifier)
            if span.identifier == ActivityRecorder.logIdentifier {
                return NotRecordedLine(symbolName: symbolName, text: reason == "paused" ? "Recording paused" : reasonText(reason))
            }
            // The source and its reason as one sentence, as the summary of Not Recorded lists
            // sources: "Screen could not be captured".
            let text = reasonText(reason)
            return NotRecordedLine(symbolName: symbolName, text: "\(sourceName(span.identifier)) \(text.prefix(1).lowercased() + text.dropFirst())")
        }
    }

    /// What the label on a picture shown where the screen was not recorded says of the
    /// picture: when it was taken, which is before the moment, written as the info writes a
    /// time around the moment.
    static func pictureNote(_ picture: Date, beside moment: Date, formatter: MomentFormatter = MomentFormatter()) -> String {
        "Picture from \(formatter.time(picture, beside: moment))"
    }

    /// What a source that was not available is, by the identifier its span carries.
    private static func sourceName(_ identifier: String?) -> String {
        switch identifier {
        case Permission.screenRecording.identifier: "Screen"
        case Permission.accessibility.identifier: "Input and Window Text"
        case SoundStateSource.soundIdentifier: "Sound"
        case Permission.microphone.identifier: "Microphone"
        case Permission.systemAudio.identifier: "System Audio"
        case ActivityRecorder.logIdentifier: "Recording"
        case NowPlayingSource.identifier: "Now Playing"
        case let identifier?: reportedSourceName(identifier) ?? identifier
        case nil: "Unknown"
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
        case let identifier? where reportedSourceName(identifier) != nil: "laptopcomputer.and.iphone"
        default: "questionmark.circle"
        }
    }

    private static func reasonText(_ reason: String?) -> String {
        switch reason {
        case "permissionMissing": "Not allowed in \(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings)"
        case "paused": "Paused"
        case "notRunning": "Computer History was not running"
        case "turnedOff": "Audio was off"
        case "excludedApp": "An excluded app was using a microphone"
        case "noInputDevice": "No microphone"
        case "captureFailed": "Could not be captured"
        case "formatChanged", NowPlayingSource.notAnsweringReason: "Can’t be read on this version of macOS"
        case let reason?: reason
        case nil: "Reason unknown"
        }
    }

    // MARK: Text

    private static func object(_ json: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    /// A text to offer in full, when its row shows only the start of it.
    private static func fullText(_ title: String, _ text: String, length: Int = 80) -> FullText? {
        excerpt(text, length: length) == text ? nil : FullText(title: title, text: text)
    }

    /// The start of a text on one line, for a row.
    static func excerpt(_ text: String, length: Int = 80) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > length ? line.prefix(length) + "…" : line
    }

    private static func lineCount(_ text: String) -> String {
        let count = text.split(whereSeparator: \.isNewline).count
        return count == 1 ? "1 line" : "\(count.formatted()) lines"
    }
}
