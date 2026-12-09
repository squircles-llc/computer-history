import AppKit
import Testing
@testable import App

/// The moment's info: what the library says about a moment, how it is put in words, and
/// how the popover looks. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite struct MomentInfoTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func date(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func makeLibrary() throws -> (library: Library, directory: URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "MomentInfoTests-\(UUID().uuidString)")
        return (try Library(location: LibraryLocation(directory: directory)), directory)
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

    /// A library with a moment rich in data at 100 s: windows, the text of the window in
    /// front and of the frame, a selection, input around it, states of the Mac and a star.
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
        let windowReading = try await library.store(TextReading(windowLines: ["Version 2", "Fixed the timeline", "Faster search"]))
        try await library.insert(span(
            WindowContentSource.kind, from: 90, to: 110,
            value: json(WindowContentValue(bundleID: "com.apple.Safari", reading: windowReading, elementCount: 40, isTruncated: true))
        ))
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
        try await library.addStar(at: date(101))

        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 3024, height: 1964, startDate: date(0)))
        try await library.insert(FrameRecord(id: 1, date: date(97), chunkID: 1, chunkIndex: 0, windowSpanID: frontID))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 10)
        try await library.setReading(
            TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "Version 2\nFixed the timeline")], layout: Data(count: 16)),
            forFrame: 1
        )
        try await library.setTextState(.read, forFrame: 1)

        // Sound recorded across the moment, with something said in it, and the microphone.
        let sound = try await library.beginSound(at: date(80))
        try await library.endSound(id: sound.id, at: date(130), byteCount: 1000)
        let deviceID = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        try await library.setSpeech(
            [HeardSpeech(track: .microphone, startDate: date(96), endDate: date(103), text: "Let's ship the timeline fix today.")],
            forSound: sound.id, deviceID: deviceID, model: "test", source: "test", state: .read
        )
        try await library.insert(span(
            SoundStateSource.recordedMicrophoneKind, from: 80, to: nil, identifier: "BuiltInMicrophoneDevice",
            value: #"{"name":"MacBook Pro Microphone","transport":"builtIn"}"#
        ))
    }

    @Test func theLibraryGivesEverythingHeldAboutAMoment() async throws {
        let (library, directory) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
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
        // Events and stars within the reach, in order.
        #expect(moment.events.map(\.kind) == [
            InputEventRecorder.clickKind, InputEventRecorder.typedTextKind, InputEventRecorder.keyPressKind, InputEventRecorder.clipboardKind,
        ])
        #expect(moment.stars == [date(101)])
        // The sound that holds the moment, and what was said around it.
        #expect(moment.sounds.map(\.textState) == [.read])
        #expect(moment.speech.map(\.track) == [.microphone])
        #expect(moment.speech.first?.text.passages.map(\.text).joined() == "Let's ship the timeline fix today.")

        // A moment before anything was recorded has no frame after it either way, and says so.
        let empty = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: empty.directory) }
        let nothing = try await empty.library.moment(at: date(100))
        #expect(nothing.frame == nil && nothing.spans.isEmpty && nothing.events.isEmpty)
    }

    @Test func theDescriptionSaysWhatIsKnownAndWhatIsNot() async throws {
        let (library, directory) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await fillRichMoment(library)
        let details = MomentDescription(try await library.moment(at: date(100)), displayNames: [1: "Built-in Display"])
        func section(_ title: String) -> MomentDescription.Section? { details.sections.first { $0.title == title } }
        func value(_ title: String, _ label: String) -> String? { section(title).flatMap { $0.rows.first { $0.label == label }?.value } }

        #expect(value("Moment", "Display") == "Built-in Display")
        #expect(value("Front Window", "Address") == "https://example.com/notes")
        #expect(value("Other Windows", "Mail") == "Inbox")
        #expect(value("Text", "From the App") == "3 lines")
        #expect(section("Text")?.rows.first?.detail == "Read up to a limit, not to the end")
        #expect(value("Text", "In the Picture") == "2 lines")
        #expect(value("Text", "Selected") == "Fixed the timeline")
        #expect(section("Activity")?.rows.map(\.value) == ["Clicked “Download”", "Typed “timeline”", "Pressed ⌘C", "Copied “Fixed the timeline”"])
        #expect(value("Mac", "Microphone") == "In use by zoom.us")
        // A time found by asking is approximate, and says so.
        #expect(section("Mac")?.rows.first { $0.label == "Power" }?.value == "Battery")
        #expect(value("Not Recorded", "Input and Window Text") == "Not allowed in Privacy & Security")
        #expect(value("Sound", "Recorded From") == "MacBook Pro Microphone")
        #expect(section("Sound")?.rows.last?.value == "“Let's ship the timeline fix today.”")
        #expect(section("Sound")?.rows.last?.detail == "Heard by the microphone")
        // What sound capture reports is shown there, not among the Mac's states.
        #expect(section("Other") == nil)

        // Nothing on record: unknown is shown as unknown.
        let empty = MomentDescription(try await library.moment(at: date(-1000)))
        #expect(empty.sections.first { $0.title == "Front Window" }?.rows.first?.value == "Unknown")
        #expect(empty.sections.first { $0.title == "Activity" }?.rows.first?.value == "None recorded")
    }

    @Test func previews() async throws {
        let (library, directory) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await fillRichMoment(library)
        // A moment with sources missing: recording paused, the frame not read yet.
        try await library.insert(span(SpanRecord.unavailableKind, from: 300, to: 400, identifier: "activity", value: #"{"reason":"paused"}"#, resolution: 5))
        try await library.insert(span(SpanRecord.unavailableKind, from: 300, to: 400, identifier: Permission.screenRecording.identifier, value: #"{"reason":"permissionMissing"}"#))
        let cases = [
            ("rich", MomentDescription(try await library.moment(at: date(100)), displayNames: [1: "Built-in Display"])),
            ("missing", MomentDescription(try await library.moment(at: date(350)))),
        ]
        for (name, details) in cases {
            let controller = MomentInfoViewController(details: details)
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.borderless]
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.layoutIfNeeded()
            #expect(controller.view.frame.height > 100)
            guard PreviewImage.directory != nil else { continue }
            var pages = [(name, { () in })]
            if name == "rich", let row = details.sections.first(where: { $0.title == "Text" })?.rows.first {
                pages.append(("\(name)-text", { controller.showFullText(of: row) }))
            }
            for (page, show) in pages {
                show()
                // The whole of the info, also what lies beyond the popover's height.
                let scrollView = controller.view.subviews.compactMap { $0 as? NSScrollView }.first { !$0.isHidden }
                let view = page == name ? try #require(scrollView?.documentView) : controller.view
                for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    try PreviewImage.write(view, appearance: appearance, name: "moment-info-\(page)-\(appearanceName)")
                }
            }
        }
    }
}
