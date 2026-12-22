import Foundation
import OSLog

/// Every importer has a log that can hold back reports until its rules are stored.
nonisolated protocol ImportLog: Sendable {
    var isReadyForImport: Bool { get async }
}

extension ActivityRecorder: ImportLog {}

/// Reads into the library what the system reported of the user's devices in its Biome
/// store: which app was in front on the other devices, what played, which Focus was on,
/// which apps showed notifications, and who was written to or called and when.
///
/// A pass reads, of each stream, the records after the place it has read up to, and stores
/// what they say with the new place, a run of records at a time. So a record is read once,
/// whenever it arrives and whatever date it carries, and a pass that finds nothing new
/// writes nothing. The system keeps a record for weeks or longer, so a pass a minute loses
/// nothing; every record carries its own time.
///
/// The format is the system's own and can change. A stream whose file or record is not as
/// this build knows it is read no further: nothing of that record or after it is stored, the
/// place stays before it, and the library says that the stream was not available from then.
/// The same build finds the same in the same file, so the stream is tried again only once
/// the file has changed (records added, pruned or deleted change its header) or the app has
/// started again, as it does after an update; it goes on from its place once it reads.
///
/// Of no device is anything kept for a time the user paused recording on this Mac; the time
/// the app did not run is not a pause. An event dated in a pause is not stored. A state is cut
/// at the pause's edges: what held when it began ends then, and what holds when it ends begins
/// then, as a record dated in it says. While a pause goes on, the states open at its start
/// end there, and the records from its start wait in their files until it ends.
///
/// The user can turn the reading off (`RecordingSwitch.reportedActivity`): no pass reads
/// while it is off. Its switch cuts reports from every device, and Now Playing cuts
/// this Mac's plays too, including those reported after a later launch.
actor BiomeImporter {
    /// What a pass read of one stream. Counts only.
    struct StreamReport: Sendable, Equatable {
        var segmentCount = 0
        /// The records met after the place read up to.
        var recordCount = 0
        /// Pruned or deleted by the system, zeroed, or never finished.
        var prunedCount = 0
        /// Records of a known version that say nothing the app keeps.
        var silentCount = 0
        var excludedCount = 0
        /// Dated before what the library keeps.
        var tooOldCount = 0
        /// Dated within a stretch the user deleted.
        var deletedCount = 0
        /// Dated while recording was paused on this Mac: an event left out, or a state taken to
        /// change when the pause ended.
        var pausedCount = 0
        var rowCount = 0
        var joinedCount = 0
        /// Of this Mac, plays that the app recorded itself, of which no row is made.
        var recordedCount = 0
        /// Records dated while their source was turned off.
        var turnedOffCount = 0
        /// What of the format differed, when the stream was read no further.
        var fault: String?

        var isEmpty: Bool { self == StreamReport() }
    }

    /// How often the store is read while the app runs.
    static let interval: Duration = .seconds(60)
    /// How long this Mac's records of what played wait before they are read: by then the
    /// app's own record of the same play is written, which the library keeps in their place
    /// (`NowPlayingSource`). Its slowest way finds a change within one reading of the log.
    static let playSettlingTime: TimeInterval = 6 * ActivityRecorder.pollingInterval
    /// How many records are stored in one change of the library, so that what else writes
    /// to the library never waits long.
    static let batchSize = 500
    private static let sourceName = "BiomeImporter"

    private let library: Library
    private let store: BiomeStore
    private let device: DeviceIdentity
    private let isOn: @Sendable () -> Bool
    private let changes = OrderedTasks(priority: .utility)
    private let passes = OrderedTasks(priority: .background)
    private var readsReports: Bool
    private let recorder: any ImportLog
    private let cutoff: @Sendable () async -> Date?
    private let now: @Sendable () -> Date
    private let beforeBatchCommit: @Sendable (BiomeImporter) -> Void
    private let onRowsWritten: @Sendable () -> Void
    private let logger = Logger(subsystem: "Import", category: "BiomeImporter")
    private let signals: AsyncStream<Void>.Continuation
    private var ticker: Task<Void, Never>?
    private var pass: Task<[BiomeStream: StreamReport], Never>?
    private var isTerminating = false
    /// What the last pass found wrong with each stream, so that the log says it once.
    private var faults: [BiomeStream: String] = [:]
    /// Where each stream that this build could not read stopped, with the first bytes its
    /// file had then.
    private var stops: [BiomeStream: Stop] = [:]
    private var hasRead = false
    private var wasOn: Bool?
    private var wasTurnedOff: Bool?
    private var wasWaitingForLog = false

    private struct Stop {
        let folder: BiomeStore.Folder
        let segment: String
        let header: Data
        let fault: String
    }

    /// - Parameters:
    ///   - isOn: Whether the system lets the app read the store (Full Disk Access).
    ///   - turnedOff: The initial settings, before the activity log starts.
    ///   - cutoff: The moment before which the library keeps nothing, when there is one.
    ///   - now: The date now, which the newest records are held back from.
    ///   - beforeBatchCommit: Runs with the rows and cursor still inside the savepoint. It cannot await the library.
    ///   - onRowsWritten: Called after a pass that stored something.
    init(
        library: Library, recorder: any ImportLog, store: BiomeStore, device: DeviceIdentity = .current, isOn: @escaping @Sendable () -> Bool,
        turnedOff: Set<RecordingSwitch> = [], cutoff: @escaping @Sendable () async -> Date?,
        now: @escaping @Sendable () -> Date, beforeBatchCommit: @escaping @Sendable (BiomeImporter) -> Void = { _ in },
        onRowsWritten: @escaping @Sendable () -> Void = {}
    ) {
        self.now = now
        self.library = library
        self.recorder = recorder
        self.store = store
        self.device = device
        self.isOn = isOn
        readsReports = !turnedOff.contains(.reportedActivity)
        self.cutoff = cutoff
        self.beforeBatchCommit = beforeBatchCommit
        self.onRowsWritten = onRowsWritten
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        signals = continuation
        // At background priority the system gives the work the processor only when nothing
        // else wants it, and holds its reads and writes back behind those of other work.
        Task(priority: .background) { [weak self] in
            for await _ in stream {
                await self?.read()
            }
        }
    }

    /// Reads the store now and then every `interval`.
    func start() {
        guard !isTerminating, ticker == nil else { return }
        ticker = Task(priority: .background) { [signals] in
            while !Task.isCancelled {
                signals.yield()
                try? await Task.sleep(for: Self.interval, tolerance: .seconds(10))
            }
        }
    }

    /// Invalidate a batch even if the library is still inside its savepoint. Later
    /// passes wait for this change before they can ask the store for anything.
    nonisolated func beginTermination() {
        library.importRevision.invalidate {
            signals.finish()
            changes.add { await self.stop() }
        }
    }

    private func stop() {
        isTerminating = true
        ticker?.cancel()
        ticker = nil
        pass?.cancel()
    }

    /// The library must stay open until even a read that ignored cancellation has returned.
    nonisolated func finishTermination() async {
        await settle()
        await passes.add {}.value
    }

    /// The revision changes synchronously, even while the actor is decoding a file.
    /// A new pass needs the log's spans even when the user turned a source
    /// off and on again before the first change reached the library.
    nonisolated func configure(turnedOff: Set<RecordingSwitch>, submitting: () -> Task<Void, Never>? = { nil }) {
        library.importRevision.invalidate {
            let log = submitting()
            changes.add {
                await log?.value
                await self.apply(turnedOff)
            }
        }
    }

    private func apply(_ turnedOff: Set<RecordingSwitch>) {
        readsReports = !turnedOff.contains(.reportedActivity)
        if ticker != nil { signals.yield() }
    }

    /// Waits for the log and switch changes independently of a potentially long pass.
    nonisolated func settle() async {
        await changes.add {}.value
    }

    /// A permission or retention change makes earlier snapshots obsolete.
    nonisolated func readSoon() {
        library.importRevision.invalidate()
        signals.yield()
    }

    /// One pass over every stream, when the store is read at all.
    @discardableResult
    nonisolated func read() async -> [BiomeStream: StreamReport] {
        let revision = library.importRevision.current
        return await passes.add { await self.read(revision: revision) }.value
    }

    private func read(revision: Int) async -> [BiomeStream: StreamReport] {
        await settle()
        guard !isTerminating, revision == library.importRevision.current else { return [:] }
        let task = Task { await run(revision: revision) }
        pass = task
        defer { pass = nil }
        return await task.value
    }

    private func run(revision: Int) async -> [BiomeStream: StreamReport] {
        guard !Task.isCancelled, revision == library.importRevision.current else { return [:] }
        let isOn = isOn()
        if isOn != wasOn {
            logger.notice("\(isOn ? "Reading the store" : "Not reading the store: the app may not read it", privacy: .public)")
            wasOn = isOn
        }
        guard isOn else { return [:] }
        let isTurnedOff = !readsReports
        if isTurnedOff != wasTurnedOff {
            if isTurnedOff || wasTurnedOff != nil { logger.notice("\(isTurnedOff ? "Not reading the store: turned off" : "Reading the store", privacy: .public)") }
            wasTurnedOff = isTurnedOff
        }
        guard !isTurnedOff else { return [:] }
        let ready = await recorder.isReadyForImport
        if ready == wasWaitingForLog {
            logger.notice("\(ready ? "Activity log ready for import" : "Waiting for the activity log to save the recording rules", privacy: .public)")
            wasWaitingForLog = !ready
        }
        guard ready else { return [:] }
        guard revision == library.importRevision.current else { return [:] }
        let start = ContinuousClock.now
        var reports: [BiomeStream: StreamReport] = [:]
        do {
            let thisDeviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
            try library.importRevision.check(revision)
            let peers = store.peers()
            try library.importRevision.check(revision)
            try await library.noteSyncPeers(peers, thisDeviceID: thisDeviceID, revision: revision)
            let earliest = await cutoff()
            try library.importRevision.check(revision)
            let deleted = try await library.deletedPeriods()
            let pauses = try await library.recordingPauses(deviceID: thisDeviceID)
            let boundaries = try await library.importBoundaries(deviceID: thisDeviceID, through: now())
            try library.importRevision.check(revision)
            try await library.prepareImportedStates(deviceID: thisDeviceID, pauses: pauses, boundaries: boundaries, revision: revision)
            for stream in BiomeStream.allCases {
                try library.importRevision.check(revision)
                let report = try await read(
                    stream, thisDeviceID: thisDeviceID, peers: peers, earliest: earliest, deleted: deleted, pauses: pauses,
                    boundaries: boundaries, revision: revision
                )
                try library.importRevision.check(revision)
                reports[stream] = report
                if try await library.setImportFault(
                    report.fault, ofSource: stream.source, deviceID: thisDeviceID, recordedBy: Self.sourceName, at: now(), revision: revision
                ) || faults[stream] != report.fault {
                    if let fault = report.fault {
                        logger.error("\(stream.source, privacy: .public): stopped, \(fault, privacy: .public)")
                    } else {
                        logger.notice("\(stream.source, privacy: .public): read again")
                    }
                }
                faults[stream] = report.fault
                guard !report.isEmpty else { continue }
                logger.notice(
                    """
                    \(stream.source, privacy: .public): segments \(report.segmentCount), records \(report.recordCount), \
                    pruned \(report.prunedCount), silent \(report.silentCount), excluded \(report.excludedCount), \
                    too old \(report.tooOldCount), deleted \(report.deletedCount), paused \(report.pausedCount), \
                    turned off \(report.turnedOffCount), rows written \(report.rowCount), joined \(report.joinedCount), recorded by the app \(report.recordedCount)
                    """
                )
            }
        } catch is CancellationError {
            return reports
        } catch {
            logger.error("Could not read the store: \(String(describing: error), privacy: .public)")
        }
        let recordCount = reports.values.reduce(0) { $0 + $1.recordCount }
        if !hasRead || recordCount > 0 {
            let elapsed = start.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            logger.notice(
                "\(self.hasRead ? "Pass" : "First pass", privacy: .public): \(recordCount) records in \(seconds, format: .fixed(precision: 2)) s"
            )
        }
        hasRead = true
        if reports.values.contains(where: { $0.rowCount > 0 }) { onRowsWritten() }
        return reports
    }

    /// Stores a run of records of a file with the file's new place.
    private func flush(
        _ records: inout [ImportBatch.Record], of file: (source: String, folder: String, name: String, deviceID: Int64), readTo recordCount: Int,
        pauses: RecordingPauses, turnedOff: [DateInterval], revision: Int, into report: inout StreamReport
    ) async throws {
        try library.importRevision.check(revision)
        let batch = ImportBatch(
            source: file.source, folder: file.folder, segment: file.name, deviceID: file.deviceID, recordCount: recordCount, records: records,
            pauses: pauses, turnedOff: turnedOff
        )
        records = []
        let outcome = try await library.store(batch, revision: revision) { [beforeBatchCommit] in beforeBatchCommit(self) }
        report.rowCount += outcome.rowCount
        report.joinedCount += outcome.joinedCount
        report.recordedCount += outcome.recordedCount
        // What else waits for the library goes first.
        await Task.yield()
    }

    private func read(
        _ stream: BiomeStream, thisDeviceID: Int64, peers: [BiomeStore.Peer], earliest: Date?,
        deleted: [DateInterval], pauses: RecordingPauses, boundaries: ImportBoundaries, revision: Int
    ) async throws -> StreamReport {
        var report = StreamReport()
        if let stop = stops[stream] {
            guard store.header(of: stop.segment, in: stop.folder) != stop.header else {
                report.fault = stop.fault
                return report
            }
            stops[stream] = nil
        }
        let readCounts = try await library.importedRecordCounts(source: stream.source)
        var deviceIDs: [String: Int64] = [:]
        for device in try await library.devices() {
            for alias in device.aliases { deviceIDs[alias.syncIdentifier] = device.id }
        }
        try library.importRevision.check(revision)
        for folder in store.folders(of: stream) where folder.owner != .thisDevice || stream.takesLocalRecords {
            try library.importRevision.check(revision)
            let names = store.segments(in: folder)
            var deviceID: Int64? = switch folder.owner {
            case .thisDevice: thisDeviceID
            case .other(let identifier): deviceIDs[identifier]
            }
            // A sync alias can identify this Mac even in a remote folder. This Mac's plays wait
            // until the log has written its own observations.
            let isThisMacPlaying = deviceID == thisDeviceID && stream == .nowPlaying
            let turnedOff = boundaries.intervals(forLocalPlay: isThisMacPlaying, pausedSince: pauses.ongoingSince)
            let waitsFrom = isThisMacPlaying
                ? min(pauses.ongoingSince ?? .distantFuture, boundaries.observedAt.addingTimeInterval(-Self.playSettlingTime))
                : pauses.ongoingSince
            for name in names {
                try library.importRevision.check(revision)
                // The system adds records to the end of a file only, so a file holds
                // records not yet read when it holds more than were read. Its first
                // bytes say so; the rest is read only then.
                let readCount = readCounts[folder.name]?[name] ?? 0
                guard let header = store.header(of: name, in: folder) else { continue }
                do {
                    guard try BiomeSegment.recordCount(header: header) > readCount else { continue }
                    try library.importRevision.check(revision)
                    guard let data = store.contents(of: name, in: folder) else { continue }
                    try library.importRevision.check(revision)
                    let segment = try BiomeSegment(data, from: readCount, mayGrow: name == names.last)
                    if deviceID == nil, case .other(let identifier) = folder.owner {
                        let peer = peers.first { $0.identifier == identifier }
                        deviceID = try await library.deviceID(
                            syncIdentifier: identifier, platform: peer?.platform, systemBuild: peer?.systemBuild, revision: revision
                        )
                    }
                    guard let deviceID else { continue }
                    let isWaiting = try await read(
                        segment, named: name, in: folder, of: stream, from: readCount, deviceID: deviceID, boundaries: boundaries, earliest: earliest,
                        deleted: deleted, pauses: pauses, waitingFrom: waitsFrom, turnedOff: turnedOff,
                        revision: revision, into: &report
                    )
                    // The records after it in the folder's later files are later still.
                    if isWaiting { break }
                } catch let error as BiomeFormatError {
                    stops[stream] = Stop(folder: folder, segment: name, header: header, fault: error.detail)
                    report.fault = error.detail
                    return report
                }
            }
        }
        return report
    }

    /// Stores what the records of a file say, from the first not read. A record that is not
    /// as this build knows it throws, after what came before it is stored.
    /// - Parameters:
    ///   - waitingFrom: The first date of the records that wait for a later pass: the start
    ///     of a pause that goes on, and of what played too recently.
    ///   - turnedOff: Stretches when the boundaries barred records of this stream and device.
    /// - Returns: Whether the file stopped at a record that waits.
    private func read(
        _ segment: BiomeSegment, named name: String, in folder: BiomeStore.Folder, of stream: BiomeStream, from readCount: Int, deviceID: Int64,
        boundaries: ImportBoundaries, earliest: Date?, deleted: [DateInterval], pauses: RecordingPauses, waitingFrom: Date?, turnedOff: [DateInterval],
        revision: Int, into report: inout StreamReport
    ) async throws -> Bool {
        report.segmentCount += 1
        var index = readCount
        var records: [ImportBatch.Record] = []
        var fault: BiomeFormatError?
        var isWaiting = false
        let file = (source: stream.source, folder: folder.name, name: name, deviceID: deviceID)
        for record in segment.records {
            try library.importRevision.check(revision)
            guard record.state == .written, record.isIntact else {
                report.recordCount += 1
                report.prunedCount += 1
                index = record.index + 1
                continue
            }
            let fact: ImportedFact?
            do {
                fact = try stream.fact(of: record)
            } catch {
                fault = error
                break
            }
            if let waitingFrom, fact?.reaches(waitingFrom) == true {
                isWaiting = true
                break
            }
            report.recordCount += 1
            index = record.index + 1
            guard var fact else {
                report.silentCount += 1
                continue
            }
            if turnedOff.contains(where: { $0.start <= fact.date && fact.date < $0.end }) {
                report.turnedOffCount += 1
                continue
            }
            // A pause can move a begin to the time of resumption. Its app is
            // judged at the original time and cannot cross an exclusion to get there.
            let exclusions = boundaries.exclusions(of: fact.app)
            let exclusion = exclusions.first { $0.end > fact.date }
            // An app excluded now contributes no new reports, including reports older
            // than the log of exclusions. Later, its closed intervals still apply.
            var isExcluded = exclusions.last?.end == .distantFuture || (exclusion.map { $0.start <= fact.date } ?? false)
            if let pause = pauses.ended(holding: fact.date) {
                switch fact.change {
                case .event, .shared(_, _, _, nil):
                    report.pausedCount += 1
                    continue
                case .begin, .end:
                    // What it says held when recording resumed, and until then nothing is kept.
                    report.pausedCount += 1
                    // A switch turned off during a pause ends the state for good.
                    if turnedOff.contains(where: { fact.date < $0.start && $0.start <= pause.end }) { continue }
                    if let exclusion, exclusion.start <= pause.end { isExcluded = true }
                    fact.date = pause.end
                case .shared:
                    // A span of its own: the library cuts it by the pause.
                    break
                }
            }
            if isExcluded {
                report.excludedCount += 1
                // What an excluded app began is not stored, and still ends what was before it;
                // its end still ends what it began before it was excluded.
                if let ending = fact.change.ending {
                    records.append(ImportBatch.Record(offset: record.offset, length: record.length, fact: ImportedFact(change: ending, date: fact.date)))
                }
            } else if let earliest, fact.date < earliest {
                report.tooOldCount += 1
            } else if let stretch = deleted.first(where: { $0.start <= fact.date && fact.date < $0.end }) {
                report.deletedCount += 1
                // What was reported in the stretch is not stored. What it says ended or was
                // followed by another state does not go on after the stretch. It is dated just
                // before the stretch ends, as another state can begin with the end.
                if stretch.start > .distantPast, let ending = fact.change.ending {
                    records.append(ImportBatch.Record(offset: record.offset, length: record.length, fact: ImportedFact(change: ending, date: stretch.end.addingTimeInterval(-0.001))))
                }
            } else {
                records.append(ImportBatch.Record(offset: record.offset, length: record.length, fact: fact, excludedAt: exclusion?.start))
            }
            if records.count >= Self.batchSize {
                try await flush(&records, of: file, readTo: index, pauses: pauses, turnedOff: turnedOff, revision: revision, into: &report)
            }
        }
        // The closing entry is read with the records: the file is not read again.
        if fault == nil, !isWaiting { index = segment.readCount }
        if index > readCount {
            try await flush(&records, of: file, readTo: index, pauses: pauses, turnedOff: turnedOff, revision: revision, into: &report)
        }
        if let fault { throw fault }
        return isWaiting
    }
}
