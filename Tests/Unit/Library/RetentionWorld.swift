import CoreGraphics
import CWordIndex
import Foundation
import Testing
@testable import App

/// A generated library for the retention oracle: what writes the inputs of a test as the
/// recorders write them, and what reads the library back, through its own readers and apart
/// from them.
struct RetentionWorld {
    /// A midnight in universal time: the date everything before which is deleted.
    static let date = Date(timeIntervalSinceReferenceDate: 799_977_600)

    let location: LibraryLocation
    let library: Library
    /// A connection of the test's own, for what the rows hold whatever the readers say.
    let raw: SQLiteDatabase
    let device: Int64
    let model = RetentionModel(date: RetentionWorld.date)

    init(
        named name: String = "Library", retryInterval: Duration = Library.standardRetryInterval,
        indexAfterDeletion: (@Sendable (Library, WordIndexRewrites) async throws -> Void)? = nil
    ) async throws {
        location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "\(name)-\(UUID().uuidString)"))
        if let indexAfterDeletion {
            library = try Library(location: location, commitInterval: .zero, retryInterval: retryInterval, indexAfterDeletion: indexAfterDeletion)
        } else {
            library = try Library(location: location, commitInterval: .zero, retryInterval: retryInterval)
        }
        raw = try SQLiteDatabase.beside(library)
        device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
    }

    /// The library of a folder as it is found after the app ended without closing it: opened
    /// as a launch opens it, with the recovery of a launch.
    init(reopening location: LibraryLocation) async throws {
        self.location = location
        library = try await Library.open(at: { location }, device: { DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1") })
        raw = try SQLiteDatabase.beside(library)
        device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        try await library.commit()
    }

    /// A time by its seconds from the date.
    func at(_ seconds: TimeInterval) -> Date { Self.date.addingTimeInterval(seconds) }

    // MARK: Writing

    struct Frame {
        var id: Int64
        var seconds: TimeInterval
        /// The picture: one gray level over the whole frame.
        var gray: Int
        var window: Int64?
        var text: String?
    }

    /// Records a movie of its own with a picture for each frame, and seals it.
    @discardableResult
    func recordMovie(id: Int64, _ frames: [Frame]) async throws -> URL {
        let start = at(frames[0].seconds)
        let path = location.chunkRelativePath(id: id, startDate: start)
        try await library.insert(ChunkRecord(id: id, relativePath: path, displayID: 1, width: 128, height: 128, startDate: start))
        let url = location.chunkURL(relativePath: path)
        let writer = try await ChunkWriter(url: url, width: 128, height: 128)
        for frame in frames {
            let index = try await writer.append(TestImages.pixelBuffer(width: 128, height: 128) { context in
                context.setFillColor(gray: CGFloat(frame.gray) / 255, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
            })
            _ = try await library.insert(FrameRecord(id: frame.id, date: at(frame.seconds), chunkID: id, chunkIndex: index, windowSpanID: frame.window))
            if let text = frame.text {
                let line = FrameContent.Line(text: text, box: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.05), isInFrontWindow: true)
                try await library.setReading(FrameContent(lines: [line]).reading, forFrame: frame.id)
            }
        }
        try await library.sealChunk(id: id, frameCount: frames.count, byteCount: try await writer.finish())
        return url
    }

    func recordWindow(titled title: String, from start: TimeInterval, to end: TimeInterval?) async throws -> Int64 {
        let value = WindowValue(bundleID: "com.example.editor", applicationName: "Editor", title: title, displayID: 1, isFront: true)
        return try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: at(start), endDate: end.map(at), resolution: 0, identifier: nil,
            value: StateReading.encoded(value), source: "test"
        ))
    }

    func recordWindowContent(_ text: String, from start: TimeInterval, to end: TimeInterval?) async throws -> Int64 {
        let value = WindowContentValue(bundleID: "com.example.editor", reading: nil, elementCount: 1, isTruncated: nil)
        return try await library.insert(SpanRecord(
            kind: WindowContentSource.kind, deviceID: device, startDate: at(start), endDate: end.map(at), resolution: 0, identifier: nil,
            value: StateReading.encoded(value), source: "test"
        ), text: TextReading(source: .accessibility, passages: [TextReading.Passage(part: .frontWindow, text: text)]))
    }

    func recordState(_ kind: String, from start: TimeInterval, to end: TimeInterval?) async throws -> Int64 {
        try await library.insert(SpanRecord(
            kind: kind, deviceID: device, startDate: at(start), endDate: end.map(at), resolution: 0, identifier: nil, value: "{}", source: "test"
        ))
    }

    /// Records typing as the recorder stores it: one record at the first key, with the whole
    /// text and how long the typing took.
    func recordTyping(_ text: String, at seconds: TimeInterval, for duration: TimeInterval) async throws {
        struct Value: Encodable {
            let bundleID: String
            let text: String
            let duration: Double
        }
        try await library.insert(EventRecord(
            kind: InputEventRecorder.typedTextKind, deviceID: device, date: at(seconds), identifier: nil,
            value: StateReading.encoded(Value(bundleID: "com.example.editor", text: text, duration: duration)), source: "test"
        ))
    }

    /// Records a complete sound: a tone for its whole length.
    func recordSound(_ track: SoundTrack, from start: TimeInterval, for seconds: Int) async throws -> SoundRecord {
        let samples = (0..<(seconds * SoundTrack.sampleRate)).map { Float(sin(Double($0) * 2 * .pi * 440 / Double(SoundTrack.sampleRate)) * 0.4) }
        return try await library.recordTestSound(track, at: at(start), samples: samples)
    }

    func recordSpeech(_ text: String, from start: TimeInterval, to end: TimeInterval, in sound: SoundRecord) async throws {
        try await library.storeTestSpeech([HeardSpeech(startDate: at(start), endDate: at(end), text: text)], forSound: sound.id, deviceID: device)
    }

    // MARK: Reading as the app reads

    /// Whether a search for a word finds anything, and the times of what it finds.
    func found(_ word: String) async throws -> [Date] {
        try await library.search(SearchQuery(text: word)).map(\.date)
    }

    func span(_ id: Int64) async throws -> SpanRecord? {
        try await library.spans(from: .distantPast, to: .distantFuture).first { $0.id == id }
    }

    func sound(_ id: Int64) async throws -> SoundRecord? {
        try await library.sounds(from: .distantPast, to: .distantFuture).first { $0.id == id }
    }

    func typedTexts() async throws -> [String] {
        try await library.events(from: .distantPast, to: .distantFuture)
            .filter { $0.kind == InputEventRecorder.typedTextKind }.map(\.value)
    }

    /// The gray level of the picture the library shows for a frame, decoded from its movie
    /// at exactly the frame's place.
    func gray(ofFrame id: Int64) async throws -> Int? {
        guard let frame = try await library.frame(id: id) else { return nil }
        let image = try await FrameImageProvider(location: location, clock: ContinuousClock()).image(for: frame, requireExactSample: true)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel[1])
    }

    // MARK: Reading apart from the app

    /// How many rows of a table a condition on a date, the date of the deletion unless given, holds for.
    func rowCount(_ table: String, where condition: String, at moment: Date = Self.date) throws -> Int {
        try raw.query("SELECT COUNT(*) FROM \(table) WHERE \(condition)", [moment]) { Int($0.integer(0)) }.first ?? 0
    }

    /// Whether the bytes of any file under `folder`, or of the file itself, hold `word` as
    /// plain text.
    func holds(_ word: String, in folder: URL) -> Bool {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: folder.path, isDirectory: &isDirectory) else { return false }
        let urls = isDirectory.boolValue
            ? (files.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            : [folder]
        let needle = Data(word.utf8)
        return urls.contains { url in (try? Data(contentsOf: url))?.range(of: needle) != nil }
    }

    /// Whether the database, with what it has not yet moved into its main file, holds `word`
    /// as plain text.
    func databaseHolds(_ word: String) -> Bool {
        let path = location.databaseURL.path
        return holds(word, in: location.databaseURL) || holds(word, in: URL(filePath: path + "-wal"))
    }

    /// The texts the library keeps to search, whatever a reader would show of them.
    func storedTexts() async throws -> [String] {
        try await library.entryTexts(after: 0, upTo: .max, limit: .max).flatMap { [$0.title, $0.address, $0.document, $0.passage].compactMap(\.self) }
    }

    func fileExists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// A copy of the library's folder as it is now, as the folder is found after the app
    /// ended at this instant without closing anything. The word index merges its parts in the
    /// background and replaces files while they are copied: then the folder is copied again.
    func snapshot() throws -> LibraryLocation {
        while true {
            let copy = TemporaryFolder.current.appending(path: "Snapshot-\(UUID().uuidString)")
            do {
                try FileManager.default.copyItem(at: location.directory, to: copy)
                // The lock belongs to the process that is gone.
                return LibraryLocation(directory: copy)
            } catch CocoaError.fileNoSuchFile where fileExists(location.directory) {}
        }
    }
}
