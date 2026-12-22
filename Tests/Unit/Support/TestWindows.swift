import Foundation
@testable import App

/// A stretch during which a window was in front, for tests that need one on record.
func frontWindow(
    id: Int64, bundleID: String, appName: String, windowTitle: String?, url: String?, displayID: UInt32,
    startDate: Date, endDate: Date?
) -> FrontWindowRecord {
    FrontWindowRecord(
        id: id, bundleID: bundleID, appName: appName, windowTitle: windowTitle, url: url, displayID: displayID,
        startDate: startDate, endDate: endDate, source: "Tests"
    )
}

extension Library {
    /// Stores the window span that `window` stands for, under its identifier.
    func insert(_ window: FrontWindowRecord) throws {
        let value = WindowValue(
            bundleID: window.bundleID, applicationName: window.appName, title: window.windowTitle, url: window.url,
            displayID: window.displayID, frame: nil, isFront: true
        )
        try insert(SpanRecord(
            id: window.id, kind: SpanRecord.windowKind, deviceID: try deviceID(identifier: "test-device", model: "Test"),
            startDate: window.startDate, endDate: window.endDate, resolution: 0, identifier: nil,
            value: StateReading.encoded(value), source: window.source
        ))
    }

    /// The window of an app as the capture pipeline is told of it: the same span for every
    /// frame, begun at the first.
    func frontWindow(bundleID: String, appName: String, title: String?, at date: Date) throws -> FrontWindow {
        if let known = try frontWindows(from: .distantPast, to: .distantFuture).first(where: { $0.bundleID == bundleID }) {
            return FrontWindow(spanID: known.id, frame: nil)
        }
        let id = Int64(try frontWindows(from: .distantPast, to: .distantFuture).count + 1)
        try insert(FrontWindowRecord(
            id: id, bundleID: bundleID, appName: appName, windowTitle: title, url: nil, displayID: 1,
            startDate: date, endDate: nil, source: "Tests"
        ))
        return FrontWindow(spanID: id, frame: nil)
    }
}

extension CapturePipeline {
    /// The fixture supplies the observation directly, in submission order as in the log.
    init(
        library: Library, indexer: TextIndexer, seeds: IdentifierSeeds, clock: TestClock = TestClock(),
        frontWindow: @escaping @Sendable (Date) async -> FrontWindow?
    ) {
        let work = OrderedTasks(priority: .utility)
        self.init(library: library, indexer: indexer, seeds: seeds, clock: clock) { date, _ in
            work.add { FrontWindow.Observation.observed(await frontWindow(date)) }
        }
    }
}
