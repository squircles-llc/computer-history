import AppKit

/// One invented visit to a website, with a conversation, music and an activity report.
/// As with a recorded moment, Get Info supplies the words, symbols, quotations and times.
struct PreviewMoment {
    let name: String
    let place: String
    let question: String
    let date: Date
    let formatter: MomentFormatter
    let details: MomentDescription

    /// The same picture the Music window shows on the recorded desktop.
    private static let artwork = PreviewLandscape.albumCover.flatMap {
        NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:])
    }.map { Artwork(data: $0, type: "image/png") }

    static func artwork(named name: String) -> Artwork? {
        artwork?.name == name ? artwork : nil
    }

    init(strings: SettingsStrings, apps: AppCatalog) {
        let place = strings(.init("Juniper Bay", comment: "A fictional place name in Settings illustrations. It is also the name of the song about the place."))
        let name = strings(.init("Mira Chen", comment: "A fictional person in Settings illustrations. Write a natural full name in your language."))
        let question = strings(.init("Where should we meet?", comment: "In the Audio illustration in Settings, the first line of an invented conversation. The answer is a place name."))
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        self.date = date
        self.name = name
        self.place = place
        self.question = question
        formatter = MomentFormatter(now: date.addingTimeInterval(600))

        func json(_ value: some Encodable) -> String {
            guard let data = try? JSONEncoder().encode(value) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        func span(_ kind: String, _ offset: TimeInterval, _ value: String, device: Int64 = 1) -> SpanRecord {
            SpanRecord(kind: kind, deviceID: device, startDate: date.addingTimeInterval(offset), resolution: 1, value: value,
                       source: device == 1 ? "example" : BiomeStream.sourcePrefix)
        }
        func event(_ kind: String, _ offset: TimeInterval, _ value: String) -> EventRecord {
            EventRecord(kind: kind, deviceID: 1, date: date.addingTimeInterval(offset), value: value, source: "example")
        }
        let address = "https://juniper.example"
        let safari = PreviewDesktop.Window.safari.rawValue
        let window = WindowValue(bundleID: safari, applicationName: apps.name(for: safari), title: place, url: address, displayID: 1, isFront: true)
        let song = NowPlayingValue(bundleID: PreviewDesktop.Window.music.rawValue, title: place, artist: name, artwork: Self.artwork?.name)
        let content = span(WindowContentSource.kind, -16, "")
        let reading = TextReading(windowLines: [question, place, address])
        let moment = MomentRecord(
            date: date, frame: nil, spans: [
                span(SpanRecord.windowKind, -50, json(window)),
                span(SpanRecord.nowPlayingKind, -35, json(song)),
                span(SpanRecord.appFocusKind, -18, json(AppFocusValue(bundleID: "com.apple.Maps", focusType: "App")), device: 2),
                content,
                span(SelectionStateSource.kind, -4, json(["text": place])),
            ], windowText: .init(span: content, text: reading, isTruncated: false),
            surroundings: DateInterval(start: date.addingTimeInterval(-30), duration: 60), sounds: [],
            speech: [
                .init(span: span(SpanRecord.speechKind, -8, ""), track: .application(safari), text: TextReading(speech: question)),
                .init(span: span(SpanRecord.speechKind, -4, ""), track: .microphone, text: TextReading(speech: place)),
            ], site: nil, events: [
                event(InputEventRecorder.typedTextKind, -2, json(["text": place])),
                event(InputEventRecorder.clickKind, 1, json(["target": ["title": strings(.search)]])),
                event(InputEventRecorder.clipboardKind, 4, json(["text": place])),
                event(InputEventRecorder.clipboardKind, 9, json(["text": address])),
            ], markers: [],
            devices: [2: DeviceRecord(id: 2, label: MomentDescription.platformName("iPhone"))]
        )
        details = MomentDescription(moment, formatter: formatter, appName: apps.name(for:))
    }
}
