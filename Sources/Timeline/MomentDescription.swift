import AppKit

/// What the moment's info shows, in words: the library's record of a moment, grouped in
/// sections of labeled rows. Unknown is said to be unknown, an approximate time is said to
/// be approximate, and a source that was not available is listed with its reason.
struct MomentDescription: Equatable {
    struct Row: Equatable {
        let label: String
        let value: String
        /// A second, quieter line under the value: when a state began, how exact it is.
        var detail: String? = nil
        /// Text that the row offers to show in full.
        var fullText: FullText? = nil
    }

    struct FullText: Equatable {
        let title: String
        let text: String
    }

    struct Section: Equatable {
        let title: String
        let rows: [Row]
        /// A line under the title that says what the section covers.
        var note: String? = nil
    }

    let sections: [Section]

    /// - Parameter displayNames: Names of displays by their identifier, for the displays
    ///   that the system can still name.
    init(_ moment: MomentRecord, displayNames: [UInt32: String] = [:], timeZone: TimeZone = .current) {
        var format = Date.FormatStyle(date: .omitted, time: .standard)
        format.timeZone = timeZone
        var fullFormat = Date.FormatStyle(date: .abbreviated, time: .standard)
        fullFormat.timeZone = timeZone
        func time(_ date: Date) -> String { date.formatted(format) }
        /// When a span began, saying so when the time is not exact.
        func since(_ span: SpanRecord) -> String {
            span.resolution > 1 ? "Since about \(time(span.startDate))" : "Since \(time(span.startDate))"
        }

        var sections: [Section] = []

        // The moment and its picture.
        var momentRows = [Row(label: "Time", value: moment.date.formatted(fullFormat))]
        if let frame = moment.frame {
            momentRows.append(Row(label: "Picture", value: "Taken at \(time(frame.reference.date))"))
            momentRows.append(Row(
                label: "Display", value: displayNames[frame.displayID] ?? "Display \(frame.displayID)",
                detail: "\(frame.pixelWidth) × \(frame.pixelHeight) pixels"
            ))
        } else {
            momentRows.append(Row(label: "Picture", value: "None recorded"))
        }
        if let star = moment.stars.min(by: { abs($0.timeIntervalSince(moment.date)) < abs($1.timeIntervalSince(moment.date)) }) {
            momentRows.append(Row(label: "Starred", value: "At \(time(star))"))
        }
        sections.append(Section(title: "Moment", rows: momentRows))

        // The window in front, then the others on screen.
        let windows = moment.windows
        if let front = windows.first(where: { $0.value.isFront }) {
            var rows = [
                Row(label: "App", value: front.value.applicationName, detail: front.value.bundleID),
                Row(label: "Title", value: front.value.title ?? "No title given", detail: since(front.span)),
            ]
            if let url = front.value.url { rows.append(Row(label: "Address", value: url)) }
            if let document = front.value.document { rows.append(Row(label: "Document", value: document)) }
            sections.append(Section(title: "Front Window", rows: rows))
        } else {
            sections.append(Section(title: "Front Window", rows: [Row(label: "App", value: "Unknown")]))
        }
        let others = windows.filter { !$0.value.isFront }
        if !others.isEmpty {
            sections.append(Section(
                title: "Other Windows",
                rows: others.map { Row(label: $0.value.applicationName, value: $0.value.title ?? "No title given") }
            ))
        }

        // The text that was read, and the text that was selected.
        var textRows: [Row] = []
        if let windowText = moment.windowText {
            let text = windowText.text.passages.map(\.text).joined(separator: "\n")
            textRows.append(Row(
                label: "From the App", value: Self.lineCount(text),
                detail: windowText.isTruncated ? "Read up to a limit, not to the end" : nil,
                fullText: FullText(title: "Text from the App", text: text)
            ))
        } else {
            textRows.append(Row(label: "From the App", value: "None recorded"))
        }
        if let frame = moment.frame {
            switch frame.textState {
            case .notRead:
                textRows.append(Row(label: "In the Picture", value: "Not read yet"))
            case .unreadable:
                textRows.append(Row(label: "In the Picture", value: "Could not be read"))
            case .read:
                let text = frame.text?.passages.map(\.text).joined(separator: "\n") ?? ""
                textRows.append(text.isEmpty
                    ? Row(label: "In the Picture", value: "None found")
                    : Row(label: "In the Picture", value: Self.lineCount(text), fullText: FullText(title: "Text in the Picture", text: text)))
            }
        }
        for span in moment.spans where span.kind == SelectionStateSource.kind {
            guard let value = Self.object(span.value), let text = value["text"] as? String else { continue }
            textRows.append(Row(
                label: "Selected", value: Self.excerpt(text), detail: since(span), fullText: Self.fullText("Selected Text", text)
            ))
        }
        sections.append(Section(title: "Text", rows: textRows))

        let reach = Int((moment.surroundings.duration / 2).rounded())
        let surroundingsNote = "From \(reach) seconds before to \(reach) seconds after"

        // The sound recorded then, and what was said around the moment.
        var soundRows: [Row] = []
        for sound in moment.sounds {
            let detail: String? = switch sound.textState {
            case .notRead: "Not written down yet"
            case .unreadable: "Could not be written down"
            case .read: nil
            }
            soundRows.append(Row(label: "Recording", value: "Started at \(time(sound.interval.start))", detail: detail))
        }
        for span in moment.spans where span.kind == SoundStateSource.recordedMicrophoneKind {
            soundRows.append(Row(label: "Recorded From", value: Self.object(span.value)?["name"] as? String ?? "Unknown", detail: since(span)))
        }
        for speech in moment.speech {
            let text = speech.text.passages.map(\.text).joined(separator: " ")
            let source = switch speech.track {
            case .microphone: "Heard by the microphone"
            case .system: "Played by the Mac"
            case nil: "Source unknown"
            }
            soundRows.append(Row(
                label: time(speech.span.startDate), value: "“\(Self.excerpt(text))”", detail: source,
                fullText: Self.fullText("What Was Said", text)
            ))
        }
        if !soundRows.isEmpty {
            sections.append(Section(title: "Sound", rows: soundRows, note: moment.speech.isEmpty ? nil : "What was said: \(surroundingsNote.lowercased())"))
        }

        // What was done around the moment.
        let events = moment.events.compactMap { event in
            Self.describe(event).map { Row(label: time(event.date), value: $0.value, detail: $0.detail, fullText: $0.fullText) }
        }
        sections.append(Section(
            title: "Activity",
            rows: events.isEmpty ? [Row(label: "", value: "None recorded")] : events,
            note: surroundingsNote
        ))

        // The states of the Mac that held.
        var states: [Row] = []
        var other: [Row] = []
        for span in moment.spans {
            switch span.kind {
            case SpanRecord.windowKind, WindowContentSource.kind, SelectionStateSource.kind, SpanRecord.unavailableKind,
                 SystemStateSource.displayKind, SpanRecord.speechKind, SoundStateSource.recordedMicrophoneKind:
                continue
            default:
                if let row = Self.describe(span, since: since(span)) { states.append(row) } else {
                    other.append(Row(label: span.kind, value: span.value, detail: since(span)))
                }
            }
        }
        if !states.isEmpty { sections.append(Section(title: "Mac", rows: states)) }
        if !other.isEmpty { sections.append(Section(title: "Other", rows: other)) }

        // What could not be recorded then.
        let unavailable = moment.unavailableSources.map { span in
            let reason = Self.object(span.value)?["reason"] as? String
            return Row(label: Self.sourceName(span.identifier), value: Self.reasonText(reason), detail: since(span))
        }
        if !unavailable.isEmpty { sections.append(Section(title: "Not Recorded", rows: unavailable)) }

        self.sections = sections
    }

    // MARK: Events

    private static func describe(_ event: EventRecord) -> (value: String, detail: String?, fullText: FullText?)? {
        let value = object(event.value) ?? [:]
        switch event.kind {
        case InputEventRecorder.clickKind:
            let count = value["clickCount"] as? Int ?? 1
            var verb = count == 2 ? "Double-clicked" : count > 2 ? "Clicked \(count) times" : "Clicked"
            if value["button"] as? String == "right" { verb = "Right-clicked" }
            if let modifiers = value["modifiers"] as? String, !modifiers.isEmpty { verb = "\(modifiers)-\(verb.lowercased())" }
            guard let target = value["target"] as? [String: Any] else { return (verb, nil, nil) }
            let role = roleDescription(target["role"] as? String, subrole: target["subrole"] as? String)
            if let title = target["title"] as? String, !title.isEmpty {
                return ("\(verb) “\(title)”", role, nil)
            }
            return (role.map { "\(verb) \($0)" } ?? verb, nil, nil)
        case InputEventRecorder.dragKind:
            return ("Dragged", nil, nil)
        case InputEventRecorder.keyPressKind:
            return ("Pressed \(value["keys"] as? String ?? "a key")", nil, nil)
        case InputEventRecorder.typedTextKind:
            let text = value["text"] as? String ?? ""
            let deleted = value["deletedBefore"] as? Int ?? 0
            return ("Typed “\(excerpt(text))”", deleted > 0 ? "Deleted \(deleted) characters before" : nil, fullText("Typed Text", text))
        case InputEventRecorder.clipboardKind:
            if let text = value["text"] as? String {
                return ("Copied “\(excerpt(text))”", (value["isTruncated"] as? Bool ?? false) ? "Kept up to a limit" : nil, fullText("Copied Text", text))
            }
            return ("Copied", (value["types"] as? [String])?.first, nil)
        case ActivityController.applicationLaunchedKind:
            return ("Opened \(value["name"] as? String ?? event.identifier ?? "an app")", nil, nil)
        case ActivityController.applicationQuitKind:
            return ("Quit \(value["name"] as? String ?? event.identifier ?? "an app")", nil, nil)
        default:
            return (event.kind, event.value, nil)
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

    private static func describe(_ span: SpanRecord, since: String) -> Row? {
        let value = object(span.value) ?? [:]
        let name = value["processName"] as? String ?? value["name"] as? String
        switch span.kind {
        case SessionStateSource.screenLockedKind: return Row(label: "Screen", value: "Locked", detail: since)
        case SessionStateSource.displaysAsleepKind: return Row(label: "Displays", value: "Asleep", detail: since)
        case SessionStateSource.asleepKind: return Row(label: "Mac", value: "Asleep", detail: since)
        case InputIdleSource.kind: return Row(label: "Input", value: "None", detail: since)
        case AudioStateSource.inputUseKind: return Row(label: "Microphone", value: "In use by \(name ?? span.identifier ?? "an app")", detail: since)
        case AudioStateSource.outputUseKind: return Row(label: "Sound", value: "Playing from \(name ?? span.identifier ?? "an app")", detail: since)
        case CameraStateSource.kind: return Row(label: "Camera", value: "In use", detail: name.map { "\($0) · \(since)" } ?? since)
        case AudioStateSource.deviceKind:
            let isInput = value["role"] as? String == "input"
            return Row(label: isInput ? "Sound Input" : "Sound Output", value: name ?? "Unknown")
        case SystemStateSource.powerKind:
            let source = value["source"] as? String
            let lowPower = value["isLowPowerModeEnabled"] as? Bool ?? false
            let sourceName = source == "Battery Power" ? "Battery" : source == "AC Power" ? "Power Adapter" : source ?? "Unknown"
            return Row(label: "Power", value: sourceName, detail: lowPower ? "Low Power Mode on" : nil)
        case SystemStateSource.inputSourceKind: return Row(label: "Input Source", value: name ?? "Unknown")
        case SystemStateSource.systemKind:
            let appearance = (value["appearance"] as? String).map { $0.localizedCaseInsensitiveContains("dark") ? "Dark" : "Light" }
            return Row(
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
        case let reason?: reason
        case nil: "Reason unknown"
        }
    }

    // MARK: Text

    private static func object(_ json: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    /// A text to offer in full, when its row shows only the start of it.
    private static func fullText(_ title: String, _ text: String) -> FullText? {
        excerpt(text) == text ? nil : FullText(title: title, text: text)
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
