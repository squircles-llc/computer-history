import AppKit
import Testing
@testable import App

/// The moment's info: what the library says about a moment, how it is put in words, and
/// how the popover looks. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder) struct MomentInfoTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// The info, showing its changes at once, so that a test reads each layout and page as it
    /// ends. `changesAreAnimated` checks what is asked for otherwise.
    private static func makeController(
        details: MomentDescription, preferences: Preferences, artwork: @escaping (String) async -> Artwork? = { _ in nil }
    ) -> MomentInfoViewController {
        MomentInfoViewController(
            details: details, preferences: preferences, motion: Motion { _, changes, completion in changes(); completion() }, artwork: artwork
        )
    }

    private func makeLibrary() throws -> Library {
        try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
    }

    private func json<Value: Encodable>(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try! encoder.encode(value), as: UTF8.self)
    }

    private func span(_ kind: String, from start: TimeInterval, to end: TimeInterval?, identifier: String? = nil, value: String = "{}", resolution: TimeInterval = 0) -> SpanRecord {
        SpanRecord(
            kind: kind, deviceID: 1, startDate: date(start), endDate: end.map(date), resolution: resolution,
            identifier: identifier, value: value, source: "test"
        )
    }

    private func event(_ kind: String, at seconds: TimeInterval, value: String) -> EventRecord {
        EventRecord(kind: kind, deviceID: 1, date: date(seconds), value: value, source: "test")
    }

    /// Different sites can have the same displayed name. A reply also belongs to
    /// the app showing that site, which can become excluded while the reply waits.
    @Test func anIconBelongsToTheFullHostAndApp() {
        func header(_ address: String) -> MomentDescription.Header {
            let window = WindowValue(
                bundleID: "app", applicationName: "App", title: "Title", url: address, displayID: 1, frame: nil, isFront: true
            )
            let record = MomentRecord(
                date: start, frame: nil, spans: [span(SpanRecord.windowKind, from: 0, to: 1, value: json(window))],
                windowText: nil, surroundings: DateInterval(start: start, duration: 1), sounds: [], speech: [],
                site: nil, events: [], markers: []
            )
            return MomentDescription(record).header
        }
        let www = header("https://www.example.test/a")
        let bare = header("https://example.test/b")
        let site = SiteRecord(host: "www.example.test", icon: Data([3]), checkedDate: start)
        #expect(www.host == "example.test")
        #expect(www.subtitle == bare.subtitle)
        #expect(www.icon(in: site) == site.icon)
        #expect(bare.icon(in: site) == nil)
        #expect(www.acceptsIcon(from: site.host, app: "app", excluding: []))
        #expect(!bare.acceptsIcon(from: site.host, app: "app", excluding: []))
        #expect(!www.acceptsIcon(from: site.host, app: "other", excluding: []))
        #expect(!www.acceptsIcon(from: site.host, app: "app", excluding: ["app"]))
        #expect(header("http://WWW.Example.test/c").iconHost == site.host)
        #expect(header("file:///example").iconHost == nil)
    }

    /// A library with a moment rich in data at 100 s: windows, the text of the window in
    /// front and of the frame, a selection, input around it, states of the Mac and a marker.
    private func fillRichMoment(_ library: Library) async throws {
        let front = WindowValue(
            bundleID: "com.apple.Safari", applicationName: "Safari", title: "Release Notes", url: "https://example.com/notes",
            document: nil, displayID: 1, frame: [0, 0, 1200, 800], isFront: true
        )
        let other = WindowValue(
            bundleID: "com.apple.mail", applicationName: "Mail", title: "Inbox", url: nil, document: nil, displayID: 1,
            frame: [100, 100, 900, 700], isFront: false
        )
        let frontID = try await library.insert(span(SpanRecord.windowKind, from: 60, to: nil, identifier: "11", value: json(front)))
        try await library.insert(span(SpanRecord.windowKind, from: 20, to: nil, identifier: "12", value: json(other)))
        try await library.insert(span(
            WindowContentSource.kind, from: 90, to: 110,
            value: json(WindowContentValue(bundleID: "com.apple.Safari", reading: nil, elementCount: 40, isTruncated: true))
        ), text: TextReading(windowLines: ["Version 2", "Fixed the timeline", "Faster search"]))
        try await library.insert(span(SelectionStateSource.kind, from: 95, to: 120, value: #"{"text":"Fixed the timeline"}"#))
        try await library.insert(span(AudioStateSource.inputUseKind, from: 30, to: nil, identifier: "us.zoom.xos", value: #"{"processName":"zoom.us"}"#))
        try await library.insert(span(SystemStateSource.powerKind, from: 0, to: nil, value: #"{"isLowPowerModeEnabled":false,"source":"Battery Power"}"#, resolution: 10))
        try await library.insert(span(SpanRecord.unavailableKind, from: 0, to: nil, identifier: Permission.accessibility.identifier, value: #"{"reason":"permissionMissing"}"#))
        // Over before the moment: not part of it.
        try await library.insert(span(SessionStateSource.screenLockedKind, from: 0, to: 50))

        try await library.insert(event(InputEventRecorder.clickKind, at: 92, value: #"{"button":"left","clickCount":1,"target":{"role":"AXButton","title":"Download"},"x":10,"y":10}"#))
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 98, value: #"{"duration":2,"text":"timeline"}"#))
        try await library.insert(event(InputEventRecorder.keyPressKind, at: 104, value: #"{"keys":"⌘C"}"#))
        try await library.insert(event(InputEventRecorder.clipboardKind, at: 105, value: #"{"text":"Fixed the timeline","types":["public.utf8-plain-text"]}"#))
        // Beyond the reach of the moment.
        try await library.insert(event(InputEventRecorder.keyPressKind, at: 200, value: #"{"keys":"⌘Q"}"#))
        try await library.addMarker(at: date(101))

        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 3024, height: 1964, startDate: date(0)))
        try await library.insert(FrameRecord(id: 1, date: date(97), chunkID: 1, chunkIndex: 0, windowSpanID: frontID))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 10)
        try await library.setReading(
            TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Version 2\nFixed the timeline")], layout: Data(count: 16)),
            forFrame: 1
        )
        try await library.setTextState(.read, forFrame: 1)

        // Sound recorded across the moment, with something said in it, and the microphone.
        let sound = try await library.beginSound(.microphone, at: date(80))
        try await library.endSound(id: sound.id, at: date(130), byteCount: 1000)
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        try await library.storeTestSpeech(
            [HeardSpeech(startDate: date(96), endDate: date(103), text: "Let's ship the timeline fix today.")],
            forSound: sound.id, deviceID: deviceID
        )
        try await library.insert(span(
            SoundStateSource.recordedMicrophoneKind, from: 80, to: nil, identifier: "BuiltInMicrophoneDevice",
            value: #"{"name":"MacBook Pro Microphone","transport":"builtIn"}"#
        ))
    }

    @Test(.timeLimit(.minutes(1))) func theLibraryGivesEverythingHeldAboutAMoment() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)

        let moment = try await library.moment(at: date(100))
        let frame = try #require(moment.frame)
        #expect(frame.reference.id == 1 && frame.displayID == 1 && frame.pixelWidth == 3024)
        #expect(frame.textState == .read)
        #expect(frame.text?.text(of: .frontWindow) == "Version 2\nFixed the timeline")
        // Only what held at the moment.
        #expect(!moment.spans.contains { $0.kind == SessionStateSource.screenLockedKind })
        #expect(moment.windows.map(\.value.applicationName) == ["Safari", "Mail"])
        #expect(moment.windowText?.text.passages.map(\.text).joined(separator: "\n") == "Version 2\nFixed the timeline\nFaster search")
        #expect(moment.windowText?.isTruncated == true)
        #expect(moment.unavailableSources.map(\.identifier) == [Permission.accessibility.identifier])
        // Events and markers within the reach, in order.
        #expect(moment.events.map(\.kind) == [
            InputEventRecorder.clickKind, InputEventRecorder.typedTextKind, InputEventRecorder.keyPressKind, InputEventRecorder.clipboardKind,
        ])
        #expect(moment.markers == [date(101)])
        // The sound that holds the moment, and what was said around it.
        #expect(moment.sounds.map(\.textState) == [.read])
        #expect(moment.speech.map(\.track) == [.microphone])
        #expect(moment.speech.first?.text.passages.map(\.text).joined() == "Let's ship the timeline fix today.")

        // A moment before anything was recorded has no frame after it either way, and says so.
        let empty = try makeLibrary()
        let nothing = try await empty.moment(at: date(100))
        #expect(nothing.frame == nil && nothing.spans.isEmpty && nothing.events.isEmpty)
    }

    /// A time on another day than the moment's says its day, a state's start as much as an
    /// action's time; one on the moment's day does not.
    @Test(.timeLimit(.minutes(1))) func timesOnAnotherDaySayTheDay() async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "UTC"))
        // Midnight at the start of Sunday, 10 May 2026, in UTC.
        let midnight: TimeInterval = 64_000
        try #require(utc.startOfDay(for: date(midnight)) == date(midnight))
        let library = try makeLibrary()
        let window = WindowValue(
            bundleID: "com.apple.Safari", applicationName: "Safari", title: "Notes", url: nil, document: nil, displayID: 1,
            frame: [0, 0, 800, 600], isFront: true
        )
        try await library.insert(span(SpanRecord.windowKind, from: midnight - 400, to: nil, identifier: "11", value: json(window)))
        try await library.insert(event(InputEventRecorder.keyPressKind, at: midnight - 5, value: #"{"keys":"⌘C"}"#))
        try await library.insert(event(InputEventRecorder.keyPressKind, at: midnight + 5, value: #"{"keys":"⌘V"}"#))
        let formatter = MomentFormatter(now: date(midnight + 4 * 86_400), calendar: utc, locale: Locale(identifier: "en_US"))
        let details = MomentDescription(try await library.moment(at: date(midnight + 10)), formatter: formatter)
        func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }
        #expect(plain(details.details.first { $0.label == "Window" }?.value) == "Since Saturday 11:53:20 PM")
        #expect(details.actions.map { plain($0.time) } == ["Saturday 11:59:55 PM", "12:00:05 AM"])
        #expect(plain(details.momentTime) == "12:00:10 AM")
        // Read the next day, the day before is "Yesterday" on its own and "yesterday" in a
        // sentence, as the middle of a sentence writes it.
        let nextDay = MomentFormatter(now: date(midnight + 3600), calendar: utc, locale: Locale(identifier: "en_US"))
        let read = MomentDescription(try await library.moment(at: date(midnight + 10)), formatter: nextDay)
        #expect(plain(read.details.first { $0.label == "Window" }?.value) == "Since yesterday at 11:53:20 PM")
        #expect(plain(read.actions.first?.time) == "Yesterday at 11:59:55 PM")
        #expect(plain(nextDay.timeInSentence(date(midnight - 5), beside: date(midnight + 10))) == "yesterday at 11:59:55 PM")
    }

    @Test(.timeLimit(.minutes(1))) func theDescriptionSaysWhatIsKnownAndWhatIsNot() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)), displayNames: [1: "Built-in Display"])
        func detail(_ label: String) -> String? { details.details.first { $0.label == label }?.value }

        // What the moment is, first.
        #expect(details.header.bundleID == "com.apple.Safari")
        #expect(details.header.title == "Release Notes")
        #expect(details.header.subtitle == "example.com" && details.header.host == "example.com")
        #expect(details.header.hasMarker)
        // What was happening, on one line: the words being said at the moment.
        let headline = try #require(details.headline)
        #expect(headline == .init(
            symbolName: "mic", text: "“Let's ship the timeline fix today.”", note: "At this moment", group: .said,
            whole: .init(source: headline.whole.source, title: "What Was Said", text: "Let's ship the timeline fix today.", subtitle: headline.whole.subtitle)
        ))
        // The states that stand out; the rest in the details.
        #expect(details.stateLines.map(\.text) == ["Microphone in use by zoom.us"])
        #expect(detail("Display") == "Built-in Display")
        #expect(detail("Address") == "https://example.com/notes")
        #expect(detail("Power") == "Battery")
        #expect(detail("Recorded From") == "MacBook Pro Microphone")
        // What was said, and what was done around the moment, the moment marked between.
        #expect(details.quotes.map(\.text) == ["“Let's ship the timeline fix today.”"])
        #expect(details.quotes.first?.source == "Heard by the microphone")
        #expect(details.speechNote == nil)
        #expect(details.actions.map(\.text) == ["Clicked “Download”", "Typed “timeline”", "Pressed \(LocalizedText.keys("⌘C"))", "Copied “Fixed the timeline”"])
        #expect(details.actions.map(\.isAfter) == [false, false, true, true])
        // The text there was.
        #expect(details.texts.map(\.title) == ["From Safari", "In the Picture", "Selected"])
        #expect(details.texts.map(\.value) == ["3 lines", "2 lines", "“Fixed the timeline”"])
        #expect(details.texts.first?.detail == "Read up to a limit, not to the end")
        #expect(details.otherWindows.map(\.title) == ["Inbox"])
        #expect(details.missing.map(\.source) == ["Input and Window Text"])
        #expect(details.missing.first?.reason == "Not allowed in Privacy & Security")
        // Each group in a row of its own. What Was Said held only the quote the headline shows,
        // so it is left out.
        #expect(details.groups.map(\.kind) == [.done, .text, .windows, .states, .notRecorded, .details])
        // Every symbol named is one the system has.
        let symbols = details.stateLines.map(\.symbolName) + details.quotes.map(\.symbolName) + details.actions.map(\.symbolName) + details.texts.map(\.symbolName)
        for symbol in symbols { #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)") }

        // Nothing on record: unknown is shown as unknown, and a group with nothing in it is left out.
        let empty = MomentDescription(try await library.moment(at: date(-1000)))
        #expect(empty.header.bundleID == nil && empty.header.title == "Unknown Window")
        #expect(empty.actions.isEmpty && empty.quotes.isEmpty && empty.headline == nil)
        #expect(!empty.details.contains { $0.label == "App" })
        #expect(!empty.groups.contains { [.said, .done, .windows, .states].contains($0.kind) })
    }

    /// Sound in use is named by the app its process worked for: a web page's sound is
    /// played by the web engine's process for the browser.
    @Test(.timeLimit(.minutes(1))) func soundInUseIsNamedByItsApp() async throws {
        let library = try makeLibrary()
        try await library.insert(span(
            AudioStateSource.outputUseKind, from: 0, to: nil, identifier: "com.apple.WebKit.GPU",
            value: #"{"bundleID":"com.apple.Safari","processName":"com.apple.WebKit.GPU"}"#
        ))
        try await library.insert(span(AudioStateSource.outputUseKind, from: 0, to: nil, identifier: "systemsoundserverd", value: #"{"processName":"systemsoundserverd"}"#))
        let names = ["com.apple.Safari": "Safari"]
        let description = MomentDescription(try await library.moment(at: date(100)), appName: { names[$0] ?? $0 })
        #expect(Set(description.stateLines.map(\.text)) == ["Sound playing from Safari", "Sound playing from systemsoundserverd"])
    }

    /// The state names what was not used, and says under it since when.
    @Test(.timeLimit(.minutes(1))) func aStretchWithoutInputSaysSinceWhen() async throws {
        let library = try makeLibrary()
        try await library.insert(span(InputIdleSource.kind, from: 10, to: nil))
        let line = try #require(MomentDescription(try await library.moment(at: date(100))).stateLines.first)
        #expect(line.text == "No keyboard or pointer activity")
        #expect(line.detail?.hasPrefix("Since ") == true)
    }

    /// A state that says by itself what was happening is the headline; otherwise the nearest of
    /// what was said and done, said first when both are as near.
    @Test(.timeLimit(.minutes(1))) func theHeadlineSaysWhatWasHappening() async throws {
        let library = try makeLibrary()
        try await library.insert(span(SessionStateSource.screenLockedKind, from: 0, to: nil))
        try await library.insert(span(AudioStateSource.inputUseKind, from: 0, to: nil, identifier: "us.zoom.xos", value: #"{"processName":"zoom.us"}"#))
        try await library.insert(event(InputEventRecorder.keyPressKind, at: 99, value: #"{"keys":"⌘L"}"#))
        let locked = MomentDescription(try await library.moment(at: date(100)))
        let lockedHeadline = try #require(locked.headline)
        #expect(lockedHeadline == .init(
            symbolName: "lock", text: "Screen locked", note: nil, group: .states,
            whole: .init(source: lockedHeadline.whole.source, title: "State of the Mac", text: "Screen locked", subtitle: lockedHeadline.whole.subtitle)
        ))
        #expect(locked.stateLines.map(\.text) == ["Microphone in use by zoom.us"])
        // The single action is not in the headline here, so its group is shown.
        #expect(locked.groups.contains { $0.kind == .done })

        let quiet = try makeLibrary()
        try await quiet.insert(event(InputEventRecorder.keyPressKind, at: 97, value: #"{"keys":"⌘L"}"#))
        try await quiet.insert(event(InputEventRecorder.keyPressKind, at: 101, value: #"{"keys":"⌘C"}"#))
        let description = MomentDescription(try await quiet.moment(at: date(100)))
        let headline = try #require(description.headline)
        #expect(headline == .init(
            symbolName: "command", text: "Pressed \(LocalizedText.keys("⌘C"))", note: "1 second after", group: .done,
            whole: .init(source: .event(2), title: "What Was Done", text: "Pressed \(LocalizedText.keys("⌘C"))", subtitle: headline.whole.subtitle)
        ))
        // The group the headline is taken from is shown while it holds more; with nothing more, it is left out.
        #expect(description.groups.contains { $0.kind == .done })
        let single = try makeLibrary()
        try await single.insert(event(InputEventRecorder.keyPressKind, at: 101, value: #"{"keys":"⌘C"}"#))
        let one = MomentDescription(try await single.moment(at: date(100)))
        #expect(one.headline?.text == "Pressed \(LocalizedText.keys("⌘C"))" && !one.groups.contains { $0.kind == .done })
        #expect(MomentDescription.distance(-12) == "12 seconds before")
    }

    /// The groups the user opened are open again for the next moment; the rest start closed.
    /// What was not recorded is a group of its own, after the states of the Mac; when nothing
    /// at all was recorded the first line says so and no group repeats it.
    @Test(.timeLimit(.minutes(1))) func whatWasNotRecordedIsAGroup() async throws {
        let library = try makeLibrary()
        try await library.insert(span(
            SpanRecord.unavailableKind, from: 0, to: nil, identifier: Permission.accessibility.identifier, value: #"{"reason":"permissionMissing"}"#
        ))
        try await library.insert(span(SpanRecord.unavailableKind, from: 0, to: nil, identifier: SoundStateSource.soundIdentifier, value: #"{"reason":"turnedOff"}"#))
        let some = MomentDescription(try await library.moment(at: date(100)))
        #expect(some.groups.contains { $0.kind == .notRecorded })
        #expect(some.missing.map(\.source) == ["Input and Window Text", "Sound"])
        #expect(some.missing.map(\.reason) == ["Not allowed in Privacy & Security", "Audio was off"])
        // A pause has one name, whichever source it kept from being recorded.
        let pausedSound = try makeLibrary()
        try await pausedSound.insert(span(SpanRecord.unavailableKind, from: 0, to: nil, identifier: SoundStateSource.soundIdentifier, value: #"{"reason":"paused"}"#))
        #expect(MomentDescription(try await pausedSound.moment(at: date(100))).missing.map(\.reason) == ["Recording paused"])

        try await library.insert(span(SpanRecord.unavailableKind, from: 50, to: nil, identifier: "activity", value: #"{"reason":"paused"}"#))
        let none = MomentDescription(try await library.moment(at: date(100)))
        #expect(none.headline?.text == "Recording paused")
        #expect(!none.groups.contains { $0.kind == .notRecorded })
    }

    @Test func otherDevicesTurnedOffDoesNotMeanRecordingWasPaused() async throws {
        let library = try makeLibrary()
        let off = span(
            SpanRecord.unavailableKind, from: 0, to: nil, identifier: RecordingSwitch.reportedActivity.logIdentifier,
            value: #"{"reason":"turnedOff"}"#
        )
        try await library.insert(off)
        #expect(!ActivityController.isUnrecorded(off))
        #expect(MomentDescription.notRecordedLine(for: [off]) == nil)
        let details = MomentDescription(try await library.moment(at: date(100)))
        #expect(details.headline?.saysNothingWasRecorded != true)
        #expect(details.missing.map(\.source) == ["Other Devices"])
        #expect(details.missing.map(\.reason) == ["Turned off"])
    }

    /// What macOS reported is a group of its own: "Reported by macOS" once, then each device
    /// once over what it reported; none of it reads as a state of the Mac or as something
    /// done; a source that could not be read is said by name.
    @Test(.timeLimit(.minutes(1))) func whatMacOSReportedIsAGroupByDevice() async throws {
        let library = try makeLibrary()
        let phone = try await library.deviceID(syncIdentifier: "PHONE", platform: "iPhone", systemBuild: "24C65")
        let tablet = try await library.deviceID(syncIdentifier: "TABLET", platform: "iPad", systemBuild: nil)
        try await library.setLabel("Work iPad", forDevice: tablet)
        func reported(_ kind: String, on device: Int64, from start: TimeInterval, to end: TimeInterval?, value: String) -> SpanRecord {
            SpanRecord(kind: kind, deviceID: device, startDate: date(start), endDate: end.map(date), resolution: 0, value: value, source: "Biome.Test")
        }
        try await library.insert(reported(SpanRecord.appFocusKind, on: phone, from: 50, to: nil, value: json(AppFocusValue(bundleID: "com.example.maps", focusType: "App"))))
        try await library.insert(reported(SpanRecord.nowPlayingKind, on: tablet, from: 60, to: 300, value: json(NowPlayingValue(bundleID: "com.apple.Music", title: "A Song", artist: "A Band"))))
        try await library.insert(reported(SpanRecord.focusKind, on: 1, from: 0, to: nil, value: json(FocusValue(semanticType: "Work", updateSource: "Local", updateReason: "UserAction"))))
        let message = InteractionValue(
            type: "INSendMessageIntent", bundleID: "com.apple.MobileSMS", direction: "received",
            entities: [.init(role: "sender", type: "Person", name: "Alex Example"), .init(role: "senderHandle", type: "PersonHandle", identifier: "+15555550100")]
        )
        try await library.insert(EventRecord(kind: SpanRecord.interactionKind, deviceID: phone, date: date(95), value: json(message), source: "Biome.Test"))
        try await library.insert(span(SpanRecord.unavailableKind, from: 0, to: nil, identifier: BiomeStream.nowPlaying.source, value: #"{"reason":"formatChanged"}"#))

        let details = MomentDescription(try await library.moment(at: date(100)))
        // Each device once, with what it reported in order.
        #expect(details.reported.map(\.device) == ["This Mac", "iPhone", "Work iPad"])
        #expect(details.reported.map { $0.items.map(\.text) } == [
            ["Work Focus on"], ["com.example.maps in front", "Message from Alex Example in com.apple.MobileSMS"], ["Playing “A Song” by A Band"],
        ])
        // That macOS reported it is said once, over the devices.
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["reported"]
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func texts(in view: NSView) -> [String] { ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts(in:)) }
        let shown = texts(in: controller.view)
        #expect(shown.filter { $0 == "Reported by macOS" }.count == 1)
        #expect(shown.filter { $0 == "iPhone" }.count == 1)
        #expect(details.groups.contains { $0.kind == .reported })
        #expect(!details.details.contains { $0.label.hasPrefix("appFocus") || $0.label.hasPrefix("nowPlaying") || $0.label.hasPrefix("focus") })
        #expect(details.actions.isEmpty)
        #expect(details.missing.map(\.source) == ["Now Playing"])
        #expect(details.missing.map(\.reason) == ["Can’t be read on this version of macOS"])

        // The apps are named by their names where the catalog knows them.
        let names = ["com.example.maps": "Maps", "com.apple.MobileSMS": "Messages"]
        let named = MomentDescription(try await library.moment(at: date(100)), appName: { names[$0] ?? $0 })
        #expect(named.reported.flatMap { $0.items.map(\.text) } == ["Work Focus on", "Maps in front", "Message from Alex Example in Messages", "Playing “A Song” by A Band"])

        // Two devices of the same name stay two.
        let otherPhone = try await library.deviceID(syncIdentifier: "PHONE-2", platform: "iPhone", systemBuild: nil)
        try await library.insert(reported(SpanRecord.appFocusKind, on: otherPhone, from: 70, to: nil, value: json(AppFocusValue(bundleID: "com.example.notes", focusType: "App"))))
        let two = MomentDescription(try await library.moment(at: date(100)))
        #expect(two.reported.map(\.device) == ["This Mac", "iPhone", "Work iPad", "iPhone"])
        #expect(two.reported.last?.items.map(\.text) == ["com.example.notes in front"])

        // A call is a span and a message an event; a device's calls and messages go by their time.
        let call = InteractionValue(
            type: "INStartCallIntent", bundleID: "com.apple.FaceTime", direction: "outgoing",
            entities: [.init(role: "contacts", type: "Person", name: "Sam Example")]
        )
        try await library.insert(reported(SpanRecord.interactionKind, on: phone, from: 98, to: 99, value: json(call)))
        try await library.insert(EventRecord(kind: SpanRecord.interactionKind, deviceID: phone, date: date(101), value: json(message), source: "Biome.Test"))
        let calls = MomentDescription(try await library.moment(at: date(100)))
        let phoneItems = try #require(calls.reported.first { $0.device == "iPhone" }).items.map(\.text)
        #expect(phoneItems.count == 4, "\(phoneItems)")
        #expect(phoneItems.first == "com.example.maps in front")
        #expect(phoneItems.dropFirst().map { $0.contains("Sam Example") } == [false, true, false], "\(phoneItems)")
    }

    /// What played on this Mac is a play with its picture and app, once, whether the app
    /// recorded it, macOS reported it or both; a stretch in which it could not be read is
    /// said by name.
    @Test(.timeLimit(.minutes(1))) func whatPlayedOnThisMacIsAPlay() async throws {
        let library = try makeLibrary()
        let picture = Artwork(data: Data([1, 2, 3]), type: "image/png")
        var playing = NowPlayingValue(bundleID: "com.apple.WebKit.GPU", parentBundleID: "com.apple.Safari", title: "A Song", artist: "A Band", album: "An Album")
        playing.artwork = picture.name
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: 1, startDate: date(60), endDate: date(300), resolution: 0,
            identifier: nil, value: json(playing), source: NowPlayingSource.Method.helper.rawValue
        ), artwork: picture)
        // macOS reports the same play on this Mac: it is not shown twice.
        let thisMac: Int64 = 1
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: thisMac, startDate: date(55), endDate: date(310), resolution: 0,
            value: json(NowPlayingValue(bundleID: "com.apple.Safari", title: "A Song", artist: "A Band")), source: "Biome.Test"
        ))
        try await library.insert(span(
            SpanRecord.unavailableKind, from: 0, to: nil, identifier: NowPlayingSource.identifier, value: #"{"reason":"notAnswering"}"#
        ))
        let names = ["com.apple.Safari": "Safari"]
        let details = MomentDescription(try await library.moment(at: date(100)), appName: { names[$0] ?? $0 })
        #expect(details.plays.map(\.title) == ["A Song"])
        #expect(details.plays.map(\.subtitle) == ["A Band — An Album"])
        #expect(details.plays.map(\.applicationName) == ["Safari"])
        #expect(details.plays.map(\.note) == [nil])
        #expect(details.plays.first?.artwork == picture.name)
        #expect(details.stateLines.isEmpty)
        #expect(details.reported.isEmpty)
        #expect(!details.details.contains { $0.label.hasPrefix("nowPlaying") })
        #expect(details.missing.map(\.source) == ["Now Playing"])
        #expect(details.missing.map(\.reason) == ["Can’t be read on this version of macOS"])

        // What macOS alone reported is said to be its report; without a title the app is named.
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: thisMac, startDate: date(400), endDate: date(500), resolution: 0,
            value: json(NowPlayingValue(bundleID: "com.apple.Safari")), source: "Biome.Test"
        ))
        let reported = MomentDescription(try await library.moment(at: date(450)), appName: { names[$0] ?? $0 })
        #expect(reported.plays.map(\.title) == [nil])
        #expect(reported.plays.map(\.note) == ["Reported by macOS"])
        #expect(reported.plays.first?.artwork == nil)
        let card = PlayView(try #require(reported.plays.first), width: 348, apps: .shared, artwork: { _ in nil })
        func visible(in view: NSView) -> [NSView] {
            view.isHidden ? [] : [view] + view.subviews.flatMap { visible(in: $0) }
        }
        let shown = visible(in: card)
        #expect(shown.compactMap { $0 as? NSImageView }.count == 1)
        #expect(shown.compactMap { ($0 as? NSTextField)?.stringValue } == ["Safari", "Reported by macOS"])

        // A title with the same words as the app's name is still a title.
        let item = MomentDescription.Play(
            spanID: 1, bundleID: "com.apple.Music", title: "Music", subtitle: "The Moorings", applicationName: "Music", note: nil, artwork: nil
        )
        let music = PlayView(item, width: 348, apps: .shared, artwork: { _ in nil })
        #expect(visible(in: music).compactMap { ($0 as? NSTextField)?.stringValue } == ["Music", "The Moorings", "Music"])
    }

    /// A picture of `width` by `height` pixels, as an app gives one: PNG bytes.
    private func pictureData(width: Int, height: Int) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    /// The info shows each play under the line of what was happening, on a plate with its
    /// texts and its app, and VoiceOver names it; the next moment of the same play keeps the
    /// view, another play replaces it, and no play leaves no place for one. A title of many
    /// lines is cut after two, with all of it in its help tag.
    @Test(.timeLimit(.minutes(1))) func aPlayIsShownOnceAndKeptWhileItPlays() async throws {
        let library = try makeLibrary()
        let picture = Artwork(data: try pictureData(width: 300, height: 300), type: "image/png")
        let longTitle = Array(repeating: "A title that goes on for a good while", count: 8).joined(separator: ", ")
        for (title, from, to) in [("Harbour Lights", 60.0, 300.0), (longTitle, 300.0, 500.0)] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.nowPlayingKind, deviceID: 1, startDate: date(from), endDate: date(to), resolution: 0, identifier: nil,
                value: json(NowPlayingValue(bundleID: "com.apple.Music", title: title, artist: "The Moorings", album: "Tides")),
                source: NowPlayingSource.Method.helper.rawValue
            ), artwork: picture)
        }
        func details(at seconds: TimeInterval) async throws -> MomentDescription {
            MomentDescription(try await library.moment(at: date(seconds)), appName: { $0 == "com.apple.Music" ? "Music" : $0 })
        }
        func views<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
            ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        let (reads, reader) = AsyncStream.makeStream(of: String.self)
        let controller = Self.makeController(details: try await details(at: 100), preferences: preferences) { name in
            reader.yield(name)
            return try? await library.artwork(named: name)
        }
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()

        let play = try #require(views(PlayView.self, in: controller.view).first)
        #expect(views(PlayView.self, in: controller.view).count == 1)
        #expect(views(NSTextField.self, in: play).map(\.stringValue) == ["Harbour Lights", "The Moorings — Tides", "Music"])
        #expect(views(NSTextField.self, in: play).allSatisfy { $0.toolTip == nil })
        #expect(play.accessibilityRole() == NSAccessibility.Role.group)
        #expect(play.accessibilityLabel() == "Now Playing")
        // The info is 380 points wide, with 16 at each side.
        #expect(play.frame.width == 348)
        // The picture is square, and the plate is as high as the picture and its padding.
        let pictureView = try #require(views(PlayPictureView.self, in: play).first)
        #expect(pictureView.frame.size == CGSize(width: PlayView.artworkSide, height: PlayView.artworkSide))
        #expect(play.frame.height >= PlayView.artworkSide + 2 * PlayView.padding)
        var requests = reads.makeAsyncIterator()
        #expect(await requests.next() == picture.name)

        // Another app plays for a moment too. The first item keeps its view.
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: 1, startDate: date(150), endDate: date(250), resolution: 0, identifier: nil,
            value: json(NowPlayingValue(bundleID: "com.apple.Safari", title: "Waves")), source: NowPlayingSource.Method.helper.rawValue
        ))
        controller.show(try await details(at: 200), siteIcon: nil)
        let together = views(PlayView.self, in: controller.view)
        #expect(together.count == 2)
        #expect(together.contains { $0 === play })
        controller.show(try await details(at: 260), siteIcon: nil)
        #expect(views(PlayView.self, in: controller.view).first === play)
        reader.finish()
        #expect(await requests.next() == nil)

        // The next item: another view, whose title is cut after two lines.
        controller.show(try await details(at: 400), siteIcon: nil)
        window.layoutIfNeeded()
        let next = try #require(views(PlayView.self, in: controller.view).first)
        #expect(next !== play)
        #expect(views(PlayView.self, in: controller.view).count == 1)
        let title = try #require(views(NSTextField.self, in: next).first)
        #expect(title.stringValue == longTitle)
        #expect(title.toolTip == longTitle)
        #expect(title.maximumNumberOfLines == 2)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: PlayView.titleFont)
        #expect(title.frame.height <= 2 * lineHeight + 1, "\(title.frame.height)")
        #expect(next.frame.maxX <= controller.view.bounds.maxX)
        for label in views(NSTextField.self, in: next) {
            let frame = next.convert(label.bounds, from: label)
            #expect(frame.minY >= PlayView.padding - 1 && frame.maxY <= next.bounds.height - PlayView.padding + 1)
        }

        // Nothing played: no play is left.
        controller.show(try await details(at: 600), siteIcon: nil)
        #expect(views(PlayView.self, in: controller.view).isEmpty)
    }

    /// A play's picture is made so that its shorter side fills the square it is shown in: one
    /// that is not square keeps its shape and is cropped by the view, a small one is not
    /// enlarged, and bytes that are no picture give none.
    @Test func aPlaysPictureFillsItsSquare() throws {
        let wide = try #require(PlayPictureView.picture(from: try pictureData(width: 400, height: 200), side: 88))
        #expect(CGSize(width: wide.width, height: wide.height) == CGSize(width: 176, height: 88))
        let tall = try #require(PlayPictureView.picture(from: try pictureData(width: 300, height: 900), side: 88))
        #expect(CGSize(width: tall.width, height: tall.height) == CGSize(width: 88, height: 264))
        let small = try #require(PlayPictureView.picture(from: try pictureData(width: 40, height: 40), side: 88))
        #expect(CGSize(width: small.width, height: small.height) == CGSize(width: 40, height: 40))
        #expect(PlayPictureView.picture(from: Data([1, 2, 3]), side: 88) == nil)
    }

    /// Two readings are of one item when the app is the same, whichever process each names.
    @Test func oneItemIsToldByItsAppNotItsProcess() {
        let helper = NowPlayingValue(bundleID: "com.apple.WebKit.GPU", parentBundleID: "com.apple.Safari", title: "A Song", artist: "A Band")
        #expect(helper.isSameItem(as: NowPlayingValue(bundleID: "com.apple.Safari", title: "A Song", artist: "A Band")))
        #expect(!helper.isSameItem(as: NowPlayingValue(bundleID: "com.google.Chrome", title: "A Song", artist: "A Band")))
        #expect(!helper.isSameItem(as: NowPlayingValue(bundleID: "com.apple.Safari", title: "Another Song", artist: "A Band")))
    }

    /// A library with the moment at 100 s after a run of shortcuts: ⌘W nine times with ⌘⇥
    /// twice between, then two clicks on things with no name, recorded before clicks named
    /// their app; after the moment one more ⌘W and a click in Safari.
    private func fillRuns(_ library: Library) async throws {
        let keys = ["⌘W", "⌘W", "⌘W", "⌘⇥", "⌘W", "⌘W", "⌘W", "⌘W", "⌘⇥", "⌘W", "⌘W"]
        for (index, key) in keys.enumerated() {
            try await library.insert(event(InputEventRecorder.keyPressKind, at: 80 + Double(index), value: #"{"keys":"\#(key)","modifiers":["command"]}"#))
        }
        for seconds in [92.0, 93] {
            try await library.insert(event(
                InputEventRecorder.clickKind, at: seconds, value: #"{"button":"left","clickCount":1,"target":{"role":"AXGroup"},"x":10,"y":10}"#
            ))
        }
        try await library.insert(event(InputEventRecorder.keyPressKind, at: 104, value: #"{"keys":"⌘W","modifiers":["command"]}"#))
        try await library.insert(event(
            InputEventRecorder.clickKind, at: 106,
            value: #"{"button":"left","clickCount":1,"target":{"applicationName":"Safari","bundleID":"com.apple.Safari","role":"AXGroup","window":"Release Notes"},"x":10,"y":10}"#
        ))
    }

    /// Actions of one kind one after another are one row that counts them and opens to them;
    /// the moment splits a run.
    @Test(.timeLimit(.minutes(1))) func runsOfActionsAreFolded() async throws {
        let library = try makeLibrary()
        try await fillRuns(library)
        let details = MomentDescription(try await library.moment(at: date(100)))
        let rows = details.entries.map { entry -> String in
            switch entry {
            case .action(let action): action.text
            case .run(let run): "\(run.text) · \(run.extent) · \(run.time)"
            }
        }
        #expect(rows == [
            "Pressed \(LocalizedText.keys("⌘W")) 9 times and \(LocalizedText.keys("⌘⇥")) 2 times · 11 actions · \(details.actions[0].time)",
            "Clicked 2 times · 2 actions · \(details.actions[11].time)",
            "Pressed \(LocalizedText.keys("⌘W"))",
            "Clicked in Safari",
        ])
        #expect(details.actions.last?.detail == "Release Notes")
        if case .run(let run) = details.entries[0] { #expect(run.actions.count == 11) } else { Issue.record("not a run") }
        #expect(details.actions.count == 15)

        // Opened, a run shows its actions one by one under it.
        let controller = Self.makeController(details: details, preferences: Preferences(
            defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)"))
        ))
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        controller.setGroup(.done, isOpen: true)
        window.layoutIfNeeded()
        func shownRows() -> Int { MomentInfoViewController.rows(in: controller.view).filter { !$0.isHiddenOrHasHiddenAncestor }.count }
        // The headline; two runs, two single actions and This Moment.
        #expect(shownRows() == 6)
        func infoHeight() -> CGFloat { controller.view.subviews.compactMap { ($0 as? NSScrollView)?.documentView?.frame.height }.first ?? 0 }
        let closedHeight = infoHeight()
        controller.setRunsOpen(true)
        window.layoutIfNeeded()
        #expect(shownRows() == 6 + 13)
        #expect(infoHeight() > closedHeight)
        // A run's actions are secondary to it: one level in, each symbol under the text of the
        // run's row, their text in the secondary colour, every row on its own one baseline.
        let shown = MomentInfoViewController.rows(in: controller.view).filter { !$0.isHiddenOrHasHiddenAncestor }
        let levels = Dictionary(grouping: shown.filter(\.hasTime), by: \.level)
        #expect(levels[1]?.count == 13)
        let centres = levels.mapValues { Set($0.map { (Self.symbolCentre($0) * 2).rounded() / 2 }) }
        #expect(centres[0]?.count == 1 && centres[1]?.count == 1)
        if let top = centres[0]?.first, let inner = centres[1]?.first { #expect(abs(inner - top - MomentRow.levelIndent) <= 0.5) }
        for row in levels[1] ?? [] {
            #expect((row.columns[0] as? NSTextField)?.textColor == .secondaryLabelColor)
            for part in row.columns.dropFirst() { #expect(abs(Self.baseline(part) - Self.baseline(row.columns[0])) <= 0.5) }
        }
        controller.setRunsOpen(false)

        // To VoiceOver a run is a disclosure triangle named with its text and count, and it
        // opens when pressed; with the keyboard it is a key view and opens with Space.
        func disclosures(in view: NSView) -> [NSView] {
            (view.accessibilityRole() == .disclosureTriangle && !(view is NSButton) ? [view] : []) + view.subviews.flatMap(disclosures)
        }
        let run = try #require(disclosures(in: controller.view).first)
        #expect(run.accessibilityLabel() == "Pressed \(LocalizedText.keys("⌘W")) 9 times and \(LocalizedText.keys("⌘⇥")) 2 times, 11 actions")
        #expect(run.isAccessibilityExpanded() == false)
        #expect(run.accessibilityPerformPress())
        #expect(run.isAccessibilityExpanded() == true)
        #expect(shownRows() == 6 + 11)
        #expect(run.canBecomeKeyView && run.acceptsFirstResponder)
        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        run.keyDown(with: space)
        #expect(run.isAccessibilityExpanded() == false)
        #expect(shownRows() == 6)
    }

    /// This Moment is a dot with a line running on from it to "This Moment" at the trailing
    /// edge: in the drawing, every pixel from the dot's centre to the line's end is covered.
    @Test(.timeLimit(.minutes(1))) func theMomentsDotAndLineMeet() async throws {
        let library = try makeLibrary()
        try await fillRuns(library)
        let controller = Self.makeController(
            details: MomentDescription(try await library.moment(at: date(100))),
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        )
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        controller.setGroup(.done, isOpen: true)
        window.layoutIfNeeded()
        func lines(in view: NSView) -> [MomentLine] { ((view as? MomentLine).map { [$0] } ?? []) + view.subviews.flatMap(lines) }
        let line = try #require(lines(in: controller.view).first)
        #expect(line.frame.width > 150)
        let bitmap = try #require(line.bitmapImageRepForCachingDisplay(in: line.bounds))
        line.cacheDisplay(in: line.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / line.bounds.width
        let middle = Int(line.bounds.midY * scale)
        let start = Int(MomentLine.dotDiameter / 2 * scale)
        let uncovered = (start..<bitmap.pixelsWide - 1).filter { (bitmap.colorAt(x: $0, y: middle)?.alphaComponent ?? 0) < 0.1 }
        #expect(uncovered.isEmpty, "uncovered columns: \(uncovered.prefix(10))")
        // "This Moment" ends at the trailing edge of the rows' text.
        func labels(in view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(labels) }
        let label = try #require(labels(in: controller.view).first { $0.stringValue == "This Moment" })
        let typed = try #require(labels(in: controller.view).first { $0.stringValue == "Pressed \(LocalizedText.keys("⌘W")) 9 times and \(LocalizedText.keys("⌘⇥")) 2 times" })
        let labelEnd = label.convert(NSPoint(x: label.bounds.maxX, y: 0), to: nil).x
        let textStart = typed.convert(NSPoint(x: 0, y: 0), to: nil).x
        #expect(labelEnd > textStart + 200)
        // Its time is drawn as every other time in the list.
        let times = MomentInfoViewController.rows(in: controller.view).filter(\.hasTime).compactMap { $0.columns.last as? NSTextField }
        #expect(times.count >= 5)
        #expect(Set(times.map { $0.textColor ?? .clear }).count == 1 && Set(times.map { $0.font ?? .systemFont(ofSize: 1) }).count == 1)
    }

    /// The info follows the moment: another moment is shown in place, with the groups as the
    /// user left them; a text shown in full is the same text of the new moment, or the info
    /// when the new moment does not hold that record.
    @Test(.timeLimit(.minutes(1))) func theInfoFollowsTheMoment() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        // Typed texts long enough to be read in full: one near each moment.
        let longer = String(repeating: "later words ", count: 20)
        let earlier = String(repeating: "earlier words ", count: 20)
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 140, value: #"{"duration":1,"text":"\#(longer)"}"#))
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 75, value: #"{"duration":1,"text":"\#(earlier)"}"#))
        try await library.insert(event(InputEventRecorder.keyPressKind, at: 145, value: #"{"keys":"⌘S","modifiers":["command"]}"#))
        let first = MomentDescription(try await library.moment(at: date(100)))
        let later = MomentDescription(try await library.moment(at: date(150)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        let controller = Self.makeController(details: first, preferences: preferences)
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        controller.setGroup(.done, isOpen: true)
        window.layoutIfNeeded()
        let height = controller.preferredContentSize.height

        controller.show(later, siteIcon: nil)
        window.layoutIfNeeded()
        #expect(controller.details == later)
        #expect(controller.isGroupOpen(.done))
        func labels(in view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
        }
        #expect(labels(in: controller.view).contains { $0.hasPrefix("Typed “later words") })
        // The popover keeps its height while it is shown; the info scrolls inside it.
        #expect(controller.preferredContentSize.height == height)

        // A typed text in full stays while the moment around it holds it, though another typed
        // text comes into reach.
        let typed = try #require(later.actions.map(\.whole).first { $0.title == "Typed Text" })
        controller.showFullText(typed)
        controller.show(MomentDescription(try await library.moment(at: date(125))), siteIcon: nil)
        #expect(controller.fullTextView?.string == longer)
        // A moment without it shows the info again, though it has another typed text.
        #expect(first.actions.contains { $0.whole.text == earlier })
        controller.show(first, siteIcon: nil)
        #expect(controller.fullTextView == nil)
        // The text of the picture is of the moment shown: it follows to the next moment's.
        let picture = try #require(first.texts.map(\.whole).first { $0.title == "Text in the Picture" })
        controller.showFullText(picture)
        controller.show(later, siteIcon: nil)
        #expect(controller.fullTextTitle == "Text in the Picture")
        // A moment with no picture shows the info again.
        controller.show(MomentDescription(try await makeLibrary().moment(at: date(100))), siteIcon: nil)
        #expect(controller.fullTextView == nil)
    }

    /// Following the moment changes what says something else of the new moment, and nothing
    /// more: a row that both moments have keeps its view, a run the user opened stays open,
    /// the header's time is written into its own label, and the info stays scrolled to where
    /// the user left it.
    @Test(.timeLimit(.minutes(1))) func followingChangesOnlyWhatDiffers() async throws {
        let library = try makeLibrary()
        try await fillRuns(library)
        func details(at seconds: TimeInterval) async throws -> MomentDescription {
            MomentDescription(try await library.moment(at: date(seconds)))
        }
        let first = try await details(at: 100)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["done", "details"]
        let controller = Self.makeController(details: first, preferences: preferences)
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()
        controller.setRunsOpen(true)
        window.layoutIfNeeded()
        // The user has scrolled down in the info.
        let scrollView = try #require(controller.view.subviews.first as? NSScrollView)
        let clip = scrollView.contentView
        try #require((scrollView.documentView?.frame.height ?? 0) > clip.bounds.height + 60)
        clip.scroll(to: NSPoint(x: 0, y: 40))
        scrollView.reflectScrolledClipView(clip)

        func rows() -> [MomentRow] { MomentInfoViewController.rows(in: controller.view).filter { !$0.isHiddenOrHasHiddenAncestor } }
        func text(_ row: MomentRow) -> String { (row.columns[0] as? NSTextField)?.stringValue ?? "" }
        func labels(in view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(labels) }
        let rowsAtFirst = rows()
        // The headline; two runs with their thirteen actions, two single actions, and This Moment.
        #expect(rowsAtFirst.count == 6 + 13)
        let timeLabel = try #require(labels(in: controller.view).first { $0.stringValue == first.header.time })
        let documentHeight = scrollView.documentView?.frame.height

        // A moment in the same second says nothing else: nothing changes.
        let sameSecond = try await details(at: 100.4)
        #expect(sameSecond == first)
        controller.show(sameSecond, siteIcon: nil)
        window.layoutIfNeeded()
        #expect(rows().elementsEqual(rowsAtFirst, by: ===))

        // The next second: the time is another in the header, in the headline and at This
        // Moment. Every other row is the view it was, the runs are open, and nothing moved.
        let next = try await details(at: 101)
        #expect(next != first && next.header.time != first.header.time)
        controller.show(next, siteIcon: nil)
        window.layoutIfNeeded()
        #expect(controller.details == next)
        #expect(timeLabel.window != nil && timeLabel.stringValue == next.header.time)
        let rowsAtNext = rows()
        #expect(rowsAtNext.count == rowsAtFirst.count)
        let changed = zip(rowsAtFirst, rowsAtNext).filter { $0 !== $1 }
        #expect(changed.map { text($0.1) } == [next.headline?.text ?? "", "This Moment"])
        #expect(labels(in: rowsAtNext.first { text($0) == "This Moment" } ?? NSView()).contains { $0.stringValue == next.momentTime })
        #expect(clip.bounds.minY == 40)
        #expect(scrollView.documentView?.frame.height == documentHeight)

        // Later, the moment has passed the two single actions: they come before This Moment,
        // in views of their own. The runs are the rows they were, still open.
        let later = try await details(at: 108)
        controller.show(later, siteIcon: nil)
        window.layoutIfNeeded()
        let rowsLater = rows()
        #expect(rowsLater.suffix(3).map(text) == ["Pressed \(LocalizedText.keys("⌘W"))", "Clicked in Safari", "This Moment"])
        #expect(rowsLater.filter { $0.level == 1 }.elementsEqual(rowsAtFirst.filter { $0.level == 1 }, by: ===))
        #expect(clip.bounds.minY == 40)

        // A moment with none of this: the info shows that moment, from its start.
        let empty = try await details(at: 5000)
        controller.show(empty, siteIcon: nil)
        window.layoutIfNeeded()
        #expect(rows().isEmpty && clip.bounds.minY == 0)
    }

    /// A text in full is as tall as its text up to the info's limit, and Back gives the info
    /// back its own height. The back button is a toolbar item's glass circle around a chevron placed
    /// by its optical centre.
    @Test(.timeLimit(.minutes(1))) func aTextInFullFitsItsText() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let short = String(repeating: "a few words ", count: 20)
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 99, value: #"{"duration":1,"text":"\#(short)"}"#))
        let details = MomentDescription(try await library.moment(at: date(100)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()
        let infoHeight = controller.preferredContentSize.height

        let typed = try #require(details.actions.map(\.whole).first { $0.title == "Typed Text" && $0.text == short })
        controller.showFullText(typed)
        window.layoutIfNeeded()
        let textView = try #require(controller.fullTextView)
        let scroll = try #require(textView.enclosingScrollView)
        // All of the text shows, with nothing left over under it.
        #expect(controller.preferredContentSize.height < 200, "\(controller.preferredContentSize)")
        #expect(abs(textView.frame.height - scroll.contentView.bounds.height) < 1, "\(textView.frame) in \(scroll.contentView.bounds)")

        let back = try #require(controller.fullTextBackButton)
        #expect(back.frame.size == NSSize(width: 36, height: 36))
        #expect(back.bezelStyle == .glass && back.borderShape == .circle)
        let image = try #require(back.image)
        let centre = image.opticalCentre
        #expect(abs(centre.x - image.size.width / 2) < 0.05 && abs(centre.y - image.size.height / 2) < 0.05, "\(centre) in \(image.size)")

        controller.showInfoPage()
        #expect(controller.preferredContentSize.height == infoHeight)
        let long = MomentDescription.FullText(source: .event(1), title: "Typed Text", text: (1...100).map { "Line \($0)" }.joined(separator: "\n"))
        controller.showFullText(long)
        #expect(controller.preferredContentSize.height == 560)
    }

    /// How long the info takes to follow the moment on a copy of a real library, when
    /// `TEST_RUNNER_LIBRARY_COPY_DIRECTORY` names its folder: reading the moment, putting it in
    /// words and showing it, at moments spread over the whole recording.
    @Test(.timeLimit(.minutes(60)), .enabled(if: ProcessInfo.processInfo.environment["LIBRARY_COPY_DIRECTORY"] != nil))
    func followingARealLibraryIsQuick() async throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIBRARY_COPY_DIRECTORY"]!)
        let library = try Library(location: LibraryLocation(directory: directory))
        let windows = try await library.frontWindows(from: .distantPast, to: .distantFuture)
        let start = try #require(windows.first?.startDate)
        let end = windows.last?.endDate ?? Date()
        let dates = (0..<60).map { start.addingTimeInterval(end.timeIntervalSince(start) * Double($0) / 60) }
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = Set(MomentDescription.Group.Kind.allCases.map(\.rawValue))
        let controller = Self.makeController(details: MomentDescription(try await library.moment(at: start)), preferences: preferences) { name in
            try? await library.artwork(named: name)
        }
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var reading: [Duration] = []
        var showing: [Duration] = []
        let clock = ContinuousClock()
        for date in dates {
            var record: MomentRecord?
            reading.append(try await clock.measure { record = try await library.moment(at: date) })
            let moment = try #require(record)
            showing.append(clock.measure {
                controller.show(MomentDescription(moment), siteIcon: nil)
                window.layoutIfNeeded()
            })
        }
        func summary(_ durations: [Duration]) -> String {
            let sorted = durations.sorted()
            return "median \(sorted[sorted.count / 2]), 90th \(sorted[sorted.count * 9 / 10]), most \(sorted.last!)"
        }
        print("Following the moment: reading \(summary(reading)); showing, every group open, \(summary(showing))")
    }

    @Test(.timeLimit(.minutes(1))) func openGroupsAreRemembered() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        let first = Self.makeController(details: details, preferences: preferences)
        _ = first.view
        #expect(MomentDescription.Group.Kind.allCases.allSatisfy { !first.isGroupOpen($0) })
        first.setGroup(.done, isOpen: true)
        first.setGroup(.details, isOpen: true)
        first.setGroup(.details, isOpen: false)
        // Every group opens, a group of one row as well.
        first.setGroup(.states, isOpen: true)
        #expect(preferences.openMomentInfoGroups == ["done", "states"])

        let next = Self.makeController(details: details, preferences: preferences)
        _ = next.view
        #expect(next.isGroupOpen(.done) && next.isGroupOpen(.states) && !next.isGroupOpen(.said) && !next.isGroupOpen(.details))
    }

    /// In every row of the info, the texts and symbols side by side stand on one baseline, and
    /// the symbols of a list stand in one column.
    /// Where a view's first baseline is, in its window: its offset from the top of its
    /// alignment rectangle, which for a symbol image runs from the baseline to the cap height.
    private static func baseline(_ view: NSView) -> CGFloat {
        let superview = view.superview!
        let rect = view.alignmentRect(forFrame: view.frame)
        let y = superview.isFlipped ? rect.minY + view.firstBaselineOffsetFromTop : rect.maxY - view.firstBaselineOffsetFromTop
        return superview.convert(NSPoint(x: 0, y: y), to: nil).y
    }

    /// Where a row's symbol is centred across, in its window.
    private static func symbolCentre(_ row: MomentRow) -> CGFloat {
        row.symbol.superview!.convert(NSPoint(x: row.symbol.alignmentRect(forFrame: row.symbol.frame).midX, y: 0), to: nil).x
    }

    @Test(.timeLimit(.minutes(1))) func everyRowStandsOnOneBaseline() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)), displayNames: [1: "Built-in Display"])
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for group in details.groups { controller.setGroup(group.kind, isOpen: true) }
        window.layoutIfNeeded()

        // Within half a point, one pixel at 2×: an image view's alignment rectangle can fall
        // half a point from its anchor once its frame is set on the pixel grid.
        let baseline = Self.baseline
        func texts(in view: NSView) -> [NSView] {
            if view.isHidden { return [] }
            if view is NSTextField || view is NSButton && !(view as! NSButton).title.isEmpty || (view as? NSButton)?.attributedTitle.length ?? 0 > 0 { return [view] }
            return view.subviews.flatMap(texts(in:))
        }
        var lines = 0
        func check(_ view: NSView) {
            let line: [NSView]? = if let stack = view as? NSStackView, stack.orientation == .horizontal, stack.alignment == .firstBaseline {
                stack.arrangedSubviews
            } else if String(describing: type(of: view)) == "BaselineLine" {
                view.subviews
            } else {
                nil
            }
            if let line {
                // The first text of each view, side by side.
                let firsts = line.compactMap { texts(in: $0).first }
                if let first = firsts.first {
                    for other in firsts.dropFirst() {
                        #expect(abs(baseline(other) - baseline(first)) <= 0.5, "\(texts(in: other).first.map { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSButton)?.title ?? "" } ?? "") is \(baseline(other) - baseline(first)) off the baseline of \((first as? NSTextField)?.stringValue ?? "")")
                    }
                    lines += 1
                }
            }
            view.subviews.forEach(check)
        }
        check(controller.view)
        #expect(lines > 3)
        // The rows of the timeline, This Moment among them: time, symbol and text on one
        // baseline, and the symbols in one column.
        let rows = MomentInfoViewController.rows(in: controller.view)
        #expect(rows.count >= details.actions.count + 1)
        var centres = Set<CGFloat>()
        for row in rows {
            let parts = row.columns
            for part in parts.dropFirst() {
                #expect(abs(baseline(part) - baseline(parts[0])) <= 0.5, "\((parts[0] as? NSTextField)?.stringValue ?? ""): \(part) is \(baseline(part) - baseline(parts[0])) off")
            }
            if row.hasTime { centres.insert(Self.symbolCentre(row)) }
        }
        #expect(centres.count == 1)
    }

    /// Every "Show All" opens a page that shows its whole text: the quotes, typed and copied
    /// text, the selection, the window's text and the picture's, each through the button's
    /// own action in a window of the popover's size, measured on the text view's layout.
    @Test(.timeLimit(.minutes(1))) func everyShowAllShowsItsText() async throws {
        let long = (1...60).map { "Line \($0) of a long text that goes on past the excerpt." }.joined(separator: "\n")
        let library = try makeLibrary()
        let front = WindowValue(
            bundleID: "com.apple.Safari", applicationName: "Safari", title: "Notes", url: nil, document: nil, displayID: 1,
            frame: [0, 0, 1200, 800], isFront: true
        )
        let frontID = try await library.insert(span(SpanRecord.windowKind, from: 60, to: nil, identifier: "11", value: json(front)))
        try await library.insert(span(
            WindowContentSource.kind, from: 90, to: 110,
            value: json(WindowContentValue(bundleID: "com.apple.Safari", reading: nil, elementCount: 40, isTruncated: false))
        ), text: TextReading(windowLines: long.components(separatedBy: "\n")))
        try await library.insert(span(SelectionStateSource.kind, from: 95, to: 120, value: json(["text": long])))
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 98, value: json(["text": long])))
        try await library.insert(event(InputEventRecorder.clipboardKind, at: 105, value: json(["text": long])))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 3024, height: 1964, startDate: date(0)))
        try await library.insert(FrameRecord(id: 1, date: date(97), chunkID: 1, chunkIndex: 0, windowSpanID: frontID))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 10)
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: long)], layout: Data(count: 16)), forFrame: 1)
        try await library.setTextState(.read, forFrame: 1)
        let sound = try await library.beginSound(.microphone, at: date(80))
        try await library.endSound(id: sound.id, at: date(130), byteCount: 1000)
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        try await library.storeTestSpeech(
            [
                HeardSpeech(startDate: date(99), endDate: date(101), text: "Now."),
                HeardSpeech(startDate: date(90), endDate: date(95), text: long),
            ],
            forSound: sound.id, deviceID: deviceID
        )
        let details = MomentDescription(try await library.moment(at: date(100)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        details.groups.forEach { controller.setGroup($0.kind, isOpen: true) }
        window.layoutIfNeeded()

        func buttons(in view: NSView) -> [NSButton] {
            (view as? NSButton).flatMap { $0.title == "Show All" || $0.attributedTitle.string == "Show All" ? [$0] : nil }
                ?? view.subviews.flatMap(buttons(in:))
        }
        // As a popover holds it: closed groups, the content view sized to the controller's
        // preferred size.
        details.groups.forEach { controller.setGroup($0.kind, isOpen: false) }
        let all = buttons(in: controller.view)
        // Said, typed, copied, from the app, in the picture, selected.
        #expect(all.count == 6)
        for (index, button) in all.enumerated() {
            #expect(button.sendAction(button.action, to: button.target))
            window.layoutIfNeeded()
            let textView = try #require(controller.fullTextView)
            let layoutManager = try #require(textView.layoutManager), container = try #require(textView.textContainer)
            layoutManager.ensureLayout(for: container)
            let glyphs = layoutManager.glyphRange(for: container)
            #expect(textView.string.count > 500, "Show All \(index)")
            #expect(glyphs.length == layoutManager.numberOfGlyphs && glyphs.length >= (textView.string as NSString).length, "Show All \(index): \(glyphs) laid out")
            #expect(textView.frame.width > 300 && textView.frame.height > layoutManager.usedRect(for: container).height, "Show All \(index): \(textView.frame)")
            let page = try #require(textView.enclosingScrollView?.superview)
            #expect(page.subviews.allSatisfy { !$0.hasAmbiguousLayout }, "Show All \(index): the page's layout is ambiguous")
            #expect(textView.visibleRect.width > 300 && textView.visibleRect.height > 100, "Show All \(index): sees \(textView.visibleRect) in \(page.frame) of \(String(describing: page.superview?.frame)), \(textView.enclosingScrollView!.frame)")
            if index == 0 {
                for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                    try PreviewImage.write(controller.view, appearance: appearance, name: "moment-info-show-all-\(name)")
                }
            }
            controller.showInfoPage()
        }
    }

    /// Opening and closing a group or a run asks for an animated change of layout, which AppKit
    /// animates except with Reduce Motion; Show All and the way back are not animated. One thing moves: the popover keeps its height, and the header and
    /// the row that was clicked stay where they are; only what is below the row moves, from
    /// where it stood before the click.
    @Test(.timeLimit(.minutes(1))) func changesAreAnimated() async throws {
        let library = try makeLibrary()
        try await fillRuns(library)
        let details = MomentDescription(try await library.moment(at: date(100)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        var layoutChanges = 0
        var atStart: [CGFloat] = []
        var groupRows: () -> [CGFloat] = { [] }
        let controller = MomentInfoViewController(
            details: details, preferences: preferences,
            motion: Motion { _, changes, completion in
                layoutChanges += 1
                atStart = groupRows()
                changes()
                completion()
            },
            artwork: { _ in nil }
        )
        func views<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
            ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        func triangles() -> [NSButton] {
            views(NSButton.self, in: controller.view).filter { $0.bezelStyle == .disclosure && !$0.isHidden && $0.identifier?.rawValue != "runChevron" }
        }
        /// Where each group's row stands in the window.
        groupRows = { triangles().map { $0.convert($0.bounds, to: nil).midY } }
        // The controller holds the motion, which holds this; let go of it at the end.
        defer { groupRows = { [] } }
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.layoutIfNeeded()
        let height = controller.preferredContentSize.height
        let before = groupRows()
        // A click on a group's triangle: the group's row and the ones above stay, the ones
        // below start where they were and move down.
        let triangle = try #require(triangles().first)
        triangle.performClick(nil)
        window.layoutIfNeeded()
        #expect(layoutChanges == 1 && controller.isGroupOpen(.done))
        #expect(atStart == before)
        let after = groupRows()
        // The rows below move down from the group's row; the info scrolls only as far as
        // shows the group's first row, which here stood at the bottom of the popover.
        let shift = try #require(after.first) - (try #require(before.first))
        #expect(shift >= 0 && zip(after.dropFirst(), before.dropFirst()).allSatisfy { $0 - shift < $1 })
        #expect(controller.preferredContentSize.height == height)
        // A press on a run's row: the same, inside the group.
        let run = try #require(views(NSView.self, in: controller.view).first { $0.accessibilityRole() == .disclosureTriangle && !($0 is NSButton) })
        let runPlace = run.convert(run.bounds, to: nil).midY
        #expect(run.accessibilityPerformPress())
        window.layoutIfNeeded()
        #expect(layoutChanges == 2 && run.convert(run.bounds, to: nil).midY == runPlace)
        #expect(controller.preferredContentSize.height == height)
        // Closed again, everything is where it was.
        #expect(run.accessibilityPerformPress())
        controller.setGroup(.done, isOpen: false)
        window.layoutIfNeeded()
        #expect(groupRows() == before)

        // Show All puts the text's page in the info's place at once, and Back puts the info
        // back at once, as a level in System Settings does: no change is animated.
        let changesBefore = layoutChanges
        controller.showFullText(MomentDescription.FullText(source: .event(1), title: "Typed", text: "A text in full"))
        let page = try #require(controller.fullTextView?.enclosingScrollView?.superview)
        #expect(controller.view.subviews == [page] && layoutChanges == changesBefore)
        let back = try #require(views(NSButton.self, in: page).first)
        #expect(back.keyEquivalent == "[" && back.keyEquivalentModifierMask == .command)
        #expect(back.sendAction(back.action, to: back.target))
        #expect(controller.fullTextView == nil && controller.view.subviews.count == 1 && groupRows() == before)

        // The system's way: implicit animation of layout; with Reduce Motion, a movement at once.
        var context: (allowsImplicitAnimation: Bool, duration: TimeInterval)?
        let system = Motion.system(reducesMotion: { false })
        system.animate(nil) { context = (NSAnimationContext.current.allowsImplicitAnimation, NSAnimationContext.current.duration) }
        #expect(context?.allowsImplicitAnimation == true && (context?.duration ?? 0) > 0)
        let reduced = Motion.system(reducesMotion: { true })
        reduced.animate(nil) { context = (NSAnimationContext.current.allowsImplicitAnimation, NSAnimationContext.current.duration) }
        #expect(context?.allowsImplicitAnimation == false && context?.duration == 0)
        // A fade is no movement: Reduce Motion keeps it.
        reduced.fade(0.2) { context = (NSAnimationContext.current.allowsImplicitAnimation, NSAnimationContext.current.duration) }
        #expect(context?.allowsImplicitAnimation == true && context?.duration == 0.2)
    }

    @Test(.timeLimit(.minutes(1))) func previews() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        // A sparse moment: one window, with no title, a document, and nothing else.
        let sparse = try makeLibrary()
        let editor = WindowValue(
            bundleID: "com.apple.TextEdit", applicationName: "TextEdit", title: nil, url: nil, document: "/Users/me/Notes.txt",
            displayID: 1, frame: [0, 0, 800, 600], isFront: true
        )
        try await sparse.insert(span(SpanRecord.windowKind, from: 1000, to: 1100, identifier: "21", value: json(editor)))
        // A moment with sources missing: the screen not allowed, and sound with Audio off.
        let missing = try makeLibrary()
        try await missing.insert(span(SpanRecord.windowKind, from: 290, to: 400, identifier: "21", value: json(editor)))
        try await missing.insert(span(
            SpanRecord.unavailableKind, from: 300, to: 400, identifier: Permission.screenRecording.identifier, value: #"{"reason":"permissionMissing"}"#
        ))
        try await missing.insert(span(SpanRecord.unavailableKind, from: 280, to: 400, identifier: SoundStateSource.soundIdentifier, value: #"{"reason":"turnedOff"}"#))
        // The case of a run of shortcuts and clicks.
        let runs = try makeLibrary()
        try await fillRuns(runs)
        // A moment while recording was paused: nothing of it was recorded.
        let paused = try makeLibrary()
        try await paused.insert(span(SpanRecord.unavailableKind, from: 300, to: 400, identifier: "activity", value: #"{"reason":"paused"}"#, resolution: 5))
        try await paused.insert(span(
            SpanRecord.unavailableKind, from: 300, to: 400, identifier: Permission.screenRecording.identifier, value: #"{"reason":"permissionMissing"}"#
        ))
        let cases = [
            ("rich", MomentDescription(try await library.moment(at: date(100)), displayNames: [1: "Built-in Display"])),
            ("sparse", MomentDescription(try await sparse.moment(at: date(1050)))),
            ("missing", MomentDescription(try await missing.moment(at: date(350)))),
            ("paused", MomentDescription(try await paused.moment(at: date(350)))),
            ("runs", MomentDescription(try await runs.moment(at: date(100)))),
        ]
        for (name, details) in cases {
            let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
            let controller = Self.makeController(details: details, preferences: preferences)
            let window = ViewTestWindow(contentViewController: controller)
            window.styleMask = [.borderless]
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.layoutIfNeeded()
            #expect(controller.view.frame.height > 60)
            guard PreviewImage.directory != nil else { continue }
            // Closed, then with one group open: the timeline where there is one, else the details.
            let opened: MomentDescription.Group.Kind = details.groups.contains { $0.kind == .done } ? .done : .details
            var pages: [(String, () -> Void)] = [
                ("\(name)-closed", {}),
                ("\(name)-open", { controller.setGroup(opened, isOpen: true) }),
            ]
            if details.groups.contains(where: { $0.kind == .notRecorded }) {
                pages.append(("\(name)-not-recorded", { controller.setGroup(opened, isOpen: false); controller.setGroup(.notRecorded, isOpen: true) }))
            }
            if details.entries.contains(where: { if case .run = $0 { true } else { false } }) {
                pages.append(("\(name)-runs-hovered", { controller.setRunsHighlighted(true) }))
                pages.append(("\(name)-runs-open", { controller.setRunsHighlighted(false); controller.setRunsOpen(true) }))
            }
            // Every group open, to measure every list's columns and baselines.
            pages.append(("\(name)-all", {
                details.groups.forEach { controller.setGroup($0.kind, isOpen: true) }
                controller.setRunsOpen(true)
            }))
            if name == "rich", let fullText = details.texts.first?.whole {
                pages.append(("\(name)-text", {
                    details.groups.forEach { controller.setGroup($0.kind, isOpen: false) }
                    controller.showFullText(fullText)
                }))
            }
            for (page, show) in pages {
                show()
                window.layoutIfNeeded()
                // The whole of the info, also what lies beyond the popover's height.
                let scrollView = controller.view.subviews.compactMap { $0 as? NSScrollView }.first { !$0.isHidden }
                let view = page.hasSuffix("-text") ? controller.view : try #require(scrollView?.documentView)
                for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    try PreviewImage.write(view, appearance: appearance, name: "moment-info-\(page)-\(appearanceName)")
                }
            }
        }
    }

    private func makeWindow(_ controller: MomentInfoViewController) -> NSWindow {
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.layoutIfNeeded()
        return window
    }

    private static func showAllButtons(in view: NSView) -> [NSButton] {
        (view as? NSButton).flatMap { $0.attributedTitle.string == "Show All" ? [$0] : nil } ?? view.subviews.flatMap(showAllButtons(in:))
    }

    /// Two texts with one title are two texts: the page of the earlier quote stays on it as the
    /// moment moves, though the later one, nearer the moment, is in the first line.
    @Test(.timeLimit(.minutes(1))) func aTextInFullIsFoundAgainByItsRecord() async throws {
        let library = try makeLibrary()
        let first = String(repeating: "The first thing said. ", count: 20)
        let second = String(repeating: "The second thing said. ", count: 20)
        let sound = try await library.beginSound(.microphone, at: date(60))
        try await library.endSound(id: sound.id, at: date(140), byteCount: 1000)
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        try await library.storeTestSpeech(
            [
                HeardSpeech(startDate: date(85), endDate: date(90), text: first),
                HeardSpeech(startDate: date(92), endDate: date(96), text: second),
            ],
            forSound: sound.id, deviceID: deviceID
        )
        let details = MomentDescription(try await library.moment(at: date(100)))
        #expect(Set(details.quotes.map(\.whole.title)) == ["What Was Said"] && details.quotes.allSatisfy(\.isInPart))
        let controller = Self.makeController(
            details: details, preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        )
        let window = makeWindow(controller)
        defer { window.close() }
        #expect(details.headline?.whole.text == second)
        let shown = try #require(details.quotes.map(\.whole).first { $0.text == first })
        controller.showFullText(shown)
        controller.show(MomentDescription(try await library.moment(at: date(101))), siteIcon: nil)
        #expect(controller.fullTextView?.string == first)
    }

    /// The only quote is shown in the first line alone, its group being left out: when it does
    /// not fit the line, Show All after it opens all of it. A short one has none.
    @Test(.timeLimit(.minutes(1))) func theFirstLinesTextCanBeReadInFull() async throws {
        let long = String(repeating: "Something said at length, ", count: 15)
        for (text, hasShowAll) in [(long, true), ("Now.", false)] {
            let library = try makeLibrary()
            let sound = try await library.beginSound(.microphone, at: date(80))
            try await library.endSound(id: sound.id, at: date(130), byteCount: 1000)
            let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
            try await library.storeTestSpeech([HeardSpeech(startDate: date(98), endDate: date(102), text: text)], forSound: sound.id, deviceID: deviceID)
            let details = MomentDescription(try await library.moment(at: date(100)))
            #expect(details.headline?.group == .said && !details.groups.contains { $0.kind == .said })
            #expect(details.headline?.whole.text == text)
            let controller = Self.makeController(
                details: details, preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
            )
            let window = makeWindow(controller)
            defer { window.close() }
            let buttons = Self.showAllButtons(in: controller.view).filter { !$0.isHiddenOrHasHiddenAncestor }
            #expect(buttons.count == (hasShowAll ? 1 : 0), "\(text.prefix(10))")
            guard let button = buttons.first else { continue }
            #expect(button.sendAction(button.action, to: button.target))
            #expect(controller.fullTextView?.string == text)
        }
    }

    /// Back from a text in full gives the keyboard focus to the Show All that opened it. A
    /// button takes the focus only while the Mac's keyboard navigation is on.
    @Test(.timeLimit(.minutes(1))) func backGivesTheFocusToShowAll() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 99, value: #"{"duration":1,"text":"\#(String(repeating: "typed words ", count: 20))"}"#))
        let details = MomentDescription(try await library.moment(at: date(100)))
        let controller = Self.makeController(
            details: details, preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        )
        let window = makeWindow(controller)
        defer { window.close() }
        controller.setGroup(.done, isOpen: true)
        window.layoutIfNeeded()
        let button = try #require(Self.showAllButtons(in: controller.view).first { !$0.isHiddenOrHasHiddenAncestor })
        #expect(button.sendAction(button.action, to: button.target))
        #expect(window.firstResponder === controller.fullTextView)
        try #require(controller.fullTextBackButton).performClick(nil)
        #expect(controller.fullTextView == nil)
        // Without keyboard navigation no button takes the focus, and the window keeps it.
        #expect(window.firstResponder === (button.canBecomeKeyView ? button as NSResponder : window))
    }

    /// Back from the first line's text in full, after the info followed the timeline to a moment
    /// whose first line has no Show All, gives the focus to the first group's row.
    @Test(.timeLimit(.minutes(1))) func backFromTheFirstLineFindsAPlace() async throws {
        let library = try makeLibrary()
        let long = String(repeating: "typed words ", count: 20)
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 100, value: #"{"duration":1,"text":"\#(long)"}"#))
        let details = MomentDescription(try await library.moment(at: date(100)))
        let controller = Self.makeController(
            details: details, preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        )
        let window = makeWindow(controller)
        defer { window.close() }
        let button = try #require(Self.showAllButtons(in: controller.view).first { !$0.isHiddenOrHasHiddenAncestor })
        #expect(button.sendAction(button.action, to: button.target))
        #expect(controller.backFocusTarget === button)
        let plain = try makeLibrary()
        try await fillRichMoment(plain)
        let next = MomentDescription(try await plain.moment(at: date(100)))
        controller.show(next, siteIcon: nil)
        window.layoutIfNeeded()
        #expect(!Self.showAllButtons(in: controller.view).contains { !$0.isHiddenOrHasHiddenAncestor })
        let target = try #require(controller.backFocusTarget)
        #expect(target is NSButton && (target as? NSButton)?.bezelStyle == .disclosure)
        #expect(target.accessibilityLabel() == next.groups.first?.kind.title)
    }

    /// A locked screen is recorded: what was not recorded then is still listed. Only a first
    /// line that says nothing at all was recorded (the Mac asleep) leaves the group out.
    @Test(.timeLimit(.minutes(1))) func notRecordedIsLeftOutOnlyWhenNothingWasRecorded() async throws {
        for (kind, isListed) in [(SessionStateSource.screenLockedKind, true), (SessionStateSource.displaysAsleepKind, true), (SessionStateSource.asleepKind, false)] {
            let library = try makeLibrary()
            try await library.insert(span(kind, from: 0, to: nil))
            try await library.insert(span(
                SpanRecord.unavailableKind, from: 0, to: nil, identifier: Permission.accessibility.identifier, value: #"{"reason":"permissionMissing"}"#
            ))
            let details = MomentDescription(try await library.moment(at: date(100)))
            #expect(details.headline?.group == .states, "\(kind)")
            #expect(details.groups.contains { $0.kind == .notRecorded } == isListed, "\(kind)")
        }
    }

    /// Every line of the info that holds a text on one line follows one rule: when the text
    /// does not fit, Show All after it opens the whole text. A state in the first line and a
    /// window's title are such lines, as much as what was said or done.
    @Test(.timeLimit(.minutes(1))) func everyCutLineCanBeReadInFull() async throws {
        let library = try makeLibrary()
        let title = String(repeating: "A window with a title much longer than its line, ", count: 4)
        let front = WindowValue(
            bundleID: "com.apple.Safari", applicationName: "Safari", title: "Notes", url: nil, document: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: true
        )
        let other = WindowValue(
            bundleID: "com.apple.mail", applicationName: "Mail", title: title, url: nil, document: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: false
        )
        try await library.insert(span(SpanRecord.windowKind, from: 0, to: nil, identifier: "1", value: json(front)))
        try await library.insert(span(SpanRecord.windowKind, from: 0, to: nil, identifier: "2", value: json(other)))
        try await library.insert(span(SessionStateSource.screenLockedKind, from: 0, to: nil))
        let details = MomentDescription(try await library.moment(at: date(100)))
        let state = try #require(details.headline)
        #expect(state.group == .states && state.whole.text == state.text)
        #expect(details.otherWindows.map(\.whole) == [.init(source: details.otherWindows[0].whole.source, title: "Mail", text: title)])

        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["windows"]
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func cutLabels(in view: NSView) -> [NSTextField] {
            // A text on one line is cut when it is wider than its line; one in more lines when
            // it needs more than its lines at its width.
            func isCut(_ label: NSTextField) -> Bool {
                guard label.maximumNumberOfLines > 1, let font = label.font else { return label.intrinsicContentSize.width > label.frame.width + 0.5 }
                let needed = (label.stringValue as NSString).boundingRect(
                    with: NSSize(width: label.frame.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]
                ).height
                return needed > label.frame.height + 0.5
            }
            let own = (view as? NSTextField).flatMap {
                ($0.lineBreakMode == .byTruncatingTail || $0.cell?.truncatesLastVisibleLine == true) && isCut($0) && !$0.isHiddenOrHasHiddenAncestor ? [$0] : nil
            } ?? []
            return own + view.subviews.flatMap(cutLabels(in:))
        }
        let cut = cutLabels(in: controller.view)
        #expect(cut.map(\.stringValue).contains(title))
        for label in cut {
            let button = try #require(label.superview.flatMap { Self.showAllButtons(in: $0).first }, "\(label.stringValue.prefix(20))")
            #expect(button.sendAction(button.action, to: button.target))
            #expect(controller.fullTextView?.string == label.stringValue)
            try #require(controller.fullTextBackButton).performClick(nil)
        }
    }

    /// The first line says how far from the moment it was before what was said or done, whole:
    /// what it shows may have happened after the moment.
    @Test(.timeLimit(.minutes(1))) func theTimeRelationComesFirstAndWhole() async throws {
        let library = try makeLibrary()
        try await library.insert(event(InputEventRecorder.typedTextKind, at: 101, value: #"{"duration":1,"text":"a long text typed, and typed on, and on, far past the end of the line it stands in"}"#))
        let details = MomentDescription(try await library.moment(at: date(100)))
        let headline = try #require(details.headline)
        let note = try #require(headline.note)
        let controller = Self.makeController(
            details: details, preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        )
        let window = makeWindow(controller)
        defer { window.close() }
        func label(_ string: String, in view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.stringValue == string ? $0 : nil } ?? view.subviews.lazy.compactMap { label(string, in: $0) }.first
        }
        let noteLabel = try #require(label(note, in: controller.view))
        let textLabel = try #require(label(headline.text, in: controller.view))
        let noteFrame = noteLabel.convert(noteLabel.bounds, to: nil)
        let textFrame = textLabel.convert(textLabel.bounds, to: nil)
        #expect(noteFrame.maxX <= textFrame.minX)
        #expect(noteLabel.intrinsicContentSize.width <= noteLabel.frame.width + 0.5)
        #expect(noteLabel.textColor == .secondaryLabelColor)
    }

    /// The popover keeps its height, so a group opened at the bottom of what is in view would
    /// open out of sight: the info scrolls just far enough to show its first row.
    @Test(.timeLimit(.minutes(1))) func openingAGroupShowsItsFirstRow() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        // Every group open but the last, so that the info is taller than the popover.
        let kinds = details.groups.map(\.kind)
        preferences.openMomentInfoGroups = Set(kinds.dropLast().map(\.rawValue))
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        let scrollView = controller.infoScrollViewForTests
        try #require(try #require(scrollView.documentView).frame.height > scrollView.contentView.bounds.height)
        let height = controller.preferredContentSize.height
        let last = try #require(kinds.last)
        controller.setGroup(last, isOpen: true)
        controller.view.layoutSubtreeIfNeeded()
        let row = try #require(controller.firstRowForTests(of: last))
        let rect = row.convert(row.bounds, to: scrollView.documentView)
        let visible = scrollView.contentView.bounds
        // In view with about a row's space under it, and scrolled no further.
        #expect(visible.contains(rect))
        #expect((0...10).contains(visible.maxY - rect.maxY))
        #expect(controller.preferredContentSize.height == height)

        // A group whose first row is already in view scrolls nothing.
        let top = Self.makeController(details: details, preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)"))))
        let topWindow = makeWindow(top)
        defer { topWindow.close() }
        top.setGroup(kinds[0], isOpen: true)
        top.view.layoutSubtreeIfNeeded()
        #expect(top.infoScrollViewForTests.contentView.bounds.origin.y == 0)
    }

    /// A text in full says who or what it is of and when under its title, and its page finds
    /// words in it with ⌘F.
    @Test(.timeLimit(.minutes(1))) func aTextInFullSaysItsSourceAndCanBeSearched() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)))
        // The text typed, under its title, says when it was typed: the time of its row.
        let action = try #require(details.actions.first { $0.whole.title == "Typed Text" })
        let typed = action.whole
        #expect(typed.subtitle == action.time && !action.time.isEmpty)
        let controller = Self.makeController(
            details: details, preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        )
        let window = makeWindow(controller)
        defer { window.close() }
        controller.showFullText(typed)
        #expect(controller.fullTextSubtitle == typed.subtitle)
        let find = try #require(controller.fullTextFindButton)
        #expect(find.keyEquivalent == "f" && find.keyEquivalentModifierMask == .command)
        #expect(controller.fullTextView?.usesFindBar == true)
        #expect(find.target === controller.fullTextView && find.tag == NSTextFinder.Action.showFindInterface.rawValue)
        // A click shows the text view's own find bar.
        let scrollView = try #require(controller.fullTextView?.enclosingScrollView)
        #expect(!scrollView.isFindBarVisible)
        #expect(find.sendAction(find.action, to: find.target))
        #expect(scrollView.isFindBarVisible)
    }

    /// A long title of another window goes on in a second line, with all of it in its help tag.
    @Test(.timeLimit(.minutes(1))) func aLongWindowTitleTakesTwoLines() async throws {
        let library = try makeLibrary()
        let title = "A window with a title that is longer than one line of the list"
        let front = WindowValue(bundleID: "com.apple.Safari", applicationName: "Safari", title: "Notes", url: nil, document: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: true)
        let other = WindowValue(bundleID: "com.apple.mail", applicationName: "Mail", title: title, url: nil, document: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: false)
        try await library.insert(span(SpanRecord.windowKind, from: 0, to: nil, identifier: "1", value: json(front)))
        try await library.insert(span(SpanRecord.windowKind, from: 0, to: nil, identifier: "2", value: json(other)))
        let details = MomentDescription(try await library.moment(at: date(100)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["windows"]
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func label(_ string: String, in view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.stringValue == string ? $0 : nil } ?? view.subviews.lazy.compactMap { label(string, in: $0) }.first
        }
        let titleLabel = try #require(label(title, in: controller.view))
        #expect(titleLabel.maximumNumberOfLines == 2 && titleLabel.toolTip == title)
        // As high as two lines of a label of one line in the same font.
        let oneLine = NSTextField(labelWithString: "X")
        oneLine.font = titleLabel.font
        #expect(titleLabel.frame.height >= 2 * oneLine.intrinsicContentSize.height - 1)
        // Two lines hold it, so nothing is cut and there is no Show All.
        #expect(Self.showAllButtons(in: controller.view).isEmpty)

        // An app's name longer than half the line is cut at its end, so that the title keeps
        // its room and Show All its place.
        let longName = String(repeating: "Long App Name ", count: 6)
        let longTitle = String(repeating: "A long window title ", count: 12)
        let crowded = WindowValue(bundleID: "com.example.long", applicationName: longName, title: longTitle, url: nil, document: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: false)
        try await library.insert(span(SpanRecord.windowKind, from: 0, to: nil, identifier: "3", value: json(crowded)))
        let crowdedInfo = Self.makeController(details: MomentDescription(try await library.moment(at: date(100))), preferences: preferences)
        let otherWindow = makeWindow(crowdedInfo)
        defer { otherWindow.close() }
        let nameLabel = try #require(label(longName, in: crowdedInfo.view))
        let crowdedTitle = try #require(label(longTitle, in: crowdedInfo.view))
        #expect(nameLabel.toolTip == longName && nameLabel.frame.width < crowdedInfo.view.frame.width / 2, "\(nameLabel.frame) in \(crowdedInfo.view.frame)")
        #expect(crowdedTitle.frame.width > 60, "\(crowdedTitle.frame)")
        #expect(Self.showAllButtons(in: crowdedInfo.view).count == 1)
    }

    /// Details add what the header does not say: the app's identifier where the header names
    /// the app, and since when the window was in front, not its title again.
    @Test(.timeLimit(.minutes(1))) func detailsDoNotRepeatTheHeader() async throws {
        let library = try makeLibrary()
        let front = WindowValue(bundleID: "com.apple.TextEdit", applicationName: "TextEdit", title: "Notes", url: nil, document: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: true)
        try await library.insert(span(SpanRecord.windowKind, from: 0, to: nil, identifier: "1", value: json(front)))
        let details = MomentDescription(try await library.moment(at: date(100)))
        #expect(details.header.title == "Notes" && details.header.subtitle == "TextEdit")
        let app = try #require(details.details.first { $0.label == "App" })
        #expect(app.value == "com.apple.TextEdit" && app.isIdentifier)
        let windowRow = try #require(details.details.first { $0.label == "Window" })
        #expect(windowRow.value.hasPrefix("Since"))
        #expect(!details.details.contains { $0.value == "Notes" || $0.value == "TextEdit" })

        let rich = try makeLibrary()
        try await fillRichMoment(rich)
        let site = MomentDescription(try await rich.moment(at: date(100)))
        // The header names the site, so the app is named here, with its identifier under it.
        let siteApp = try #require(site.details.first { $0.label == "App" })
        #expect(siteApp.value == "Safari" && siteApp.detail == "com.apple.Safari")
    }

    /// A group that holds only a note opens to it like any other: What Was Said to a sound
    /// not transcribed yet, Text to a picture not read for search yet.
    @Test(.timeLimit(.minutes(1))) func aGroupOfANoteOpensToIt() async throws {
        let library = try makeLibrary()
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 3024, height: 1964, startDate: date(0)))
        try await library.insert(FrameRecord(id: 1, date: date(97), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 10)
        let sound = try await library.beginSound(.system, at: date(80))
        try await library.endSound(id: sound.id, at: date(130), byteCount: 1000)
        // This picture has no window to say how long it lasted.
        #expect(try await library.moment(at: date(100)).frame == nil)
        let details = MomentDescription(try await library.moment(at: date(97)))
        #expect(details.quotes.isEmpty && details.speechNote == "Not transcribed yet")
        #expect(details.texts.map(\.value) == ["Not read for search yet"])
        #expect(details.groups.map(\.kind).prefix(2) == [.said, .text])
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["said", "text"]
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func texts(in view: NSView) -> [String] {
            guard !view.isHidden else { return [] }
            return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts(in:))
        }
        let shown = texts(in: controller.view)
        #expect(shown.contains("Not transcribed yet"), "\(shown)")
        #expect(shown.contains("Not read for search yet"), "\(shown)")
    }

    /// A closed group's row is its disclosure triangle and its title, with nothing at its
    /// trailing edge; every group opens, a group of one row as well.
    @Test(.timeLimit(.minutes(1))) func aClosedGroupIsItsTitleOnly() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)))
        #expect(details.stateLines.count == 1)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func views<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
            ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
        }
        let width = controller.view.frame.width
        for kind in details.groups.map(\.kind) {
            let title = try #require(views(NSTextField.self, in: controller.view).first { $0.stringValue == kind.title }, "\(kind)")
            let row = try #require(title.superview)
            #expect(views(NSTextField.self, in: row) == [title], "\(kind)")
            #expect(views(NSButton.self, in: row).map(\.bezelStyle) == [.disclosure], "\(kind)")
            // As wide as its group, so that a click anywhere across it opens the group.
            #expect(abs(row.frame.width - (row.superview?.frame.width ?? 0)) < 0.5, "\(kind): \(row.frame) in \(row.superview?.frame ?? .zero)")
        }
        let state = try #require(details.stateLines.first?.text)
        func shown(_ text: String) -> Bool {
            views(NSTextField.self, in: controller.view).contains { $0.stringValue == text && !$0.isHiddenOrHasHiddenAncestor }
        }
        #expect(!shown(state))
        // As a click on its triangle opens it.
        let statesTitle = try #require(views(NSTextField.self, in: controller.view).first { $0.stringValue == MomentDescription.Group.Kind.states.title })
        let statesRow = try #require(statesTitle.superview)
        try #require(views(NSButton.self, in: statesRow).first).performClick(nil)
        controller.view.layoutSubtreeIfNeeded()
        #expect(shown(state))
        #expect(controller.view.frame.width == width)
    }

    /// A run's row has the system's disclosure chevron at its trailing end, pointing right
    /// while the run is closed and down while it is open; VoiceOver reads the row alone.
    @Test(.timeLimit(.minutes(1))) func aRunHasAChevronThatFollowsIt() async throws {
        let library = try makeLibrary()
        for second in [96.0, 97, 98] { try await library.insert(event(InputEventRecorder.keyPressKind, at: second, value: #"{"keys":"⌘W"}"#)) }
        try await library.insert(event(InputEventRecorder.keyPressKind, at: 104, value: #"{"keys":"⌘C"}"#))
        let details = MomentDescription(try await library.moment(at: date(100)))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["done"]
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let chevrons = descendants(of: controller.view).compactMap { $0 as? NSButton }.filter { $0.identifier?.rawValue == "runChevron" }
        let chevron = try #require(chevrons.first)
        #expect(chevrons.count == 1 && chevron.bezelStyle == .disclosure)
        let row = try #require(chevron.superview)
        #expect(abs(chevron.frame.maxX - row.bounds.maxX) < 0.5)
        #expect(row.accessibilityRole() == .disclosureTriangle)
        // VoiceOver finds the row alone, not the chevron in it.
        func elements(_ element: Any) -> [any NSAccessibilityElementProtocol] {
            ((element as? any NSAccessibilityProtocol)?.accessibilityChildren() ?? []).flatMap { child in
                ((child as? any NSAccessibilityElementProtocol).map { [$0] } ?? []) + elements(child)
            }
        }
        let inRow = elements(row).compactMap { $0 as? any NSAccessibilityProtocol }.filter { $0.accessibilityRole() == .disclosureTriangle }
        #expect(inRow.isEmpty)
        #expect(chevron.state == .off)
        controller.setRunsOpen(true)
        #expect(chevron.state == .on)
        controller.setRunsOpen(false)
        #expect(chevron.state == .off)
    }

    /// A value in words breaks between words; an address or a path, which has no spaces,
    /// breaks at any character.
    @Test(.timeLimit(.minutes(1))) func detailsBreakBetweenWords() async throws {
        let library = try makeLibrary()
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)))
        #expect(details.details.first { $0.label == "Address" }?.isIdentifier == true)
        #expect(details.details.first { $0.label == "Power" }?.isIdentifier == false)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["details"]
        let controller = Self.makeController(details: details, preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func label(_ string: String, in view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.stringValue == string ? $0 : nil } ?? view.subviews.lazy.compactMap { label(string, in: $0) }.first
        }
        #expect(label("Battery", in: controller.view)?.lineBreakMode == .byWordWrapping)
        #expect(label("https://example.com/notes", in: controller.view)?.lineBreakMode == .byCharWrapping)
    }

    /// A run opens when the press is released over it, as a button acts: a press alone does
    /// nothing, and one dragged away before its release is cancelled.
    @Test(.timeLimit(.minutes(1))) func aRunOpensOnRelease() async throws {
        let library = try makeLibrary()
        try await fillRuns(library)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "MomentInfoTests-\(UUID().uuidString)")))
        preferences.openMomentInfoGroups = ["done"]
        let controller = Self.makeController(details: MomentDescription(try await library.moment(at: date(100))), preferences: preferences)
        let window = makeWindow(controller)
        defer { window.close() }
        func disclosures(in view: NSView) -> [NSView] {
            (view.accessibilityRole() == .disclosureTriangle && !(view is NSButton) ? [view] : []) + view.subviews.flatMap(disclosures)
        }
        let run = try #require(disclosures(in: controller.view).first)
        let inside = run.convert(NSPoint(x: run.bounds.midX, y: run.bounds.midY), to: nil)
        let outside = run.convert(NSPoint(x: run.bounds.midX, y: run.bounds.maxY + 200), to: nil)
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
        }
        run.mouseDown(with: try mouse(.leftMouseDown, at: inside))
        #expect(run.isAccessibilityExpanded() == false)
        run.mouseUp(with: try mouse(.leftMouseUp, at: outside))
        #expect(run.isAccessibilityExpanded() == false)
        run.mouseDown(with: try mouse(.leftMouseDown, at: inside))
        run.mouseUp(with: try mouse(.leftMouseUp, at: inside))
        #expect(run.isAccessibilityExpanded() == true)
    }

    /// Modifier keys held for a click are one run of key symbols, kept in their order in a
    /// language written from right to left, as the keys of a key press are.
    @Test(.timeLimit(.minutes(1))) func aClicksModifierKeysAreIsolated() async throws {
        let library = try makeLibrary()
        try await library.insert(event(
            InputEventRecorder.clickKind, at: 99, value: #"{"button":"left","clickCount":1,"modifiers":["command","shift"],"target":{"role":"AXButton","title":"Download"},"x":10,"y":10}"#
        ))
        let details = MomentDescription(try await library.moment(at: date(100)))
        #expect(details.actions.map(\.text) == ["\(LocalizedText.keys("⇧⌘"))-clicked “Download”"])
    }
}
