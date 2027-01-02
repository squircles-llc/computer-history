import CoreAudio
import Foundation
import OSLog
import Synchronization

extension Notification.Name {
    /// Posted by `AudioCaptureController` when what is recorded, or what cannot be, changed.
    static let soundStatusDidChange = Notification.Name("AudioCaptureController.statusDidChange")
}

/// Starts and stops the recording of sound in line with the preferences, the permissions
/// and the devices: what each app plays, and what the Mac plays for no app, through
/// `SystemSoundTaps`, and the microphones that `MicrophoneChoice` chooses, each through a
/// `MicrophoneInput`. While Audio is off or recording is paused, nothing is open and nothing
/// runs.
///
/// Each process in Core Audio's list goes to the source of the app it works for
/// (`AudioProcess.owner`), or to the source of no app; this app's own processes and the
/// excluded apps' go to none. The processes are given out again whenever the list or the
/// excluded apps change. From the moment an app is excluded, nothing more of what it plays is
/// written: its track ends with the last second the recorder has closed.
final class AudioCaptureController {
    /// How often the microphones in use are looked up while sound is recorded. Of a
    /// process's running state Core Audio announces only whether it runs at all, not in
    /// which direction, so an app that plays sound and then opens a microphone would go
    /// unseen; it is asked instead. One look takes about 5 ms and 0.6 ms of processor time.
    /// The recorder's latency is longer than this and its tolerance together.
    nonisolated static let microphoneCheckInterval: Duration = .seconds(2)
    nonisolated static let microphoneCheckTolerance: Duration = .milliseconds(500)

    private(set) var status = SoundCaptureStatus()
    /// Whether the recorder saves what it hears.
    private var storage = CapturePipeline.Storage.storing
    private var storageTask: Task<Void, Never>?
    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let sources: SoundSources
    private let clock: any Clock<Duration>
    private let recorder: SoundRecorder
    private let onStatusChange: (SoundCaptureStatus) -> Void
    private let tap: any SystemSoundInput
    private var microphones: [String: any MicrophoneRecording] = [:]
    /// The last look that found no excluded app listening. What the microphones heard
    /// after it may already be the excluded app's.
    private var lastClearLook: (hostTime: UInt64, date: Date)
    /// Since when the microphones are left out because an excluded app is listening.
    private var microphonesLeftOutSince: Date?
    /// Whether the last look found a microphone. Opening it can fail.
    private var hasMicrophone: Bool?
    /// Only a successful start establishes a tap for the current output.
    /// Process assignments can still succeed on the previous device.
    private var isTapping = false
    /// Device callbacks can already be in flight when an input is closed. Retiring a
    /// run and submitting samples from it must have a single order.
    private nonisolated final class Run: Sendable {
        private let accepting = Mutex(true)

        func stop() {
            accepting.withLock { $0 = false }
        }

        func sink(for source: SoundSource, recorder: SoundRecorder) -> AudioDeviceInput.Sink {
            { [self] samples, sampleRate, hostTime in
                accepting.withLock { active in
                    if active { recorder.submit(samples, from: source, sampleRate: sampleRate, hostTime: hostTime) }
                }
            }
        }

        func sink(recorder: SoundRecorder) -> SystemSoundInput.Sink {
            { [self] source, samples, sampleRate, hostTime in
                accepting.withLock { active in
                    if active { recorder.submit(samples, from: source, sampleRate: sampleRate, hostTime: hostTime) }
                }
            }
        }
    }

    private var run: Run?
    private var isRunning: Bool { run != nil }
    private var finishing: Task<Void, Never>?
    /// The run's sink for what this app played, while sound is recorded.
    private nonisolated let playedSink = Mutex<AudioDeviceInput.Sink?>(nil)
    private let counterparts: @Sendable (String) -> [String]?
    private var excludedBundleIDs: Set<String> = []
    private var excludedApps = ExcludedApps.none
    private var checkTask: Task<Void, Never>?
    /// The ways to stop listening to the devices and processes.
    private var listeners: [() -> Void] = []
    private var observers: [any NSObjectProtocol] = []
    private let logger = Logger(subsystem: "Sound", category: "AudioCaptureController")

    /// - Parameters:
    ///   - permissions: Asked whether sound may be recorded, and to ask the user for the microphone.
    ///   - sources: The Mac's sound and its microphones.
    ///   - clock: What the recording's periodic work waits on.
    ///   - settled: Where the recorder notes up to when its tracks are settled, for the transcription.
    ///   - onSoundWritten: Called with a sound's identifier each time more of its file is on disk: a fragment of it, or its end.
    ///   - onStatusChange: Receives the initial state and each change of what is recorded, or what cannot be.
    init(
        library: Library, preferences: Preferences, permissions: PermissionMonitor, sources: SoundSources, clock: any Clock<Duration>,
        counterparts: @escaping @Sendable (String) -> [String]? = { _ in [] }, settled: SettledSound = SettledSound(),
        onSoundWritten: @escaping @Sendable (Int64) -> Void, onStatusChange: @escaping (SoundCaptureStatus) -> Void
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.sources = sources
        self.counterparts = counterparts
        self.onStatusChange = onStatusChange
        tap = sources.makeSystemSoundInput()
        self.clock = clock
        lastClearLook = (sources.hostTime(), Date())
        let (storageChanges, storageChange) = AsyncStream.makeStream(of: CapturePipeline.Storage.self, bufferingPolicy: .bufferingNewest(1))
        recorder = SoundRecorder(
            library: library, clock: clock, hostTime: sources.hostTime, settled: settled, onStorageChange: { storageChange.yield($0) },
            onSoundWritten: onSoundWritten
        )
        storageTask = Task { [weak self] in
            for await storage in storageChanges {
                self?.storage = storage
                self?.publishStatus()
            }
        }
        onStatusChange(status)
        let center = NotificationCenter.default
        // A permission given or taken away changes what can be recorded.
        observers.append(center.addObserver(forName: .permissionsDidChange, object: permissions, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.permissionsDidChange() }
        })
        observers.append(center.addObserver(forName: ResponsibleApp.didIdentifyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.processWasIdentified() }
        })
    }

    #if DEBUG || TESTABLE_BUILD
    /// Lets the stage show a failure as the recorder reports it.
    func show(_ storage: CapturePipeline.Storage) {
        self.storage = storage
        publishStatus()
    }
    #endif

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        storageTask?.cancel()
    }

    var isSuspended = false {
        didSet { if isSuspended { synchronize() } }
    }

    /// Whether sound is wanted: Audio is on and recording is not paused.
    private var isWanted: Bool { !isSuspended && preferences.isRecordingEnabled && preferences.audioRecording.isOn }

    /// Retire the sinks synchronously, and end the tracks of apps just excluded. Closing the
    /// taps can wait on the window server.
    /// `counterpartsChanged`: an app's counterparts changed (`AppCounterparts`), so the
    /// excluded apps are worked out again.
    func retireInputsIfNeeded(counterpartsChanged: Bool = false) {
        applyExclusions(counterpartsChanged: counterpartsChanged)
        if !isWanted { run?.stop() }
    }

    /// Takes the excluded apps of the preferences: their processes go to no source from now
    /// on, their tracks end, and the tracks of apps no longer excluded are kept again.
    private func applyExclusions(settling: Bool = false, counterpartsChanged: Bool = false) {
        let changed = counterpartsChanged || excludedBundleIDs != preferences.excludedBundleIDs
        guard changed || settling else { return }
        if changed {
            excludedBundleIDs = preferences.excludedBundleIDs
            excludedApps = ExcludedApps(excludedBundleIDs, counterparts: counterparts)
            recorder.exclude(excludedApps, at: sources.hostTime())
        }
        guard isRunning else { return }
        updateMicrophones(openNew: !settling && isWanted)
        if changed { reassign() }
    }

    /// Brings the recording of sound in line with the preferences. Called at launch and
    /// whenever they change.
    func synchronize() {
        applyExclusions()
        guard isWanted else {
            stopInputs()
            publishStatus()
            return
        }
        if !isRunning {
            let run = Run()
            self.run = run
            recorder.start()
            playedSink.withLock { $0 = run.sink(for: .played, recorder: recorder) }
            lastClearLook = (sources.hostTime(), Date())
            observeDevicesAndProcesses()
            startTap()
            // With permission, make the first report about both inputs at once. Otherwise
            // a grant starts the microphone through permissionsDidChange().
            if permissions.isGranted(.microphone) { updateMicrophones() }
            checkTask = Task { [weak self, permissions, clock] in
                guard !Task.isCancelled else { return }
                // The Mac's sound can recover while the microphone request waits for an answer.
                async let _ = permissions.ask(.microphone)
                while !Task.isCancelled {
                    try? await clock.sleep(for: Self.microphoneCheckInterval, tolerance: Self.microphoneCheckTolerance)
                    guard !Task.isCancelled else { return }
                    if self?.isTapping == false { self?.startTap() }
                    self?.updateMicrophones()
                }
            }
        }
        publishStatus()
    }

    /// Returns once what the recorder was given before is written, and the tracks of apps
    /// just excluded have ended.
    func settle() async {
        applyExclusions(settling: true)
        await recorder.settle()
    }

    /// Stops recording sound and finishes the file being written. `synchronize` starts again.
    func stop() async {
        stopInputs()
        publishStatus()
        await finishing?.value
    }

    private func stopInputs() {
        guard let run else { return }
        run.stop()
        // Settling or stopping closes even the seconds younger than the latency.
        // Take the last look after the last buffer, without opening a new device.
        if !microphones.isEmpty { _ = chooseMicrophones() }
        self.run = nil
        playedSink.withLock { $0 = nil }
        checkTask?.cancel()
        checkTask = nil
        stopObservingDevicesAndProcesses()
        tap.stop()
        for microphone in microphones.values { microphone.stop() }
        microphones = [:]
        microphonesLeftOutSince = nil
        hasMicrophone = nil
        isTapping = false
        finishing = recorder.finishRecording()
    }

    /// Records what this app played, on its own track, while sound is recorded: the Mac's
    /// track leaves this app out, and the microphone may have heard it through the speakers.
    /// What was played comes from any thread, so it goes through the run's sink like a device's
    /// samples, and none is taken once the run is retired.
    nonisolated func record(_ played: [PlayedSound]) {
        guard let sink = playedSink.withLock({ $0 }) else { return }
        for piece in played {
            sink(piece.samples, Double(SoundTrack.sampleRate), piece.hostTime)
        }
    }

    /// Makes the taps again, with the processes of the moment. While they run, the new ones
    /// take over without a gap.
    private func startTap() {
        guard let run else { return }
        isTapping = false
        let processes = currentProcesses()
        do {
            try tap.start(
                processes, sink: run.sink(recorder: recorder),
                onChange: { [weak self] in
                    guard let self, self.run === run else { return }
                    self.startTap()
                    self.publishStatus()
                }
            )
            isTapping = true
        } catch {
            logger.error("Could not record the Mac's sound: \(String(describing: error))")
        }
    }

    /// Gives the processes of the moment to their sources in the running taps. Taps that
    /// cannot be changed are made again.
    private func reassign() {
        guard isRunning else { return }
        let processes = currentProcesses()
        do {
            try tap.assign(processes)
        } catch {
            logger.error("Could not change which processes the recording of the Mac's sound takes: \(String(describing: error))")
            startTap()
            publishStatus()
        }
    }

    /// It became known which app a process works for, whose sound was no app's until then: it
    /// goes to the app's track from now on, or to none when the app is excluded.
    private func processWasIdentified() {
        guard isRunning else { return }
        reassign()
        updateMicrophones()
    }

    /// Each source's processes now, in Core Audio's list (`assignment`).
    private func currentProcesses() -> [SoundSource: [AudioObjectID]] {
        Self.assignment(sources.processes(), ownProcessID: ProcessInfo.processInfo.processIdentifier, excluding: excludedApps)
    }

    /// Which source each process goes to: the app it works for, or no app's when it works for
    /// none. This app's processes and those of the excluded apps go to none.
    nonisolated static func assignment(
        _ processes: [(AudioObjectID, AudioProcess.Owner)], ownProcessID: pid_t, excluding excludedApps: ExcludedApps
    ) -> [SoundSource: [AudioObjectID]] {
        var assignment: [SoundSource: [AudioObjectID]] = [:]
        for (object, owner) in processes where !AudioProcess.isLeftOut(owner, ownProcessID: ownProcessID, excluding: excludedApps) {
            let source = owner.app?.bundleID.map(SoundSource.application) ?? .system
            assignment[source, default: []].append(object)
        }
        return assignment
    }

    /// Leave out microphone sound back to the last clear look. An excluded app
    /// may have started listening at any time since then.
    private func chooseMicrophones() -> [MicrophoneDevice] {
        let look = (hostTime: sources.hostTime(), date: Date())
        let granted = permissions.isGranted(.microphone)
        let choice = granted || !microphones.isEmpty ? sources.microphoneChoice(excludedApps.identifiers) : .record([])
        switch choice {
        case .leftOut:
            hasMicrophone = nil
            if microphonesLeftOutSince == nil {
                recorder.leaveOut(.microphone, from: lastClearLook.hostTime)
                microphonesLeftOutSince = lastClearLook.date
            }
            recorder.checkedMicrophone(through: nil)
            return []
        case .record(let devices):
            hasMicrophone = granted ? !devices.isEmpty : nil
            if microphonesLeftOutSince != nil {
                recorder.keep(.microphone, from: look.hostTime)
                microphonesLeftOutSince = nil
            }
            lastClearLook = look
            let watchesUse = granted && !devices.isEmpty && !excludedApps.identifiers.isEmpty
            recorder.checkedMicrophone(through: watchesUse ? look.hostTime : nil)
            return granted ? devices : []
        }
    }

    private func updateMicrophones(openNew: Bool = true) {
        guard let run else { return }
        let chosen = chooseMicrophones()
        let chosenIDs = Set(chosen.map(\.uid))
        for (uid, microphone) in microphones where !chosenIDs.contains(uid) || microphone.device != chosen.first(where: { $0.uid == uid }) {
            microphone.stop()
            microphones[uid] = nil
            recorder.remove(.microphone(uid))
        }
        // A deletion can close a microphone, but opening a device is a recording decision.
        for device in chosen where openNew && microphones[device.uid] == nil {
            let input = sources.makeMicrophoneInput(device)
            let source = SoundSource.microphone(device.uid)
            do {
                try input.start(
                    sink: run.sink(for: source, recorder: recorder),
                    onInterruption: { [weak self, weak input] in
                        guard let self, self.run === run, self.microphones[device.uid] === input else { return }
                        self.restartMicrophone(device.uid)
                    }
                )
                microphones[device.uid] = input
            } catch {
                logger.error("Could not record the microphone \(device.name): \(error.localizedDescription)")
            }
        }
        publishStatus()
    }

    /// A microphone's device changed its format or went away: it is opened again at once,
    /// if it is still chosen.
    private func restartMicrophone(_ uid: String) {
        microphones[uid]?.stop()
        microphones[uid] = nil
        recorder.remove(.microphone(uid))
        updateMicrophones()
    }

    /// The taps are made again when the Mac's output changes, since they stay with the output
    /// device they were made on. A process comes into Core Audio's list when it first uses
    /// sound, which may be long after it launched and is before it first plays, and an object
    /// of the list can later stand for another process, so the processes are given out again
    /// at each change of the list.
    private func observeDevicesAndProcesses() {
        guard let run else { return }
        let output = sources.listen(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            guard let self, self.run === run else { return }
            self.startTap()
            self.publishStatus()
        }
        let processes = sources.listen(kAudioHardwarePropertyProcessObjectList) { [weak self] in
            guard let self, self.run === run else { return }
            self.reassign()
        }
        listeners = [output, processes].compactMap { $0 }
    }

    private func stopObservingDevicesAndProcesses() {
        for stop in listeners { stop() }
        listeners = []
    }

    /// Reconcile inputs with the new permissions before announcing what records. A tap
    /// started without permission hears nothing until it is made again.
    private func permissionsDidChange() {
        let before = status
        if isRunning, before.systemSoundPermission != .allowed, permissions.isGranted(.systemAudio) { startTap() }
        if isRunning, before.microphonePermission != permissions.state(of: .microphone) {
            updateMicrophones()
        } else {
            publishStatus()
        }
    }

    private func publishStatus() {
        let current = SoundCaptureStatus(
            isOn: isRunning, isTappingMacSound: isTapping, hasMicrophone: hasMicrophone, microphones: microphones.values.map(\.device).sorted { $0.uid < $1.uid },
            microphonesLeftOutSince: microphonesLeftOutSince,
            microphonePermission: permissions.state(of: .microphone), systemSoundPermission: permissions.state(of: .systemAudio),
            storage: storage
        )
        guard current != status else { return }
        status = current
        onStatusChange(current)
        NotificationCenter.default.post(name: .soundStatusDidChange, object: self)
    }
}
