import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import App

/// Deleting what was recorded of apps: the frames that show them go with their pixels, the frames
/// of other displays stay without the app's window, the activity records go, and what is left
/// is said with its reason.
@Suite(.temporaryFolder)
struct AppRecordingsDeletionTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let width = 320
    private let height = 192

    private func makeLocation() -> LibraryLocation {
        LibraryLocation(directory: TemporaryFolder.current.appending(path: "AppRecordingsDeletionTests-\(UUID().uuidString)"))
    }

    private func frame(grey level: Int) -> CVReadOnlyPixelBuffer { TestImages.grey(level, width: width, height: height) }
    private func greys(ofChunkAt url: URL, count: Int) async throws -> [Int] { try await TestImages.greys(ofChunkAt: url, count: count) }

    /// A window in front of `app` on `display`, from `minutes` after the start for a minute.
    private func window(_ id: Int64, app: String, display: UInt32, minutes: Double, in library: Library) async throws {
        let date = start.addingTimeInterval(minutes * 60)
        try await library.insert(frontWindow(
            id: id, bundleID: app, appName: app, windowTitle: "\(app) window \(id)", url: nil, displayID: display,
            startDate: date, endDate: date.addingTimeInterval(60)
        ))
    }

    /// Writes a sealed chunk of `display` whose frames are of the greys given, each pointing to
    /// its window and showing its words, and returns its file.
    @discardableResult
    private func chunk(
        _ id: Int64, display: UInt32, frames: [(id: Int64, grey: Int, window: Int64?, words: String)], in library: Library,
        location: LibraryLocation, isSealed: Bool = true
    ) async throws -> URL {
        let record = ChunkRecord(
            id: id, relativePath: location.chunkRelativePath(id: id, startDate: start), displayID: display, width: width, height: height,
            startDate: start
        )
        try await library.insert(record)
        let url = location.chunkURL(relativePath: record.relativePath)
        let writer = try await ChunkWriter(url: url, width: width, height: height)
        for frame in frames {
            let index = try await writer.append(self.frame(grey: frame.grey))
            try await library.insert(FrameRecord(
                // Within its window's minute, as `window` places window n at minute n − 1.
                id: frame.id, date: start.addingTimeInterval(Double(max((frame.window ?? 1) - 1, 0) * 60 + frame.id)), chunkID: id,
                chunkIndex: index, windowSpanID: frame.window
            ))
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: frame.words)]), forFrame: frame.id)
        }
        let byteCount = try await writer.finish()
        if isSealed { try await library.sealChunk(id: id, frameCount: frames.count, byteCount: byteCount) }
        return url
    }

    /// The frames that a search for `text` shows, which stand for the moments found.
    private func found(_ text: String, in library: Library) async throws -> [Int64] {
        try await library.commit()
        return try await library.search(SearchQuery(text: text)).compactMap(\.frame?.id)
    }

    /// The passages of the reading a frame shows.
    private func text(ofFrame id: Int64, in library: Library) async throws -> [String]? {
        try await library.commit()
        let database = try SQLiteDatabase(url: library.location.databaseURL)
        guard let reading = try database.query("SELECT readingID FROM frame WHERE id = ?", [id], map: { $0.optionalInteger(0) }).first ?? nil else { return nil }
        return try await library.reading(id: reading)?.passages.map(\.text)
    }

    private func event(_ kind: String, app: String, minutes: Double, in library: Library) async throws {
        try await library.insert(EventRecord(
            kind: kind, deviceID: try await library.deviceID(identifier: "test-device", model: "Test"),
            date: start.addingTimeInterval(minutes * 60), identifier: nil, value: "{\"bundleID\":\"\(app)\"}", source: "Tests"
        ))
    }

    @Test(.timeLimit(.minutes(1))) func theAppsFramesGoWithTheirPixelsAndTheirRecords() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "excluded", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        // A chunk of display 1 in which the excluded app and another take turns in front.
        let mixed = try await chunk(1, display: 1, frames: [
            (1, 20, 1, "alpha secret one"), (2, 60, 1, "alpha secret two"), (3, 100, 2, "bravo public three"),
            (4, 140, 1, "alpha secret four"), (5, 180, 2, "bravo public five"),
        ], in: library, location: location)
        // A chunk taken only while the excluded app was in front.
        let only = try await chunk(2, display: 1, frames: [(6, 220, 1, "alpha secret six")], in: library, location: location)
        // Display 2, taken while the excluded app's window on display 1 was in front: it shows other apps.
        let other = try await chunk(3, display: 2, frames: [(7, 120, 1, "charlie elsewhere")], in: library, location: location)
        let otherBytes = try Data(contentsOf: other)
        let mixedGreys = try await greys(ofChunkAt: mixed, count: 5)
        // The excluded app's window text, what was typed in it, and what it played; the other app's typing.
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await library.insert(
            SpanRecord(
                kind: WindowContentSource.kind, deviceID: device, startDate: start, endDate: start.addingTimeInterval(60), resolution: 0,
                value: StateReading.encoded(WindowContentValue(bundleID: "excluded", elementCount: 1)), source: "Tests"
            ),
            text: TextReading(source: .accessibility, passages: [.init(part: .frontWindow, text: "delta window text")])
        )
        try await library.insert(SpanRecord(
            kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: start, endDate: start.addingTimeInterval(60), resolution: 0,
            value: StateReading.encoded(NowPlayingValue(bundleID: "com.apple.WebKit.GPU", parentBundleID: "excluded", title: "echo song")),
            source: "Tests"
        ))
        try await event(InputEventRecorder.typedTextKind, app: "excluded", minutes: 0.5, in: library)
        try await event(InputEventRecorder.typedTextKind, app: "kept", minutes: 1.5, in: library)
        #expect(try await !found("alpha", in: library).isEmpty)
        #expect(try location.wordIndexFilesHold("alpha"))
        try await library.addMarker(at: start.addingTimeInterval(5))
        // That there is something to delete is found beforehand, under any letter case.
        #expect(try await library.holdsRecordings(ofApps: ["EXCLUDED"]))

        let deletion = await library.deleteRecordings(ofApps: ["excluded"])

        #expect(deletion.isComplete)
        #expect(deletion.deleted == RecordingsDeletion.Counts(frames: 4, spans: 3, events: 1, chunks: 1, markers: 1))
        #expect(try await !library.holdsRecordings(ofApps: ["EXCLUDED"]))
        // The kept frames are in a new file, at places 0 and 1, and the old file is gone.
        let database = try SQLiteDatabase(url: location.databaseURL)
        let rows = try database.query("SELECT id, chunkID, chunkIndex, windowSpanID FROM frame ORDER BY id") {
            [$0.integer(0), $0.integer(1), $0.integer(2), $0.isNull(3) ? -1 : $0.integer(3)]
        }
        #expect(rows == [[3, 1, 0, 2], [5, 1, 1, 2], [7, 3, 0, -1]])
        let path = try #require(try database.query("SELECT relativePath, frameCount FROM chunk WHERE id = 1") { ($0.text(0), $0.integer(1)) }.first)
        #expect(path.1 == 2)
        let rewritten = location.chunkURL(relativePath: path.0)
        #expect(rewritten != mixed)
        #expect(!FileManager.default.fileExists(atPath: mixed.path(percentEncoded: false)))
        // Encoded once more, a frame decodes to nearly the same pixels.
        let greys = try await greys(ofChunkAt: rewritten, count: 2)
        #expect(greys.count == 2 && abs(greys[0] - mixedGreys[2]) <= 2 && abs(greys[1] - mixedGreys[4]) <= 2, "\(greys) of \(mixedGreys)")
        // The chunk with nothing left goes; the other display's file is as it was.
        #expect(try database.query("SELECT COUNT(*) FROM chunk WHERE id = 2") { $0.integer(0) } == [0])
        #expect(!FileManager.default.fileExists(atPath: only.path(percentEncoded: false)))
        #expect(try Data(contentsOf: other) == otherBytes)
        try await library.commit()
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        // Its words are in no file of the index, before a search could bring that up to date.
        #expect(try !location.wordIndexFilesHold("alpha") && !location.wordIndexFilesHold("delta"))
        #expect(try location.wordIndexFilesHold("bravo"))
        // The excluded app's text is found nowhere; the rest is, the other display's in no document.
        #expect(try await found("alpha", in: library).isEmpty)
        #expect(try await found("delta", in: library).isEmpty)
        #expect(try await found("echo", in: library).isEmpty)
        #expect(try await !found("bravo", in: library).isEmpty)
        #expect(try await text(ofFrame: 7, in: library) == ["charlie elsewhere"])
        #expect(try database.query("SELECT descriptionID FROM reading WHERE id = (SELECT readingID FROM frame WHERE id = 7)") { $0.optionalInteger(0) } == [nil])
        // Of the activity log, only the other app's records stay.
        #expect(try database.query("SELECT DISTINCT json_extract(value, '$.bundleID') FROM span") { $0.text(0) } == ["kept"])
        #expect(try database.query("SELECT json_extract(value, '$.bundleID') FROM event") { $0.text(0) } == ["kept"])
        try await library.close()
    }

    /// A window behind is kept only by a frame that stays, so deleting apps whose windows share
    /// a display takes both windows with the frame.
    @Test(.timeLimit(.minutes(1))) func theDeletionTakesTheWindowsBehindWithTheirFrame() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "first", display: 1, minutes: 0, in: library)
        try await window(2, app: "second", display: 1, minutes: 0, in: library)
        try await chunk(1, display: 1, frames: [(1, 20, 1, "first in front")], in: library, location: location)
        #expect(try await library.holdsRecordings(ofApps: ["first", "second"]))
        let count = RecordingsDeletion.Counts(frames: 1, spans: 2, events: 0, chunks: 1)
        let deletion = await library.deleteRecordings(ofApps: ["first", "second"])
        #expect(deletion.isComplete && deletion.deleted == count, "\(deletion)")
        try await library.close()
    }

    /// A frame taken while a window of the app was on its display goes, whichever window was
    /// in front or none known; a frame of another display stays.
    @Test(.timeLimit(.minutes(1))) func aFrameThatShowsTheAppBehindAnotherWindowGoes() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "other", display: 1, minutes: 0, in: library)
        try await window(2, app: "first", display: 1, minutes: 0, in: library)
        try await chunk(1, display: 1, frames: [(1, 20, 1, "omega behind"), (2, 60, nil, "no window known")], in: library, location: location)
        try await chunk(2, display: 2, frames: [(3, 100, 1, "second display")], in: library, location: location)
        #expect(try await library.holdsRecordings(ofApps: ["first"]))
        let count = RecordingsDeletion.Counts(frames: 2, spans: 1, events: 0, chunks: 1)
        let deletion = await library.deleteRecordings(ofApps: ["first"])
        #expect(deletion.isComplete && deletion.deleted == count, "\(deletion)")
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT id FROM frame") { $0.integer(0) } == [3])
        #expect(try await found("omega", in: library).isEmpty)
        try await library.close()
    }

    /// A window that lies across two displays is in the frames of both.
    @Test(.timeLimit(.minutes(1))) func aFrameOfEachDisplayAWindowLiesAcrossGoes() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await window(1, app: "other", display: 2, minutes: 0, in: library)
        let across = WindowValue(bundleID: "first", applicationName: "First", displayID: 1, otherDisplayIDs: [2], isFront: false)
        try await library.insert(SpanRecord(
            id: 2, kind: SpanRecord.windowKind, deviceID: device, startDate: start, endDate: start + 60, resolution: 0,
            identifier: "17", value: StateReading.encoded(across), source: "test"
        ))
        try await chunk(1, display: 2, frames: [(1, 20, 1, "omega beside")], in: library, location: location)
        try await chunk(2, display: 3, frames: [(2, 100, nil, "third display")], in: library, location: location)
        #expect(try await library.holdsRecordings(ofApps: ["first"]))
        let count = RecordingsDeletion.Counts(frames: 1, spans: 1, events: 0, chunks: 1)
        let deletion = await library.deleteRecordings(ofApps: ["first"])
        #expect(deletion.isComplete && deletion.deleted == count, "\(deletion)")
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT id FROM frame") { $0.integer(0) } == [2])
        #expect(try database.query("SELECT id FROM span WHERE kind = 'window'") { $0.integer(0) } == [1])
        #expect(try await found("omega", in: library).isEmpty)
        try await library.close()
    }

    /// A microphone's sound whose file is gone has nothing to cut. What was said while the app
    /// used the microphone goes, and what was said before and after stays.
    @Test(.timeLimit(.minutes(1))) func whatWasSaidOutsideTheAppsUseStaysWithoutASoundFile() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let sound = try await library.beginSound(.microphone, at: start)
        try await library.endSound(id: sound.id, at: start + 100, byteCount: 1)
        try await library.storeTestSpeech(
            [(10, "before"), (50, "during"), (80, "after")].map {
                HeardSpeech(startDate: start + $0.0, endDate: start + $0.0 + 2, text: $0.1)
            }, forSound: sound.id, deviceID: device
        )
        try await library.insert(SpanRecord(
            kind: AudioStateSource.inputUseKind, deviceID: device, startDate: start + 40, endDate: start + 60, resolution: 0,
            identifier: "1", value: #"{"bundleID":"first"}"#, source: "test"
        ))
        let deletion = await library.deleteRecordings(ofApps: ["first"])
        #expect(deletion.isComplete)
        #expect(try await found("during", in: library).isEmpty)
        let database = try SQLiteDatabase(url: location.databaseURL)
        let said = try database.query(
            """
            SELECT sound.startDate, sound.endDate FROM span JOIN sound ON sound.id = json_extract(span.value, '$.sound')
            WHERE span.kind = 'speech' ORDER BY span.startDate
            """
        ) { [$0.date(0), $0.date(1)] }
        #expect(said == [[start, start + 40], [start + 60, start + 100]])
        #expect(try database.query("SELECT COUNT(*) FROM sound") { $0.integer(0) } == [2])
        try await library.close()
        // Both stay when the library is opened again and its files are compared with its rows.
        let reopened = try Library(location: location)
        #expect(try await reopened.sounds(from: start, to: start + 100).count == 2)
        try await reopened.close()
    }

    @Test(.timeLimit(.minutes(1))) func aMomentBelongsOnlyToTheWindowAndSoundBeginningThere() async throws {
        let library = try Library(location: makeLocation())
        try await window(1, app: "Before", display: 1, minutes: 0, in: library)
        try await window(2, app: "After", display: 1, minutes: 1, in: library)
        let boundary = start.addingTimeInterval(60)
        let previous = try await library.beginSound(.application("Before"), at: start)
        try await library.endSound(id: previous.id, at: boundary, byteCount: 1)
        let next = try await library.beginSound(.application("After"), at: boundary)
        let before = try await library.moment(at: boundary.addingTimeInterval(-1))
        #expect(before.windows.map { $0.span.id } == [1])
        #expect(before.sounds.map(\.id) == [previous.id])
        let moment = try await library.moment(at: boundary)
        #expect(moment.windows.map { $0.span.id } == [2])
        #expect(moment.sounds.map(\.id) == [next.id])
        #expect(try await library.frontWindows(from: boundary, to: boundary).map(\.id) == [2])
        #expect(try await library.spans(from: boundary, to: boundary).map(\.id) == [2])
    }

    /// Records are of an app however they name it, in any letter case: an input event or a
    /// state by the app it names, a click stored before clicks named their app by the element
    /// clicked, a launch by its identifier, input that names no app by when the app was in
    /// front, what played by the app it played for. The stretches in which the app used sound
    /// stay, for playback silences it by them, and a state that still holds is kept from the
    /// moment of the request on.
    @Test(.timeLimit(.minutes(1))) func recordsGoByEveryWayTheyNameTheirApp() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await window(1, app: "com.example.Vault", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        func event(_ kind: String, identifier: String? = nil, value: String, minutes: Double) async throws {
            try await library.insert(EventRecord(
                kind: kind, deviceID: device, date: start.addingTimeInterval(minutes * 60), identifier: identifier, value: value, source: "Tests"
            ))
        }
        try await event(InputEventRecorder.typedTextKind, value: #"{"bundleID":"com.example.Vault","text":"a"}"#, minutes: 0.1)
        try await event(InputEventRecorder.clickKind, value: #"{"button":"left","target":{"bundleID":"com.example.Vault"}}"#, minutes: 0.2)
        try await event(ActivityController.applicationLaunchedKind, identifier: "com.example.Vault", value: #"{"name":"Vault"}"#, minutes: 0.3)
        try await event(InputEventRecorder.typedTextKind, value: #"{"text":"typed in front"}"#, minutes: 0.4)
        try await event(InputEventRecorder.typedTextKind, value: #"{"text":"typed elsewhere"}"#, minutes: 1.5)
        func span(_ kind: String, value: String, ended: Bool = true) async throws {
            try await library.insert(SpanRecord(
                kind: kind, deviceID: device, startDate: start.addingTimeInterval(10), endDate: ended ? start.addingTimeInterval(20) : nil,
                resolution: 0, value: value, source: "Tests"
            ))
        }
        try await span(AudioStateSource.outputUseKind, value: #"{"bundleID":"com.example.Vault"}"#)
        try await span(SpanRecord.nowPlayingKind, value: #"{"bundleID":"com.example.Vault","parentBundleID":"kept","title":"t"}"#)
        try await span(SelectionStateSource.kind, value: #"{"bundleID":"com.example.Vault","text":"still selected"}"#, ended: false)

        let deletion = await library.deleteRecordings(ofApps: ["com.example.vault"])

        #expect(deletion.deleted == RecordingsDeletion.Counts(frames: 0, spans: 1, events: 4))
        #expect(deletion.isComplete)
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT value FROM event") { $0.text(0) } == [#"{"text":"typed elsewhere"}"#])
        #expect(try database.query("SELECT kind FROM span ORDER BY kind") { $0.text(0) }.sorted() == [
            AudioStateSource.outputUseKind, SpanRecord.nowPlayingKind, SelectionStateSource.kind, SpanRecord.windowKind,
        ].sorted())
        try await library.close()
    }

    /// The apps' windows and uses are read once and an index finds what was recorded in their
    /// time. Comparing every recording with every window takes minutes in a large library.
    @Test func whatTheAppsShowedIsFoundByTheTimeOfTheirWindows() async throws {
        let library = try Library(location: makeLocation())
        let database = try SQLiteDatabase.beside(library)
        func plan(_ query: String) throws -> [String] {
            try database.query("EXPLAIN QUERY PLAN " + query, ["[\"excluded\"]"]) { $0.text(3) }
        }
        let frames = try plan(Library.frames(showingApps: "?1", before: "?2"))
        #expect(frames.contains { $0.contains("SEARCH frame USING INDEX frame_windowSpanID (windowSpanID=?)") })
        #expect(frames.contains { $0.contains("SEARCH frame USING COVERING INDEX frame_date (date>? AND date<?)") || $0.contains("SEARCH frame USING INDEX frame_date (date>? AND date<?)") })
        // The windows are read once, by their kind, and the frames of each by an index.
        #expect(!frames.contains { $0.contains("SCAN frame") || $0.contains("SEARCH window USING INTEGER PRIMARY KEY") }, "\(frames)")
        let markers = try plan("SELECT date FROM marker WHERE \(Library.isMarker(ofApps: "?1"))")
        #expect(markers.contains { $0.contains("SEARCH marker USING PRIMARY KEY (date>? AND date<?)") })
        let sounds = try plan("SELECT id FROM sound WHERE \(Library.isSoundDuringUse(ofApps: "?1", kinds: [AudioStateSource.inputUseKind]))")
        // The sounds of each use are found by the R*Tree of sounds in the use's time, however
        // long a sound is.
        #expect(sounds.contains { $0.contains("SCAN held VIRTUAL TABLE INDEX 2:") }, "\(sounds)")
        #expect(sounds.contains { $0.contains("SEARCH heard USING INTEGER PRIMARY KEY") }, "\(sounds)")
        #expect(!sounds.contains { $0.contains("SCAN heard") || $0.contains("SCAN use") || $0.contains("SCAN sound") }, "\(sounds)")
        #expect(!(markers + sounds).contains { $0.contains("CORRELATED") })
        for query in ["SELECT id FROM event WHERE \(Library.isEvent(ofApps: "?1"))", "SELECT id FROM span WHERE \(Library.isSpan(ofApps: "?1"))"] {
            let plan = try plan(query)
            #expect(plan.contains { $0.contains("SEARCH front USING INTEGER PRIMARY KEY (rowid=?)") })
            #expect(!plan.contains { $0.contains("SCAN front") })
        }
        try await library.close()
    }

    /// A chunk that capture is still writing keeps its frames, and the windows they show, and
    /// says so; the rest goes.
    @Test(.timeLimit(.minutes(1))) func aChunkBeingWrittenIsLeftAndReported() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "excluded", display: 1, minutes: 0, in: library)
        try await window(2, app: "excluded", display: 1, minutes: 1, in: library)
        try await chunk(1, display: 1, frames: [(1, 20, 1, "alpha one")], in: library, location: location)
        try await chunk(2, display: 1, frames: [(2, 60, 2, "alpha two"), (3, 100, 2, "alpha three")], in: library, location: location, isSealed: false)
        try await event(InputEventRecorder.clickKind, app: "excluded", minutes: 0.5, in: library)

        let deletion = await library.deleteRecordings(ofApps: ["excluded"])

        #expect(!deletion.isComplete)
        #expect(deletion.deleted == RecordingsDeletion.Counts(frames: 1, spans: 1, events: 1, chunks: 1))
        #expect(deletion.problem == .chunksBeingWritten)
        #expect(try await text(ofFrame: 2, in: library) == ["alpha two"])
        try await library.close()
    }

    /// A chunk whose file cannot be read is left as it was, with no new file beside it.
    /// A movie set aside because it cannot be read goes when all it holds is the app's. With
    /// frames of another app in it, it stays, and the reason is not that it is being written.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aMovieThatCannotBeReadIsNotTakenForOneBeingWritten(holdsAnother: Bool) async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "excluded", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        let file = try await chunk(1, display: 1, frames: [(1, 20, 1, "alpha"), (2, 60, holdsAnother ? 2 : 1, "bravo")], in: library, location: location, isSealed: false)
        try Data([0, 0, 0, 3] + Array("moov".utf8)).write(to: file)
        library.waitingChunks.withLock { $0.setAside = [1] }
        let deletion = await library.deleteRecordings(ofApps: ["excluded"])
        #expect(FileManager.default.fileExists(atPath: file.path) == holdsAnother)
        #expect(deletion.deleted.frames == (holdsAnother ? 0 : 2))
        #expect(deletion.problem != .chunksBeingWritten)
        #expect((deletion.problem == .recordsNotDeleted) == holdsAnother)
        try await library.close()
    }

    @Test(.timeLimit(.minutes(1))) func aChunkThatCannotBeWrittenAgainIsLeftAsItWas() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "excluded", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        let url = try await chunk(1, display: 1, frames: [(1, 20, 1, "alpha one"), (2, 60, 2, "bravo two")], in: library, location: location)
        try Data("not a movie".utf8).write(to: url)

        let deletion = await library.deleteRecordings(ofApps: ["excluded"])

        #expect(deletion.problem == .recordsNotDeleted && deletion.deleted.frames == 0)
        #expect(try Data(contentsOf: url) == Data("not a movie".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path(percentEncoded: false)) == [url.lastPathComponent])
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT id, chunkIndex FROM frame ORDER BY id") { [$0.integer(0), $0.integer(1)] } == [[1, 0], [2, 1]])
        try await library.commit()
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        try await library.close()
    }

    /// A new movie whose rows could not be committed goes at once, even while another program
    /// reads the library: no row ever named it.
    @Test(.timeLimit(.minutes(1))) func anUncommittedReplacementGoesAtOnce() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "excluded", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        let original = try await chunk(1, display: 1, frames: [(1, 20, 1, "one"), (2, 60, 2, "two")], in: library, location: location)
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.execute("""
            CREATE TRIGGER stop BEFORE UPDATE OF relativePath ON chunk BEGIN SELECT RAISE(ABORT, 'stopped'); END;
            BEGIN; SELECT id FROM chunk
            """)
        let result = await library.deleteRecordings(ofApps: ["excluded"])
        #expect(result.problem == .recordsNotDeleted)
        try database.execute("ROLLBACK; DROP TRIGGER stop")
        #expect(try database.query("SELECT path FROM fileToRemove") { $0.text(0) }.isEmpty)
        let folder = original.deletingLastPathComponent().path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == [original.lastPathComponent])
        try await library.close()
    }

    /// A file listed to remove when the app stopped is removed by the first deletion after the
    /// library is next opened: the pass of retention at launch.
    @Test(.timeLimit(.minutes(1))) func aFileListedToRemoveGoesAfterTheLibraryIsOpened() async throws {
        let location = makeLocation()
        try await Library(location: location).close()
        let file = location.chunkURL(relativePath: "2026-12/11/9-left.mov")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try database.run(
            "INSERT INTO fileToRemove (path) VALUES (?), (?)", location.pathInLibrary(ofChunk: "2026-12/11/9-left.mov"),
            location.pathInLibrary(ofSound: "2026-12/11/gone.m4a")
        )

        let library = try Library(location: location)
        try await library.purge(before: .distantPast).requireComplete()

        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        #expect(try database.query("SELECT COUNT(*) FROM fileToRemove") { $0.integer(0) } == [0])
        try await library.close()
    }

    /// Text read from a frame that was deleted meanwhile is not stored, and the state of a frame
    /// read from a chunk file that was written again since stays.
    @Test(.timeLimit(.minutes(1))) func whatIsReadFromADeletedOrMovedFrameIsNotStored() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "excluded", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        try await chunk(1, display: 1, frames: [(1, 20, 1, "alpha one"), (2, 60, 2, "bravo two")], in: library, location: location)
        let before = try #require(try await library.frame(id: 2)).chunkRelativePath
        _ = await library.deleteRecordings(ofApps: ["excluded"])

        #expect(try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "alpha late")]), forFrame: 1) == nil)
        #expect(try await found("alpha", in: library).isEmpty)
        try await library.setTextState(.unreadable, forFrames: [2], readFrom: before)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try await library.commit()
        #expect(try database.query("SELECT textState FROM frame WHERE id = 2") { $0.integer(0) } == [TextState.read.rawValue])
        try await library.setTextState(.unreadable, forFrames: [2], readFrom: try #require(try await library.frame(id: 2)).chunkRelativePath)
        try await library.commit()
        #expect(try database.query("SELECT textState FROM frame WHERE id = 2") { $0.integer(0) } == [TextState.unreadable.rawValue])
        try await library.close()
    }

    /// A microphone use that ends while its sound is cut, after the parts to keep are written
    /// and before they are put in place. The change that puts them in place looks at the uses
    /// again, and the sound is cut again: what was recorded before and after the use stays, and
    /// nothing of the use. A sound whose file is gone keeps what was said on both sides.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aMicrophoneUseThatEndsWhileItsSoundIsCutKeepsBothSides(fileIsGone: Bool) async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let sound: SoundRecord
        if fileIsGone {
            sound = try await library.beginSound(.microphone, at: start)
            try await library.endSound(id: sound.id, at: start + 60, byteCount: 1)
            try await library.storeTestSpeech(
                [(10, "before"), (24, "during"), (45, "after")].map { HeardSpeech(startDate: start + $0.0, endDate: start + $0.0 + 2, text: $0.1) },
                forSound: sound.id, deviceID: device
            )
        } else {
            sound = try await library.recordTestSound(.microphone, at: start, samples: [Float](repeating: 0.25, count: 60 * SoundTrack.sampleRate))
        }
        let use = StateReading(kind: AudioStateSource.inputUseKind, identifier: "1", value: ["bundleID": "first"])
        let span = SpanRecord(
            kind: use.kind, deviceID: device, startDate: start + 20, endDate: nil, resolution: 0, identifier: use.identifier, value: use.value, source: "test"
        )
        let open = try await library.recordActivity(.init(starts: [(use, span, false)]), deviceID: device, open: [:], after: nil)
        try await library.commit()
        let ended = Mutex(false)
        let start = start
        await library.endDeletions { step in
            guard step == .soundWritten, !ended.withLock({ was in defer { was = true }; return was }) else { return false }
            do {
                _ = try await library.recordActivity(.init(ends: [(use, start + 30, 0)]), deviceID: device, open: open.ids, after: open.commit)
                try await library.commit()
            } catch {
                Issue.record(error)
            }
            return false
        }
        try await library.deleteRecordings(ofApps: ["first"]).requireComplete()
        #expect(ended.withLock { $0 })
        let database = try SQLiteDatabase(url: location.databaseURL)
        if fileIsGone {
            #expect(try await found("during", in: library).isEmpty)
            let said = try database.query(
                """
                SELECT sound.startDate, sound.endDate FROM span JOIN sound ON sound.id = json_extract(span.value, '$.sound')
                WHERE span.kind = 'speech' ORDER BY span.startDate
                """
            ) { [$0.date(0), $0.date(1)] }
            #expect(said == [[start, start + 20], [start + 30, start + 60]])
        } else {
            let kept = try await library.sounds(from: start, to: start + 60).filter { $0.track == .microphone }.map {
                [$0.startDate.timeIntervalSince(start), $0.endDate.map { $0.timeIntervalSince(start) } ?? -1]
            }
            #expect(kept.count == 2, "\(kept)")
            if kept.count == 2 {
                #expect(kept[0][0] == 0 && abs(kept[0][1] - 20) < 0.1 && abs(kept[1][0] - 30) < 0.1 && kept[1][1] == 60, "\(kept)")
            }
        }
        #expect(sound.id > 0)
        try await library.close()
    }

    /// A deletion of an app that keeps failing does not stop the deletion of old recordings.
    /// What is kept because it runs past the cutoff keeps the states that say it is of the app,
    /// and only those: when the deletion of the app is done at last, it still finds the frame
    /// taken while the app's window was on screen and the stretch of sound in which the app used
    /// the microphone. Once the sound of that stretch is gone, its state goes with the next pass.
    @Test(.timeLimit(.minutes(1))) func oldRecordingsGoWhileADeletionOfAppsFailsAndKeepWhatFindsItsRecords() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        try await window(3, app: "first", display: 1, minutes: -5, in: library)
        try await window(1, app: "first", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        // Frame 1 is taken while the window of the app is on the display, frame 40 after the cutoff.
        try await chunk(1, display: 1, frames: [(1, 20, nil, "shown"), (40, 60, 2, "later")], in: library, location: location)
        let rate = SoundTrack.sampleRate
        let old = try await library.recordTestSound(.microphone, at: start - 200, samples: [Float](repeating: 0.25, count: 60 * rate))
        let heard = try await library.recordTestSound(.microphone, at: start, samples: [Float](repeating: 0.25, count: 120 * rate))
        for (from, to) in [(-190.0, -180.0), (10, 20)] {
            try await library.insert(SpanRecord(
                kind: AudioStateSource.inputUseKind, deviceID: device, startDate: start + from, endDate: start + to, resolution: 0,
                identifier: "1", value: #"{"bundleID":"first"}"#, source: "test"
            ))
        }
        let request = try await library.requestDeletion(ofApps: ["first"], at: Date())
        #expect(try await library.runDeletions(mayDeleteRecordsOfApps: false)[request]?.problems == [.recordsNotDeleted])

        let cutoff = start + 90
        try await library.purge(before: cutoff).requireComplete()
        try await library.commit()
        let database = try SQLiteDatabase(url: location.databaseURL)
        func spans() throws -> [[Double]] {
            try database.query("SELECT startDate, endDate FROM span WHERE kind IN ('window', ?) ORDER BY startDate", [AudioStateSource.inputUseKind]) {
                [$0.date(0).timeIntervalSince(start), $0.date(1).timeIntervalSince(start)]
            }
        }
        #expect(try database.query("SELECT id FROM sound ORDER BY id") { $0.integer(0) } == [heard.id])
        #expect(old.id != heard.id)
        #expect(try database.query("SELECT id FROM frame ORDER BY id") { $0.integer(0) } == [1, 40])
        // The old window and use go; the window of frame 1's time and the use within the kept sound stay.
        #expect(try spans() == [[0, 60], [10, 20], [60, 120]])
        #expect(try await library.runDeletions(mayDeleteRecordsOfApps: false)[request]?.problems == [.recordsNotDeleted])

        try #require(try await library.runDeletions()[request]?.isComplete == true)
        try await library.commit()
        #expect(try database.query("SELECT id FROM frame ORDER BY id") { $0.integer(0) } == [40])
        let kept = try await library.sounds(from: start, to: start + 120).filter { $0.track == .microphone }.map {
            [$0.startDate.timeIntervalSince(start), $0.endDate.map { $0.timeIntervalSince(start) } ?? -1]
        }
        #expect(kept.count == 2 && abs(kept[0][1] - 10) < 0.1 && abs(kept[1][0] - 20) < 0.1 && kept[1][1] == 120, "\(kept)")
        #expect(try spans() == [[10, 20], [60, 120]])

        // The use's stretch of sound is gone. The use is from after the start of the movie that
        // holds the cutoff, so it stays until a later cutoff passes it.
        try await library.purge(before: cutoff).requireComplete()
        try await library.commit()
        #expect(try spans() == [[10, 20], [60, 120]])
        try await library.purge(before: start + 400).requireComplete()
        try await library.commit()
        #expect(try spans().isEmpty)
        try await library.close()
    }

    /// Uses of a microphone after a sound ended cut nothing of it.
    @Test(.timeLimit(.minutes(1))) func usesOfAMicrophoneAfterASoundCutNothingOfIt() async throws {
        let library = try Library(location: makeLocation())
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        _ = try await library.recordTestSound(.microphone, at: start, samples: [Float](repeating: 0.25, count: 60 * SoundTrack.sampleRate))
        for (from, to) in [(10.0, 20.0), (100, 110), (130, 140)] {
            try await library.insert(SpanRecord(
                kind: AudioStateSource.inputUseKind, deviceID: device, startDate: start + from, endDate: start + to, resolution: 0,
                identifier: "1", value: #"{"bundleID":"first"}"#, source: "test"
            ))
        }
        try await library.deleteRecordings(ofApps: ["first"]).requireComplete()
        let kept = try await library.sounds(from: start, to: start + 60).map {
            [$0.startDate.timeIntervalSince(start), $0.endDate.map { $0.timeIntervalSince(start) } ?? -1]
        }
        #expect(kept.count == 2 && kept[0][0] == 0 && abs(kept[0][1] - 10) < 0.1 && abs(kept[1][0] - 20) < 0.1 && kept[1][1] == 60, "\(kept)")
        try await library.close()
    }

    /// A movie that holds a picture no row names (written before the app stopped) is written
    /// again with only the pictures of the frames that stay.
    @Test(.timeLimit(.minutes(1))) func aMovieWithMorePicturesThanRowsKeepsOnlyTheFramesThatStay() async throws {
        let location = makeLocation()
        let library = try Library(location: location)
        try await window(1, app: "excluded", display: 1, minutes: 0, in: library)
        try await window(2, app: "kept", display: 1, minutes: 1, in: library)
        let record = ChunkRecord(
            id: 1, relativePath: location.chunkRelativePath(id: 1, startDate: start), displayID: 1, width: width, height: height, startDate: start
        )
        try await library.insert(record)
        let writer = try await ChunkWriter(url: location.chunkURL(relativePath: record.relativePath), width: width, height: height)
        for grey in [20, 60, 100] { _ = try await writer.append(frame(grey: grey)) }
        try await library.insert(FrameRecord(id: 1, date: start + 10, chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: start + 70, chunkID: 1, chunkIndex: 2, windowSpanID: 2))
        try await library.sealChunk(id: 1, frameCount: 3, byteCount: try await writer.finish())
        let before = try await greys(ofChunkAt: location.chunkURL(relativePath: record.relativePath), count: 3)

        try await library.deleteRecordings(ofApps: ["excluded"]).requireComplete()

        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT id, chunkIndex FROM frame") { [$0.integer(0), $0.integer(1)] } == [[2, 0]])
        let path = try #require(try database.query("SELECT relativePath FROM chunk") { $0.text(0) }.first)
        let movie = location.chunkURL(relativePath: path)
        #expect(try await ChunkRecovery.measure(movie).frameCount == 1)
        let greys = try await greys(ofChunkAt: movie, count: 1)
        #expect(greys.count == 1 && before.count == 3 && abs(greys[0] - before[2]) <= 2, "\(greys) of \(before)")
        try await library.close()
    }
}
