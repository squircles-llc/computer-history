import Foundation
import OSLog

/// Keeps the activity log: reads the sources of state, and writes what began and what
/// ended as spans, and what happened as events.
///
/// All work arrives through one ordered command stream, so readings never interleave and
/// rows are written in the order things happened.
actor ActivityRecorder {
    /// How often the sources are read when nothing announces a change.
    static let pollingInterval: TimeInterval = 5
    /// How often a checkpoint is stored. If the app ends without closing its spans, they
    /// are ended at the last checkpoint, so this is how exact that end can be.
    static let checkpointInterval: TimeInterval = 60
    private static let sourceName = "ActivityRecorder"
    /// The identifier of a span of kind `unavailable` during which the log itself was not
    /// written: paused, or the app not running.
    nonisolated static let logIdentifier = "activity"

    private enum Command: Sendable {
        case start
        /// Read the sources now. States of `announcedKinds` changed at this very moment
        /// according to the system; the others are found by asking.
        case refresh(announcedKinds: Set<String>)
        case event(kind: String, identifier: String?, value: String, bundleID: String?, date: Date)
        case configure(isPaused: Bool, excludedBundleIDs: Set<String>)
        case stop(CheckedContinuation<Void, Never>)
        case drain(CheckedContinuation<Void, Never>)
        case read(any StateSource, date: Date, CheckedContinuation<[RecordedReading], Never>)
    }

    /// A state that holds, with the span that stands for it in the library.
    struct RecordedReading: Sendable {
        let reading: StateReading
        let spanID: Int64
    }

    private struct PauseValue: Encodable {
        let reason: String
    }

    private let library: Library
    private let sources: [any StateSource]
    private let device: DeviceIdentity
    private let displaysAreAsleep: @Sendable () -> Bool
    private let commands: AsyncStream<Command>.Continuation
    private let logger = Logger(subsystem: "Activity", category: "ActivityRecorder")

    private var tracker = SpanTracker()
    private var spanIDs: [StateReading: Int64] = [:]
    private var deviceID: Int64?
    private var isRunning = false
    private var isPaused = false
    private var excludedBundleIDs: Set<String> = []
    private var lastCheckpoint = Date.distantPast
    /// Whether every display slept at the last read of the sources.
    private var isScreenDark = false
    private var pollingTask: Task<Void, Never>?

    /// - Parameter displaysAreAsleep: Whether every display sleeps, the test that screen
    ///   capture also waits on.
    init(
        library: Library, sources: [any StateSource], device: DeviceIdentity = .current,
        displaysAreAsleep: @escaping @Sendable () -> Bool
    ) {
        self.library = library
        self.sources = sources
        self.device = device
        self.displaysAreAsleep = displaysAreAsleep
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        Task(priority: .utility) { [weak self] in
            for await command in stream {
                await self?.perform(command)
            }
        }
    }

    /// Begins writing the log. Until `stop`, the sources are read every few seconds and
    /// whenever `refresh` is called.
    nonisolated func start() {
        commands.yield(.start)
    }

    /// Reads the sources now, because the system announced that states of `kinds` changed.
    nonisolated func refresh(announcing kinds: Set<String> = []) {
        commands.yield(.refresh(announcedKinds: kinds))
    }

    /// Records something that happened at one moment.
    /// - Parameter bundleID: The app it is about, when it is about one; events of excluded
    ///   apps are not stored.
    nonisolated func record<Value: Encodable>(
        event kind: String, identifier: String?, value: Value, bundleID: String? = nil, at date: Date = Date()
    ) {
        commands.yield(.event(kind: kind, identifier: identifier, value: StateReading.encoded(value), bundleID: bundleID, date: date))
    }

    /// Applies the user's choices: while paused nothing is read and the stretch is marked
    /// as not available; apps in `excludedBundleIDs` are left out.
    nonisolated func configure(isPaused: Bool, excludedBundleIDs: Set<String>) {
        commands.yield(.configure(isPaused: isPaused, excludedBundleIDs: excludedBundleIDs))
    }

    /// Ends every open span and stops reading, before quitting or deleting data. `start`
    /// begins again.
    nonisolated func stop() async {
        await withCheckedContinuation { commands.yield(.stop($0)) }
    }

    /// Returns once everything asked for so far has been written.
    nonisolated func drain() async {
        await withCheckedContinuation { commands.yield(.drain($0)) }
    }

    /// Reads one source now, writes what changed as of `date`, and returns what holds with
    /// the spans that stand for it. Empty while the log is not being written, and for a
    /// source of what the screen shows while every display sleeps.
    nonisolated func read(_ source: any StateSource, at date: Date) async -> [RecordedReading] {
        await withCheckedContinuation { commands.yield(.read(source, date: date, $0)) }
    }

    private func perform(_ command: Command) async {
        // Whoever waits for an answer gets one even when the work fails.
        if case .read(let source, let date, let continuation) = command {
            var recorded: [RecordedReading] = []
            do {
                if isRunning, !isPaused, !(source.readsScreen && displaysAreAsleep()) {
                    try await record(await source.read(), of: source.kinds, announcedKinds: [], at: date)
                    recorded = spanIDs.filter { source.kinds.contains($0.key.kind) }
                        .map { RecordedReading(reading: $0.key, spanID: $0.value) }
                }
            } catch {
                logger.error("Activity log: \(error.localizedDescription)")
            }
            continuation.resume(returning: recorded)
            return
        }
        do {
            switch command {
            case .start:
                guard !isRunning else { return }
                let now = Date()
                let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
                self.deviceID = deviceID
                try await library.resumeActivity(at: now, deviceID: deviceID, source: Self.sourceName)
                isRunning = true
                try await refresh(announcedKinds: [], at: now)
                pollingTask = Task(priority: .utility) { [commands] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(Self.pollingInterval), tolerance: .seconds(1))
                        commands.yield(.refresh(announcedKinds: []))
                    }
                }
            case .refresh(let announcedKinds):
                guard isRunning else { return }
                try await refresh(announcedKinds: announcedKinds, at: Date())
            case .event(let kind, let identifier, let value, let bundleID, let date):
                guard isRunning, !isPaused, let deviceID, !(bundleID.map(excludedBundleIDs.contains) ?? false) else { return }
                try await library.insert(EventRecord(
                    kind: kind, deviceID: deviceID, date: date, identifier: identifier, value: value, source: Self.sourceName
                ))
            case .configure(let isPaused, let excludedBundleIDs):
                let changed = isPaused != self.isPaused || excludedBundleIDs != self.excludedBundleIDs
                self.isPaused = isPaused
                self.excludedBundleIDs = excludedBundleIDs
                for source in sources { source.setExcludedBundleIDs(excludedBundleIDs) }
                // A pause the user asks for begins and ends at the moment of asking.
                if changed, isRunning { try await refresh(announcedKinds: [SpanRecord.unavailableKind], at: Date()) }
            case .drain(let continuation):
                continuation.resume()
            case .read:
                break
            case .stop(let continuation):
                defer { continuation.resume() }
                guard isRunning else { return }
                pollingTask?.cancel()
                pollingTask = nil
                isRunning = false
                let now = Date()
                for (_, id) in spanIDs {
                    try await library.endSpan(id: id, at: now, resolution: 0)
                }
                spanIDs = [:]
                tracker.reset()
                try await library.setActivityCheckpoint(ActivityCheckpoint(date: now, resolution: 0))
            }
        } catch {
            logger.error("Activity log: \(error.localizedDescription)")
        }
    }

    private func refresh(announcedKinds: Set<String>, at date: Date) async throws {
        guard deviceID != nil else { return }
        var kinds: Set<String> = [SpanRecord.unavailableKind]
        var readings: [StateReading] = []
        var announcedKinds = announcedKinds
        // While every display sleeps the screen shows nothing, so nothing on it is read
        // and the states of what it showed end. When the system announces that the
        // displays slept or woke, they end or begin again at that very moment.
        let wasScreenDark = isScreenDark
        isScreenDark = displaysAreAsleep()
        if isScreenDark != wasScreenDark, announcedKinds.contains(SessionStateSource.displaysAsleepKind) {
            announcedKinds.formUnion(sources.filter(\.readsScreen).flatMap(\.kinds))
        }
        for source in sources {
            kinds.formUnion(source.kinds)
            if !isPaused, !(isScreenDark && source.readsScreen) { readings += await source.read() }
        }
        if isPaused {
            readings = [StateReading(kind: SpanRecord.unavailableKind, identifier: Self.logIdentifier, value: PauseValue(reason: "paused"))]
        }
        try await record(readings, of: kinds, announcedKinds: announcedKinds, at: date)
        if date.timeIntervalSince(lastCheckpoint) >= Self.checkpointInterval {
            lastCheckpoint = date
            try await library.setActivityCheckpoint(ActivityCheckpoint(date: date, resolution: Self.checkpointInterval))
        }
    }

    /// Writes the difference between what held for `kinds` and what holds now.
    private func record(_ readings: [StateReading], of kinds: Set<String>, announcedKinds: Set<String>, at date: Date) async throws {
        guard let deviceID else { return }
        let readings = readings.filter { !($0.bundleID.map(excludedBundleIDs.contains) ?? false) }
        for change in tracker.update(to: readings, kinds: kinds) {
            switch change {
            case .end(let reading):
                guard let id = spanIDs.removeValue(forKey: reading) else { continue }
                try await library.endSpan(id: id, at: date, resolution: resolution(of: reading.kind, announcedKinds))
            case .begin(let reading):
                // A reading that knows when its state began is exact about it; one that was
                // found by asking began at some point since the previous read.
                let knowsStart = reading.began != nil
                spanIDs[reading] = try await library.insert(SpanRecord(
                    kind: reading.kind, deviceID: deviceID, startDate: min(reading.began ?? date, date), endDate: nil,
                    resolution: knowsStart ? 0 : resolution(of: reading.kind, announcedKinds),
                    identifier: reading.identifier, value: reading.value, source: Self.sourceName
                ), text: reading.text)
            }
        }
    }

    private func resolution(of kind: String, _ announcedKinds: Set<String>) -> TimeInterval {
        announcedKinds.contains(kind) ? 0 : Self.pollingInterval
    }
}
