import Foundation
import OSLog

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
        var rowCount = 0
        var joinedCount = 0
        /// What of the format differed, when the stream was read no further.
        var fault: String?

        var isEmpty: Bool { self == StreamReport() }
    }

    /// How often the store is read while the app runs.
    static let interval: Duration = .seconds(60)
    /// How many records are stored in one change of the library, so that what else writes
    /// to the library never waits long.
    static let batchSize = 500
    private static let sourceName = "BiomeImporter"

    private let library: Library
    private let store: BiomeStore
    private let device: DeviceIdentity
    private let isOn: @Sendable () -> Bool
    private let excludedBundleIDs: @Sendable () async -> Set<String>
    private let cutoff: @Sendable () async -> Date?
    private let logger = Logger(subsystem: "Import", category: "BiomeImporter")
    private let signals: AsyncStream<Void>.Continuation
    private var ticker: Task<Void, Never>?
    /// What the last pass found wrong with each stream, so that the log says it once.
    private var faults: [BiomeStream: String] = [:]
    /// Where each stream that this build could not read stopped, with the first bytes its
    /// file had then.
    private var stops: [BiomeStream: Stop] = [:]
    private var hasRead = false
    private var wasOn: Bool?

    /// - Parameters:
    ///   - isOn: Whether the store is read: the one place that decides it. The app reads
    ///     whenever the system lets it (Full Disk Access).
    ///   - excludedBundleIDs: The apps the user has excluded, of which nothing is stored.
    ///   - cutoff: The moment before which the library keeps nothing, when there is one.
    private struct Stop {
        let folder: BiomeStore.Folder
        let segment: String
        let header: Data
        let fault: String
    }

    init(
        library: Library, store: BiomeStore, device: DeviceIdentity = .current, isOn: @escaping @Sendable () -> Bool,
        excludedBundleIDs: @escaping @Sendable () async -> Set<String>, cutoff: @escaping @Sendable () async -> Date?
    ) {
        self.library = library
        self.store = store
        self.device = device
        self.isOn = isOn
        self.excludedBundleIDs = excludedBundleIDs
        self.cutoff = cutoff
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
        guard ticker == nil else { return }
        ticker = Task(priority: .background) { [signals] in
            while !Task.isCancelled {
                signals.yield()
                try? await Task.sleep(for: Self.interval, tolerance: .seconds(10))
            }
        }
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
    }

    /// Reads the store soon, because the answer of `isOn` may have changed.
    nonisolated func readSoon() {
        signals.yield()
    }

    /// One pass over every stream, when the store is read at all.
    @discardableResult
    func read() async -> [BiomeStream: StreamReport] {
        let isOn = isOn()
        if isOn != wasOn {
            logger.notice("\(isOn ? "Reading the store" : "Not reading the store: the app may not read it", privacy: .public)")
            wasOn = isOn
        }
        guard isOn else { return [:] }
        let start = ContinuousClock.now
        var reports: [BiomeStream: StreamReport] = [:]
        do {
            let thisDeviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
            let peers = store.peers()
            try await library.noteSyncPeers(peers, thisDeviceID: thisDeviceID)
            let excluded = await excludedBundleIDs()
            let earliest = await cutoff()
            let deleted = try await library.deletedPeriods()
            for stream in BiomeStream.allCases {
                let report = try await read(stream, thisDeviceID: thisDeviceID, peers: peers, excluded: excluded, earliest: earliest, deleted: deleted)
                reports[stream] = report
                if try await library.setImportFault(
                    report.fault, ofSource: stream.source, deviceID: thisDeviceID, recordedBy: Self.sourceName, at: Date()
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
                    too old \(report.tooOldCount), deleted \(report.deletedCount), rows written \(report.rowCount), joined \(report.joinedCount)
                    """
                )
            }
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
        return reports
    }

    /// Stores a run of records of a file with the file's new place.
    private func flush(
        _ records: inout [ImportBatch.Record], of file: (source: String, folder: String, name: String, deviceID: Int64), readTo recordCount: Int,
        into report: inout StreamReport
    ) async throws {
        let batch = ImportBatch(
            source: file.source, folder: file.folder, segment: file.name, deviceID: file.deviceID, recordCount: recordCount, records: records
        )
        records = []
        let outcome = try await library.store(batch)
        report.rowCount += outcome.rowCount
        report.joinedCount += outcome.joinedCount
        // What else waits for the library goes first.
        await Task.yield()
    }

    private func read(
        _ stream: BiomeStream, thisDeviceID: Int64, peers: [BiomeStore.Peer], excluded: Set<String>, earliest: Date?,
        deleted: [DateInterval]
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
        for folder in store.folders(of: stream) where folder.owner != .thisDevice || stream.takesLocalRecords {
            let names = store.segments(in: folder)
            var deviceID: Int64? = switch folder.owner {
            case .thisDevice: thisDeviceID
            case .other(let identifier): deviceIDs[identifier]
            }
            for name in names {
                // The system adds records to the end of a file only, so a file holds
                // records not yet read when it holds more than were read. Its first
                // bytes say so; the rest is read only then.
                let readCount = readCounts[folder.name]?[name] ?? 0
                guard let header = store.header(of: name, in: folder) else { continue }
                do {
                    guard try BiomeSegment.recordCount(header: header) > readCount, let data = store.contents(of: name, in: folder) else { continue }
                    let segment = try BiomeSegment(data, from: readCount, mayGrow: name == names.last)
                    if deviceID == nil, case .other(let identifier) = folder.owner {
                        let peer = peers.first { $0.identifier == identifier }
                        deviceID = try await library.deviceID(syncIdentifier: identifier, platform: peer?.platform, systemBuild: peer?.systemBuild)
                    }
                    guard let deviceID else { continue }
                    try await read(segment, named: name, in: folder, of: stream, from: readCount, deviceID: deviceID, excluded: excluded, earliest: earliest, deleted: deleted, into: &report)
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
    private func read(
        _ segment: BiomeSegment, named name: String, in folder: BiomeStore.Folder, of stream: BiomeStream, from readCount: Int, deviceID: Int64,
        excluded: Set<String>, earliest: Date?, deleted: [DateInterval], into report: inout StreamReport
    ) async throws {
        report.segmentCount += 1
        var index = readCount
        var records: [ImportBatch.Record] = []
        var fault: BiomeFormatError?
        let file = (source: stream.source, folder: folder.name, name: name, deviceID: deviceID)
        for record in segment.records {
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
            report.recordCount += 1
            index = record.index + 1
            guard let fact else {
                report.silentCount += 1
                continue
            }
            if let bundleID = fact.bundleID, excluded.contains(bundleID) {
                report.excludedCount += 1
                // What an excluded app began is not stored, and still ends what was before it.
                if case .begin(let kind, _, _, let exactly) = fact.change {
                    records.append(ImportBatch.Record(
                        offset: record.offset, length: record.length,
                        fact: ImportedFact(change: .end(kind: kind, identifier: nil, exactly: exactly), date: fact.date)
                    ))
                }
            } else if let earliest, fact.date < earliest {
                report.tooOldCount += 1
            } else if deleted.contains(where: { $0.contains(fact.date) }) {
                report.deletedCount += 1
            } else {
                records.append(ImportBatch.Record(offset: record.offset, length: record.length, fact: fact))
            }
            if records.count >= Self.batchSize { try await flush(&records, of: file, readTo: index, into: &report) }
        }
        // The closing entry is read with the records: the file is not read again.
        if fault == nil { index = segment.readCount }
        if index > readCount { try await flush(&records, of: file, readTo: index, into: &report) }
        if let fault { throw fault }
    }
}
