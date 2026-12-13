import CoreAudio
import Foundation
import OSLog
import Synchronization

extension Notification.Name {
    /// Posted by `AudioCaptureController` when what is recorded, or what cannot be, changed.
    static let soundStatusDidChange = Notification.Name("AudioCaptureController.statusDidChange")
}

/// Starts and stops the recording of sound in line with the preferences, the permissions
/// and the devices: the Mac's sound through `SystemSoundTap`, and the microphones that
/// `MicrophoneChoice` chooses, each through a `MicrophoneInput`. While Audio is
/// off or recording is paused, nothing is open and nothing runs.
final class AudioCaptureController {
    /// How often the microphones in use are looked up while sound is recorded. Of a
    /// process's running state Core Audio announces only whether it runs at all, not in
    /// which direction, so an app that plays sound and then opens a microphone would go
    /// unseen; it is asked instead. One look takes about 5 ms and 0.6 ms of processor time.
    /// The recorder's latency is longer than this and its tolerance together.
    nonisolated static let microphoneCheckInterval: Duration = .seconds(2)
    nonisolated static let microphoneCheckTolerance: Duration = .milliseconds(500)

    private(set) var status = SoundCaptureStatus()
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
    /// Whether the tap of the Mac's sound started and is open.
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
    }

    private var run: Run?
    private var isRunning: Bool { run != nil }
    private var finishing: Task<Void, Never>?
    /// The run's sink for what this app played, while sound is recorded.
    private nonisolated let playedSink = Mutex<AudioDeviceInput.Sink?>(nil)
    private let counterparts: @Sendable (String) -> [String]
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
    ///   - onSoundWritten: Called with a sound's identifier each time more of its file is on disk: a fragment of it, or its end.
    ///   - onStatusChange: Receives the initial state and each change of what is recorded, or what cannot be.
    init(
        library: Library, preferences: Preferences, permissions: PermissionMonitor, sources: SoundSources, clock: any Clock<Duration>,
        counterparts: @escaping @Sendable (String) -> [String] = { _ in [] },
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
        recorder = SoundRecorder(library: library, clock: clock, hostTime: sources.hostTime, onSoundWritten: onSoundWritten)
        onStatusChange(status)
        let center = NotificationCenter.default
        // A permission given or taken away changes what can be recorded.
        observers.append(center.addObserver(forName: .permissionsDidChange, object: permissions, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.permissionsDidChange() }
        })
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    var isSuspended = false {
        didSet { if isSuspended { synchronize() } }
    }

    /// Whether sound is wanted: Audio is on and recording is not paused.
    private var isWanted: Bool { !isSuspended && preferences.isRecordingEnabled && preferences.audioRecording.isOn }

    /// Retire the sinks synchronously. Closing the tap can wait on the window server.
    func retireInputsIfNeeded() {
        if !isWanted || excludedBundleIDs != preferences.excludedBundleIDs { run?.stop() }
    }

    /// Brings the recording of sound in line with the preferences. Called at launch and
    /// whenever they change.
    func synchronize() {
        guard isWanted else {
            stopInputs()
            publishStatus()
            return
        }
        if excludedBundleIDs != preferences.excludedBundleIDs {
            stopInputs()
            excludedBundleIDs = preferences.excludedBundleIDs
            excludedApps = ExcludedApps(excludedBundleIDs, counterparts: counterparts)
        }
        if !isRunning {
            let run = Run()
            self.run = run
            recorder.start()
            playedSink.withLock { $0 = run.sink(for: .played, recorder: recorder) }
            lastClearLook = (sources.hostTime(), Date())
            startTap()
            observeDevicesAndProcesses()
            // With permission, make the first report about both inputs at once. Otherwise
            // a grant starts the microphone through permissionsDidChange().
            if permissions.isGranted(.microphone) { updateMicrophones() }
            checkTask = Task { [weak self, permissions, clock] in
                // Asking for the microphone shows the system's request once.
                guard !Task.isCancelled else { return }
                await permissions.ask(.microphone)
                while !Task.isCancelled {
                    try? await clock.sleep(for: Self.microphoneCheckInterval, tolerance: Self.microphoneCheckTolerance)
                    guard !Task.isCancelled else { return }
                    self?.updateMicrophones()
                }
            }
        }
        publishStatus()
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

    /// Makes the tap again, with the excluded apps of the moment.
    private func startTap() {
        guard let run else { return }
        isTapping = false
        do {
            try tap.start(
                excluding: excludedApps.identifiers,
                sink: run.sink(for: .system, recorder: recorder),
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

    /// Leaves out of the running tap the processes of the excluded apps of the moment. A tap
    /// that cannot be changed is made again.
    private func excludeFromTap() {
        do {
            try tap.exclude(excludedApps.identifiers)
        } catch {
            logger.error("Could not change what the recording of the Mac's sound leaves out: \(String(describing: error))")
            startTap()
            publishStatus()
        }
    }

    /// Opens the microphones that are chosen now, and closes the others. While an excluded
    /// app listens, none is open, and the microphone track is left out back to the last
    /// look that found none listening, since the app may have begun at any time after it.
    private func updateMicrophones() {
        guard let run else { return }
        let look = (hostTime: sources.hostTime(), date: Date())
        let allowed = permissions.isGranted(.microphone)
        let choice = allowed ? sources.microphoneChoice(excludedApps.identifiers) : .record([])
        let chosen: [MicrophoneDevice]
        switch choice {
        case .leftOut:
            chosen = []
            hasMicrophone = nil
            if microphonesLeftOutSince == nil {
                recorder.leaveOut(.microphone, from: lastClearLook.hostTime)
                microphonesLeftOutSince = lastClearLook.date
            }
        case .record(let devices):
            chosen = devices
            hasMicrophone = allowed ? !devices.isEmpty : nil
            if microphonesLeftOutSince != nil {
                recorder.keep(.microphone, from: look.hostTime)
                microphonesLeftOutSince = nil
            }
            lastClearLook = look
        }
        let chosenIDs = Set(chosen.map(\.uid))
        for (uid, microphone) in microphones where !chosenIDs.contains(uid) || microphone.device != chosen.first(where: { $0.uid == uid }) {
            microphone.stop()
            microphones[uid] = nil
            recorder.remove(.microphone(uid))
        }
        for device in chosen where microphones[device.uid] == nil {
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

    /// The tap is made again when the Mac's output changes, since it stays with the output
    /// device it was made on. A process comes into Core Audio's list when it first uses
    /// sound, which may be long after it launched, and an object of the list can later
    /// stand for another process, so what the tap leaves out is chosen again at each change
    /// of the list.
    private func observeDevicesAndProcesses() {
        guard let run else { return }
        let output = sources.listen(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            guard let self, self.run === run else { return }
            self.startTap()
            self.publishStatus()
        }
        let processes = sources.listen(kAudioHardwarePropertyProcessObjectList) { [weak self] in
            guard let self, self.run === run else { return }
            self.excludeFromTap()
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
            microphonePermission: permissions.state(of: .microphone), systemSoundPermission: permissions.state(of: .systemAudio)
        )
        guard current != status else { return }
        status = current
        onStatusChange(current)
        NotificationCenter.default.post(name: .soundStatusDidChange, object: self)
    }
}
