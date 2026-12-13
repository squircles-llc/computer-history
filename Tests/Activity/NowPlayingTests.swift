import Foundation
import Synchronization
import Testing
@testable import App

/// How what plays on this Mac is read: the helper first, the script when the helper does not
/// do, and neither when the system answers neither.
@Suite(.timeLimit(.minutes(1))) struct NowPlayingSourceTests {
    /// A Mac whose helper and script the test plays.
    private final class FakeMac: Sendable {
        final class Helper: NowPlayingHelper {
            let onAnswer: @Sendable (NowPlayingAnswer) -> Void
            let onExit: @Sendable (Int32) -> Void
            let isStopped = Mutex(false)

            init(onAnswer: @escaping @Sendable (NowPlayingAnswer) -> Void, onExit: @escaping @Sendable (Int32) -> Void) {
                self.onAnswer = onAnswer
                self.onExit = onExit
            }

            func stop() { isStopped.withLock { $0 = true } }
        }

        let helpers = Mutex<[Helper]>([])
        let scriptAnswer = Mutex<NowPlayingAnswer?>(nil)
        let scriptAsks = Mutex(0)
        let soundPlayers = Mutex<Set<String>>([])
        let now = Mutex(SuspendingClock().now)
        let announced = Mutex(0)

        var methods: NowPlayingSource.Methods {
            NowPlayingSource.Methods(
                startHelper: { onAnswer, onExit in
                    let helper = Helper(onAnswer: onAnswer, onExit: onExit)
                    self.helpers.withLock { $0.append(helper) }
                    return helper
                },
                askScript: {
                    self.scriptAsks.withLock { $0 += 1 }
                    return self.scriptAnswer.withLock { $0 }
                },
                soundPlayers: { self.soundPlayers.withLock { $0 } },
                uptime: { self.now.withLock { $0 } }
            )
        }

        /// Reads the source once a log's interval apart, for `seconds`.
        func read(_ source: NowPlayingSource, for seconds: TimeInterval) async -> [StateReading] {
            var readings: [StateReading] = []
            for _ in 0...Int(seconds / ActivityRecorder.pollingInterval) {
                readings = await source.read()
                now.withLock { $0 = $0.advanced(by: .seconds(ActivityRecorder.pollingInterval)) }
            }
            return readings
        }

        var helper: Helper? { helpers.withLock(\.last) }
        var helperCount: Int { helpers.withLock(\.count) }
    }

    private func song(_ title: String, isPlaying: Bool = true) -> NowPlayingAnswer {
        var answer = NowPlayingAnswer(bundleID: "com.apple.Music", isPlaying: isPlaying, title: title, artist: "A Band")
        answer.storeIdentifier = "\(title.count)"
        answer.artwork = Data([1, 2, 3])
        answer.artworkType = "image/jpeg"
        answer.date = Date(timeIntervalSinceNow: -2)
        return answer
    }

    @Test func whatTheHelperSaysIsReadAndAnnouncedAtOnce() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        #expect(await source.read().isEmpty)
        source.startListening { _ in mac.announced.withLock { $0 += 1 } }
        let helper = try #require(mac.helper)
        helper.onAnswer(song("First"))
        #expect(mac.announced.withLock { $0 } == 1)
        let reading = try #require(await source.read().first)
        #expect(reading.kind == SpanRecord.nowPlayingKind)
        #expect(reading.identifier == "5")
        #expect(reading.method == NowPlayingSource.Method.helper.rawValue)
        #expect(reading.artwork == Artwork(data: Data([1, 2, 3]), type: "image/jpeg"))
        #expect(reading.bundleID == "com.apple.Music")
        let value = try JSONDecoder().decode(NowPlayingValue.self, from: Data(reading.value.utf8))
        #expect(value.title == "First")

        // The same answer again, as when only the time changed, is not announced.
        var later = song("First")
        later.date = Date()
        helper.onAnswer(later)
        #expect(mac.announced.withLock { $0 } == 1)
        // The app tells the item's length more exactly as it loads it: the play goes on.
        var refined = song("First")
        refined.duration = 270.804
        helper.onAnswer(refined)
        #expect(await source.read().first?.value == reading.value)
        // A pause is: nothing plays.
        helper.onAnswer(song("First", isPlaying: false))
        #expect(mac.announced.withLock { $0 } == 3)
        #expect(await source.read().isEmpty)

        source.stopListening()
        #expect(helper.isStopped.withLock { $0 })
    }

    @Test func aPlayThatBeganBeforeTheAppListenedBeginsWhenItDid() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        let before = Date()
        source.startListening { _ in }
        var answer = song("Long")
        answer.date = Date(timeIntervalSinceNow: -600)
        try #require(mac.helper).onAnswer(answer)
        let began = try #require(await source.read().first?.began)
        #expect(began >= before)
    }

    @Test func stoppingTheHelperOnPurposeDoesNotUseUpItsRestarts() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        for cycle in 1...4 {
            let old = try #require(mac.helper)
            source.stopListening()
            #expect(old.isStopped.withLock { $0 })
            source.startListening { _ in }
            let current = try #require(mac.helper)
            #expect(current !== old)
            current.onAnswer(song("Current"))
            old.onAnswer(song("Previous"))
            old.onExit(1)
            #expect(mac.helperCount == cycle + 1)
            #expect(await source.read().first?.value == StateReading.encoded(song("Current").value))
        }
        try #require(mac.helper).onExit(1)
        #expect(mac.helperCount == 6)
        #expect(source.method == .helper)
        source.stopListening()
    }

    @Test func aHelperThatEndsIsStartedAgainAFewTimesThenTheScriptIsUsed() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        for _ in 1..<NowPlayingSource.helperExitLimit {
            try #require(mac.helper).onExit(1)
        }
        #expect(mac.helperCount == NowPlayingSource.helperExitLimit)
        #expect(source.method == .helper)
        try #require(mac.helper).onExit(1)
        #expect(mac.helperCount == NowPlayingSource.helperExitLimit)
        #expect(source.method == .script)

        // The script is asked only while some app plays sound.
        mac.scriptAnswer.withLock { $0 = song("Second") }
        #expect(await source.read().isEmpty)
        #expect(mac.scriptAsks.withLock { $0 } == 0)
        mac.soundPlayers.withLock { $0 = ["com.apple.Music"] }
        let reading = try #require(await source.read().first)
        #expect(reading.method == NowPlayingSource.Method.script.rawValue)
        #expect(mac.scriptAsks.withLock { $0 } == 1)
    }

    @Test func aHelperThatFindsTheServiceLackingIsNotStartedAgain() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        try #require(mac.helper).onExit(NowPlayingHelperProcess.faultStatus)
        #expect(mac.helperCount == 1)
        #expect(source.method == .script)
    }

    @Test func whenNoWayNamesAnAppWhileTheSystemsPlayerPlaysTheSourceSaysSo() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        // The helper says nothing plays.
        try #require(mac.helper).onAnswer(NowPlayingAnswer())
        // Sound from any other app, also one that played items before, as a browser or a call
        // does, says nothing about the helper: it may be no item.
        mac.soundPlayers.withLock { $0 = ["com.google.Chrome", "com.example.game"] }
        _ = await mac.read(source, for: NowPlayingSource.silenceLimit * 4)
        #expect(source.method == .helper)
        // Many reads close together, as the log's announcements make them, are not a silence.
        mac.soundPlayers.withLock { $0 = ["com.apple.Music"] }
        for _ in 0..<20 { _ = await source.read() }
        #expect(source.method == .helper)

        _ = await mac.read(source, for: NowPlayingSource.silenceLimit)
        #expect(source.method == .script)
        #expect(try #require(mac.helper).isStopped.withLock { $0 })
        mac.scriptAnswer.withLock { $0 = NowPlayingAnswer() }
        _ = await mac.read(source, for: NowPlayingSource.silenceLimit)
        #expect(source.method == nil)
        let readings = await source.read()
        #expect(readings.map(\.kind) == [SpanRecord.unavailableKind])
        #expect(readings.map(\.identifier) == [NowPlayingSource.identifier])
        #expect(readings.first?.value == #"{"reason":"notAnswering"}"#)
    }

    @Test func aWayThatNamesThePlayerGoesOnAlsoWhileItPlaysNothing() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        // Music keeps its sound open a while after a pause, and the service names it still.
        try #require(mac.helper).onAnswer(song("Paused", isPlaying: false))
        mac.soundPlayers.withLock { $0 = ["com.apple.Music"] }
        #expect(await mac.read(source, for: NowPlayingSource.silenceLimit * 3).isEmpty)
        #expect(source.method == .helper)
    }

    @Test func aScriptThatGivesNoAnswerIsGivenUp() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        try #require(mac.helper).onExit(NowPlayingHelperProcess.faultStatus)
        #expect(source.method == .script)
        // A browser's sound: the script is run, and does not answer.
        mac.soundPlayers.withLock { $0 = ["com.google.Chrome"] }
        for _ in 1..<NowPlayingSource.scriptFailureLimit { _ = await source.read() }
        #expect(source.method == .script)
        // An answer starts the count again.
        mac.scriptAnswer.withLock { $0 = NowPlayingAnswer() }
        _ = await source.read()
        mac.scriptAnswer.withLock { $0 = nil }
        for _ in 1..<NowPlayingSource.scriptFailureLimit { _ = await source.read() }
        #expect(source.method == .script)
        _ = await source.read()
        #expect(source.method == nil)
    }

    @Test func theHelpersLinesAreTheAnswers() throws {
        let line = Data(#"{"artwork":"AQID","artworkType":"image\/png","bundleID":"com.apple.Music","date":1000,"duration":215.5,"isPlaying":true,"storeIdentifier":"42","title":"A Song"}"#.utf8)
        let answer = try #require(NowPlayingAnswer.decoded(line))
        #expect(answer.isPlaying)
        #expect(answer.artwork == Data([1, 2, 3]))
        #expect(answer.artworkType == "image/png")
        #expect(answer.date == Date(timeIntervalSince1970: 1000))
        #expect(answer.value?.duration == 215.5)
        #expect(answer.value?.storeIdentifier == "42")
        #expect(NowPlayingAnswer.decoded(Data(#"{"isPlaying":false}"#.utf8))?.value == nil)
    }
}

/// What the library keeps of what played: its picture once, and its title, artist and album
/// as text that search finds.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct NowPlayingLibraryTests {
    private static let mac = DeviceIdentity(identifier: "TEST-MAC", model: "Mac1,1")

    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

    @Test func aPlayIsFoundByWhatPlayedAndItsPictureIsKeptOnce() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "NowPlaying-\(UUID().uuidString)")))
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let artwork = Artwork(data: Data(repeating: 7, count: 100), type: "image/jpeg")
        var ids: [Int64] = []
        for (index, title) in ["Harbour Lights", "Harbour Lights"].enumerated() {
            let value = NowPlayingValue(bundleID: "com.apple.Music", title: title, artist: "The Moorings", album: "Tides")
            ids.append(try await library.insert(SpanRecord(
                kind: SpanRecord.nowPlayingKind, deviceID: device, startDate: date(Double(index) * 100), endDate: date(Double(index) * 100 + 90),
                resolution: 0, identifier: "1", value: StateReading.encoded(value), source: NowPlayingSource.Method.helper.rawValue
            ), artwork: artwork))
        }
        try await library.insert(FrameRecord(id: 1, date: date(150), chunkID: 1, chunkIndex: 0, windowSpanID: nil))
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: 1)

        let spans = try await library.spans(from: date(0), to: date(200), kinds: [SpanRecord.nowPlayingKind])
        let values = try spans.map { try JSONDecoder().decode(NowPlayingValue.self, from: Data($0.value.utf8)) }
        #expect(values.map(\.artwork) == [artwork.name, artwork.name])
        #expect(try await library.artwork(named: artwork.name) == artwork)
        let reading = try #require(values.first?.reading)
        #expect(values.map(\.reading) == [reading, reading])
        #expect(try await library.reading(id: reading)?.passages.map(\.text) == ["Harbour Lights\nThe Moorings\nTides"])
        #expect(try await library.reading(id: reading)?.source == .nowPlaying)
        let found = try await library.search(SearchQuery(text: "moorings"))
        #expect(found.compactMap(\.frame?.id) == [1])
        // The picture of the screen does not show what played: the result says why it was found.
        #expect(found.map(\.reasons) == [[.nowPlaying]])
    }

    @Test func aChangedPlayLooksUpOnlyItsIDsAndOverlappingTimes() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Plays-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try Library.migrate(database, at: location, device: Self.mac)
        let changed = try database.query("EXPLAIN QUERY PLAN " + Library.changedPlayRange) { $0.text(3) }
        #expect(changed.contains { $0.contains("SEARCH span USING INTEGER PRIMARY KEY") })
        let overlaps = try database.query("EXPLAIN QUERY PLAN " + Library.intersectingPlays) { $0.text(3) }
        #expect(overlaps.contains { $0.contains("span_nowPlayingEnd (deviceID=? AND endDate>? AND endDate<?)") })
    }

    @Test func upgradingKeepsEveryUnrecordedPartOfAReport() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Plays-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        let database = try SQLiteDatabase(url: location.databaseURL)
        try Library.migrate(database, at: location, through: "originsOfPausedReports", device: Self.mac)
        let mac = try #require(try database.query("SELECT id FROM device WHERE identifier = ?", [Self.mac.identifier]) { $0.integer(0) }.first)
        try database.run("INSERT INTO device (id) VALUES (?)", mac + 1)
        let report = "Biome.Media.NowPlaying"
        try database.run("INSERT INTO importSegment (id, source, folder, name, deviceID, recordCount) VALUES (1, ?, 'local', '1', ?, 4)", report, mac)
        let logged = #"{"bundleID":"com.apple.WebKit.GPU","parentBundleID":"com.apple.Safari","title":"Waves"}"#
        let same = #"{"bundleID":"com.apple.safari","title":"Waves"}"#
        let different = #"{"bundleID":"com.apple.Safari","title":"Wind"}"#
        let rows: [(Int64, Double, Double, String, String)] = [
            (mac, 100, 120, logged, "NowPlayingHelper"), (mac, 300, 320, logged, "NowPlayingScript"),
            (mac, 99, 900, same, report), (mac, 102, 117, same, report), (mac, 101, 110, different, report),
            (mac + 1, 99, 900, same, report),
        ]
        for (index, row) in rows.enumerated() {
            try database.run(
                """
                INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, value, source, uuid)
                VALUES (?, 'nowPlaying', ?, ?, ?, ?, ?, ?, randomblob(16))
                """,
                index + 1, row.0, row.1, row.2, row.4 == report ? 1 : index + 3, row.3, row.4
            )
            if row.4 == report {
                try database.run("INSERT INTO importOrigin (segmentID, offset, length, spanID) VALUES (1, ?, 20, ?)", index * 20, index + 1)
            }
        }
        try Library.migrate(database, at: location, through: "playsOutsideLocalRecordings", device: Self.mac)
        let parts = try database.query(
            """
            SELECT offset, part, startDate, endDate, resolution FROM importOrigin JOIN span ON span.id = spanID
            ORDER BY offset, part
            """
        ) { row in (0..<5).map { row.integer($0) } }
        #expect(parts == [
            [40, 0, 99, 100, 3], [40, 1, 120, 300, 4], [40, 2, 320, 900, 4],
            [80, 0, 101, 110, 1], [100, 0, 99, 900, 1],
        ])
        #expect(try database.query("SELECT COUNT(*) FROM spanTime") { $0.integer(0) } == [7])
        #expect(try database.query("PRAGMA foreign_key_check") { $0.text(0) }.isEmpty)
        #expect(try database.query("SELECT value FROM property WHERE name = 'orphanedRowsLeft'") { $0.text(0) } == ["1"])
    }

    /// The stretches the log guessed Now Playing could not be read are dropped, and so are
    /// the plays macOS reported with no app, whose text is then left for the next launch to
    /// delete; every other record stays.
    @Test func theGuessedStretchesAndThePlaysOfNoAppAreDropped() throws {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "NowPlaying-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: location.chunksDirectory, withIntermediateDirectories: true)
        do {
            let database = try SQLiteDatabase(url: location.databaseURL)
            try Library.migrate(database, at: location, through: "logRunEnds", device: Self.mac)
            try database.run("INSERT INTO device (id, identifier, model) VALUES (9, 'THIS', 'Test1,1')")
            let log = ActivityRecorder.logIdentifier, imported = BiomeStream.nowPlaying.source, helper = NowPlayingSource.Method.helper.rawValue
            let rows: [(kind: String, identifier: String?, value: String, source: String)] = [
                ("unavailable", "nowPlaying", #"{"reason":"notAnswering"}"#, log),
                ("unavailable", "nowPlaying", #"{"reason":"turnedOff"}"#, log),
                ("unavailable", "screen", #"{"reason":"notAnswering"}"#, log),
                ("nowPlaying", nil, #"{"bundleID":""}"#, imported),
                ("nowPlaying", "1", #"{"bundleID":"com.apple.Music","title":"Harbour Lights"}"#, imported),
                ("nowPlaying", "2", #"{"bundleID":"com.apple.Music","title":"Tides"}"#, helper),
            ]
            for (index, row) in rows.enumerated() {
                try database.run(
                    "INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid) VALUES (?, 9, ?, ?, 0, ?, ?, ?, ?)",
                    row.kind, Double(index), Double(index + 1), row.identifier, row.value, row.source, UUID().uuidString
                )
            }
            try Library.migrate(database, at: location, through: "nowPlayingGuessesDropped", device: Self.mac)
        }
        let database = try SQLiteDatabase(url: location.databaseURL)
        #expect(try database.query("SELECT kind, value FROM span ORDER BY id") { "\($0.text(0)) \($0.text(1))" } == [
            #"unavailable {"reason":"turnedOff"}"#, #"unavailable {"reason":"notAnswering"}"#,
            #"nowPlaying {"bundleID":"com.apple.Music","title":"Harbour Lights"}"#, #"nowPlaying {"bundleID":"com.apple.Music","title":"Tides"}"#,
        ])
        #expect(try database.query("SELECT COUNT(*) FROM spanTime") { $0.integer(0) } == [4])
        #expect(try database.query("SELECT value FROM property WHERE name = 'orphanedRowsLeft'") { $0.text(0) } == ["1"])
    }
}

/// The helper ends when the app that started it ends, however the app ends.
@Suite(.timeLimit(.minutes(1))) struct NowPlayingHelperTests {
    @Test func theHelperEndsWhenItsParentIsKilled() async throws {
        let library = try #require(NowPlayingHelperProcess.library)
        // A shell stands for the app: it starts the system's perl, which loads the helper's
        // library and calls only its watch on the parent, so that nothing of the system's
        // media service is asked, and waits for it (a helper that fails ends the shell and
        // its output); then the shell is killed, as a crash ends the app.
        let script = """
            use DynaLoader;
            my $library = DynaLoader::dl_load_file($ARGV[0], 0) or die DynaLoader::dl_error();
            my $watch = DynaLoader::dl_find_symbol($library, "endWithParent") or die DynaLoader::dl_error();
            DynaLoader::dl_install_xsub("main::endWithParent", $watch);
            main::endWithParent();
            $| = 1;
            print "watching\\n";
            sleep 600;
            """
        let parent = Process()
        parent.executableURL = URL(filePath: "/bin/sh")
        parent.arguments = ["-c", "\(NowPlayingHelperProcess.program.path) -e \"$0\" \"$1\" & echo $!; wait", script, library.path]
        let output = Pipe()
        parent.standardOutput = output
        parent.standardError = FileHandle.nullDevice
        parent.standardInput = FileHandle.nullDevice
        try parent.run()
        defer { if parent.isRunning { parent.terminate() } }

        // The helper's process number, and its word that it watches, in either order.
        var helperID: pid_t?
        var isWatching = false
        for try await line in output.fileHandleForReading.bytes.lines {
            if let number = pid_t(line) { helperID = number }
            if line == "watching" { isWatching = true }
            if helperID != nil, isWatching { break }
        }
        let helper = try #require(helperID)
        #expect(isWatching)
        let ended = AsyncStream<Void> { continuation in
            let source = DispatchSource.makeProcessSource(identifier: helper, eventMask: .exit, queue: .global())
            source.setEventHandler { continuation.yield() }
            continuation.onTermination = { _ in source.cancel() }
            source.resume()
            // The helper may have ended before the watch began.
            if kill(helper, 0) != 0 { continuation.yield() }
        }
        #expect(kill(helper, 0) == 0)
        kill(parent.processIdentifier, SIGKILL)
        // The kernel says the helper ended; the suite's time limit fails a helper that lives on.
        var iterator = ended.makeAsyncIterator()
        _ = await iterator.next()
    }
}
