import Foundation
import Synchronization
import Testing
@testable import App

/// One example, written out by hand, of each record that is kept from an agent, and of what
/// can go wrong around them.
@Suite(.temporaryFolder) struct PermittedRecordTests {
    private static let vault = "com.example.vault"
    private static let editor = "com.example.Editor"
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "PermittedRecordTests-\(UUID().uuidString)"))

    private func date(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    private func open(_ location: LibraryLocation? = nil) async throws -> (library: Library, device: Int64) {
        let library = try Library(location: location ?? self.location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        return (library, try await library.deviceID(identifier: "test-device", model: "Test"))
    }

    private func tools(_ library: Library, excluding excluded: Set<String> = [vault]) -> AgentTools {
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        return AgentTools(
            library: library, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()),
            exclusions: exclusions, scheme: "test-links"
        )
    }

    private func span(
        _ id: Int64, _ kind: String, _ first: Double, _ last: Double?, value: some Encodable, identifier: String? = nil, resolution: Double = 0, device: Int64
    ) -> SpanRecord {
        SpanRecord(
            id: id, kind: kind, deviceID: device, startDate: date(first), endDate: last.map(date), resolution: resolution, identifier: identifier,
            value: StateReading.encoded(value), source: "test"
        )
    }

    private func window(_ id: Int64, _ app: String, _ first: Double, _ last: Double?, isFront: Bool = true, device: Int64) -> SpanRecord {
        span(id, SpanRecord.windowKind, first, last, value: WindowValue(
            bundleID: app, applicationName: app, title: nil, url: nil, displayID: 1, frame: nil, isFront: isFront
        ), device: device)
    }

    private func movie(_ frames: [(id: Int64, seconds: Double, window: Int64?)], in library: Library) async throws {
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for (index, frame) in frames.enumerated() {
            try await library.insert(FrameRecord(id: frame.id, date: date(frame.seconds), chunkID: 1, chunkIndex: index, windowSpanID: frame.window))
        }
        try await library.sealChunk(id: 1, frameCount: frames.count, byteCount: 1)
    }

    private func identifiers(_ sql: String, in library: Library, hiding apps: Set<String> = [vault]) async throws -> [Int64] {
        try await Library.$hiddenApps.withValue(ExcludedApps(apps)) {
            try await library.read { library in try library.testDatabase().query(sql) { $0.integer(0) } }
        }
    }

    private func time(_ seconds: Double) -> JSONValue { .string(LibraryLink.format(date(seconds))) }

    private func text(_ answer: [String: JSONValue]) -> String { answer["content"]?.array?.first?["text"]?.string ?? "" }

    // MARK: Each record

    /// Each record has an even number when it may be given and an odd one when it may not.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func eachRecordOfAnExcludedAppIsHidden(reopened: Bool) async throws {
        var library = try await open().library
        let device = try await library.deviceID(identifier: "test-device", model: "Test")
        let interaction = { @Sendable (app: String, name: String) in
            InteractionValue(type: "INSendMessageIntent", bundleID: app, direction: "received", groupIdentifier: name, entities: [
                InteractionValue.Entity(role: "senderHandle", type: "PersonHandle", identifier: "\(name)@example.com", name: name, handleType: "email"),
            ])
        }
        let spans = [
            window(1, Self.vault, 10, 20, isFront: false, device: device),
            window(3, "maccatalyst.COM.example.Vault", 40, 50, isFront: false, device: device),
            window(2, Self.editor, 0, 100, device: device),
            // A helper plays for another app.
            span(5, SpanRecord.nowPlayingKind, 60, 70, value: NowPlayingValue(bundleID: "com.example.helper", parentBundleID: Self.vault, title: "a"), device: device),
            span(4, SpanRecord.nowPlayingKind, 60, 70, value: NowPlayingValue(bundleID: "com.example.helper", parentBundleID: Self.editor, title: "b"), device: device),
            // A process of the app works for another app. It is another app's use, and names the process.
            span(7, AudioStateSource.outputUseKind, 200, 210, value: ["bundleID": Self.editor], identifier: Self.vault, device: device),
            // A process that names no app but its own.
            span(9, AudioStateSource.inputUseKind, 220, 230, value: [String: String](), identifier: Self.vault, resolution: 5, device: device),
            span(6, AudioStateSource.inputUseKind, 220, 230, value: [String: String](), identifier: Self.editor, device: device),
            // The identifier of a Focus is not an app's.
            span(8, SpanRecord.focusKind, 220, 230, value: [String: String](), identifier: Self.vault, device: device),
            span(11, SpanRecord.appFocusKind, 220, 230, value: [String: String](), identifier: Self.vault, device: device),
            // What is there only because an app was excluded.
            span(13, SpanRecord.unavailableKind, 220, 230, value: ["reason": "excludedApp"], identifier: "microphone", device: device),
            span(15, SpanRecord.exclusionKind, 220, 230, value: [String: String](), identifier: "com.example.formerly", device: device),
            span(10, SpanRecord.unavailableKind, 240, 250, value: ["reason": "noInputDevice"], identifier: "microphone", device: device),
            span(17, SpanRecord.interactionKind, 300, 310, value: interaction(Self.vault, "Bo"), identifier: "c1", device: device),
            span(12, SpanRecord.interactionKind, 300, 310, value: interaction("com.example.phone", "Al"), identifier: "c2", device: device),
        ]
        for span in spans { _ = try await library.insert(span) }
        try await library.read { library in
            let database = try library.testDatabase()
            func speech(_ id: Int64, _ track: SoundTrack, _ first: Double, _ last: Double) throws {
                try database.run(
                    "INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid) VALUES (?, 'speech', ?, ?, ?, 0, ?, ?, 'test', ?)",
                    id, device, date(first), date(last), track.kind, #"{"reading":\#(id)}"#, UUID()
                )
            }
            // The excluded app used the microphone from 220 to 230, and each end can be off by 5.
            try speech(19, .microphone, 214, 216)
            try speech(14, .microphone, 213, 215)
            try speech(21, .mixed, 234, 236)
            try speech(16, .mixed, 235, 236)
            // A track of an app's own sound has nothing else in it.
            try speech(18, .application(Self.editor), 222, 224)
            for (id, kind, identifier, value) in [
                (1, InputEventRecorder.typedTextKind, nil, #"{"bundleID":"com.example.vault"}"#), (2, InputEventRecorder.typedTextKind, nil, "{}"),
                (3, InputEventRecorder.clickKind, nil, #"{"bundleID":"com.example.Editor","target":{"bundleID":"com.example.vault"}}"#),
                (5, ActivityController.applicationLaunchedKind, Self.vault, "{}"), (4, ActivityController.applicationLaunchedKind, Self.editor, "{}"),
                (7, SpanRecord.interactionKind, "e1", StateReading.encoded(interaction(Self.vault, "Bo"))),
                (6, SpanRecord.interactionKind, "e2", StateReading.encoded(interaction("com.example.phone", "Al"))),
            ] as [(Int64, String, String?, String)] {
                try database.run(
                    "INSERT INTO event (id, kind, deviceID, date, identifier, value, source) VALUES (?, ?, ?, ?, ?, ?, 'test')", id, kind, device, date(5), identifier, value
                )
            }
            try database.run("INSERT INTO soundFile (id, relativePath) VALUES (1, 'a')")
            for (id, track, app) in [(1, "application", Self.vault), (2, "application", Self.editor), (4, "microphone", nil)] as [(Int64, String, String?)] {
                try database.run("INSERT INTO sound (id, fileID, track, bundleID, startDate, endDate) VALUES (?, 1, ?, ?, ?, ?)", id, track, app, date(0), date(9))
            }
            try database.run("INSERT INTO importSegment (id, source, folder, name, deviceID, recordCount) VALUES (1, 'a', 'b', 'c', ?, 0)", device)
            // Also of spans that are hidden though they are of no excluded app: a process's use for
            // another app, what tells of an exclusion, and speech while an excluded app had the microphone.
            for (offset, span, event) in [(1, 17, nil), (2, 12, nil), (3, nil, 7), (4, nil, 6), (5, 7, nil), (6, 13, nil), (7, 19, nil)] as [(Int64, Int64?, Int64?)] {
                try database.run("INSERT INTO importOrigin (segmentID, offset, length, spanID, eventID) VALUES (1, ?, 1, ?, ?)", offset, span, event)
            }
        }
        // In the hidden window's time, of the hidden window itself, at its end, and later.
        try await movie([(1, 15, 2), (3, 25, 1), (2, 20, 2), (5, 49, 2), (4, 50, 2), (6, 5, nil)], in: library)
        if reopened {
            try await library.close()
            library = try await open().library
        }
        #expect(try await identifiers("SELECT id FROM span ORDER BY id", in: library) == [2, 4, 6, 8, 10, 12, 14, 16, 18])
        let withText = "SELECT span.id FROM span INDEXED BY span_reading WHERE json_extract(value, '$.reading') IS NOT NULL ORDER BY id"
        #expect(try await identifiers(withText, in: library) == [4, 14, 16, 18])
        #expect(try await identifiers(withText, in: library, hiding: []) == [4, 5, 14, 16, 18, 19, 21])
        #expect(try await identifiers("SELECT id FROM event ORDER BY id", in: library) == [2, 4, 6])
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library) == [2, 4, 6])
        #expect(try await identifiers("SELECT id FROM sound ORDER BY id", in: library) == [2, 4])
        #expect(try await identifiers("SELECT COUNT(*) FROM conversation WHERE identifier = 'Al'", in: library) == [1])
        #expect(try await identifiers("SELECT COUNT(*) FROM conversation", in: library) == [1])
        for table in ["interaction", "interactionParticipant", "importOrigin"] {
            #expect(try await identifiers("SELECT COALESCE(spanID, eventID) FROM \(table) ORDER BY 1", in: library) == [6, 12], "\(table)")
        }
        // Without an excluded app only what tells of an exclusion is hidden.
        #expect(try await identifiers("SELECT id FROM span WHERE id IN (13, 15) OR id < 4 ORDER BY id", in: library, hiding: []) == [1, 2, 3])
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library, hiding: []) == [1, 2, 3, 4, 5, 6])
        for table in ["span", "event", "frame", "sound", "conversation", "interaction", "interactionParticipant", "importOrigin"] {
            for apps in [[], [Self.vault]] as [Set<String>] {
                await #expect(throws: (any Error).self, "\(table)") { try await identifiers("SELECT COUNT(*) FROM main.\(table)", in: library, hiding: apps) }
                await #expect(throws: (any Error).self, "\(table)") { try await identifiers("DELETE FROM \(table) RETURNING 1", in: library, hiding: apps) }
            }
        }
        try await library.close()
    }

    /// The times of the excluded apps are read a part at a time, with the library let go
    /// between, and judge the rows as if read at once.
    @Test(.timeLimit(.minutes(1))) func theTimesOfExcludedAppsAreGatheredInParts() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.vault, 10, 20, isFront: false, device: device))
        _ = try await library.insert(window(2, Self.editor, 0, 100, device: device))
        _ = try await library.insert(window(3, Self.vault, 40, 50, isFront: false, device: device))
        // A process of the excluded app that names no other app, and one that works for another.
        _ = try await library.insert(span(4, AudioStateSource.inputUseKind, 60, 70, value: [String: String](), identifier: Self.vault, device: device))
        _ = try await library.insert(span(5, AudioStateSource.inputUseKind, 80, 90, value: ["bundleID": Self.editor], identifier: Self.vault, device: device))
        try await movie([(1, 15, 2), (2, 30, 2), (3, 45, 2), (4, 95, 2)], in: library)
        try await library.read { library in
            for (id, first) in [(6, 64.0), (7, 84.0)] {
                try library.testDatabase().run(
                    "INSERT INTO span (id, kind, deviceID, startDate, endDate, resolution, identifier, value, source, uuid) VALUES (?, 'speech', ?, ?, ?, 0, ?, '{}', 'test', ?)",
                    id, device, date(first), date(first + 2), SoundTrack.microphone.kind, UUID()
                )
            }
        }
        let parts = Atomic(0)
        try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.gatherPermittedTimes(partSize: 1, pause: { parts.add(1, ordering: .relaxed) })
        }
        #expect(parts.load(ordering: .relaxed) >= 5)
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library) == [2, 4])
        #expect(try await identifiers("SELECT id FROM span WHERE kind = 'speech' ORDER BY id", in: library) == [7])
        try await library.close()
    }

    /// The excluded app's times change between two parts of a gathering: its open window
    /// ends, or a window of it is recorded. Either is noted, and the times are gathered again.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aChangeBetweenTwoPartsOfAGatheringIsNoted(isAdded: Bool) async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.editor, 0, 1_000, device: device))
        _ = try await library.insert(window(2, Self.vault, 10, isAdded ? 20 : nil, isFront: false, device: device))
        _ = try await library.insert(window(3, Self.vault, 30, 40, isFront: false, device: device))
        try await movie([(1, 15, 1), (2, 35, 1), (3, 500, 1), (4, 650, 1)], in: library)
        let pauses = Atomic(0), written = Atomic(false)
        try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.gatherPermittedTimes(partSize: 1, pause: {
                // After the parts that read the app's windows, one a part, and the part that
                // found no more.
                guard pauses.add(1, ordering: .relaxed).newValue == 4, !written.exchange(true, ordering: .relaxed) else { return }
                try await Library.$hiddenApps.withValue(nil) {
                    if isAdded {
                        _ = try await library.insert(window(4, Self.vault, 600, 700, isFront: false, device: device))
                    } else {
                        try await library.read { try $0.testDatabase().run("UPDATE span SET endDate = ? WHERE id = 2", date(20)) }
                    }
                }
            })
        }
        let wasWritten = written.load(ordering: .relaxed)
        #expect(wasWritten)
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library) == (isAdded ? [3] : [3, 4]))
        try await library.close()
    }

    /// Calls for two lists, as around a change of the list, gather each for its own and keep
    /// both: neither undoes the other, and neither gathers again.
    @Test(.timeLimit(.minutes(1))) func twoListsGatherTheirTimesSideBySide() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.editor, 0, 1_000, device: device))
        for id in 2...5 { _ = try await library.insert(window(Int64(id), Self.vault, Double(id) * 10, Double(id) * 10 + 5, isFront: false, device: device)) }
        try await movie([(1, 22, 1), (2, 500, 1)], in: library)
        let other = ExcludedApps(["com.example.other"])
        let turns = Atomic(0)
        try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.gatherPermittedTimes(partSize: 1, pause: {
                turns.add(1, ordering: .relaxed)
                try await Library.$hiddenApps.withValue(other) { try await library.gatherPermittedTimes(partSize: 1, pause: {}) }
            })
        }
        // One part for the list's names, one for each window and one that ends the app, then the end.
        let turnCount = turns.load(ordering: .relaxed)
        #expect(turnCount == 6)
        let kept = try await library.read { library in
            let rows = try #require(Mirror(reflecting: library).descendant("permittedRows") as? PermittedRows)
            return try #require(Mirror(reflecting: rows).descendant("kept") as? [PermittedRows.Permission]).map(\.apps)
        }
        #expect(kept.count == 2 && kept.contains(other) && kept.contains(ExcludedApps([Self.vault])))
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library) == [2])
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library, hiding: ["com.example.other"]) == [1, 2])
        try await library.close()
    }

    /// No window meets a link to a site that no address holds or to a page never visited: the
    /// walk reads a bounded page of windows in each hold, for the user and for an agent.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aLinkThatNoWindowMeetsReadsABoundedPageInEachHold(isAgents: Bool) async throws {
        let (library, device) = try await open()
        for id in 1...3_000 as ClosedRange<Int64> {
            _ = try await library.insert(span(id, SpanRecord.windowKind, Double(id), Double(id) + 0.5, value: WindowValue(
                bundleID: "com.example.Browser", applicationName: "Browser", title: nil, url: "https://example.org/\(id)", displayID: 1, frame: nil, isFront: true
            ), device: device))
        }
        // Each window the walk reads is counted, by a function added to its range.
        let read = Atomic(0)
        let kept = try await library.read { library in
            let database = try library.testDatabase(), statement = database.statement
            try database.define(function: "countRead", argumentCount: 0) { call in
                read.add(1, ordering: .relaxed)
                call.answer(1)
            }
            database.statement = { sql in
                let counted = sql.replacingOccurrences(of: "AND (startDate, id) < (?3, ?4)", with: "AND (startDate, id) < (?3, ?4) AND countRead()")
                return try statement?(counted) ?? counted
            }
            return Kept(statement)
        }
        for link in [LibraryLink.site(host: "nowhere.example"), .page(address: "https://nowhere.example/")] {
            let holds = Mutex<[Int]>([])
            let date = try await Library.$hiddenApps.withValue(isAgents ? ExcludedApps([Self.vault]) : nil) {
                try await library.date(of: link) { holds.withLock { $0.append(read.exchange(0, ordering: .relaxed)) } }
            }
            #expect(date == nil)
            let counts = holds.withLock { $0 } + [read.exchange(0, ordering: .relaxed)]
            #expect(counts == [16, 32, 64, 128, 256, 512, 1_024, 968], "\(link)")
        }
        try await library.read { library in try library.testDatabase().statement = kept.value }
        try await library.close()
    }

    /// The rows of the library's permission, whose times stay after their last use for `inUse`.
    private func permittedRows(of library: Library, inUse: Duration? = nil) async throws {
        try await library.read { library in
            let rows = try #require(Mirror(reflecting: library).descendant("permittedRows") as? PermittedRows)
            if let inUse { rows.inUse = inUse }
        }
    }

    /// A record of an app makes only the lists that exclude it gathered again, and of the times
    /// kept, once none is in use, those of the list used longest ago make room.
    @Test(.timeLimit(.minutes(1))) func theTimesOfAListAreKeptByUseAndForgottenByItsOwnApps() async throws {
        let (library, device) = try await open()
        try await permittedRows(of: library, inUse: .zero)
        _ = try await library.insert(window(1, Self.editor, 0, 100, device: device))
        let other = "com.example.other", third = "com.example.third"
        func kept() async throws -> [ExcludedApps] {
            try await library.read { library in
                let rows = try #require(Mirror(reflecting: library).descendant("permittedRows") as? PermittedRows)
                return try #require(Mirror(reflecting: rows).descendant("kept") as? [PermittedRows.Permission]).map(\.apps)
            }
        }
        let count = "SELECT COUNT(*) FROM span"
        _ = try await identifiers(count, in: library, hiding: [Self.vault, other])
        _ = try await identifiers(count, in: library, hiding: [other])
        _ = try await library.insert(window(2, Self.vault, 10, 20, device: device))
        #expect(try await kept() == [ExcludedApps([other])])
        _ = try await identifiers(count, in: library, hiding: [Self.vault, other])
        _ = try await identifiers(count, in: library, hiding: [other])
        #expect(try await kept() == [ExcludedApps([Self.vault, other]), ExcludedApps([other])])
        _ = try await identifiers(count, in: library, hiding: [Self.vault, other])
        _ = try await identifiers(count, in: library, hiding: [third])
        #expect(try await kept() == [ExcludedApps([Self.vault, other]), ExcludedApps([third])])
        try await library.close()
    }

    /// Of three lists gathered at once, once none is in use, the one worked on longest ago
    /// makes room, and the one worked on last goes on where it was.
    @Test(.timeLimit(.minutes(1))) func theGatheringWorkedOnLastIsKeptAmongThree() async throws {
        let (library, device) = try await open()
        try await permittedRows(of: library, inUse: .zero)
        let other = "com.example.other", third = "com.example.third"
        var id = Int64(0)
        for app in [Self.vault, other, third] {
            for start in [10.0, 30] {
                id += 1
                _ = try await library.insert(window(id, app, start, start + 5, isFront: false, device: device))
            }
        }
        /// One part of the gathering for the list, and how many gatherings had begun after it.
        func part(_ apps: Set<String>) async throws -> Int {
            try await Library.$hiddenApps.withValue(ExcludedApps(apps)) {
                try await library.read { library in
                    let rows = try #require(Mirror(reflecting: library).descendant("permittedRows") as? PermittedRows)
                    _ = try rows.gatherPart(size: 1)
                    return rows.gatheringsBegun
                }
            }
        }
        _ = try await part([Self.vault])
        _ = try await part([other])
        _ = try await part([Self.vault])
        let begun = try await part([third])
        #expect(try await part([Self.vault]) == begun)
        #expect(try await part([other]) == begun + 1)
        try await library.close()
    }

    /// Three calls for three lists take turns at the library: each gathering goes on where it
    /// was, and each finishes and is kept.
    @Test(.timeLimit(.minutes(1))) func threeListsGatheredInTurnEachFinish() async throws {
        let (library, device) = try await open()
        let lists: [Set<String>] = [[Self.vault], ["com.example.other"], ["com.example.third"]]
        var id = Int64(0)
        for list in lists {
            for start in [10.0, 30, 50] {
                id += 1
                _ = try await library.insert(window(id, list.first!, start, start + 5, isFront: false, device: device))
            }
        }
        var finished: Set<Int> = []
        var turns = 0
        while finished.count < lists.count {
            turns += 1
            try #require(turns < 100)
            for (index, list) in lists.enumerated() where !finished.contains(index) {
                let isDone = try await Library.$hiddenApps.withValue(ExcludedApps(list)) {
                    try await library.read { library in
                        let rows = try #require(Mirror(reflecting: library).descendant("permittedRows") as? PermittedRows)
                        return try rows.gatherPart(size: 1)
                    }
                }
                if isDone { finished.insert(index) }
            }
        }
        let (begun, kept) = try await library.read { library in
            let rows = try #require(Mirror(reflecting: library).descendant("permittedRows") as? PermittedRows)
            return (rows.gatheringsBegun, try #require(Mirror(reflecting: rows).descendant("kept") as? [PermittedRows.Permission]).map(\.apps))
        }
        #expect(begun == 3)
        #expect(Set(kept.map(\.identifiers)) == Set(lists.map { ExcludedApps($0).identifiers }))
        try await library.close()
    }

    /// On a library with every migration, the statements that read an agent's rows in parts
    /// take the index they were written for, whatever other indexes the library has: the
    /// recorded processes by the index of sound uses, the spans of a site alone by their key,
    /// the walk to a link by the index of windows in front or of an app's windows.
    @Test(.timeLimit(.minutes(1))) func theStatementsReadInPartsTakeTheirIndexes() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.editor, 0, 100, device: device))
        _ = try await library.insert(span(2, AudioStateSource.inputUseKind, 10, 20, value: ["bundleID": Self.vault], identifier: Self.vault, device: device))
        let asked = Mutex<[String]>([])
        let kept = try await library.read { library in
            let database = try library.testDatabase(), statement = database.statement
            database.statement = { sql in
                let run = try statement?(sql) ?? sql
                asked.withLock { $0.append(run) }
                return run
            }
            return Kept(statement)
        }
        try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.gatherPermittedTimes()
            _ = try await library.permittedScope(in: WindowCondition(hosts: ["example.com"]), periods: nil, withPictures: false)
            _ = try await library.date(of: .site(host: "example.com"))
            _ = try await library.date(of: .app(bundleID: Self.editor))
        }
        try await library.read { library in try library.testDatabase().statement = kept.value }
        let statements = asked.withLock { $0 }
        func plan(of marker: String) async throws -> [String] {
            let sql = try #require(statements.first { $0.contains(marker) }, "\(marker)")
            return try await library.read { library in try library.testDatabase().query("EXPLAIN QUERY PLAN \(sql)") { $0.text(3) } }
        }
        let processes = try await plan(of: "WITH RECURSIVE recorded(identifier)")
        #expect(processes.filter { $0.contains("INDEX") }.count == 2 && processes.allSatisfy { !$0.contains("INDEX") || $0.contains("span_soundUse") }, "\(processes)")
        let sites = try await plan(of: "held.id > ?4 AND held.id <= ?5")
        #expect(sites.contains { $0.contains("USING INTEGER PRIMARY KEY (rowid>? AND rowid<?)") } && !sites.contains { $0.contains("(kind=?)") }, "\(sites)")
        let pages = statements.filter { $0.contains("(startDate, id) < (?3, ?4)") }
        #expect(pages.count == 2)
        for (page, index) in zip(pages, ["span_frontWindow", "span_windowApplication"]) {
            let steps = try await library.read { library in try library.testDatabase().query("EXPLAIN QUERY PLAN \(page)") { $0.text(3) } }
            #expect(steps.contains { $0.contains("INDEX \(index)") } && !steps.contains { $0.contains("(kind=?)") }, "\(steps)")
        }
        try await library.close()
    }

    /// The newest window of an app is too short for a link to name a moment in it: the link to
    /// the app goes to the visit before.
    @Test(.timeLimit(.minutes(1))) func aLinkToAnAppPassesOverAWindowTooShortToLinkTo() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.editor, 10, 20, device: device))
        _ = try await library.insert(window(2, Self.editor, 30.000_1, 30.000_4, device: device))
        let moment = try #require(try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.date(of: .app(bundleID: Self.editor))
        })
        #expect(moment > date(19) && moment < date(20))
        try await library.close()
    }

    /// Many later addresses hold the text of a site's host but are of another host: the link
    /// to the site goes to its own visit, a page of windows at a time with the library free
    /// between, each page read by one statement.
    @Test(.timeLimit(.minutes(1))) func aLinkToASitePassesOverManyAddressesOfAnotherHostInParts() async throws {
        let (library, device) = try await open()
        func page(_ id: Int64, _ address: String, _ first: Double) -> SpanRecord {
            span(id, SpanRecord.windowKind, first, first + 0.5, value: WindowValue(
                bundleID: "com.example.Browser", applicationName: "Browser", title: nil, url: address, displayID: 1, frame: nil, isFront: true
            ), device: device)
        }
        _ = try await library.insert(page(1, "https://apple.com/", 10))
        for id in 2...3_000 as ClosedRange<Int64> {
            _ = try await library.insert(page(id, "https://developer.apple.com/\(id)", 20 + Double(id)))
        }
        let statements = Atomic(0), pauses = Atomic(0), mostInAHold = Atomic(0)
        let kept = try await library.read { library in
            let database = try library.testDatabase(), statement = database.statement
            database.statement = { sql in
                if sql.contains("(startDate, id) < (?3, ?4)") { statements.add(1, ordering: .relaxed) }
                return try statement?(sql) ?? sql
            }
            return Kept(statement)
        }
        let moment = try #require(try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.date(of: .site(host: "apple.com")) {
                mostInAHold.max(statements.exchange(0, ordering: .relaxed), ordering: .relaxed)
                pauses.add(1, ordering: .relaxed)
                try await Library.pauseBetweenParts()
            }
        })
        try await library.read { library in try library.testDatabase().statement = kept.value }
        #expect(moment > date(10) && moment < date(10.5))
        // 16, 32, … 1,024 windows, then 1,024 more each time: eight pages for 3,000.
        let pauseCount = pauses.load(ordering: .relaxed), most = max(mostInAHold.load(ordering: .relaxed), statements.load(ordering: .relaxed))
        #expect(pauseCount == 7)
        #expect(most == 1)
        try await library.close()
    }

    /// Nothing from before the time of a deletion, and a minute after it, is given while an app is excluded.
    @Test(.timeLimit(.minutes(1))) func nothingVouchesForTheMinuteAfterADeletion() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(2, Self.editor, 0, 500, device: device))
        try await movie([(1, 99, 2), (2, 159, 2), (3, 160, 2)], in: library)
        try await library.purge(before: date(100)).requireComplete()
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library) == [3])
        // Also for an agent with no excluded app, which cannot tell whether any is.
        #expect(try await identifiers("SELECT id FROM frame ORDER BY id", in: library, hiding: []) == [3])
        #expect(try await library.read { library in try library.testDatabase().query("SELECT id FROM frame ORDER BY id") { $0.integer(0) } } == [1, 2, 3])
        try await library.close()
    }

    /// The log says that a microphone was not recorded, and why. An agent is not told when
    /// that was because of an excluded app.
    @Test(.timeLimit(.minutes(1)), arguments: [[], [vault]] as [Set<String>]) func noToolTellsWhenAMicrophoneWasLeftOut(excluded: Set<String>) async throws {
        let (library, device) = try await open()
        let status = span(1, SpanRecord.unavailableKind, 10, 20, value: ["reason": "excludedApp"], identifier: "microphone", device: device)
        _ = try await library.insert(status)
        _ = try await library.insert(span(2, SpanRecord.unavailableKind, 10, 20, value: ["reason": "noInputDevice"], identifier: "microphone", device: device))
        let tools = tools(library, excluding: excluded)
        for (tool, arguments) in [("timeline", ["from": time(0), "to": time(30)]), ("moment", ["link": time(15)])] as [(String, [String: JSONValue])] {
            let answer = text(await tools.call(tool, arguments: arguments))
            #expect(answer.contains("noInputDevice") && !answer.contains("excludedApp"), "\(tool)")
        }
        let link = JSONValue.string(LibraryLink.span(status.uuid).url(scheme: "test-links").absoluteString)
        #expect(await tools.call("moment", arguments: ["link": link])["isError"] == true)
        // The user is told.
        #expect(try await library.spans(from: date(0), to: date(30)).count == 2)
        try await library.close()
    }

    /// A call is an agent's also when no app is excluded.
    @Test(.timeLimit(.minutes(1)), arguments: [[], [vault]] as [Set<String>]) func eachCallReadsAsAnAgent(excluded: Set<String>) async throws {
        let (library, _) = try await open()
        let readers = Mutex<[ExcludedApps?]>([])
        let people = PeopleDirectory(library: library, contacts: .empty, mayReadContacts: {
            readers.withLock { $0.append(Library.hiddenApps) }
            return false
        })
        let exclusions = AgentExclusions()
        exclusions.set(excluded)
        let tools = AgentTools(
            library: library, people: people, semanticIndex: nil, pictureSearch: nil, reranker: nil,
            imageProvider: FrameImageProvider(location: library.location, clock: TestClock()), exclusions: exclusions, scheme: "test-links"
        )
        #expect(await tools.call("people", arguments: [:])["isError"] == false)
        let seen = readers.withLock { $0 }
        #expect(!seen.isEmpty && seen.allSatisfy { $0 == ExcludedApps(excluded) })
        try await library.close()
    }

    // MARK: Permission

    /// The apps are excluded, and the library cannot be read as their times are gathered.
    /// The next call does not go by the times of the apps before.
    @Test(.timeLimit(.minutes(1))) func timesThatCouldNotBeGatheredAreNotGoneBy() async throws {
        let (library, device) = try await open()
        // The times of lists no longer in use make room at once.
        try await permittedRows(of: library, inUse: .zero)
        _ = try await library.insert(window(1, Self.vault, 10, 20, isFront: false, device: device))
        _ = try await library.insert(window(2, Self.editor, 0, 100, device: device))
        try await movie([(1, 15, 2), (2, 30, 2)], in: library)
        let frames = "SELECT id FROM frame ORDER BY id"
        #expect(try await identifiers(frames, in: library, hiding: ["com.example.other"]) == [1, 2])
        struct Failure: Error {}
        for failing in ["deletedPeriod", "span_bundleID", "'audioInputInUse'"] {
            // Two other lists take the place of the times kept for this one.
            for other in [["com.example.other"], ["com.example.other", "com.example.third"]] as [Set<String>] {
                #expect(try await identifiers(frames, in: library, hiding: other) == [1, 2])
            }
            let statement = try await library.read { library in
                let database = try library.testDatabase(), statement = database.statement
                database.statement = { sql in
                    if Library.hiddenApps == nil, sql.contains(failing) { throw Failure() }
                    return try statement?(sql) ?? sql
                }
                return Kept(statement)
            }
            await #expect(throws: (any Error).self, "\(failing)") { try await identifiers(frames, in: library) }
            try await library.read { library in try library.testDatabase().statement = statement.value }
            #expect(try await identifiers(frames, in: library) == [2], "\(failing)")
        }
        try await library.close()
    }

    private struct Kept: @unchecked Sendable {
        let value: ((String) throws -> String)?
        init(_ value: ((String) throws -> String)?) { self.value = value }
    }

    /// The excluded app is named only as the one that a helper played for. No entry of the
    /// permitted text holds both words, so the entries that hold any of them are found, also by
    /// the first search.
    @Test(.timeLimit(.minutes(1))) func aHiddenEntryDoesNotDecideWhichWordsAreAskedFor() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(2, Self.editor, 0, 100, device: device))
        try await movie([(1, 5, 2)], in: library)
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "harbor")]), forFrame: 1)
        _ = try await library.insert(span(
            3, SpanRecord.nowPlayingKind, 10, 20, value: NowPlayingValue(bundleID: "com.example.helper", parentBundleID: Self.vault, title: "harbor lantern"),
            device: device
        ))
        let tools = tools(library)
        for _ in 0..<2 {
            let found = try await tools.search(["query": "harbor lantern"])
            #expect(found["results"]?.array?.compactMap { $0["time"]?.string } == [AgentTools.format(date(5))])
        }
        try await library.close()
    }

    /// The same words were said and played, and a hidden play held them before. Which result
    /// comes first does not depend on it, and the words weigh the same with it and without.
    @Test(.timeLimit(.minutes(1)), arguments: [nil, SearchQuery.allOfIt]) func aHiddenOccurrenceDoesNotChangeTheOrder(period: DateInterval?) async throws {
        var orders: [[Date]] = [], entries: [[Int64]] = []
        for withHidden in [false, true] {
            let place = LibraryLocation(directory: TemporaryFolder.current.appending(path: "Order-\(UUID().uuidString)"))
            let (library, device) = try await open(place)
            _ = try await library.insert(window(2, Self.editor, 0, 1_000, device: device))
            func play(_ app: String, _ title: String, at seconds: Double) async throws {
                _ = try await library.insert(span(0, SpanRecord.nowPlayingKind, seconds, seconds + 5, value: NowPlayingValue(bundleID: app, title: title), device: device))
            }
            try await movie([(1, 0, 2), (2, 99, 2), (3, 699, 2), (4, 899, 2)], in: library)
            if withHidden {
                try await play(Self.vault, "Harbor", at: 10)
                try await play(Self.vault, "Harbor ferry", at: 20)
            }
            let sound = try await library.beginSound(.application(Self.editor), at: start)
            try await library.endSound(id: sound.id, at: date(900), byteCount: 1)
            try await library.storeTestSpeech([HeardSpeech(startDate: date(100), endDate: date(102), text: "Harbor")], forSound: sound.id, deviceID: device)
            // Two texts that match equally well.
            try await play("com.example.music", "Harbor lantern", at: 500)
            try await play("com.example.music", "Harbor ferry", at: 600)
            try await play("com.example.music", "Harbor", at: 700)
            if !withHidden {
                // The words weigh the same.
                try await play("com.example.music", "Harbor", at: 700)
            }
            let found = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
                try await library.search(SearchQuery(text: "harbor", period: period))
            }
            orders.append(found.flatMap { [$0] + $0.others }.map(\.date))
            entries.append(found.compactMap(\.entryID))
            try await library.close()
        }
        #expect(orders[0] == orders[1] && orders[0].count >= 2, "\(orders) \(entries)")
        // The latest comes first.
        #expect(orders[1].first == date(700))
    }

    /// The search by meaning gives every entry, also those of no permitted row, and the search
    /// of pictures every picture. A picture is seen last behind the excluded app. Only what a
    /// permitted row showed is found, where it showed it.
    @Test(.timeLimit(.minutes(1))) func meaningAndPicturesFindOnlyWhatIsPermitted() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(2, Self.editor, 0, 100, device: device))
        _ = try await library.insert(window(1, Self.vault, 10, 20, isFront: false, device: device))
        _ = try await library.insert(window(3, Self.vault, 35, 45, isFront: false, device: device))
        try await movie([(1, 15, 2), (2, 30, 2), (3, 40, 2)], in: library)
        for (frame, text) in [(1, "osprey"), (2, "harbor")] as [(Int64, String)] {
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: frame)
        }
        try await library.read { library in
            let database = try library.testDatabase()
            for (picture, frames) in [(1, [1]), (2, [2, 3])] as [(Int64, [Int64])] {
                try database.run("INSERT INTO picture (id, hash) VALUES (?, ?)", picture, Data("\(picture)".utf8))
                for frame in frames { try database.run("INSERT INTO framePicture (frameID, pictureID, box) VALUES (?, ?, x'00')", frame, picture) }
            }
        }
        let entries = try await library.read { library in try library.testDatabase().query("SELECT id FROM entry") { $0.integer(0) } }
        #expect(entries.count == 2)
        let related: @concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [RelatedEntry] = { _, _ in
            entries.map { RelatedEntry(entryID: $0, score: 0.9) }
        }
        let pictures: @concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [PictureMatch] = { _, scope in
            let scope = try await scope()
            let seen = try await library.appearances(ofPictures: [1, 2], windows: scope?.windows ?? WindowCondition(), periods: scope?.periods, limit: 1)
            return [1, 2].compactMap { picture in
                seen[picture].flatMap { $0.isEmpty ? nil : PictureMatch(pictureID: picture, cosine: 1, probability: 1, appearances: $0) }
            }
        }
        func found(hiding apps: Set<String>?) async throws -> Set<Date> {
            let results = try await Library.$hiddenApps.withValue(apps.map { ExcludedApps($0) }) {
                try await library.search(SearchQuery(text: "dugong"), related: related, pictures: pictures)
            }
            return Set(results.flatMap { [$0] + $0.others }.map(\.date))
        }
        #expect(try await found(hiding: nil) == [date(15), date(30), date(40)])
        #expect(try await found(hiding: [Self.vault]) == [date(30)])
        try await library.close()
    }

    // MARK: Opening

    /// A library that is opened again is first read by an agent, with each tool.
    @Test(.timeLimit(.minutes(1)), arguments: ["search", "timeline", "moment", "passage", "apps", "people", "devices", "moment_image"])
    func theFirstReadOfALibraryCanBeAnAgents(tool: String) async throws {
        do {
            let (library, device) = try await open()
            _ = try await library.insert(window(1, Self.vault, 10, 20, isFront: false, device: device))
            _ = try await library.insert(window(2, Self.editor, 0, 100, device: device))
            try await movie([(1, 15, 2), (2, 30, 2)], in: library)
            for (frame, text) in [(1, "osprey"), (2, "harbor")] as [(Int64, String)] {
                try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: frame)
            }
            try await library.close()
        }
        func link(to text: String) -> [String: JSONValue] {
            ["link": .string(LibraryLink.passage(TextReading.Passage(part: .frontWindow, text: text).hash).url(scheme: "test-links").absoluteString)]
        }
        for excluded in [[], [Self.vault]] as [Set<String>] {
            let (library, _) = try await open()
            let tools = tools(library, excluding: excluded)
            let arguments: [String: JSONValue] = switch tool {
            case "search": ["query": "harbor"]
            case "timeline": ["from": time(0), "to": time(90)]
            case "moment": ["link": time(30)]
            case "passage", "moment_image": link(to: "harbor")
            default: [:]
            }
            let answer = await tools.call(tool == "passage" ? "moment" : tool, arguments: arguments)
            if tool == "moment_image" {
                // The movie of this library is not a file.
                #expect(text(answer) == "The picture could not be made.")
            } else {
                #expect(answer["isError"] == false, "\(text(answer))")
                #expect(["people", "devices"].contains(tool) || text(answer).contains(tool == "apps" || tool == "timeline" ? Self.editor : "harbor"))
            }
            let hidden = await tools.call("moment", arguments: link(to: "osprey"))
            #expect(hidden["isError"] == .bool(!excluded.isEmpty))
            try await library.close()
        }
    }

    // MARK: Changes during a call

    /// An answer is not sent once the library changed so that it may hold something that may
    /// not be given any more. What is only recorded refuses nothing.
    @Test(.timeLimit(.minutes(1))) func anAnswerIsRefusedWhenARecordIsDeletedOrHiddenMeanwhile() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.vault, 10, 20, isFront: false, device: device))
        _ = try await library.insert(window(2, Self.editor, 0, 1_000, device: device))
        _ = try await library.insert(span(3, SpanRecord.nowPlayingKind, 30, 40, value: NowPlayingValue(bundleID: "com.example.helper", title: "harbor"), device: device))
        try await movie((1...9).map { (Int64($0), Double($0) * 100, 2) }, in: library)
        let tools = tools(library)
        func isRefused(after change: () async throws -> Void) async throws -> Bool {
            let revision = tools.revision
            #expect(await tools.call("moment", arguments: ["link": time(500)])["isError"] == false)
            #expect(tools.ifCurrent(revision) { true } == true)
            try await change()
            return tools.ifCurrent(revision) { true } == nil
        }
        // Recorded: a window, its end, its text, a play, an event, a sentence.
        #expect(try await !isRefused {
            _ = try await library.insert(window(20, Self.editor, 1_000, nil, device: device))
            try await library.read { try $0.testDatabase().run("UPDATE span SET endDate = ? WHERE id = 20", date(1_100)) }
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "osprey")]), forFrame: 5)
            _ = try await library.insert(span(21, SpanRecord.nowPlayingKind, 1_000, 1_100, value: NowPlayingValue(bundleID: Self.vault, title: "a"), device: device))
            try await library.insert(EventRecord(
                kind: InputEventRecorder.typedTextKind, deviceID: device, date: date(1_000), identifier: nil, value: "{}", source: "test"
            ))
            let sound = try await library.beginSound(.microphone, at: date(1_000))
            try await library.endSound(id: sound.id, at: date(1_030), byteCount: 1)
            try await library.storeTestSpeech([HeardSpeech(startDate: date(1_002), endDate: date(1_004), text: "dugong")], forSound: sound.id, deviceID: device)
        })
        // The microphone is left out while the excluded app uses it, and taken again when it
        // stops: no row of that is given, and its end says nothing an answer holds.
        _ = try await library.insert(span(
            1_022, SpanRecord.unavailableKind, 1_000, nil, value: ["reason": SoundStateSource.excludedAppReason], identifier: "microphone", device: device
        ))
        #expect(try await !isRefused { try await library.read { try $0.testDatabase().run("UPDATE span SET endDate = ? WHERE id = 1022", date(1_050)) } })
        // A row that becomes one that tells of an exclusion is hidden from then on.
        _ = try await library.insert(span(1_023, SpanRecord.unavailableKind, 1_100, 1_200, value: ["reason": "noInputDevice"], identifier: "microphone", device: device))
        #expect(try await isRefused {
            let value = StateReading.encoded(["reason": SoundStateSource.excludedAppReason])
            try await library.read { try $0.testDatabase().run("UPDATE span SET value = ? WHERE id = 1023", value) }
        })
        // The excluded app's process, started from another app, uses the microphone for that
        // app, and stops: the use is the other app's, and hides nothing of the excluded one.
        #expect(try await !isRefused {
            _ = try await library.insert(span(
                1_024, AudioStateSource.inputUseKind, 1_000, nil, value: ["bundleID": "com.apple.Terminal"], identifier: Self.vault, device: device
            ))
            try await library.read { try $0.testDatabase().run("UPDATE span SET endDate = ? WHERE id = 1024", date(1_040)) }
        })
        // A later record tells that the excluded app had a window behind the picture.
        #expect(try await isRefused { _ = try await library.insert(window(30, Self.vault, 490, 510, isFront: false, device: device)) })
        // A record is found to be of the excluded app: each table that says so itself.
        let play = StateReading.encoded(NowPlayingValue(bundleID: "com.example.helper", parentBundleID: Self.vault, title: "harbor"))
        #expect(try await isRefused { try await library.read { try $0.testDatabase().run("UPDATE span SET value = ? WHERE id = 3", play) } })
        #expect(try await isRefused {
            try await library.read { try $0.testDatabase().run(#"UPDATE event SET value = '{"bundleID":"com.example.vault"}'"#) }
        })
        #expect(try await isRefused { try await library.read { try $0.testDatabase().run("UPDATE frame SET date = ? WHERE id = 9", date(15)) } })
        // The helper's own play goes with a deletion of its recordings.
        _ = try await library.insert(span(40, SpanRecord.nowPlayingKind, 50, 60, value: NowPlayingValue(bundleID: "com.example.helper", title: "tern"), device: device))
        let deletedSpans = Atomic(0)
        #expect(try await isRefused { deletedSpans.store(await library.deleteRecordings(ofApps: ["com.example.helper"]).deleted.spans, ordering: .relaxed) })
        let deletedSpanCount = deletedSpans.load(ordering: .relaxed)
        #expect(deletedSpanCount == 1)
        // A sentence is replaced by a longer one, which can now reach into the excluded app's
        // sound; a marker is deleted.
        #expect(try await isRefused {
            try await library.read { try $0.testDatabase().run("UPDATE span SET endDate = ? WHERE kind = ?", date(1_006), SpanRecord.speechKind) }
        })
        try await library.addMarker(at: date(600))
        #expect(try await isRefused { try await library.deleteMarker(at: date(600)) })
        // The movie stays, and the moment asked for is in the minute that nothing vouches for.
        #expect(try await isRefused { try await library.purge(before: date(470)).requireComplete() })
        try await library.close()
    }

    /// The same at the last moment, as the answer is written.
    @Test(.timeLimit(.minutes(1))) func anAnswerThatWaitsToBeSentIsRefusedAfterADeletion() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(2, Self.editor, 0, 1_000, device: device))
        try await movie([(1, 100, 2), (2, 900, 2)], in: library)
        let handler = AgentProtocol(tools: tools(library))
        for isDeleted in [false, true] {
            let message = AgentMessage(id: 1, method: "tools/call", params: ["name": "apps", "_meta": [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:],
            ]])
            let reply = try #require(await handler.reply(to: message, in: AgentSession(), revision: handler.tools.revision))
            if isDeleted { try await library.purge(before: date(90)).requireComplete() }
            var sent = Data()
            #expect(AgentConnection.write([reply], asBatch: false, using: handler, send: { part in
                sent.append(contentsOf: part)
                return .sent(part.count)
            }, wait: { true }))
            let answer = try JSONDecoder().decode(JSONValue.self, from: sent)
            #expect(answer["result"]?["isError"] == .bool(isDeleted))
            #expect((answer["result"]?["content"] == AgentTools.changedMeanwhile["content"]) == isDeleted)
        }
        try await library.close()
    }

    // MARK: Links and dates

    /// A link opens in the time it is made for, or there is none: a time shorter than a
    /// millisecond holds no moment that a link can name.
    @Test func aLinkOpensInsideItsTime() throws {
        let start = Date(timeIntervalSince1970: 1_000_030.000_1)
        #expect(Library.linkedMoment(from: start, through: start.addingTimeInterval(0.000_3)) == nil)
        let moment = try #require(Library.linkedMoment(from: start, through: start.addingTimeInterval(0.002)))
        #expect(moment >= start && moment <= start.addingTimeInterval(0.002))
        guard case .moment(let read) = LibraryLink(url: LibraryLink.moment(of: moment).url()) else { Issue.record(); return }
        #expect(read == moment)
    }

    /// The only picture of the visit is hidden. The link to the app keeps the time of the
    /// visit, and does not go to the picture of another app from before it.
    @Test(.timeLimit(.minutes(1))) func aLinkToAnAppKeepsTheTimeOfItsVisit() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, "com.example.Calendar", 10, 30, device: device))
        let value = WindowValue(
            bundleID: Self.editor, applicationName: "Editor", title: nil, url: "https://example.com/page", document: "/a/b.txt", displayID: 1, frame: nil, isFront: true
        )
        _ = try await library.insert(span(2, SpanRecord.windowKind, 30, 40, value: value, device: device))
        _ = try await library.insert(window(3, Self.vault, 30, 40, isFront: false, device: device))
        // Mail is in front from the moment the visit ends; then Notes, of which no picture was taken.
        _ = try await library.insert(window(4, "com.example.Mail", 40, 50, device: device))
        _ = try await library.insert(window(5, "com.example.Notes", 50, 60, device: device))
        try await movie([(1, 11, 1), (2, 33, 2)], in: library)
        let tools = tools(library)
        for link in [LibraryLink.app(bundleID: Self.editor), .site(host: "example.com"), .page(address: "https://example.com/page"), .file(path: "/a/b.txt")] {
            let date = try #require(try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) { try await library.date(of: link) })
            #expect(date > self.date(39) && date < self.date(40), "\(link)")
            let moment = try await tools.moment(["link": .string(link.url(scheme: "test-links").absoluteString)])
            #expect(moment["screen"]?.string == "No screen was recorded at or near this moment.", "\(link)")
            #expect(moment["windows"]?.array?.compactMap { $0["bundleID"]?.string } == [Self.editor], "\(link)")
            // The link the answer gives, written and read again, opens in the visit too.
            let followed = try await tools.moment(["link": try #require(moment["moment"])])
            #expect(followed["windows"]?.array?.compactMap { $0["bundleID"]?.string } == [Self.editor], "\(link)")
            #expect(followed["time"] == moment["time"], "\(link)")
        }
        // The user's own link goes to the picture before the visit, as it always did.
        #expect(try await library.date(of: .app(bundleID: "com.example.Notes")) == date(33))
        let notes = try #require(try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) { try await library.date(of: .app(bundleID: "com.example.Notes")) })
        #expect(notes > date(59) && notes < date(60))
        try await library.close()
    }

    /// The windows of a period, newest first, are found from its end. They are the same as
    /// when every window is looked at, also when frames were stored out of order.
    @Test(.timeLimit(.minutes(1))) func theWindowsOfAPeriodAreFoundFromItsEnd() async throws {
        let (library, device) = try await open()
        for id in 0..<40 as Range<Int64> {
            _ = try await library.insert(window(id + 1, id % 5 == 4 ? Self.vault : Self.editor, Double(id) * 10, Double(id) * 10 + 10, device: device))
        }
        _ = try await library.insert(window(100, Self.vault, 151, 238, isFront: false, device: device))
        let seconds = (0..<400).map { Double(($0 * 7) % 400) }
        try await movie(seconds.enumerated().map { (Int64($0.offset + 1), $0.element, Int64($0.element / 10) % 11 + Int64($0.element / 10) / 2 + 1) }, in: library)
        for (first, last) in [(0.0, 400.0), (100, 300), (160, 200), (390, 395), (500, 600)] {
            let period = DateInterval(start: date(first), end: date(last))
            let all = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
                try await library.latestFrameOfEachWindow(in: period, limit: 1_000, partSize: 1_000)
            }
            // Each window's last stored permitted picture, worked out here.
            var expected: [Int64: (id: Int64, seconds: Double)] = [:]
            for (index, second) in seconds.enumerated() where second >= first && second <= last {
                let window = Int64(second / 10) % 11 + Int64(second / 10) / 2 + 1
                let isHidden = (window - 1) % 5 == 4 || Int(second / 10) % 5 == 4 || (second >= 151 && second < 238)
                if !isHidden { expected[window] = (Int64(index + 1), second) }
            }
            #expect(all.map(\.frame.id) == expected.values.sorted { $0.seconds > $1.seconds }.map(\.id))
            for (limit, partSize) in [(1, 1), (1, 7), (3, 7), (5, 50), (1_000, 7)] {
                let found = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
                    try await library.latestFrameOfEachWindow(in: period, limit: limit, partSize: partSize, pause: {})
                }
                #expect(found.map(\.frame.id) == all.prefix(limit).map(\.frame.id), "\(period) \(limit) \(partSize)")
            }
        }
        // The first window found has a picture that was stored last and is from long before.
        let other = try await open(LibraryLocation(directory: TemporaryFolder.current.appending(path: "Order-\(UUID().uuidString)")))
        for id in [1, 2] as [Int64] { _ = try await other.library.insert(window(id, Self.editor, 0, 100, device: other.device)) }
        try await movie([(1, 100, 1), (2, 90, 2), (3, 50, 1)], in: other.library)
        let first = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await other.library.latestFrameOfEachWindow(in: DateInterval(start: date(0), end: date(100)), limit: 1, partSize: 1, pause: {})
        }
        #expect(first.map(\.frame.id) == [2])
        try await other.library.close()
        // The newest is found without reading what is older.
        let pauses = Atomic(0)
        _ = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.latestFrameOfEachWindow(in: DateInterval(start: date(0), end: date(400)), limit: 1, partSize: 40) { pauses.add(1, ordering: .relaxed) }
        }
        #expect(pauses.load(ordering: .relaxed) <= 2)
        try await library.close()
    }

    /// The timeline is read in parts. Nothing is missing or twice at their edges, however
    /// long a time holds nothing.
    @Test(.timeLimit(.minutes(1))) func theTimelineIsTheSameInParts() async throws {
        let (library, device) = try await open()
        // Six hours is the length of a part.
        let seconds = [0.0, 100, 21_599, 21_600, 21_601, 43_200, 50_000, 4_000_000, 4_000_001, 4_021_600]
        for (index, second) in seconds.enumerated() {
            _ = try await library.insert(window(Int64(index + 1), Self.editor, second, second + 30_000, device: device))
            try await library.insert(EventRecord(
                kind: InputEventRecorder.typedTextKind, deviceID: device, date: date(second), identifier: nil, value: #"{"text":"\#(index)"}"#, source: "test"
            ))
        }
        let tools = tools(library)
        for (first, wanted) in [(0.0, seconds), (50, seconds), (21_600, seconds), (60_000, [43_200, 50_000, 4_000_000, 4_000_001, 4_021_600])] as [(Double, [Double])] {
            for limit in [1, 4, 100] {
                let answer = try await tools.timeline([
                    "from": time(first), "to": time(4_021_600), "include": ["windows", "events"], "limit": .number(Double(limit)),
                ])
                let windows = wanted.map { (seconds: $0, isEvent: false) }, events = seconds.filter { $0 >= first }.map { (seconds: $0, isEvent: true) }
                let all = (windows + events).sorted { ($0.seconds, $0.isEvent ? 1 : 0) < ($1.seconds, $1.isEvent ? 1 : 0) }
                let items = try #require(answer["items"]?.array)
                #expect(items.map { $0["start"]?.string ?? $0["time"]?.string } == all.prefix(limit).map { AgentTools.format(date($0.seconds)) }, "\(first) \(limit)")
                #expect((answer["truncated"] != nil) == (all.count > limit))
            }
        }
        try await library.close()
    }

    /// Where nothing is hidden, an agent's search looks through what the user's does, in one
    /// stretch of time, in as many as a person was talked to, and in apps and sites.
    @Test(.timeLimit(.minutes(1))) func anAgentsScopeIsTheUsersWhereNothingIsHidden() async throws {
        let (library, device) = try await open()
        for id in 0..<120 as Range<Int64> {
            let app = "com.example.app\(id % 3)", first = Double(id) * 10
            let value = WindowValue(
                bundleID: app, applicationName: app, title: "title \(id % 50)", url: "https://site\(id % 4).test/", displayID: 1, frame: nil, isFront: true
            )
            // Some are held for long, behind the next ones.
            _ = try await library.insert(span(id + 1, SpanRecord.windowKind, first, first + (id % 7 == 0 ? 200 : 10), value: value, device: device))
        }
        var frames: [(id: Int64, seconds: Double, window: Int64?)] = []
        for index in 0..<600 as Range<Int64> { frames.append((index + 1, Double(index) * 2 + 0.5, index / 5 + 1)) }
        try await movie(frames, in: library)
        for frame in stride(from: Int64(1), through: 600, by: 3) {
            let reading = TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "text \(frame % 90)")])
            try await library.setReading(reading, forFrame: frame)
        }
        try await library.read { library in
            let database = try library.testDatabase()
            for picture in 1...40 {
                try database.run("INSERT INTO picture (id, hash) VALUES (?, ?)", Int64(picture), Data("\(picture)".utf8))
                for frame in [picture, picture * 14] {
                    try database.run("INSERT INTO framePicture (frameID, pictureID, box) VALUES (?, ?, x'00')", Int64(frame), Int64(picture))
                }
            }
        }
        let many = (0..<80).map { (index: Int) in DateInterval(start: date(Double(index) * 14 + 3), duration: Double(index % 5)) }
        var inApp = SearchQuery(text: "text"), atSite = inApp
        inApp.bundleIDs = ["com.example.app1"]
        atSite.hosts = ["site2.test"]
        for periods in [nil, [], [DateInterval(start: date(95), end: date(300))], many] as [[DateInterval]?] {
            for query in [SearchQuery(text: "text"), inApp, atSite] where !query.windows.isEmpty || periods != nil {
                let users = try #require(try await library.scope(of: query, periods: periods, withPictures: true))
                for partSize in [1, 80, 8_000] {
                    let agents = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
                        try await library.permittedScope(in: query.windows, periods: periods, withPictures: true, partSize: partSize, pause: {})
                    }
                    let about = Comment(rawValue: "\(query) \(periods?.count ?? -1) \(partSize)")
                    #expect(agents.readings.identifiers == users.readings.identifiers, about)
                    #expect(agents.entries.identifiers == users.entries.identifiers, about)
                    #expect(agents.pictures?.identifiers == users.pictures?.identifiers, about)
                    #expect(users.readings.identifiers.isEmpty == (periods?.isEmpty == true), about)
                }
            }
        }
        try await library.close()
    }

    /// Words, a person, an app and a period in one question of an agent's.
    @Test(.timeLimit(.minutes(1))) func anAgentSearchesTheTimeWithAPerson() async throws {
        let (library, device) = try await open()
        let phone = "com.example.phone"
        for (id, first) in [(1, 100), (2, 4_100), (3, 8_100)] as [(Int64, Double)] {
            let call = InteractionValue(type: "INStartCallIntent", bundleID: phone, direction: "received", entities: [
                InteractionValue.Entity(role: "contactHandles", type: "PersonHandle", identifier: "ana@example.com", name: "Ana", handleType: "email"),
            ])
            _ = try await library.insert(span(id, SpanRecord.interactionKind, first, first + 100, value: call, identifier: "call \(id)", device: device))
        }
        let seconds = [50.0, 150, 2_000, 4_150, 8_150]
        for (index, second) in seconds.enumerated() {
            _ = try await library.insert(window(Int64(index) + 10, phone, second - 5, second + 5, device: device))
        }
        _ = try await library.insert(window(20, Self.vault, 4_140, 4_160, isFront: false, device: device))
        try await movie(seconds.enumerated().map { (Int64($0.offset + 1), $0.element, Int64($0.offset + 10)) }, in: library)
        for frame in 1...5 as ClosedRange<Int64> {
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "harbor \(frame)")]), forFrame: frame)
        }
        func found(hiding excluded: Set<String>, _ more: [String: JSONValue]) async throws -> Set<String> {
            let arguments = (["query": "harbor", "people": ["ana@example.com"]] as [String: JSONValue]).merging(more) { $1 }
            let answer = try await tools(library, excluding: excluded).search(arguments)
            return Set(answer["results"]?.array?.compactMap { $0["time"]?.string } ?? [])
        }
        func times(_ seconds: [Double]) -> Set<String> { Set(seconds.map { AgentTools.format(date($0)) }) }
        let asked: [[String: JSONValue]] = [[:], ["apps": [.string(phone)]], ["from": time(0), "to": time(5_000)], ["apps": [.string(phone)], "from": time(0), "to": time(5_000)]]
        for more in asked {
            let last = more["to"] == nil ? [8_150.0] : []
            #expect(try await found(hiding: [], more) == times([150, 4_150] + last), "\(more)")
            #expect(try await found(hiding: [Self.vault], more) == times([150] + last), "\(more)")
        }
        try await library.close()
    }

    // MARK: Beside the user

    /// The user's filter for a period is still there after an agent searched the same period.
    @Test(.timeLimit(.minutes(1)), arguments: [[], [vault]] as [Set<String>]) func anAgentLeavesTheUsersFilter(excluded: Set<String>) async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(2, Self.editor, 0, 100, device: device))
        try await movie([(1, 5, 2), (2, 50, 2)], in: library)
        for frame in [1, 2] as [Int64] {
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "harbor")]), forFrame: frame)
        }
        let query = SearchQuery(text: "harbor", period: DateInterval(start: date(0), end: date(20)))
        _ = try await library.search(query)
        func isKept() async throws -> Bool {
            try await library.read { library in
                let filter = try #require(Mirror(reflecting: library).children.first { $0.label == "periodFilter" }).value
                return Mirror(reflecting: filter).children.count == 1
            }
        }
        #expect(try await isKept())
        let found = try await tools(library, excluding: excluded).search(["query": "harbor", "from": time(0), "to": time(20)])
        #expect(found["results"]?.array?.count == 1)
        #expect(try await isKept())
        try await library.close()
    }

    // MARK: Answers and orders that hidden rows do not change

    /// A request that excludes nothing reads between the reading of a newer request that
    /// excludes the app and the record of its window. The newer answer is refused.
    @Test(.timeLimit(.minutes(1))) func anOlderRequestDoesNotTurnOffTheCheckOfANewerOne() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(2, Self.editor, 0, 1_000, device: device))
        try await movie((1...9).map { (Int64($0), Double($0) * 100, 2) }, in: library)
        let older = tools(library, excluding: []), newer = tools(library)
        let revision = newer.revision
        #expect(await newer.call("moment", arguments: ["link": time(500)])["isError"] == false)
        #expect(await older.call("timeline", arguments: ["from": time(0), "to": time(1_000)])["isError"] == false)
        #expect(newer.ifCurrent(revision) { true } == true)
        _ = try await library.insert(window(30, Self.vault, 490, 510, isFront: false, device: device))
        #expect(newer.ifCurrent(revision) { true } == nil)
        try await library.close()
    }

    /// The excluded app's movie of the active display holds no picture that may be given. The
    /// title played is found at the permitted picture of the other display, as without it.
    @Test(.timeLimit(.minutes(1))) func anExcludedMovieDoesNotHideAPermittedPicture() async throws {
        for withExcludedMovie in [false, true] {
            let (library, device) = try await open(LibraryLocation(directory: TemporaryFolder.current.appending(path: "Displays-\(UUID().uuidString)")))
            _ = try await library.insert(window(1, Self.editor, 0, 1_000, device: device))
            _ = try await library.insert(span(2, SpanRecord.nowPlayingKind, 100, 120, value: NowPlayingValue(bundleID: "com.example.music", title: "harbor"), device: device))
            try await library.insert(ChunkRecord(id: 2, relativePath: "2.mov", displayID: 2, width: 10, height: 10, startDate: date(100)))
            try await library.insert(FrameRecord(id: 1, date: date(105), chunkID: 2, chunkIndex: 0, windowSpanID: 1))
            try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
            if withExcludedMovie {
                _ = try await library.insert(window(3, Self.vault, 0, 50, isFront: false, device: device))
                try await library.insert(ChunkRecord(id: 3, relativePath: "3.mov", displayID: 1, width: 10, height: 10, startDate: date(0)))
                try await library.insert(FrameRecord(id: 2, date: date(10), chunkID: 3, chunkIndex: 0, windowSpanID: 3))
                try await library.sealChunk(id: 3, frameCount: 1, byteCount: 1)
            }
            let query = SearchQuery(text: "harbor", period: DateInterval(start: date(102), end: date(119)))
            #expect(try await library.search(query, hiding: [Self.vault]).map(\.date) == [date(105)], "\(withExcludedMovie)")
            try await library.close()
        }
    }

    /// Two sentences match as well and were said in the same millisecond. A hidden sentence
    /// said one of them before. Which comes first does not depend on it.
    @Test(.timeLimit(.minutes(1))) func equalMatchesAtTheSameTimeAreOrderedByTheirOwnRows() async throws {
        var first: [String] = []
        for withHidden in [false, true] {
            let (library, device) = try await open(LibraryLocation(directory: TemporaryFolder.current.appending(path: "Ties-\(UUID().uuidString)")))
            _ = try await library.insert(window(1, Self.editor, 0, 1_000, device: device))
            try await movie([(1, 0, 1)], in: library)
            func say(_ text: String, by app: String, at seconds: Double) async throws {
                let sound = try await library.beginSound(.application(app), at: date(seconds - 1))
                try await library.endSound(id: sound.id, at: date(seconds + 10), byteCount: 1)
                try await library.storeTestSpeech([HeardSpeech(startDate: date(seconds), endDate: date(seconds + 2), text: text)], forSound: sound.id, deviceID: device)
            }
            if withHidden { try await say("Harbor lantern", by: Self.vault, at: 10) }
            try await say("Harbor ferry", by: "com.example.a", at: 100)
            try await say("Harbor lantern", by: "com.example.b", at: 100)
            let found = try await tools(library).search(["query": "harbor", "limit": 1])
            first.append(try #require(found["results"]?.array?.first?["passage"]?["text"]?.string))
            try await library.close()
        }
        #expect(first[0] == first[1])
    }

    /// 101 entries are as near in meaning, and the search by meaning keeps 100. An excluded
    /// app showed the one shown least lately first. The same entries are found, in the same
    /// order, as without it.
    @Test(.timeLimit(.minutes(1))) func equalMeaningsAreCutByWhenTheyWereShown() async throws {
        var orders: [[Date]] = []
        for withHidden in [false, true] {
            let place = TemporaryFolder.current.appending(path: "Meaning-\(UUID().uuidString)")
            let (library, device) = try await open(LibraryLocation(directory: place))
            _ = try await library.insert(window(1, Self.editor, 0, 10_000, device: device))
            if withHidden {
                _ = try await library.insert(span(2, SpanRecord.nowPlayingKind, 1, 2, value: NowPlayingValue(bundleID: Self.vault, title: "lantern"), device: device))
            }
            try await movie((1...101).map { (Int64($0), Double($0) * 10, 1) }, in: library)
            for frame in 2...101 as ClosedRange<Int64> {
                try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "word\(frame)")]), forFrame: frame)
            }
            // Shown least lately, and read last.
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "lantern")]), forFrame: 1)
            let entries = try await library.read { library in try library.testDatabase().query("SELECT id FROM entry") { $0.integer(0) } }
            let store = try VectorStore(directory: place.appending(path: "vectors"), format: .signedBytes, dimension: 64)
            let vector = [Float](repeating: 0.125, count: 64)
            try store.append(entries.map { ($0, VectorStore.quantized(vector)) })
            nonisolated(unsafe) let shared = store
            // As the semantic index does for an agent.
            let related: @concurrent @Sendable (Int, @escaping Library.Scope) async throws -> [RelatedEntry] = { limit, scope in
                let among = try await scope()?.entries
                return shared.nearest(to: vector, limit: limit, among: among, keepingTies: true).map { RelatedEntry(entryID: $0.identifier, score: $0.score) }
            }
            let found = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
                try await library.search(SearchQuery(text: "dugong"), related: related)
            }
            orders.append(found.flatMap { [$0] + $0.others }.map(\.date))
            try await library.close()
        }
        #expect(orders[0] == orders[1])
        #expect(orders[1].count == 101 && orders[1].first == date(1_010))
    }

    /// Pictures as near are given by where they were seen last, then by their place in that
    /// picture of the screen, whatever their identifiers.
    @Test func equalPicturesAreOrderedByWhereTheyWereSeen() {
        func match(_ picture: Int64, cosine: Float, frame: Int64, seconds: Double, box: CGRect) -> PictureMatch {
            let reference = FrameReference(
                id: frame, date: date(seconds), chunkRelativePath: "1.mov", chunkIndex: 0, bundleID: Self.editor, appName: "Editor", windowTitle: nil, url: nil
            )
            return PictureMatch(pictureID: picture, cosine: cosine, probability: 1, appearances: [PictureAppearance(frame: reference, box: box)])
        }
        let matches = [
            match(1, cosine: 0.5, frame: 1, seconds: 10, box: CGRect(x: 0, y: 0, width: 1, height: 1)),
            match(2, cosine: 0.5, frame: 2, seconds: 20, box: CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.1)),
            match(3, cosine: 0.5, frame: 2, seconds: 20, box: CGRect(x: 0.1, y: 0.5, width: 0.1, height: 0.1)),
            match(4, cosine: 0.7, frame: 1, seconds: 10, box: CGRect(x: 0, y: 0, width: 1, height: 1)),
        ]
        for order in [matches, matches.reversed()] {
            #expect(PictureSearch.agentsOrder(of: order).map(\.pictureID) == [4, 3, 2, 1])
        }
    }

    /// A play is found to be of the excluded app after a search, and a picture is read again
    /// so that its text is shown earlier than another's. The next search follows both.
    @Test(.timeLimit(.minutes(1))) func theKeptTextFollowsAChangedAppAndAReadingAgain() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.editor, 0, 1_000, device: device))
        _ = try await library.insert(span(2, SpanRecord.nowPlayingKind, 30, 40, value: NowPlayingValue(bundleID: "com.example.helper", title: "osprey"), device: device))
        try await movie([(1, 35, 1), (2, 100, 1), (3, 200, 1), (4, 300, 1)], in: library)
        for (frame, text) in [(2, "harbor ferry"), (3, "harbor lantern"), (4, "harbor ferry")] as [(Int64, String)] {
            try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: frame)
        }
        let tools = tools(library)
        func first(_ query: String) async throws -> String? {
            try await tools.search(["query": .string(query), "limit": 1])["results"]?.array?.first?["passage"]?["text"]?.string
        }
        #expect(try await first("osprey") == "osprey")
        #expect(try await first("harbor") == "harbor ferry")
        // Of the excluded app, with the same text.
        try await library.read { library in
            try library.testDatabase().run("UPDATE span SET value = json_set(value, '$.parentBundleID', ?) WHERE id = 2", Self.vault)
        }
        #expect(try await first("osprey") == nil)
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: "bilby")]), forFrame: 4)
        #expect(try await first("harbor") == "harbor lantern")
        try await library.close()
    }

    /// The latest frame of a long visit at the start of a period is found a part at a time.
    @Test(.timeLimit(.minutes(1))) func aLongVisitIsReadInParts() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.editor, 0, 10_000, device: device))
        try await movie((1...2_000).map { (Int64($0), Double($0), 1) }, in: library)
        let pauses = Atomic(0)
        let found = try await Library.$hiddenApps.withValue(ExcludedApps([Self.vault])) {
            try await library.latestFrameOfEachWindow(in: DateInterval(start: date(0), end: date(50)), limit: 1, partSize: 100) {
                pauses.add(1, ordering: .relaxed)
            }
        }
        #expect(found.map(\.frame.id) == [50])
        // One part of the period, and the visit from its end back to the period.
        let count = pauses.load(ordering: .relaxed)
        #expect(count >= 19 && count <= 23, "\(count)")
        try await library.close()
    }

    /// A search that is cancelled stops working out what an agent may see.
    @Test(.timeLimit(.minutes(1))) func aCancelledSearchStopsItsScope() async throws {
        let (library, device) = try await open()
        _ = try await library.insert(window(1, Self.vault, 0, 10, isFront: false, device: device))
        try await library.read { library in
            try library.testDatabase().run(
                """
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000)
                INSERT INTO span (kind, deviceID, startDate, endDate, resolution, identifier, value, source)
                SELECT 'focus', ?, ? + i, ? + i + 1, 0, NULL, '{}', 'test' FROM n
                """, device, date(0).timeIntervalSince1970, date(0).timeIntervalSince1970
            )
        }
        /// The last key read, and of which table.
        func progress() async -> String? {
            await library.read { library in
                let text = Mirror(reflecting: library).descendant("permittedText", "some")
                return text.map { text in "\(Mirror(reflecting: text).descendant("last") ?? "") \(Mirror(reflecting: text).descendant("tables") ?? "")" }
            }
        }
        let search = Task { try await library.search(SearchQuery(text: "harbor"), hiding: [Self.vault]) }
        while await progress() == nil { try await Task.sleep(for: .milliseconds(1)) }
        search.cancel()
        _ = try? await search.value
        let stopped = await progress()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await progress() == stopped)
        #expect(stopped?.hasSuffix("[]") == false)
        try await library.close()
    }
}

private extension SearchQuery {
    /// A period that holds everything.
    static let allOfIt = DateInterval(start: Date(timeIntervalSinceReferenceDate: 799_999_000), end: Date(timeIntervalSinceReferenceDate: 800_010_000))
}
