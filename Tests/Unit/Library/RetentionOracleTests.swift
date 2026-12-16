import Foundation
import Testing
@testable import App

/// The oracle of the retention period: after the old recordings were deleted, every reader
/// answers and the disk holds what a library would that had only ever been given the records
/// from the boundary on. The boundary is the start of the earliest movie or sound that holds
/// the date, or the date when none does: a movie or a sound is never cut. Each test writes
/// generated records around the date as the recorders write them, runs the deletion, and
/// compares with `RetentionModel` or with the boundary it works out from its inputs.
@Suite(.temporaryFolder, .timeLimit(.minutes(3))) struct RetentionOracleTests {
    private typealias Oracle = RetentionOracle
    private let date = RetentionWorld.date

    // MARK: Movies and what their frames show

    @Test func moviesAndTheirFrames() async throws {
        let world = try await RetentionWorld()
        let oldWindow = try await world.recordWindow(titled: "oldtitle quillwort", from: -900, to: -1.5)
        let window = try await world.recordWindow(titled: "crosstitle saltbush", from: -1.5, to: 30)
        let before = try await world.recordMovie(id: 1, [
            .init(id: 1, seconds: -600, gray: 40, window: oldWindow, text: "oldscreen bitterroot"),
            .init(id: 2, seconds: -598, gray: 90, window: oldWindow, text: "samescreen arrowgrass"),
        ])
        let crossing = try await world.recordMovie(id: 2, [
            .init(id: 3, seconds: -2, gray: 40, window: oldWindow, text: "lastold pennywort"),
            .init(id: 4, seconds: -1, gray: 90, window: window, text: "nearlynew gromwell"),
            .init(id: 5, seconds: 0, gray: 140, window: window, text: "firstnew toadflax"),
            .init(id: 6, seconds: 1, gray: 190, window: window, text: "samescreen arrowgrass"),
        ])
        let after = try await world.recordMovie(id: 3, [.init(id: 7, seconds: 60, gray: 240, text: "newscreen sandwort")])
        // A movie of another moment that began before the boundary and ended after it.
        let acrossBoundary = try await world.recordMovie(id: 4, [
            .init(id: 8, seconds: -5, gray: 40, text: "beforeboundary hogweed"), .init(id: 9, seconds: -1.8, gray: 90, text: "afterboundary knotweed"),
        ])
        for seconds in [-10, -1.5, 0, 10] { try await world.library.addMarker(at: world.at(seconds)) }
        try await world.library.indexWords()
        for word in ["bitterroot", "pennywort", "gromwell", "toadflax", "arrowgrass", "quillwort", "saltbush", "sandwort"] {
            #expect(try await !world.found(word).isEmpty, "\(word)")
        }
        try world.location.setWordIndexAge(days: 8)
        try await world.library.purge(before: date).requireComplete()
        let library = world.library
        // The movie across the date begins two seconds before it.
        let boundary = world.at(-2)

        // A movie that ended before the boundary.
        Oracle.check("movie.before.frames", try await Oracle.all(library.frame(id: 1) == nil, library.frame(id: 2) == nil))
        Oracle.check("movie.before.file", !world.fileExists(before))
        Oracle.check("movie.before.text", try await world.found("bitterroot").isEmpty)

        // The movie with frames on both sides of the date stays whole.
        var shown: [Int?] = []
        for id: Int64 in [3, 4, 5, 6, 7] { shown.append(try await world.gray(ofFrame: id)) }
        Oracle.check(
            "movie.crossing.keptPictures", zip(shown, [40, 90, 140, 190, 240]).allSatisfy { shown, made in shown.map { abs($0 - made) < 25 } ?? false },
            "\(shown)"
        )
        Oracle.check("movie.crossing.keptText", try await Oracle.all(
            world.found("pennywort") == [world.at(-2)], world.found("gromwell") == [world.at(-1)], world.found("toadflax") == [world.at(0)]
        ))
        let frameCount = try await ChunkRecovery.measure(crossing).frameCount
        Oracle.check("movie.crossing.file", frameCount == 4, "the file holds \(frameCount) frames")
        Oracle.check("movie.after.file", world.fileExists(after) && world.fileExists(crossing))

        // A movie that began before the boundary and stays shows only its pictures from the
        // boundary on; its file stays as it is.
        Oracle.check("movie.acrossBoundary.oldFrame", try await Oracle.all(library.frame(id: 8) == nil, world.found("hogweed").isEmpty))
        Oracle.check("movie.acrossBoundary.keptPicture", try await world.gray(ofFrame: 9).map { abs($0 - 90) < 25 } ?? false)
        Oracle.check("movie.acrossBoundary.keptText", try await world.found("knotweed") == [world.at(-1.8)])
        Oracle.check("movie.acrossBoundary.file", world.fileExists(acrossBoundary))

        // The same text on a deleted frame and on a kept one.
        Oracle.check("movie.sameText.kept", try await library.content(forFrame: 6)?.reading.passages.map(\.text) == ["samescreen arrowgrass"])
        let sameText = try await world.found("arrowgrass")
        Oracle.check("movie.sameText.found", sameText == [world.at(1)], "\(sameText)")

        // The windows the frames were of. The window of the old frames went on across the
        // boundary, so it is kept from the boundary on.
        Oracle.check("window.old.kept", try await world.span(oldWindow).map { $0.startDate == boundary && $0.endDate == world.at(-1.5) } ?? false)
        Oracle.check("window.old.title", try await library.frame(id: 3)?.windowTitle == "oldtitle quillwort")
        Oracle.check("window.crossing.kept", try await world.span(window)?.endDate == world.at(30))
        Oracle.check("window.crossing.start", try await world.span(window).map { $0.startDate == world.at(-1.5) } ?? false)
        Oracle.check("window.crossing.title", try await library.frame(id: 5)?.windowTitle == "crosstitle saltbush")

        // Markers.
        let markers = try await library.markerDates(from: .distantPast, to: .distantFuture)
        Oracle.check("marker.old", !markers.contains(world.at(-10)))
        Oracle.check("marker.afterBoundary", markers.contains(world.at(-1.5)))
        Oracle.check("marker.atDate", markers.contains(date) && markers.contains(world.at(10)))

        // Where the recordings begin.
        Oracle.check("start.statistics", try await library.statistics().earliestDate == boundary)
        Oracle.check("start.firstRecorded", try await library.firstRecordedDate(onOrAfter: .distantPast).map { $0 >= boundary } ?? false)
        Oracle.check("start.hours", try await library.activeHours(from: world.at(-86_400), to: world.at(-3), timeZone: .gmt).isEmpty)
        Oracle.check("start.moment", try await library.moment(at: world.at(-3)).frame == nil)

        // The rows and the bytes, whatever the readers show.
        try await library.commit()
        Oracle.check("rows.frames", try world.rowCount("frame", where: "date < ?", at: boundary) == 0)
        Oracle.check("rows.markers", try world.rowCount("marker", where: "date < ?", at: boundary) == 0)
        Oracle.check("rows.windows", try world.rowCount("span", where: "startDate < ?", at: boundary) == 0)
        let stored = try await world.storedTexts()
        Oracle.check("stored.oldText", !stored.contains { $0.contains("bitterroot") })
        Oracle.check("wordIndex.oldText", try !world.location.wordIndexFilesHold("bitterroot"))
        try await library.close()
    }

    // MARK: Sound and speech

    @Test func soundAndSpeech() async throws {
        let world = try await RetentionWorld()
        let old = try await world.recordSound(.system, from: -700, for: 3)
        try await world.recordSpeech("oldsentence mudwort", from: -700, to: -698, in: old)
        let endsAtDate = try await world.recordSound(.microphone, from: -5, for: 5)
        let crossing = try await world.recordSound(.system, from: -2, for: 4)
        try await world.recordSpeech("crossbefore hornwort crossafter spearwort", from: -1.5, to: 1.5, in: crossing)
        let new = try await world.recordSound(.system, from: 10, for: 2)
        try await world.recordSpeech("newsentence glasswort", from: 10, to: 11, in: new)
        // No movie holds the date, so the boundary is the date, and the sound across it is cut there.
        try await world.recordMovie(id: 1, [.init(id: 1, seconds: -705, gray: 40), .init(id: 2, seconds: -695, gray: 40)])
        try await world.recordMovie(id: 2, [.init(id: 3, seconds: -8, gray: 40), .init(id: 6, seconds: -3, gray: 90)])
        try await world.recordMovie(id: 3, [.init(id: 4, seconds: 9, gray: 240), .init(id: 5, seconds: 13, gray: 240)])
        try await world.library.indexWords()
        for word in ["mudwort", "hornwort", "spearwort", "glasswort"] { #expect(try await !world.found(word).isEmpty, "\(word)") }
        try world.location.setWordIndexAge(days: 8)
        try await world.library.purge(before: date).requireComplete()
        let library = world.library
        func url(_ sound: SoundRecord) -> URL { world.location.soundURL(relativePath: sound.relativePath) }
        // The cut keeps the packets that hold the date, which begin a little before it.
        let kept = date.addingTimeInterval(-Library.soundKeptBeforeMoment - 0.001)

        Oracle.check("sound.before.gone", try await Oracle.all(world.sound(old.id) == nil, !world.fileExists(url(old))))
        Oracle.check("sound.before.speech", try await world.found("mudwort").isEmpty)
        // A sound that ended at the date holds nothing from the date on.
        Oracle.check("sound.endsAtDate.gone", try await Oracle.all(world.sound(endsAtDate.id) == nil, !world.fileExists(url(endsAtDate))))

        // A sound with samples on both sides of the date is cut at the date.
        let cut = try await library.sounds(from: .distantPast, to: .distantFuture).filter { $0.endDate == world.at(2) }
        Oracle.check("sound.crossing.cut", cut.count == 1 && cut[0].startDate >= kept && cut[0].startDate <= date, "\(cut.map(\.startDate))")
        Oracle.check("sound.crossing.oldFile", try await Oracle.all(world.sound(crossing.id) == nil, !world.fileExists(url(crossing))))
        let seconds = (try? await SoundFileReader.duration(of: url(cut[0]))) ?? 0
        Oracle.check("sound.crossing.file", seconds > 1.9 && seconds < 2.3, "the file holds \(seconds) s")
        // What was said in it goes with the sound and is transcribed again from the part kept.
        Oracle.check("speech.crossing.oldWords", try await world.found("hornwort").isEmpty)
        let speech = try await library.spans(from: .distantPast, to: .distantFuture, kinds: [SpanRecord.speechKind])
        Oracle.check("speech.start", speech.allSatisfy { $0.startDate >= date })
        Oracle.check("speech.played", try await library.playedSpeech(from: world.at(-86_400), to: kept).isEmpty)
        Oracle.check("movie.before.gone", try await Oracle.all(library.frame(id: 3) == nil, library.frame(id: 6) == nil))

        Oracle.check("sound.after.kept", try await Oracle.all(world.sound(new.id) != nil, world.fileExists(url(new))))
        let newSpeech = try await world.found("glasswort")
        Oracle.check("speech.after.kept", newSpeech == [world.at(10)], "\(newSpeech)")
        Oracle.check("start.statistics.sound", try await library.statistics().earliestDate.map { $0 >= kept } ?? false)

        try await library.commit()
        Oracle.check("rows.frames", try world.rowCount("frame", where: "date < ?") == 0)
        Oracle.check("rows.sounds", try world.rowCount("sound", where: "startDate < ?", at: kept) == 0)
        Oracle.check("rows.speech", try world.rowCount("span", where: "kind = 'speech' AND startDate < ?") == 0)
        let stored = try await world.storedTexts()
        Oracle.check("stored.oldSpeech", !stored.contains { $0.contains("mudwort") })
        Oracle.check("wordIndex.oldSpeech", try !world.location.wordIndexFilesHold("mudwort"))
        try await library.close()
    }

    // MARK: Typing, window text and states

    @Test func typingWindowTextAndStates() async throws {
        let world = try await RetentionWorld()
        try await world.recordTyping("oldtyped figwort", at: -500, for: 2)
        // Typing that began a second before the date and went on for three seconds.
        let run = RetentionModel.TimedText(name: "across", pieces: [(world.at(-1), "crossbefore milkwort"), (world.at(2), "crossafter ragwort")])
        try await world.recordTyping(run.pieces.map(\.text).joined(separator: " "), at: -1, for: 3)
        try await world.recordTyping("attyped lungwort", at: 0, for: 1)
        try await world.recordTyping("newtyped soapwort", at: 5, for: 1)
        let window = try await world.recordWindow(titled: "editor", from: -900, to: nil)
        let oldText = try await world.recordWindowContent("oldcontent bladderwort", from: -800, to: -700)
        _ = try await world.recordWindowContent("samecontent masterwort", from: -750, to: -740)
        let crossingText = try await world.recordWindowContent("crosscontent stitchwort", from: -100, to: 20)
        let newText = try await world.recordWindowContent("samecontent masterwort", from: 70, to: 80)
        let oldState = try await world.recordState(CameraStateSource.kind, from: -400, to: -300)
        let crossingState = try await world.recordState(CameraStateSource.kind, from: -50, to: 50)
        let openState = try await world.recordState(InputIdleSource.kind, from: -40, to: nil)
        let stateToDate = try await world.recordState(CameraStateSource.kind, from: -200, to: 0)
        // A picture of the window while each text was in it.
        try await world.recordMovie(id: 1, [.init(id: 1, seconds: -790, gray: 40, window: window), .init(id: 2, seconds: -745, gray: 90, window: window)])
        try await world.recordMovie(id: 2, [.init(id: 3, seconds: 10, gray: 140, window: window), .init(id: 4, seconds: 75, gray: 190, window: window)])
        try await world.library.indexWords()
        for word in ["bladderwort", "masterwort", "stitchwort"] { #expect(try await !world.found(word).isEmpty, "\(word)") }
        try world.location.setWordIndexAge(days: 8)
        try await world.library.purge(before: date).requireComplete()
        let library = world.library

        // No movie or sound holds the date, so the boundary is the date.
        let typed = try await world.typedTexts()
        Oracle.check("typing.old", !typed.contains { $0.contains("figwort") })
        let keys = world.model.split(run)
        Oracle.check("typing.crossing.oldKeys", !typed.contains { text in keys.deleted.contains { text.contains($0) } })
        Oracle.check("typing.crossing.keptKeys", typed.contains { text in keys.kept.allSatisfy { text.contains($0) } })
        let crossingRun = try await library.events(from: .distantPast, to: .distantFuture).first { $0.value.contains("ragwort") }
        Oracle.check("typing.crossing.start", crossingRun?.date == date)
        Oracle.check("typing.crossing.end", crossingRun.map { $0.value.contains("\"duration\":2") } ?? false, "\(crossingRun?.value ?? "")")
        Oracle.check("typing.atDate", typed.contains { $0.contains("lungwort") } && typed.contains { $0.contains("soapwort") })

        Oracle.check("windowText.old", try await Oracle.all(world.span(oldText) == nil, world.found("bladderwort").isEmpty))
        Oracle.check("windowText.crossing.kept", try await Oracle.all(world.span(crossingText)?.endDate == world.at(20), !world.found("stitchwort").isEmpty))
        Oracle.check("windowText.crossing.start", try await world.span(crossingText).map { $0.startDate >= date } ?? false)
        let crossingFound = try await world.found("stitchwort")
        Oracle.check("windowText.crossing.found", crossingFound.allSatisfy { $0 >= date }, "\(crossingFound)")
        // The same text in a deleted stretch and in a kept one.
        Oracle.check("windowText.same.kept", try await Oracle.all(world.span(newText) != nil, !world.found("masterwort").isEmpty))
        let sameFound = try await world.found("masterwort")
        Oracle.check("windowText.same.found", sameFound.allSatisfy { $0 >= date }, "\(sameFound)")

        Oracle.check("state.old", try await world.span(oldState) == nil)
        // A state that ended at the date did not hold at the date or after it.
        Oracle.check("state.endsAtDate", try await world.span(stateToDate) == nil)
        Oracle.check("state.crossing.kept", try await world.span(crossingState)?.endDate == world.at(50))
        Oracle.check("state.crossing.start", try await world.span(crossingState).map { $0.startDate >= date } ?? false)
        Oracle.check("state.open.kept", try await world.span(openState).map { $0.endDate == nil } ?? false)
        Oracle.check("state.open.start", try await world.span(openState).map { $0.startDate >= date } ?? false)
        Oracle.check("window.open.start", try await world.span(window).map { $0.startDate >= date } ?? false)
        Oracle.check("start.statistics.activity", try await library.statistics().earliestDate.map { $0 >= date } ?? true)

        try await library.commit()
        Oracle.check("rows.events", try world.rowCount("event", where: "date < ?") == 0)
        Oracle.check("rows.states", try world.rowCount("span", where: "startDate < ?") == 0)
        let stored = try await world.storedTexts()
        Oracle.check("stored.oldWindowText", !stored.contains { $0.contains("bladderwort") })
        Oracle.check("bytes.oldTyping", !world.databaseHolds("figwort"))
        Oracle.check("wordIndex.oldWindowText", try !world.location.wordIndexFilesHold("bladderwort"))
        try await library.close()
    }

    // MARK: Generated records

    /// Records drawn from a seed on each side of the date, at the date and a thousandth of a
    /// second from it, with the same words in many of them.
    @Test(arguments: [1, 2, 3, 5, 8, 13] as [UInt64]) func generatedRecordsOnEachSideOfTheDate(seed: UInt64) async throws {
        var generator = SeededGenerator(state: seed)
        let world = try await RetentionWorld()
        let model = world.model
        let words = ["agrimony", "bugloss", "cudweed", "dropwort", "eyebright", "fleabane"]
        func seconds() -> TimeInterval {
            switch Int.random(in: 0..<6, using: &generator) {
            case 0: -0.001
            case 1: 0
            case 2: 0.001
            case 3: Double(Int.random(in: -300...300, using: &generator))
            default: Double.random(in: 400...5000, using: &generator) * (Bool.random(using: &generator) ? 1 : -1)
            }
        }
        var typing: [RetentionModel.Point] = []
        var frames: [(id: Int64, point: RetentionModel.Point, file: URL)] = []
        var markers = Set<Date>()
        var states: [(id: Int64, stretch: RetentionModel.Stretch)] = [
            (try await world.recordState(CameraStateSource.kind, from: -7.5, to: 7.5), .init(name: "across", start: world.at(-7.5), end: world.at(7.5))),
        ]
        for step in 0..<80 {
            let seconds = seconds()
            let word = words.randomElement(using: &generator)!
            switch Int.random(in: 0..<4, using: &generator) {
            case 0:
                try await world.recordTyping("\(word) typed", at: seconds, for: 0)
                typing.append(.init(name: "\(word) typed", date: world.at(seconds)))
            case 1:
                markers.insert(world.at(seconds))
                try await world.library.addMarker(at: world.at(seconds))
            case 2:
                // A movie of one frame, so that no movie holds frames on both sides.
                guard !frames.contains(where: { $0.point.date == world.at(seconds) }) else { continue }
                let id = Int64(step + 1)
                let file = try await world.recordMovie(id: id, [.init(id: id, seconds: seconds, gray: 128, text: "\(word) screen")])
                frames.append((id, .init(name: word, date: world.at(seconds)), file))
            default:
                // Half a second off the whole seconds, so that none ends at the very date.
                let start = seconds.rounded() + 0.5
                let end = Bool.random(using: &generator) ? nil : start + Double(Int.random(in: 1...600, using: &generator))
                states.append((try await world.recordState(InputIdleSource.kind, from: start, to: end), .init(name: "\(step)", start: world.at(start), end: end.map(world.at))))
            }
        }
        try await world.library.indexWords()
        try await world.library.purge(before: date).requireComplete()
        let library = world.library

        let typed = try await library.events(from: .distantPast, to: .distantFuture).filter { $0.kind == InputEventRecorder.typedTextKind }
        // A stored time comes back within a millionth of a second of what was written.
        func thousandths(_ dates: some Sequence<Date>) -> [Int] { dates.map { Int(($0.timeIntervalSince(date) * 1000).rounded()) }.sorted() }
        Oracle.check("generated.typing", thousandths(typed.map(\.date)) == thousandths(typing.filter(model.keeps).map(\.date)), "seed \(seed)")
        let marked = try await library.markerDates(from: .distantPast, to: .distantFuture)
        Oracle.check("generated.markers", thousandths(marked) == thousandths(markers.filter(model.keeps)), "seed \(seed)")
        for frame in frames {
            let isShown = try await library.frame(id: frame.id) != nil
            Oracle.check("generated.frames", isShown == model.keeps(frame.point) && world.fileExists(frame.file) == model.keeps(frame.point), "seed \(seed), \(frame.point)")
        }
        for word in words {
            let found = Set(thousandths(try await world.found(word)))
            let kept = Set(thousandths(frames.filter { $0.point.name == word && model.keeps($0.point) }.map(\.point.date)))
            Oracle.check("generated.search", found.isSubset(of: kept) && found.isEmpty == kept.isEmpty, "seed \(seed), \(word): \(found.sorted()) of \(kept.sorted())")
        }
        var starts = true
        for state in states {
            let shown = try await world.span(state.id)
            let kept = model.kept(state.stretch)
            Oracle.check("generated.states", (shown != nil) == (kept != nil) && shown?.endDate == kept?.end, "seed \(seed), \(state.stretch)")
            if let shown, let kept, shown.startDate != kept.start { starts = false }
        }
        Oracle.check("generated.states.start", starts, "seed \(seed)")
        let earliest = model.earliest(points: typing + frames.map(\.point), stretches: states.map(\.stretch))
        Oracle.check("generated.start", try await library.statistics().earliestDate.map { $0 >= date } ?? (earliest == nil), "seed \(seed)")
        try await library.commit()
        Oracle.check("generated.rows", try world.rowCount("frame", where: "date < ?") + world.rowCount("event", where: "date < ?") + world.rowCount("marker", where: "date < ?") == 0, "seed \(seed)")
        try await library.close()
    }

    // MARK: What the system reports

    private let mac = DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1")
    private let phone = "11111111-AAAA-BBBB-CCCC-000000000001"

    private func importer(_ world: RetentionWorld, _ fixture: BiomeFixture, cutoff: Date?, now: Date) -> BiomeImporter {
        BiomeImporter(
            library: world.library, recorder: ReadyImportLog(), store: fixture.store, device: mac, isOn: { true }, cutoff: { cutoff }, now: { now }
        )
    }

    private func spans(_ world: RetentionWorld, _ kind: String) async throws -> [SpanRecord] {
        try await world.library.spans(from: .distantPast, to: .distantFuture, kinds: [kind])
    }

    private func events(_ world: RetentionWorld, _ kind: String) async throws -> [EventRecord] {
        try await world.library.events(from: .distantPast, to: .distantFuture).filter { $0.kind == kind }
    }

    @Test func reportsStoredBeforeTheDeletion() async throws {
        let world = try await RetentionWorld()
        let fixture = BiomeFixture(directory: world.location.directory.deletingLastPathComponent().appending(path: "Biome-\(UUID().uuidString)"))
        // A Focus that the system reported on before the date and not again; one it reported
        // off after the date; notifications on both sides and at the date.
        try fixture.write([
            BiomeFixture.focus("5A5A5A5A-0000-0000-0000-000000000001", starting: true, at: world.at(-100)),
        ], to: .focusMode)
        try fixture.write([
            BiomeFixture.notification(from: "com.example.old", at: world.at(-50)),
            BiomeFixture.notification(from: "com.example.at", at: world.at(0)),
            BiomeFixture.notification(from: "com.example.new", at: world.at(50)),
        ], to: .notificationUsage)
        // A call that two devices reported, begun before the date and ended after it.
        try fixture.write([BiomeFixture.interaction(type: "INStartCallIntent", contentHash: 7, duration: 60, at: world.at(-30))], to: .messageHistory)
        try fixture.write(
            [BiomeFixture.interaction(type: "INStartCallIntent", contentHash: 7, duration: 60, at: world.at(-30))], to: .messageHistory, device: phone
        )
        let first = importer(world, fixture, cutoff: nil, now: world.at(100))
        _ = await first.read()
        #expect(try await spans(world, SpanRecord.focusKind).count == 1)
        #expect(try await events(world, EventRecord.notificationKind).count == 3)

        try await world.library.purge(before: date).requireComplete()
        // The pass of the importer after the deletion reads the same store again.
        _ = await importer(world, fixture, cutoff: date, now: world.at(120)).read()

        // A state known only from a report before the date is unknown from the date on.
        let focus = try await spans(world, SpanRecord.focusKind)
        Oracle.check("report.focus.unknown", focus.isEmpty, "\(focus.map(\.startDate))")
        let notified = try await events(world, EventRecord.notificationKind)
        Oracle.check("report.event.old", !notified.contains { $0.date < date })
        Oracle.check("report.event.atDate", notified.contains { $0.date == date })
        Oracle.check("report.event.new", notified.contains { $0.date == world.at(50) })
        // A call reported before the date is unknown, as the Focus is.
        let calls = try await spans(world, SpanRecord.interactionKind)
        Oracle.check("report.call.unknown", calls.isEmpty, "\(calls.map(\.startDate))")
        try await world.library.commit()
        Oracle.check("rows.reports", try world.rowCount("span", where: "startDate < ?") == 0 && world.rowCount("event", where: "date < ?") == 0)
        try await world.library.close()
    }

    @Test func reportsThatArriveAfterTheDeletion() async throws {
        let world = try await RetentionWorld()
        let fixture = BiomeFixture(directory: world.location.directory.deletingLastPathComponent().appending(path: "Biome-\(UUID().uuidString)"))
        try await world.recordTyping("old", at: -500, for: 1)
        try await world.library.purge(before: date).requireComplete()
        try fixture.write([
            BiomeFixture.notification(from: "com.example.old", at: world.at(-50)),
            BiomeFixture.notification(from: "com.example.at", at: world.at(0)),
            BiomeFixture.notification(from: "com.example.new", at: world.at(50)),
        ], to: .notificationUsage)
        try fixture.write([
            BiomeFixture.focus("5A5A5A5A-0000-0000-0000-000000000001", starting: true, at: world.at(-100)),
            BiomeFixture.focus("5A5A5A5A-0000-0000-0000-000000000001", starting: false, at: world.at(40)),
            BiomeFixture.focus("5A5A5A5A-0000-0000-0000-000000000002", starting: true, at: world.at(70)),
        ], to: .focusMode)
        _ = await importer(world, fixture, cutoff: date, now: world.at(100)).read()
        let notified = try await events(world, EventRecord.notificationKind)
        Oracle.check("lateReport.event.old", !notified.contains { $0.date < date })
        Oracle.check("lateReport.event.atDate", notified.contains { $0.date == date })
        Oracle.check("lateReport.event.new", notified.contains { $0.date == world.at(50) })
        let focus = try await spans(world, SpanRecord.focusKind)
        Oracle.check("lateReport.focus.old", focus.allSatisfy { $0.startDate >= date }, "\(focus.map(\.startDate))")
        Oracle.check("lateReport.focus.new", focus.contains { $0.startDate == world.at(70) })
        try await world.library.close()
    }

    // MARK: Time zones and the clock

    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    /// The alert named a day in one time zone; the pass runs after travel.
    @Test(arguments: ["America/Los_Angeles", "Europe/London"]) @MainActor func aPassAfterTravelKeepsTheDayTheAlertNamed(zone: String) {
        let confirmed = date.addingTimeInterval(8 * 86_400 + 17 * 3600)
        let named = RetentionPeriod.oneWeek.cutoff(from: confirmed, calendar: calendar("America/New_York"))!
        // Two hours later the Mac is in another time zone and the pass runs.
        let later = RetentionPeriod.oneWeek.cutoff(from: confirmed.addingTimeInterval(7200), calendar: calendar(zone))!
        // Nothing the alert said is kept may go, and nothing it said goes may come to stay.
        Oracle.check(zone == "Europe/London" ? "travel.east" : "travel.west", later == named, "\(later.timeIntervalSince(named) / 3600) h")
    }

    /// The clock of the Mac was set back to before the date after the deletion.
    @Test func recordsDatedBeforeTheDateAfterTheDeletion() async throws {
        let world = try await RetentionWorld()
        try await world.recordTyping("old", at: -500, for: 1)
        try await world.library.purge(before: date).requireComplete()
        try await world.recordMovie(id: 1, [.init(id: 1, seconds: -100, gray: 40, text: "clockback woundwort")])
        try await world.recordTyping("clockback typed", at: -90, for: 1)
        Oracle.check("clockBack.frame", try await world.library.frame(id: 1) == nil)
        Oracle.check("clockBack.typing", try await world.typedTexts().isEmpty)
        // With the clock still wrong, the pass works out an earlier date. The date does not go back.
        try await world.library.purge(before: world.at(-86_400)).requireComplete()
        Oracle.check("clockBack.afterPass", try await world.library.frame(id: 1) == nil)
        try await world.library.close()
    }

    // MARK: A deletion that stops part of the way

    /// Only whole recordings on each side of the date, so that what is right does not
    /// depend on how a recording across the date is cut.
    private func wholeRecordings(_ world: RetentionWorld) async throws -> (old: [URL], new: [URL]) {
        let oldMovie = try await world.recordMovie(id: 1, [.init(id: 1, seconds: -600, gray: 40, text: "oldscreen bitterroot")])
        let newMovie = try await world.recordMovie(id: 2, [.init(id: 2, seconds: 60, gray: 240, text: "newscreen sandwort")])
        let oldSound = try await world.recordSound(.system, from: -700, for: 2)
        let newSound = try await world.recordSound(.system, from: 10, for: 2)
        try await world.recordTyping("oldtyped figwort", at: -500, for: 1)
        try await world.recordTyping("newtyped soapwort", at: 5, for: 1)
        try await world.library.addMarker(at: world.at(-10))
        try await world.library.addMarker(at: world.at(10))
        try await world.library.indexWords()
        try await world.library.commit()
        return ([oldMovie, world.location.soundURL(relativePath: oldSound.relativePath)], [newMovie, world.location.soundURL(relativePath: newSound.relativePath)])
    }

    /// Everything from the date on is there and can be read; `deleted` says whether what was
    /// before the date must be gone or must all still be there.
    private func checkWhole(_ name: String, _ world: RetentionWorld, files: (old: [URL], new: [URL]), deleted: Bool?, in snapshot: LibraryLocation? = nil) async throws {
        func moved(_ url: URL) -> URL {
            guard let snapshot else { return url }
            return URL(filePath: url.path.replacingOccurrences(of: files.new[0].path.components(separatedBy: "/Chunks/")[0], with: snapshot.directory.path))
        }
        let library = world.library
        Oracle.check("\(name).kept", try await Oracle.all(library.frame(id: 2) != nil, world.typedTexts().contains { $0.contains("soapwort") },
            library.markerDates(from: .distantPast, to: .distantFuture).contains(world.at(10)),
            !library.sounds(from: date, to: .distantFuture).isEmpty))
        Oracle.check("\(name).keptFiles", files.new.allSatisfy { world.fileExists(moved($0)) })
        Oracle.check("\(name).keptPicture", try await world.gray(ofFrame: 2).map { abs($0 - 240) < 25 } ?? false)
        let oldRows = try await library.frame(id: 1) != nil
        let oldTyping = try await world.typedTexts().contains { $0.contains("figwort") }
        let oldFiles = files.old.map { world.fileExists(moved($0)) }
        if let deleted {
            Oracle.check("\(name).old", deleted ? (!oldRows && !oldTyping) : (oldRows && oldTyping))
            Oracle.check("\(name).oldFiles", oldFiles.allSatisfy { $0 != deleted }, "\(oldFiles)")
        } else {
            // Either state is right, but not a part of each: rows without files can be
            // shown and not played; files without rows take space nothing gives back.
            Oracle.check("\(name).oldTogether", oldRows == oldTyping && (oldRows ? oldFiles.allSatisfy(\.self) : true))
        }
    }

    /// The change of the rows fails at each table in turn: nothing is deleted, and nothing kept is harmed.
    @Test(arguments: ["frame", "chunk", "sound", "soundFile", "event", "marker", "span"]) func aDeletionThatFailsAtATableDeletesNothing(table: String) async throws {
        let world = try await RetentionWorld()
        let files = try await wholeRecordings(world)
        if table == "span" { _ = try await world.recordState(CameraStateSource.kind, from: -400, to: -300) }
        try await world.library.commit()
        try world.raw.execute("CREATE TRIGGER stop BEFORE DELETE ON \(table) BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        let failure = await world.library.purge(before: date)
        #expect(failure.problem == .recordsNotDeleted && failure.deleted == .zero)
        try await checkWhole("stop.rows", world, files: files, deleted: false)
        // The app ends there and is opened again.
        let copy = try world.snapshot()
        let reopened = try await RetentionWorld(reopening: copy)
        try await checkWhole("stop.rows.reopened", reopened, files: files, deleted: false, in: copy)
        try reopened.raw.execute("DROP TRIGGER stop")
        try await reopened.library.purge(before: date).requireComplete()
        try await checkWhole("stop.rows.retried", reopened, files: files, deleted: true, in: copy)
        try await reopened.library.close()
        try await world.library.close()
    }

    /// The app ends after the rows are committed and before any file is removed.
    @Test func theAppEndsBetweenTheRowsAndTheFiles() async throws {
        let world = try await RetentionWorld()
        let files = try await wholeRecordings(world)
        // The step of the rows alone, as a deletion does it before it removes files.
        let turn = try await world.library.deleteRows(before: date, atMost: 1_000)
        #expect(!turn.hasMore && turn.deleted.frames > 0)
        let copy = try world.snapshot()
        let reopened = try await RetentionWorld(reopening: copy)
        Oracle.check("crash.beforeFiles.search", try await Oracle.all(reopened.found("bitterroot").isEmpty, !reopened.found("sandwort").isEmpty))
        try await reopened.library.purge(before: date).requireComplete()
        try await checkWhole("crash.beforeFiles.retried", reopened, files: files, deleted: true, in: copy)
        try await reopened.library.close()
        try await world.library.close()
    }

    /// The app ends after the files are removed and before the word index is brought up to date.
    @Test func theAppEndsBetweenTheFilesAndTheWordIndex() async throws {
        struct Stopped: Error {}
        let world = try await RetentionWorld(indexAfterDeletion: { _, _ in throw Stopped() })
        let files = try await wholeRecordings(world)
        let stopped = await world.library.purge(before: date)
        #expect(stopped.problem == .searchIndexNotUpdated)
        let copy = try world.snapshot()
        try copy.setWordIndexAge(days: 8)
        let reopened = try await RetentionWorld(reopening: copy)
        try await checkWhole("crash.beforeIndex", reopened, files: files, deleted: true, in: copy)
        Oracle.check("crash.beforeIndex.search", try await Oracle.all(reopened.found("bitterroot").isEmpty, !reopened.found("sandwort").isEmpty))
        // A launch takes the words out of the files in the background.
        try await wait(until: "the files are without the deleted words") { (try? !copy.wordIndexFilesHold("bitterroot")) == true }
        try await reopened.library.purge(before: date).requireComplete()
        Oracle.check("crash.beforeIndex.wordIndex.retried", try !copy.wordIndexFilesHold("bitterroot"))
        try await reopened.library.close()
        try await world.library.close()
    }

    /// The app ends while the files are being removed: one is gone, one is still listed.
    @Test func theAppEndsAmongTheFiles() async throws {
        let world = try await RetentionWorld()
        let files = try await wholeRecordings(world)
        // The list of files cannot be shortened, so every file is removed and still listed.
        try world.raw.execute("CREATE TRIGGER stop BEFORE DELETE ON fileToRemove BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        let stopped = await world.library.purge(before: date)
        #expect(stopped.problem == .filesNotRemoved)
        let copy = try world.snapshot()
        let reopened = try await RetentionWorld(reopening: copy)
        try reopened.raw.execute("DROP TRIGGER stop")
        // A new recording gets a name; a name still listed must not take the new file with it.
        let again = try await reopened.recordSound(.system, from: 20, for: 1)
        try await reopened.library.purge(before: date).requireComplete()
        try await checkWhole("crash.amongFiles", reopened, files: files, deleted: true, in: copy)
        Oracle.check("crash.amongFiles.newFile", reopened.fileExists(copy.soundURL(relativePath: again.relativePath)))
        try await reopened.library.close()
        try await world.library.close()
    }

    /// A second pass with the same date changes nothing.
    @Test func aSecondPassChangesNothing() async throws {
        let world = try await RetentionWorld()
        let files = try await wholeRecordings(world)
        try await world.library.purge(before: date).requireComplete()
        try await world.library.commit()
        let counts = { try ["frame", "event", "marker", "sound", "span", "entry"].map { try world.rowCount($0, where: "1 OR ? IS NULL") } }
        let before = try counts()
        let second = await world.library.purge(before: date)
        Oracle.check("again.nothing", second.isComplete && second.deleted == .zero)
        try await world.library.commit()
        Oracle.check("again.rows", try counts() == before)
        try await checkWhole("again", world, files: files, deleted: true)
        try await world.library.close()
    }
}
