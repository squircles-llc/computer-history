import AppKit

/// What the moment's info shows, in words, arranged by what the user looks for first: what
/// the moment is (the window, its site or document, the time), the states of the Mac that
/// stand out, what was said, what was done around it, the text there was, the other windows,
/// and the rest of the record as details. Unknown is said to be unknown, an approximate time
/// is said to be approximate, and a source that was not available is listed with its reason.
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
        let isStarred: Bool
    }

    /// A state of the Mac that stands out, shown as a small mark under the header.
    struct Mark: Equatable {
        let symbolName: String
        let text: String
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
    }

    /// A text recorded at the moment.
    struct Text: Equatable {
        let symbolName: String
        let title: String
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
        let reason: String
        let since: String
    }

    struct FullText: Equatable {
        let title: String
        let text: String
    }

    let header: Header
    let marks: [Mark]
    let quotes: [Quote]
    /// Whether the sound recorded then was written down, when that is not plain from the quotes.
    let speechNote: String?
    let actions: [Action]
    /// The time of the moment, where the timeline of actions marks it.
    let momentTime: String
    /// How far around the moment what was said and done is included.
    let reach: String
    let texts: [Text]
    let otherWindows: [Window]
    let details: [Detail]
    let missing: [Missing]

    /// - Parameter displayNames: Names of displays by their identifier, for the displays
    ///   that the system can still name.
    init(_ moment: MomentRecord, displayNames: [UInt32: String] = [:], timeZone: TimeZone = .current) {
        var format = Date.FormatStyle(date: .omitted, time: .standard)
        format.timeZone = timeZone
        var fullFormat = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute().second()
        fullFormat.timeZone = timeZone
        func time(_ date: Date) -> String { date.formatted(format) }
        /// When a span began, saying so when the time is not exact.
        func since(_ span: SpanRecord) -> String {
            span.resolution > 1 ? "Since about \(time(span.startDate))" : "Since \(time(span.startDate))"
        }

        // What the moment is.
        let windows = moment.windows
        let front = windows.first { $0.value.isFront }
        let host = front?.value.url.flatMap { URL(string: $0)?.host() }.map(Self.siteName)
        if let front = front?.value {
            let title = front.title.flatMap { $0.isEmpty ? nil : $0 }
            header = Header(
                bundleID: front.bundleID,
                title: title ?? front.applicationName,
                subtitle: host ?? front.document.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? (title == nil ? "No title given" : front.applicationName),
                host: host, time: moment.date.formatted(fullFormat), isStarred: !moment.stars.isEmpty
            )
        } else {
            header = Header(
                bundleID: nil, title: "Unknown Window", subtitle: "No window was recorded at this time",
                host: nil, time: moment.date.formatted(fullFormat), isStarred: !moment.stars.isEmpty
            )
        }
        momentTime = time(moment.date)
        let seconds = Int((moment.surroundings.duration / 2).rounded())
        reach = "From \(seconds) seconds before to \(seconds) seconds after"

        // The states that stand out, and the rest of the record as details.
        var marks: [Mark] = []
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
        for span in moment.spans {
            switch span.kind {
            case SpanRecord.windowKind, WindowContentSource.kind, SelectionStateSource.kind, SpanRecord.unavailableKind,
                 SystemStateSource.displayKind, SpanRecord.speechKind:
                continue
            default:
                if let mark = Self.mark(for: span, since: since(span)) {
                    marks.append(mark)
                } else if let detail = Self.detail(for: span, since: since(span)) {
                    details.append(detail)
                } else {
                    details.append(Detail(label: span.kind, value: span.value, detail: since(span)))
                }
            }
        }
        self.marks = marks

        // What was said around the moment.
        quotes = moment.speech.map { speech in
            let text = speech.text.passages.map(\.text).joined(separator: " ")
            let (source, symbolName) = switch speech.track {
            case .microphone: ("Heard by the microphone", "mic")
            case .system: ("Played by the Mac", "speaker.wave.2")
            case nil: ("Source unknown", "questionmark")
            }
            return Quote(
                time: time(speech.span.startDate), source: source, symbolName: symbolName,
                text: "“\(Self.excerpt(text, length: Self.quoteLength))”",
                fullText: Self.fullText("What Was Said", text, length: Self.quoteLength)
            )
        }

        // Whether the sound recorded then was written down.
        let states = Set(moment.sounds.map(\.textState))
        speechNote = if states.contains(.notRead) {
            "The sound recorded then is not written down yet."
        } else if states.contains(.unreadable) {
            "The sound recorded then could not be written down."
        } else if !moment.sounds.isEmpty && moment.speech.isEmpty {
            "Nothing was said."
        } else {
            nil
        }
        for sound in moment.sounds {
            details.append(Detail(label: "Sound", value: "Recorded from \(time(sound.interval.start))"))
        }

        // What was done around the moment.
        actions = moment.events.compactMap { event in
            Self.action(for: event).map {
                Action(
                    time: time(event.date), symbolName: $0.symbolName, text: $0.text, detail: $0.detail, fullText: $0.fullText,
                    isAfter: event.date > moment.date
                )
            }
        }

        // The text there was.
        var texts: [Text] = []
        let applicationName = front?.value.applicationName ?? "the App"
        if let windowText = moment.windowText {
            let text = windowText.text.passages.map(\.text).joined(separator: "\n")
            texts.append(Text(
                symbolName: "macwindow", title: "From \(applicationName)", value: Self.lineCount(text),
                detail: windowText.isTruncated ? "Read up to a limit, not to the end" : nil,
                fullText: FullText(title: "Text from \(applicationName)", text: text)
            ))
        } else {
            texts.append(Text(symbolName: "macwindow", title: "From \(applicationName)", value: "None recorded"))
        }
        if let frame = moment.frame {
            let title = "In the Picture"
            switch frame.textState {
            case .notRead, .unfinished:
                texts.append(Text(symbolName: "text.viewfinder", title: title, value: "Not read yet"))
            case .unreadable:
                texts.append(Text(symbolName: "text.viewfinder", title: title, value: "Could not be read"))
            case .read:
                let text = frame.text?.passages.map(\.text).joined(separator: "\n") ?? ""
                texts.append(text.isEmpty
                    ? Text(symbolName: "text.viewfinder", title: title, value: "None found")
                    : Text(
                        symbolName: "text.viewfinder", title: title, value: Self.lineCount(text),
                        fullText: FullText(title: "Text in the Picture", text: text)
                    ))
            }
        }
        for span in moment.spans where span.kind == SelectionStateSource.kind {
            guard let value = Self.object(span.value), let text = value["text"] as? String else { continue }
            texts.append(Text(
                symbolName: "selection.pin.in.out", title: "Selected", value: "“\(Self.excerpt(text))”", detail: since(span),
                fullText: Self.fullText("Selected Text", text)
            ))
        }
        self.texts = texts

        otherWindows = windows.filter { !$0.value.isFront }.map {
            Window(bundleID: $0.value.bundleID, applicationName: $0.value.applicationName, title: $0.value.title ?? "No title given")
        }

        self.details = details

        // What could not be recorded then.
        missing = moment.unavailableSources.map { span in
            let reason = Self.object(span.value)?["reason"] as? String
            return Missing(source: Self.sourceName(span.identifier), reason: Self.reasonText(reason), since: since(span))
        }
    }

    /// How long a quote is shown before it offers the rest.
    static let quoteLength = 240

    /// A host without the "www." that most sites put before their name.
    private static func siteName(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: Events

    private static func action(for event: EventRecord) -> (symbolName: String, text: String, detail: String?, fullText: FullText?)? {
        let value = object(event.value) ?? [:]
        switch event.kind {
        case InputEventRecorder.clickKind:
            let count = value["clickCount"] as? Int ?? 1
            var verb = count == 2 ? "Double-clicked" : count > 2 ? "Clicked \(count) times" : "Clicked"
            if value["button"] as? String == "right" { verb = "Right-clicked" }
            if let modifiers = value["modifiers"] as? String, !modifiers.isEmpty { verb = "\(modifiers)-\(verb.lowercased())" }
            let symbol = "cursorarrow.click"
            guard let target = value["target"] as? [String: Any] else { return (symbol, verb, nil, nil) }
            let role = roleDescription(target["role"] as? String, subrole: target["subrole"] as? String)
            if let title = target["title"] as? String, !title.isEmpty {
                return (symbol, "\(verb) “\(title)”", role, nil)
            }
            return (symbol, role.map { "\(verb) \($0)" } ?? verb, nil, nil)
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
            return ("doc.on.clipboard", "Copied", (value["types"] as? [String])?.first, nil)
        case ActivityController.applicationLaunchedKind:
            return ("arrow.up.forward.app", "Opened \(value["name"] as? String ?? event.identifier ?? "an app")", nil, nil)
        case ActivityController.applicationQuitKind:
            return ("xmark.app", "Quit \(value["name"] as? String ?? event.identifier ?? "an app")", nil, nil)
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
    private static func mark(for span: SpanRecord, since: String) -> Mark? {
        let value = object(span.value) ?? [:]
        let name = value["processName"] as? String ?? value["name"] as? String
        switch span.kind {
        case SessionStateSource.screenLockedKind: return Mark(symbolName: "lock", text: "Screen locked")
        case SessionStateSource.displaysAsleepKind: return Mark(symbolName: "display", text: "Displays asleep")
        case SessionStateSource.asleepKind: return Mark(symbolName: "moon.zzz", text: "Mac asleep")
        case InputIdleSource.kind: return Mark(symbolName: "hourglass", text: "No input · \(since)")
        case AudioStateSource.inputUseKind: return Mark(symbolName: "mic", text: "Microphone in use by \(name ?? span.identifier ?? "an app")")
        case AudioStateSource.outputUseKind: return Mark(symbolName: "speaker.wave.2", text: "Sound playing from \(name ?? span.identifier ?? "an app")")
        case CameraStateSource.kind: return Mark(symbolName: "video", text: name.map { "Camera in use by \($0)" } ?? "Camera in use")
        case SystemStateSource.powerKind where value["isLowPowerModeEnabled"] as? Bool == true:
            return Mark(symbolName: "bolt.badge.automatic", text: "Low Power Mode")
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

    /// What a source that was not available is, by the identifier its span carries.
    private static func sourceName(_ identifier: String?) -> String {
        switch identifier {
        case Permission.screenRecording.identifier: "Screen"
        case Permission.accessibility.identifier: "Input and Window Text"
        case SoundStateSource.soundIdentifier: "Sound"
        case Permission.microphone.identifier: "Microphone"
        case Permission.systemAudio.identifier: "System Audio"
        case "activity": "Recording"
        case let identifier?: identifier
        case nil: "Unknown"
        }
    }

    private static func reasonText(_ reason: String?) -> String {
        switch reason {
        case "permissionMissing": "Not allowed in \(SystemSettingsNames.privacyAndSecurity ?? SystemSettingsNames.systemSettings)"
        case "paused": "Paused"
        case "notRunning": "Computer History was not running"
        case "turnedOff": "Audio Capture was off"
        case "excludedApp": "An excluded app was using a microphone"
        case "noInputDevice": "No microphone"
        case "captureFailed": "Could not be captured"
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
