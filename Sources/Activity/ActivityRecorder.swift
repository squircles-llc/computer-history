import Foundation
import OSLog
import SQLite3
import Synchronization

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
    nonisolated static let sourceName = "ActivityRecorder"
    /// Every source the log writes rows under: its own, and the ways what plays is read,
    /// which name the spans of what played (`StateReading.method`).
    nonisolated static let writtenSources = [sourceName] + otherSources
    private nonisolated static let otherSources = NowPlayingSource.Method.allCases.map(\.rawValue)
    /// The identifier of a span of kind `unavailable` during which the log itself was not
    /// written: paused, or the app not running.
    nonisolated static let logIdentifier = "activity"
    /// The reason of such a span while the user paused recording, also for the time the app
    /// did not run between a pause at quitting and a pause at the next launch.
    nonisolated static let pausedReason = "paused"
    /// Why a stretch holds nothing: the user deleted what was recorded in it.
    nonisolated static let deletedReason = "deleted"
    /// The reason of such a span for the time the app did not run while recording was on.
    /// The span's value also names the app (`NotRunningValue`).
    nonisolated static let notRunningReason = "notRunning"

    /// The value of a span of the time the app did not run: the reason, and the app.
    nonisolated struct NotRunningValue: Codable, Equatable {
        var reason = ActivityRecorder.notRunningReason
        let bundleID: String
        let applicationName: String

        init(application: ApplicationIdentity) {
            bundleID = application.bundleID
            applicationName = application.name
        }
    }

    private enum Command: Sendable {
        /// Begin the log of a run that began at the date given.
        case start(Date)
        /// Read the sources now. States of `announcedKinds` changed at this very moment
        /// according to the system; the others are found by asking.
        case refresh(announcedKinds: Set<String>, date: Date)
        case event(kind: String, identifier: String?, value: String, date: Date)
        /// Events of one kind that are stored together or not at all.
        case events(kind: String, [(value: String, date: Date)])
        case configure(RecordingConfiguration, date: Date)
        case sound(SoundCaptureStatus, date: Date)
        case stop(Date)
        case discardDeleted
    }

    /// A state that holds, with the span that stands for it in the library.
    struct RecordedReading: Sendable {
        let reading: StateReading
        let spanID: Int64
    }

    private struct PauseValue: Encodable {
        let reason: String
    }

    /// The value of the `unavailable` span of a source the user turned off.
    private struct TurnedOffValue: Encodable {
        let reason = RecordingSwitch.turnedOffReason
    }

    private let library: Library
    private let sources: [any StateSource]
    private let device: DeviceIdentity
    private let counterparts: @Sendable (String) -> [String]?
    private let application: ApplicationIdentity
    private let displaysAreAsleep: @Sendable () -> Bool
    /// What the reads of the sources every `pollingInterval` wait on.
    private let clock: any Clock<Duration>
    /// Told what holds after each read of every source.
    private let onRead: @Sendable ([StateReading]) -> Void
    private let work = OrderedTasks(priority: .utility)
    private let logger = Logger(subsystem: "Activity", category: "ActivityRecorder")

    /// What the log does now, as other parts may read it at any time.
    nonisolated struct Status: Equatable, Sendable {
        /// Whether the log has started and writes, until it stops.
        var isRunning = false
        /// Whether every display slept at the last read, so that nothing on the screen is read.
        var displaysAreAsleep = false
    }

    private let published = Mutex(Status())
    private let onStatusChange: @Sendable (Status) -> Void

    /// What the log does now: set by the log itself as it starts, stops and reads, not when it
    /// is asked to.
    nonisolated var status: Status { published.withLock { $0 } }

    private func publish() {
        let status = Status(isRunning: isRunning && pending.isEmpty, displaysAreAsleep: isRunning && isScreenDark)
        let changed = published.withLock { published in
            defer { published = status }
            return published != status
        }
        if changed { onStatusChange(status) }
    }

    /// One observation can replace several spans. Pending changes refer to the readings
    /// because the row IDs of earlier changes are known only after their commit.
    nonisolated struct Transition: Sendable {
        var ends: [(reading: StateReading, date: Date, resolution: TimeInterval)] = []
        /// `precedesRun` says that the state began before this run of the log, as its source knows.
        var starts: [(reading: StateReading, span: SpanRecord, precedesRun: Bool)] = []
        var reconcileImports = false
        var checkpoint: ActivityCheckpoint?
    }

    /// Keep the row IDs from before the gathered transaction and replay its changes
    /// in order if a commit or an unrelated writer rolls the transaction back.
    private struct Gathered {
        let commit: Library.ActivityCommit
        let previous: [StateReading: Int64]
        var transitions: [Transition] = []
    }

    private var gathered: Gathered?
    private var pending: [Transition] = []
    private var startingAt: Date?
    /// A launch that cannot yet save its checkpoint must still keep the changes
    /// made between the first attempt and the first successful read.
    private var startChanges: [(choices: RecordingConfiguration, date: Date)] = []
    private static let pendingLimit = 64
    /// Changes were lost with their transaction and are not saved yet.
    private var hasLostTransitions = false
    /// Why the log could not write, until it can.
    private var failure: (any Error)?
    private var sound: [StateReading] = []
    private var tracker = SpanTracker()
    private var spanIDs: [StateReading: Int64] = [:]
    private var deviceID: Int64?
    private var isRunning = false
    /// A source can be suspended in a read when the main actor changes the preferences.
    /// The new revision is visible immediately, before its place in the queue is reached.
    private let requested = Mutex(RecordingConfiguration())
    private var applied = RecordingConfiguration()
    private var isCurrent: Bool { configuration.revision == applied.revision }
    private var listening: Set<Int> = []
    /// A delayed frame and a source's own time of onset can predate an earlier write.
    private enum Timeline: Hashable {
        case kind(String)
        case unavailable(String?)

        static func of(_ reading: StateReading) -> Self {
            guard reading.kind == SpanRecord.unavailableKind else { return .kind(reading.kind) }
            return .unavailable(reading.identifier)
        }
    }

    private var lastWritten: [Timeline: Date] = [:]
    private var windowBoundary = Date.distantPast
    private var resumed = Date.distantPast
    /// When this run of the log began.
    private var runStart = Date.distantPast
    private var includedSince: [String: Date] = [:]
    private var lastCheckpoint = Date.distantPast
    /// Whether every display slept at the last read of the sources.
    private var isScreenDark = false
    private var pollingTask: Task<Void, Never>?

    /// - Parameters:
    ///   - clock: What the reads of the sources every `pollingInterval` wait on.
    ///   - displaysAreAsleep: Whether every display sleeps, the test that screen capture
    ///     also waits on.
    ///   - onRead: Told what holds after each read of every source, as the log keeps it: none
    ///     of the excluded apps, and only unavailability while recording is paused.
    ///   - onStatusChange: Told when `status` changes.
    init(
        library: Library, sources: [any StateSource], device: DeviceIdentity = .current, application: ApplicationIdentity = .current,
        counterparts: @escaping @Sendable (String) -> [String]? = { _ in [] }, clock: any Clock<Duration>,
        displaysAreAsleep: @escaping @Sendable () -> Bool, onRead: @escaping @Sendable ([StateReading]) -> Void = { _ in },
        onStatusChange: @escaping @Sendable (Status) -> Void = { _ in }
    ) {
        self.onRead = onRead
        self.onStatusChange = onStatusChange
        self.library = library
        self.sources = sources
        self.device = device
        self.application = application
        self.clock = clock
        self.counterparts = counterparts
        self.displaysAreAsleep = displaysAreAsleep
    }

    /// Has a command performed after those sent before; await the task to wait for it.
    @discardableResult
    private nonisolated func send(_ command: Command) -> Task<Void, Never> {
        work.add { await self.perform(command) }
    }

    /// Begins writing the log. Until `stop`, the sources are read every few seconds and
    /// whenever `refresh` is called. The run begins at `date`, taken when it is asked for, not
    /// when the command comes to be done: what is recorded in between (a frame captured)
    /// belongs to it.
    nonisolated func start(at date: Date = Date()) {
        send(.start(date))
    }

    /// Reads the sources now, because the system announced that states of `kinds` changed.
    nonisolated func refresh(announcing kinds: Set<String> = []) {
        send(.refresh(announcedKinds: kinds, date: Date()))
    }

    nonisolated func soundChanged(to status: SoundCaptureStatus, at date: Date = Date()) {
        send(.sound(status, date: date))
    }

    /// Records something that happened at one moment.
    /// - Parameter bundleID: The app it is about, when it is about one; events of excluded
    ///   apps are not stored.
    nonisolated func record<Value: Encodable>(
        event kind: String, identifier: String?, value: Value, bundleID: String? = nil, at date: Date = Date(),
        under received: RecordingConfiguration? = nil
    ) {
        // An input event can finish after a change of app exclusions. It belongs to the
        // configuration at receipt, also when the event is the end of a typing burst.
        let choices = received ?? configuration
        guard !choices.isPaused, !(bundleID.map(choices.excludedApps.isExcluded) ?? false),
              !choices.turnedOff.contains(where: { $0.eventKind == kind }) else { return }
        send(.event(kind: kind, identifier: identifier, value: StateReading.encoded(value), date: date))
    }

    /// Records events of one kind that belong together, as the parts of one run of
    /// typing do: all of them are stored, in one change of the library, or none.
    /// - Parameter events: Each with the app it is about, its moment, and the choices it
    ///   was received under. When one of them is not to be stored, none is.
    nonisolated func record<Value: Encodable>(
        events kind: String, _ events: [(value: Value, bundleID: String?, date: Date, received: RecordingConfiguration)]
    ) {
        guard !events.isEmpty, events.allSatisfy({ event in
            !event.received.isPaused && !(event.bundleID.map(event.received.excludedApps.isExcluded) ?? false)
                && !event.received.turnedOff.contains(where: { $0.eventKind == kind })
        }) else { return }
        send(.events(kind: kind, events.map { (StateReading.encoded($0.value), $0.date) }))
    }

    nonisolated var configuration: RecordingConfiguration { requested.withLock { $0 } }

    /// Applies the user's choices: while paused nothing is read and the stretch is marked
    /// as not available; apps in `excludedBundleIDs` are left out; a source in `turnedOff`
    /// is not read, and the stretch is marked as not available for it alone.
    /// The input monitor needs the same boundary in the clock of AppKit events.
    @discardableResult
    nonisolated func configure(
        isPaused: Bool, excludedBundleIDs: Set<String>, turnedOff: Set<RecordingSwitch> = [], counterpartsChanged: Bool = false, at date: Date? = nil
    ) -> (date: Date, uptime: TimeInterval) {
        requested.withLock { choices in
            // A finishing read cannot validate its revision between taking the
            // two clocks for this boundary and publishing the new choices.
            let moment = (date: date ?? Date(), uptime: ProcessInfo.processInfo.systemUptime)
            if choices.update(
                isPaused: isPaused, excludedBundleIDs: excludedBundleIDs, turnedOff: turnedOff, counterparts: counterparts, counterpartsChanged: counterpartsChanged
            ) {
                send(.configure(choices, date: moment.date))
            }
            return moment
        }
    }

    /// Ends every open span and stops reading, before quitting or deleting data. `start`
    /// begins again.
    nonisolated func stop(at date: Date = Date()) async {
        await send(.stop(date)).value
    }

    /// A successful deletion leaves neither a checkpoint nor any spans to close.
    nonisolated func discardDeleted() async {
        await send(.discardDeleted).value
    }

    /// Writes and commits what the log holds, also changes that were lost with their
    /// transaction. Returns whether all of it is committed.
    nonisolated func save() async -> Bool {
        await work.add { await self.commitHeld() }.value
    }

    private func commitHeld() async -> Bool {
        do {
            try await writePending()
            try await library.commit()
        } catch {
            reportFailure(error)
            return false
        }
        takeBackLostTransitions()
        return pending.isEmpty && !hasLostTransitions
    }

    /// Returns once everything asked for so far has been written.
    nonisolated func drain() async {
        await submitted().value
    }

    /// Captures the queue's end before the caller returns to the main run loop.
    nonisolated func submitted() -> Task<Void, Never> {
        work.add {}
    }

    /// A failed boundary must keep reports in their files until the log can
    /// store the rule that decides whether to keep them.
    var isReadyForImport: Bool { isRunning && !pending.contains(where: \.reconcileImports) }

    /// Enqueue the observation with the sample. Looking up a previously open
    /// window cannot establish which app was in front when the image was taken.
    nonisolated func frontWindow(_ windows: any StateSource, on display: UInt32, at date: Date) -> Task<FrontWindow.Observation, Never> {
        requested.withLock { choices in
            let revision = choices.revision
            return work.add { await self.windowForFrame(windows, on: display, at: date, revision: revision) }
        }
    }

    private func windowForFrame(_ windows: any StateSource, on display: UInt32, at date: Date, revision: Int) async -> FrontWindow.Observation {
        // A log that failed to start, or had to stop, stores no window, and so no frame.
        if !isRunning, let failure { return .notStored(failure) }
        guard revision == applied.revision, isRunning, isCurrent, !applied.isPaused, !applied.turnedOff.contains(.screen),
              date >= windowBoundary, date >= (lastWritten[.kind(SpanRecord.windowKind)] ?? .distantPast), !displaysAreAsleep() else { return .invalidated }
        do {
            try await writePending()
            guard isCurrent else { return .invalidated }
            let readings = await windows.read()
            guard isCurrent else { return .invalidated }
            let previous = openFrontWindows
            try await record(readings, of: windows.kinds, announcedKinds: [], at: date)
            if openFrontWindows != previous { readWindowText(at: date) }
            if let reading = Self.frontReading(of: readings, on: display) {
                if let id = spanIDs[reading], var window = Self.frontWindow(value: reading.value, id: id) {
                    if let gathered, gathered.previous[reading] != id {
                        let starts = gathered.transitions.reversed().lazy.flatMap { $0.starts }
                        guard let uuid = starts.first(where: { $0.reading == reading })?.span.uuid else { return .invalidated }
                        window.commit = gathered.commit
                        window.replay = { [weak self] in
                            guard let self else { return nil }
                            return await work.add { await self.restoreWindow(uuid) }.value
                        }
                    }
                    return isCurrent ? .observed(window) : .invalidated
                }
            }
            return isCurrent ? .observed(nil) : .invalidated
        } catch {
            reportFailure(error)
            return .notStored(error)
        }
    }

    private var openFrontWindows: Set<StateReading> {
        tracker.open.filter { $0.kind == SpanRecord.windowKind && (try? JSONDecoder().decode(WindowValue.self, from: Data($0.value.utf8)))?.isFront == true }
    }

    /// A picture shows a new page before the sources are read again. Its text begins, and that
    /// of the page before ends, with that picture: else the old text stands for the new page.
    /// The source judges whether it is another page. The picture does not wait for the text.
    private func readWindowText(at date: Date) {
        for source in sources where source.kinds.contains(WindowContentSource.kind) {
            _ = work.add { await self.perform(read: source, at: date) }
        }
    }

    /// A rollback can give the old row number to another window. Only on this
    /// path commit the replay before returning its replacement row number.
    private func restoreWindow(_ uuid: UUID) async -> Int64? {
        do {
            try await writePending()
            try await library.commit()
            return try await library.span(uuid: uuid)?.id
        } catch {
            reportFailure(error)
            return nil
        }
    }

    private static func frontWindow(value: String, id: Int64) -> FrontWindow? {
        (try? JSONDecoder().decode(WindowValue.self, from: Data(value.utf8))).map { FrontWindow(spanID: id, frame: $0.bounds) }
    }

    /// The window in front on a display: the one the user works in when it is there, and
    /// otherwise the one the source says is. `nil` while no recorded window is in front there.
    private static func frontReading(of readings: [StateReading], on display: UInt32) -> StateReading? {
        readings.first { reading in
            guard let window = try? JSONDecoder().decode(WindowValue.self, from: Data(reading.value.utf8)), window.isFront else { return false }
            return window.displayID == display || window.otherDisplayIDs?.contains(display) == true
        } ?? readings.first { $0.frontDisplays.contains(display) }
    }

    /// Reads one source now, writes what changed as of `date`, and returns what holds with
    /// the spans that stand for it. Empty while the log is not being written, and for a
    /// source of what the screen shows while every display sleeps.
    nonisolated func read(_ source: any StateSource, at date: Date) async -> [RecordedReading] {
        await work.add { await self.perform(read: source, at: date) }.value
    }

    private func perform(read source: any StateSource, at date: Date) async -> [RecordedReading] {
        do {
            guard isRunning, isCurrent, isListening(source), !(source.readsScreen && displaysAreAsleep()) else { return [] }
            try await writePending()
            guard isCurrent else { return [] }
            let readings = await source.read()
            guard isCurrent else { return [] }
            try await record(readings, of: source.kinds, announcedKinds: [], at: date)
            guard isCurrent else { return [] }
            return spanIDs.filter { source.kinds.contains($0.key.kind) }
                .map { RecordedReading(reading: $0.key, spanID: $0.value) }
        } catch {
            reportFailure(error)
            return []
        }
    }

    private func perform(_ command: Command) async {
        do {
            switch command {
            case .start(let now):
                guard !isRunning, startingAt == nil else { return }
                startingAt = now
                pollingTask = Task(priority: .utility) { [weak self, clock] in
                    while !Task.isCancelled {
                        try? await clock.sleep(for: .seconds(Self.pollingInterval), tolerance: .seconds(1))
                        if !Task.isCancelled { self?.refresh() }
                    }
                }
                try await begin(at: now, observingAt: now)
            case .sound(let status, let date):
                let previous = Set(sound)
                sound = SoundStateSource.readings(for: status)
                guard isRunning, !applied.isPaused else { return }
                let kinds = SoundStateSource.announcedKinds
                let others = tracker.open.filter { kinds.contains($0.kind) && !previous.contains($0) }
                try await record(sound + others, of: kinds, announcedKinds: kinds, at: date)
            case .refresh(let announcedKinds, let date):
                if let startingAt { return try await begin(at: startingAt, observingAt: date) }
                guard isRunning else { return }
                try await refresh(announcedKinds: announcedKinds, at: date)
            case .event(let kind, let identifier, let value, let date):
                guard isRunning, let deviceID else { return }
                let moment = max(date, lastWritten[.kind(kind)] ?? .distantPast)
                try await library.insert(EventRecord(
                    kind: kind, deviceID: deviceID, date: moment, identifier: identifier, value: value, source: Self.sourceName
                ))
                lastWritten[.kind(kind)] = moment
            case .events(let kind, let events):
                guard isRunning, let deviceID else { return }
                var moment = lastWritten[.kind(kind)] ?? .distantPast
                try await library.insert(events.map { event in
                    moment = max(event.date, moment)
                    return EventRecord(kind: kind, deviceID: deviceID, date: moment, identifier: nil, value: event.value, source: Self.sourceName)
                })
                lastWritten[.kind(kind)] = moment
            case .configure(let choices, let date):
                if let startingAt {
                    startChanges.append((choices, date))
                    try await begin(at: startingAt, observingAt: date)
                } else {
                    try await apply(choices, at: date, readingSources: true)
                }
            case .discardDeleted:
                startChanges.removeAll()
                pending.removeAll()
                gathered = nil
                hasLostTransitions = false
                tracker = SpanTracker()
                spanIDs.removeAll()
                lastWritten.removeAll()
                // A log that had to stop still cannot write.
                if isRunning { failure = nil }
                resumed = Date()
            case .stop(let date):
                pollingTask?.cancel()
                pollingTask = nil
                startingAt = nil
                if let last = startChanges.last {
                    startChanges.removeAll()
                    try await apply(last.choices, at: last.date, readingSources: false)
                }
                guard isRunning else { return }
                isRunning = false
                publish()
                updateListeners()
                let now = max(date, lastWritten.values.max() ?? .distantPast)
                let kinds = Set(tracker.open.map(\.kind))
                try await record([], of: kinds, announcedKinds: kinds, at: now, checkpoint: ActivityCheckpoint(date: now, resolution: 0))
            }
        } catch {
            reportFailure(error)
        }
    }

    private func apply(_ choices: RecordingConfiguration, at date: Date, readingSources: Bool) async throws {
        let previous = Set(rules)
        let changed = applied.turnedOff.symmetricDifference(choices.turnedOff)
        let affectsReports = applied.isPaused != choices.isPaused || applied.exclusionsRevision != choices.exclusionsRevision
            || !changed.isDisjoint(with: RecordingSwitch.imported)
        let switched = sources.filter { $0.recordingSwitch.map(changed.contains) ?? false }.flatMap(\.kinds)
        if applied.exclusionsRevision != choices.exclusionsRevision {
            for app in applied.excludedApps.identifiers.subtracting(choices.excludedApps.identifiers) { includedSince[app] = date }
            for source in sources { source.setExcludedApps(choices.excludedApps) }
            windowBoundary = date
        }
        if applied.isPaused != choices.isPaused {
            windowBoundary = date
            if !choices.isPaused { resumed = date }
        }
        applied = choices
        guard isRunning else { return }
        updateListeners()
        try await applyBoundary(at: date, replacing: previous, reconcileImports: affectsReports)
        for kind in switched where kind != SpanRecord.unavailableKind {
            lastWritten[.kind(kind)] = max(date, lastWritten[.kind(kind)] ?? .distantPast)
        }
        if readingSources {
            try await refresh(announcedKinds: Set(switched).union([SpanRecord.unavailableKind]), at: date)
        }
    }

    /// Retry recovery at the original launch time. Starting the timer before recovery
    /// also gives the first observation the same retry as every later one.
    private func begin(at now: Date, observingAt date: Date) async throws {
        try await writePending()
        let deviceID = try await library.deviceID(identifier: device.identifier, model: device.model)
        self.deviceID = deviceID
        try await library.resumeActivity(
            at: now, deviceID: deviceID, isPaused: applied.isPaused, turnedOff: applied.turnedOff, source: Self.sourceName,
            otherSources: Self.otherSources, excludedApps: applied.excludedApps, application: application
        )
        startingAt = nil
        failure = nil
        runStart = now
        lastCheckpoint = now
        isRunning = true
        updateListeners()
        // Store every rule at the time it changed. The sources can only say what
        // holds at the time of the successful read. A failed boundary stays queued.
        let changes = startChanges
        startChanges.removeAll()
        do { try await applyBoundary(at: now, reconcileImports: true) }
        catch { reportFailure(error) }
        for change in changes {
            do { try await apply(change.choices, at: change.date, readingSources: false) }
            catch { reportFailure(error) }
        }
        guard isRunning, pending.isEmpty else { return }
        try await refresh(announcedKinds: [], at: date)
    }

    /// A damaged or incompatible file needs reopening. Keep retries of a temporary
    /// failure bounded too. Only explicit changes of rules or audio can add to the
    /// queue while polling waits for a failed write.
    private func reportFailure(_ error: any Error) {
        let code = (error as? SQLiteError).map { $0.code & 0xff }
        let cannotContinue = code == SQLITE_CORRUPT || code == SQLITE_NOTADB || code == SQLITE_SCHEMA
            || pending.count + startChanges.count >= Self.pendingLimit
        if cannotContinue {
            pollingTask?.cancel()
            pollingTask = nil
            startingAt = nil
            isRunning = false
            updateListeners()
            publish()
            logger.fault("Activity log stopped until next launch: \(String(describing: error))")
        } else if failure == nil {
            logger.error("Activity log waiting to retry a write: \(String(describing: error))")
        }
        failure = error
    }

    private func isListening(_ source: any StateSource) -> Bool {
        isRunning && !applied.isPaused && !(source.recordingSwitch.map(applied.turnedOff.contains) ?? false)
    }

    private func updateListeners() {
        for (index, source) in sources.enumerated() {
            if !isListening(source) {
                if listening.remove(index) != nil { source.stopListening() }
            } else if isCurrent, listening.insert(index).inserted {
                source.startListening { [weak self] kinds in self?.refresh(announcing: kinds) }
            }
        }
    }

    private var rules: [StateReading] {
        let off = applied.isPaused ? applied.turnedOff.intersection(RecordingSwitch.imported) : applied.turnedOff
        var readings = off.sorted { $0.rawValue < $1.rawValue }.map { source in
            StateReading(kind: SpanRecord.unavailableKind, identifier: source.logIdentifier, value: TurnedOffValue())
        }
        if applied.isPaused {
            readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: Self.logIdentifier, value: PauseValue(reason: Self.pausedReason)))
        }
        readings += applied.excludedApps.identifiers.map { StateReading(kind: SpanRecord.exclusionKind, identifier: $0) }
        return readings
    }

    /// Close states at the instant of the change even if a later change has already
    /// superseded it. No new observation belongs between two such queued changes.
    private func applyBoundary(at date: Date, replacing previous: Set<StateReading> = [], reconcileImports: Bool) async throws {
        var readings = rules
        if !applied.isPaused {
            let stopped = Set(sources.filter { !isListening($0) }.flatMap(\.kinds))
            readings += tracker.open.filter { reading in
                if reading.kind == SpanRecord.exclusionKind { return false }
                if reading.kind != SpanRecord.unavailableKind { return !stopped.contains(reading.kind) }
                // Other sources also report unavailability, independently of the switches.
                return !previous.contains(reading)
                    && !(reading.identifier == NowPlayingSource.identifier && applied.turnedOff.contains(.nowPlaying))
            }
        }
        let kinds = Set(tracker.open.map(\.kind)).union([SpanRecord.unavailableKind, SpanRecord.exclusionKind])
        try await record(readings, of: kinds, announcedKinds: kinds, at: date, reconcileImports: reconcileImports)
    }

    private func refresh(announcedKinds: Set<String>, at date: Date) async throws {
        guard deviceID != nil, isCurrent else { return }
        try await writePending()
        var kinds = SoundStateSource.announcedKinds
        var readings = rules + (applied.isPaused ? [] : sound)
        var announcedKinds = announcedKinds
        // While every display sleeps the screen shows nothing, so nothing on it is read
        // and the states of what it showed end. When the system announces that the
        // displays slept or woke, they end or begin again at that very moment.
        let wasScreenDark = isScreenDark
        isScreenDark = displaysAreAsleep()
        publish()
        if isScreenDark != wasScreenDark, announcedKinds.contains(SessionStateSource.displaysAsleepKind) {
            announcedKinds.formUnion(sources.filter(\.readsScreen).flatMap(\.kinds))
        }
        for source in sources {
            kinds.formUnion(source.kinds)
            guard isListening(source), !(isScreenDark && source.readsScreen) else { continue }
            guard isCurrent else { return }
            let states = await source.read()
            guard isCurrent else { return }
            // A later source may suspend until after the next exclusion. Keep
            // the completed window observation at the time it was made.
            if source.kinds.contains(SpanRecord.windowKind) {
                try await record(states, of: [SpanRecord.windowKind], announcedKinds: announcedKinds, at: date)
                kinds.remove(SpanRecord.windowKind)
            }
            readings += states
        }
        guard isCurrent else { return }
        try await record(readings, of: kinds, announcedKinds: announcedKinds, at: date)
        guard isCurrent else { return }
        onRead(readings.filter { $0.kind != SpanRecord.exclusionKind && !isExcluded($0) })
        if date.timeIntervalSince(lastCheckpoint) >= Self.checkpointInterval {
            try await library.setActivityCheckpoint(ActivityCheckpoint(date: date, resolution: Self.checkpointInterval))
            lastCheckpoint = date
        }
    }

    /// Writes the difference between what held for `kinds` and what holds now.
    private func record(
        _ readings: [StateReading], of kinds: Set<String>, announcedKinds: Set<String>, at date: Date,
        reconcileImports: Bool = false, checkpoint: ActivityCheckpoint? = nil
    ) async throws {
        guard let deviceID else { return }
        let readings = readings.filter { !isExcluded($0) }
        let changes = tracker.update(to: readings, kinds: kinds)
        guard !changes.isEmpty || reconcileImports || checkpoint != nil else { return }
        var transition = Transition(reconcileImports: reconcileImports, checkpoint: checkpoint)
        // A replacement can report an onset earlier than this observation.
        // Its predecessor ends at that onset, before either time is written.
        var starts: [(reading: StateReading, date: Date)] = []
        var replacements: [Timeline: Date] = [:]
        for case .begin(let reading) in changes {
            let key = Timeline.of(reading)
            let included = reading.bundleID.flatMap(ExcludedApps.reportedIdentifier).flatMap { includedSince[$0] } ?? .distantPast
            let start = max(min(reading.began ?? date, date), lastWritten[key] ?? .distantPast, resumed, included)
            starts.append((reading, start))
            if reading.began != nil { replacements[key] = min(replacements[key] ?? start, start) }
        }
        for case .end(let reading) in changes {
            let key = Timeline.of(reading)
            let end = replacements[key] ?? max(date, lastWritten[key] ?? .distantPast)
            let uncertainty = replacements[key] == nil ? resolution(of: reading.kind, announcedKinds) : 0
            transition.ends.append((reading, end, uncertainty))
            lastWritten[key] = end
        }
        for (reading, start) in starts.sorted(by: { $0.date < $1.date }) {
            transition.starts.append((reading, SpanRecord(
                kind: reading.kind, deviceID: deviceID, startDate: start, endDate: nil,
                resolution: reading.began == nil ? resolution(of: reading.kind, announcedKinds) : 0,
                identifier: reading.identifier, value: reading.value, source: reading.method ?? Self.sourceName
            ), reading.began != nil && start < runStart))
            lastWritten[.of(reading)] = start
        }
        pending.append(transition)
        try await writePending()
    }

    /// Keep the exact dates, including a switch changed twice between reads. Ordinary
    /// polling waits for a successful retry before collecting another observation.
    private func writePending() async throws {
        guard let deviceID else { return }
        takeBackLostTransitions()
        guard !pending.isEmpty else { return }
        defer { publish() }
        while let transition = pending.first {
            let result = try await library.recordActivity(transition, deviceID: deviceID, open: spanIDs, after: gathered?.commit, wasLost: hasLostTransitions)
            if let commit = result.commit {
                if gathered?.commit !== commit { gathered = Gathered(commit: commit, previous: spanIDs) }
                gathered?.transitions.append(transition)
            } else {
                gathered = nil
            }
            spanIDs = result.ids
            pending.removeFirst()
        }
        hasLostTransitions = false
        failure = nil
    }

    /// Changes that were lost with their transaction wait to be written again.
    private func takeBackLostTransitions() {
        guard let gathered, gathered.commit.outcome != .gathering else { return }
        self.gathered = nil
        guard gathered.commit.outcome == .rolledBack else { return }
        pending.insert(contentsOf: gathered.transitions, at: 0)
        spanIDs = gathered.previous
        hasLostTransitions = true
    }

    private func isExcluded(_ reading: StateReading) -> Bool {
        reading.bundleID.map(applied.excludedApps.isExcluded) ?? false
    }

    private func resolution(of kind: String, _ announcedKinds: Set<String>) -> TimeInterval {
        announcedKinds.contains(kind) ? 0 : Self.pollingInterval
    }
}
