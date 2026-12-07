import Foundation
import Testing
@testable import App

/// Windows in the activity log: what the recorder hands the capture pipeline, and what
/// becomes of windows, stars and sizes when recordings are deleted.
@Suite struct WindowSpanTests {
    /// A source whose windows the test sets.
    private final class Source: StateSource, @unchecked Sendable {
        let kinds: Set<String> = [SpanRecord.windowKind]
        var readings: [StateReading] = []
        func read() async -> [StateReading] { readings }
    }

    private func window(_ id: Int, app: String, title: String, isFront: Bool) -> StateReading {
        StateReading(
            kind: SpanRecord.windowKind, identifier: String(id),
            value: WindowValue(
                bundleID: app, applicationName: app, title: title, url: nil, displayID: 1, frame: [0, 0, 800, 600], isFront: isFront
            ),
            bundleID: app
        )
    }

    private func makeLibrary() throws -> (library: Library, location: LibraryLocation) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "WindowSpanTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        return (try Library(location: location), location)
    }

    @Test func aReadReturnsTheSpansOfWhatHolds() async throws {
        let (library, location) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let source = Source()
        let recorder = ActivityRecorder(
            library: library, sources: [source], device: DeviceIdentity(identifier: "TEST-DEVICE", model: "Test1,1")
        )
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

        // Before the log is being written there is nothing to point a frame to.
        #expect(await recorder.read(source, at: start).isEmpty)
        recorder.start()
        await recorder.drain()

        source.readings = [window(1, app: "editor", title: "Notes", isFront: true), window(2, app: "mail", title: "Inbox", isFront: false)]
        let first = await recorder.read(source, at: start)
        #expect(first.count == 2)
        let front = try #require(first.first { $0.reading.identifier == "1" })

        // The same windows, read again: the same spans.
        let again = await recorder.read(source, at: start.addingTimeInterval(2))
        #expect(again.first { $0.reading.identifier == "1" }?.spanID == front.spanID)

        // The other window comes to the front: both windows get new spans, and the old ones end.
        source.readings = [window(1, app: "editor", title: "Notes", isFront: false), window(2, app: "mail", title: "Inbox", isFront: true)]
        let later = await recorder.read(source, at: start.addingTimeInterval(4))
        #expect(later.first { $0.reading.identifier == "1" }?.spanID != front.spanID)
        let fronts = try await library.frontWindows(from: start, to: start.addingTimeInterval(10))
        #expect(fronts.map(\.bundleID) == ["editor", "mail"])
        #expect(fronts.first?.endDate == start.addingTimeInterval(4))
        #expect(fronts.last?.endDate == nil)

        // An excluded app's windows are not on record, so nothing is in front.
        recorder.configure(isPaused: false, excludedBundleIDs: ["mail"])
        let excluded = await recorder.read(source, at: start.addingTimeInterval(6))
        #expect(excluded.map(\.reading.identifier) == ["1"])
        await recorder.stop()
    }

    @Test func deletingOldRecordingsKeepsWhatRemainingFramesNeed() async throws {
        let (library, location) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        func date(_ day: Double) -> Date { Date(timeIntervalSince1970: day * 86_400) }
        // A window in front from day 1 to day 2, with a frame in an old chunk and one in a
        // chunk that is kept; and a window that only the old chunk shows.
        try await library.insert(frontWindow(
            id: 1, bundleID: "a", appName: "A", windowTitle: nil, url: nil, displayID: 1, startDate: date(1), endDate: date(2)
        ))
        try await library.insert(frontWindow(
            id: 2, bundleID: "b", appName: "B", windowTitle: nil, url: nil, displayID: 1, startDate: date(1), endDate: date(1.5)
        ))
        for (id, start) in [(Int64(1), date(1)), (2, date(1.9))] {
            try await library.insert(ChunkRecord(id: id, relativePath: "\(id).mov", displayID: 1, width: 10, height: 10, startDate: start))
        }
        try await library.insert(FrameRecord(id: 1, date: date(1), chunkID: 1, chunkIndex: 0, windowSpanID: 1))
        try await library.insert(FrameRecord(id: 2, date: date(1.2), chunkID: 1, chunkIndex: 1, windowSpanID: 2))
        try await library.insert(FrameRecord(id: 3, date: date(11), chunkID: 2, chunkIndex: 0, windowSpanID: 1))
        try await library.sealChunk(id: 1, frameCount: 2, byteCount: 1)
        try await library.sealChunk(id: 2, frameCount: 1, byteCount: 1)
        try await library.addStar(at: date(1.1))
        try await library.addStar(at: date(12))

        try await library.purge(before: date(10))

        let windows = try await library.frontWindows(from: date(0), to: date(20))
        #expect(windows.map(\.id) == [1])
        #expect(try await library.frame(at: date(11))?.bundleID == "a")
        // The star on the deleted recording went with it.
        #expect(try await library.starDates(from: date(0), to: date(20)) == [date(12)])
    }

    @Test func diskUsageCountsEveryFileOfTheLibrary() async throws {
        let (library, location) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let before = try await library.statistics().byteCount
        let model = location.directory.appending(path: "Models/test/weights.bin")
        try FileManager.default.createDirectory(at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 1_000_000).write(to: model)
        #expect(try await library.statistics().byteCount >= before + 1_000_000)
    }

    /// Reads the windows really on screen. What they are depends on the Mac; the reading
    /// must be well formed and have at most one window in front.
    @Test func theSystemListsWindows() async throws {
        let readings = await WindowStateSource().read()
        let windows = try readings.map { try JSONDecoder().decode(WindowValue.self, from: Data($0.value.utf8)) }
        #expect(windows.filter(\.isFront).count <= 1)
        #expect(readings.allSatisfy { $0.identifier != nil && $0.kind == SpanRecord.windowKind })
    }

    /// Opens a copy of a real library when `TEST_RUNNER_LIBRARY_COPY_DIRECTORY` names its
    /// folder, which migrates it, and checks that what was recorded is all still there.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIBRARY_COPY_DIRECTORY"] != nil))
    func aRealLibraryMigrates() async throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIBRARY_COPY_DIRECTORY"]!)
        let library = try Library(location: LibraryLocation(directory: directory))
        let seeds = try await library.identifierSeeds()
        #expect(seeds.frame > 0)
        let windows = try await library.frontWindows(from: .distantPast, to: .distantFuture)
        #expect(!windows.isEmpty)
        #expect(windows.allSatisfy { $0.endDate != nil && $0.source == "CapturePipeline" })
        let applications = try await library.applications()
        #expect(!applications.isEmpty)
        let layout = TimelineLayout(windows: windows, now: Date())
        #expect(!layout.spans.isEmpty)
        // Every app that was recorded can still be searched for, and its frames name it.
        let bundleID = try #require(applications.first?.bundleID)
        let results = try await library.search(SearchQuery(bundleIDs: [bundleID]))
        #expect(!results.isEmpty && results.allSatisfy { $0.frame.bundleID == bundleID })
        print("Migrated library: \(seeds.frame) frames, \(windows.count) windows, \(applications.count) apps, \(layout.spans.count) bars, \(layout.gaps.count) gaps")
    }
}
