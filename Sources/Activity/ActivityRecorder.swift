import Foundation
import OSLog

/// Keeps the activity log: reads the sources of state, and writes what began and what
/// ended as spans, and what happened as events.
///
/// All work is done one command after another in the order the commands came
/// (`OrderedTasks`), so readings never interleave and rows are written in the order things
/// happened. Whoever waits for a command (a frame asking for the window in front, quitting)
/// raises it and the commands before it to its own priority.
actor ActivityRecorder {
    /// How often the app reads the sources when nothing announces a change.
    static let pollingInterval: TimeInterval = 5
    /// How often a checkpoint is stored. If the app ends without closing its spans, they
    /// are ended at the last checkpoint, so this is how exact that end can be.
    static let checkpointInterval: TimeInterval = 60
    private static let sourceName = "ActivityRecorder"
    /// The identifier of a span of kind `unavailable` during which the log itself was not
    /// written: paused, or the app not running.
    nonisolated static let logIdentifier = "activity"
    /// The reason of such a span while the user paused recording, also for the time the app
    /// did not run between a pause at quitting and a pause at the next launch.
    nonisolated static let pausedReason = "paused"
    /// The reason of such a span for the time the app did not run while recording was on.
    nonisolated static let notRunningReason = "notRunning"

    private enum Command: Sendable {
        case start
        /// Read the sources now. States of `announcedKinds` changed at this very moment
        /// according to the system; the others are found by asking.
        case refresh(announcedKinds: Set<String>)
        case event(kind: String, identifier: String?, value: String, bundleID: String?, date: Date)
        case configure(isPaused: Bool, excludedBundleIDs: Set<String>)
        case stop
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
    /// What the reads of the sources every `pollingInterval` wait on.
    private let clock: any Clock<Duration>
    /// Told what holds after each read of every source.
    private let onRead: @Sendable ([StateReading]) -> Void
    private let work = OrderedTasks(priority: .utility)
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

    /// - Parameters:
    ///   - clock: What the reads of the sources every `pollingInterval` wait on.
    ///   - displaysAreAsleep: Whether every display sleeps, the test that screen capture
    ///     also waits on.
    ///   - onRead: Told what holds after each read of every source, as the log keeps it: none
    ///     of the excluded apps, and only the pause while recording is paused.
    init(
        library: Library, sources: [any StateSource], device: DeviceIdentity = .current,
        clock: any Clock<Duration>,
        displaysAreAsleep: @escaping @Sendable () -> Bool, onRead: @escaping @Sendable ([StateReading]) -> Void = { _ in }
    ) {
        self.onRead = onRead
        self.library = library
        self.sources = sources
        self.device = device
        self.clock = clock
        self.displaysAreAsleep = displaysAreAsleep
    }

    /// Has a command performed after those sent before; await the task to wait for it.
    @discardableResult
    private nonisolated func send(_ command: Command) -> Task<Void, Never> {
        work.add { await self.perform(command) }
    }

    /// Begins writing the log. Until `stop`, the sources are read every few seconds and
    /// whenever `refresh` is called.
    nonisolated func start() {
        send(.start)
    }

    /// Reads the sources now, because the system announced that states of `kinds` changed.
    nonisolated func refresh(announcing kinds: Set<String> = []) {
        send(.refresh(announcedKinds: kinds))
    }

    /// Records something that happened at one moment.
    /// - Parameter bundleID: The app it is about, when it is about one; events of excluded
    ///   apps are not stored.
    nonisolated func record<Value: Encodable>(
        event kind: String, identifier: String?, value: Value, bundleID: String? = nil, at date: Date = Date()
    ) {
        send(.event(kind: kind, identifier: identifier, value: StateReading.encoded(value), bundleID: bundleID, date: date))
    }

    /// Applies the user's choices: while paused nothing is read and the stretch is marked
    /// as not available; apps in `excludedBundleIDs` are left out.
    nonisolated func configure(isPaused: Bool, excludedBundleIDs: Set<String>) {
        send(.configure(isPaused: isPaused, excludedBundleIDs: excludedBundleIDs))
    }

    /// Ends every open span and stops reading, before quitting or deleting data. `start`
    /// begins again.
    nonisolated func stop() async {
        await send(.stop).value
    }

    /// Returns once everything asked for so far has been written.
    nonisolated func drain() async {
        await work.add {}.value
    }

    /// Reads one source now, writes what changed as of `date`, and returns what holds with
    /// the spans that stand for it. Empty while the log is not being written, and for a
    /// source of what the screen shows while every display sleeps.
    nonisolated func read(_ source: any StateSource, at date: Date) async -> [RecordedReading] {
        await work.add { await self.perform(read: source, at: date) }.value
    }

    private func perform(read source: any StateSource, at date: Date) async -> [RecordedReading] {
        do {
            guard isRunning, !isPaused, !(source.readsScreen && displaysAreAsleep()) else { return [] }
            try await record(await source.read(), of: source.kinds, announcedKinds: [], at: date)
            return spanIDs.filter { source.kinds.contains($0.key.kind) }
                .map { RecordedReading(reading: $0.key, spanID: $0.value) }
        } catch {
            logger.error("Activity log: \(error.localizedDescription)")
            return []
        }
    }

    private func perform(_ command: Command) async {
        do {
            switch command {
            case .start:
                guard !isRunning else { return }
                let now = Date()
                let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
                self.deviceID = deviceID
                try await library.resumeActivity(at: now, deviceID: deviceID, isPaused: isPaused, source: Self.sourceName)
                isRunning = true
                if !isPaused { beginListening() }
                try await refresh(announcedKinds: [], at: now)
                pollingTask = Task(priority: .utility) { [weak self, clock] in
                    while !Task.isCancelled {
                        try? await clock.sleep(for: .seconds(Self.pollingInterval), tolerance: .seconds(1))
                        self?.send(.refresh(announcedKinds: []))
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
                if isRunning, isPaused != self.isPaused {
                    if isPaused { endListening() } else { beginListening() }
                }
                self.isPaused = isPaused
                self.excludedBundleIDs = excludedBundleIDs
                for source in sources { source.setExcludedBundleIDs(excludedBundleIDs) }
                // A pause the user asks for begins and ends at the moment of asking.
                if changed, isRunning { try await refresh(announcedKinds: [SpanRecord.unavailableKind], at: Date()) }
            case .stop:
                guard isRunning else { return }
                pollingTask?.cancel()
                pollingTask = nil
                isRunning = false
                endListening()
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

    /// Has the sources that hear of changes as they happen announce them.
    private func beginListening() {
        for source in sources {
            source.startListening { [weak self] kinds in self?.refresh(announcing: kinds) }
        }
    }

    private func endListening() {
        for source in sources { source.stopListening() }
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
            readings = [StateReading(kind: SpanRecord.unavailableKind, identifier: Self.logIdentifier, value: PauseValue(reason: Self.pausedReason))]
        }
        try await record(readings, of: kinds, announcedKinds: announcedKinds, at: date)
        onRead(readings.filter { !isExcluded($0) })
        if date.timeIntervalSince(lastCheckpoint) >= Self.checkpointInterval {
            lastCheckpoint = date
            try await library.setActivityCheckpoint(ActivityCheckpoint(date: date, resolution: Self.checkpointInterval))
        }
    }

    /// Writes the difference between what held for `kinds` and what holds now.
    private func record(_ readings: [StateReading], of kinds: Set<String>, announcedKinds: Set<String>, at date: Date) async throws {
        guard let deviceID else { return }
        let readings = readings.filter { !isExcluded($0) }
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
                    identifier: reading.identifier, value: reading.value, source: reading.method ?? Self.sourceName
                ), text: reading.text, artwork: reading.artwork)
            }
        }
    }

    private func isExcluded(_ reading: StateReading) -> Bool {
        reading.bundleID.map(excludedBundleIDs.contains) ?? false
    }

    private func resolution(of kind: String, _ announcedKinds: Set<String>) -> TimeInterval {
        announcedKinds.contains(kind) ? 0 : Self.pollingInterval
    }
}
