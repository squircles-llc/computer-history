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
        let knownPlayers: Set<String>
        let announced = Mutex(0)
        /// Whether each browser has a private window open; absent for any other app.
        let privateWindows = Mutex<[String: Bool?]>([:])

        init(knownPlayers: Set<String> = []) {
            self.knownPlayers = knownPlayers
        }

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
                knownPlayers: { self.knownPlayers },
                hasPrivateWindow: { bundleID in self.privateWindows.withLock { $0[bundleID] ?? false } }
            )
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

    @Test func whenNoWayAnswersWhileAnAppThatPlayedSoundsTheSourceSaysSo() async throws {
        let mac = FakeMac(knownPlayers: ["com.apple.Music"])
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        // The helper says nothing plays.
        try #require(mac.helper).onAnswer(NowPlayingAnswer())
        // Sound from an app that never played anything says nothing about the helper.
        mac.soundPlayers.withLock { $0 = ["com.example.game"] }
        for _ in 0..<NowPlayingSource.silenceLimit * 2 { _ = await source.read() }
        #expect(source.method == .helper)

        mac.soundPlayers.withLock { $0 = ["com.apple.Music"] }
        for _ in 0..<NowPlayingSource.silenceLimit { _ = await source.read() }
        #expect(source.method == .script)
        #expect(try #require(mac.helper).isStopped.withLock { $0 })
        for _ in 0..<NowPlayingSource.silenceLimit { _ = await source.read() }
        #expect(source.method == nil)
        let readings = await source.read()
        #expect(readings.map(\.kind) == [SpanRecord.unavailableKind])
        #expect(readings.map(\.identifier) == [NowPlayingSource.identifier])
        #expect(readings.first?.value == #"{"reason":"notAnswering"}"#)
    }

    /// What a browser plays while it has a private window open is left out, the source saying
    /// so; what it plays without one, and what another app plays, is recorded.
    @Test func whatABrowserPlaysWhileItHasAPrivateWindowIsLeftOut() async throws {
        let mac = FakeMac()
        let source = NowPlayingSource(methods: mac.methods)
        source.startListening { _ in }
        let helper = try #require(mac.helper)
        var video = NowPlayingAnswer(bundleID: "com.apple.WebKit.GPU", isPlaying: true, title: "A Video")
        video.parentBundleID = "com.apple.Safari"
        helper.onAnswer(video)
        #expect(await source.read().map(\.kind) == [SpanRecord.nowPlayingKind])

        mac.privateWindows.withLock { $0["com.apple.Safari"] = true }
        var readings = await source.read()
        #expect(readings.map(\.kind) == [SpanRecord.unavailableKind])
        #expect(readings.map(\.identifier) == [NowPlayingSource.identifier])
        #expect(readings.first?.value == #"{"bundleID":"com.apple.Safari","reason":"privateWindow"}"#)
        #expect(!(readings.first?.value.contains("A Video") ?? true))

        // What the browser plays stays left out until nothing plays, even once the private
        // window has closed and the item changed: it may be what that window played or plays.
        mac.privateWindows.withLock { $0["com.apple.Safari"] = false }
        readings = await source.read()
        #expect(readings.first?.value == #"{"bundleID":"com.apple.Safari","reason":"privateWindow"}"#)
        var other = NowPlayingAnswer(bundleID: "com.apple.WebKit.GPU", isPlaying: true, title: "Another Video")
        other.parentBundleID = "com.apple.Safari"
        helper.onAnswer(other)
        readings = await source.read()
        #expect(readings.first?.value == #"{"bundleID":"com.apple.Safari","reason":"privateWindow"}"#)
        #expect(!(readings.first?.value.contains("Another Video") ?? true))

        // Once nothing plays, a new play is judged again.
        helper.onAnswer(NowPlayingAnswer(bundleID: "com.apple.WebKit.GPU", isPlaying: false))
        #expect(await source.read().isEmpty)
        mac.privateWindows.withLock { $0["com.apple.Safari"] = .some(nil) }
        helper.onAnswer(other)
        readings = await source.read()
        #expect(readings.first?.value == #"{"bundleID":"com.apple.Safari","reason":"privateWindowUnknown"}"#)

        mac.privateWindows.withLock { $0["com.apple.Safari"] = false }
        helper.onAnswer(song("A Song"))
        #expect(await source.read().map(\.kind) == [SpanRecord.nowPlayingKind])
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
        #expect(try await library.search(SearchQuery(text: "moorings")).compactMap(\.frame?.id) == [1])
    }

    @Test func theAppsThisMacPlayedFromAreKnown() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "NowPlaying-\(UUID().uuidString)")))
        let device = try await library.deviceID(identifier: "TEST-DEVICE", model: "Test1,1")
        let other = try await library.deviceID(identifier: "OTHER-DEVICE", model: "Test1,1")
        for (deviceID, value) in [
            (device, NowPlayingValue(bundleID: "com.apple.WebKit.GPU", parentBundleID: "com.apple.Safari")),
            (device, NowPlayingValue(bundleID: "com.apple.Music")),
            (other, NowPlayingValue(bundleID: "com.example.player")),
        ] {
            try await library.insert(SpanRecord(
                kind: SpanRecord.nowPlayingKind, deviceID: deviceID, startDate: date(0), endDate: date(10), resolution: 0,
                identifier: nil, value: StateReading.encoded(value), source: "test"
            ))
        }
        #expect(try await library.playingApplications(onDevice: "TEST-DEVICE") == ["com.apple.WebKit.GPU", "com.apple.Safari", "com.apple.Music"])
    }
}
