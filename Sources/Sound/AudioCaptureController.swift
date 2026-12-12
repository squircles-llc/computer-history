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
///
/// A browser with a private window open is left out as an excluded app is, since the
/// system gives sound by process, not by window (`SoundSources.privateWindowBrowsers`).
/// It is looked for at each look for the microphones, and the Mac's sound is left out
/// back to the last look that found no browser to add, since the window may have opened
/// at any time after it.
final class AudioCaptureController {
    /// How often the microphones in use are looked up while sound is recorded. Of a
    /// process's running state Core Audio announces only whether it runs at all, not in
    /// which direction, so an app that plays sound and then opens a microphone would go
    /// unseen; it is asked instead. One look takes about 5 ms and 0.6 ms of processor time.
    /// The recorder's latency is longer than this and its tolerance together.
    nonisolated static let microphoneCheckInterval: Duration = .seconds(2)
    nonisolated static let microphoneCheckTolerance: Duration = .milliseconds(500)

    let status: SoundCaptureStatusBox
    private let preferences: Preferences
    private let permissions: PermissionMonitor
    private let sources: SoundSources
    private let clock: any Clock<Duration>
    private let recorder: SoundRecorder
    private let onStatusChange: () -> Void
    private let tap: any SystemSoundInput
    private var microphones: [String: any MicrophoneRecording] = [:]
    /// The last look that found no excluded app listening. What the microphones heard
    /// after it may already be the excluded app's.
    private var lastClearLook: (hostTime: UInt64, date: Date)
    /// Since when the microphones are left out because an excluded app is listening.
    private var microphonesLeftOutSince: Date?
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
    private let counterparts: @Sendable (String) -> [String]
    private var excludedBundleIDs: Set<String> = []
    private var excludedApps = ExcludedApps.none
    /// The browsers left out for a private window at the last look.
    private var privateWindowBrowsers: Set<String> = []
    /// The last look after which the tap left out every browser with a private window, in
    /// host time; set when recording starts.
    private var lastPrivateWindowLook: UInt64 = 0
    /// The apps whose sound is not recorded: the excluded apps and the browsers with a
    /// private window.
    private var leftOutBundleIDs: Set<String> { excludedApps.identifiers.union(privateWindowBrowsers) }
    private var checkTask: Task<Void, Never>?
    /// Looks at the browsers with a private window, every `microphoneCheckInterval`.
    private var privacyTask: Task<Void, Never>?
    /// The ways to stop listening to the devices and processes.
    private var listeners: [() -> Void] = []
    private var observers: [any NSObjectProtocol] = []
    private let logger = Logger(subsystem: "Sound", category: "AudioCaptureController")

    /// - Parameters:
    ///   - permissions: Asked whether sound may be recorded, and to ask the user for the microphone.
    ///   - sources: The Mac's sound and its microphones.
    ///   - clock: What the recording's periodic work waits on.
    ///   - onSoundWritten: Called with a sound's identifier each time more of its file is on disk: a fragment of it, or its end.
    ///   - onStatusChange: Called when what is recorded, or what cannot be, changed.
    init(
        library: Library, preferences: Preferences, permissions: PermissionMonitor, sources: SoundSources, clock: any Clock<Duration>,
        counterparts: @escaping @Sendable (String) -> [String] = { _ in [] }, status: SoundCaptureStatusBox,
        onSoundWritten: @escaping @Sendable (Int64) -> Void, onStatusChange: @escaping () -> Void
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.sources = sources
        self.counterparts = counterparts
        self.status = status
        self.onStatusChange = onStatusChange
        tap = sources.makeSystemSoundInput()
        self.clock = clock
        lastClearLook = (sources.hostTime(), Date())
        recorder = SoundRecorder(library: library, clock: clock, hostTime: sources.hostTime, onSoundWritten: onSoundWritten)
        let center = NotificationCenter.default
        // A permission given or taken away changes what can be recorded.
        observers.append(center.addObserver(forName: .permissionsDidChange, object: permissions, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publishStatus() }
        })
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Whether sound is wanted: Audio is on and recording is not paused.
    private var isWanted: Bool { preferences.isRecordingEnabled && preferences.audioRecording.isOn }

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
            run = Run()
            recorder.start()
            lastClearLook = (sources.hostTime(), Date())
            // Keep known private browsers excluded until the new run's first look.
            lastPrivateWindowLook = sources.hostTime()
            startTap()
            observeDevicesAndProcesses()
            // The browsers are looked at from the start, apart from the request for the
            // microphone, which waits for the user: the recorder holds back only its latency
            // of sound not yet looked at.
            privacyTask = Task { [weak self, clock] in
                while !Task.isCancelled {
                    await self?.updatePrivateWindowBrowsers()
                    try? await clock.sleep(for: Self.microphoneCheckInterval, tolerance: Self.microphoneCheckTolerance)
                }
            }
            checkTask = Task { [weak self, permissions, clock] in
                // Asking for the microphone shows the system's request once.
                guard !Task.isCancelled else { return }
                await permissions.ask(.microphone)
                while !Task.isCancelled {
                    self?.updateMicrophones()
                    try? await clock.sleep(for: Self.microphoneCheckInterval, tolerance: Self.microphoneCheckTolerance)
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
        // What the recorder still holds is written at the stop: it is looked at first, here,
        // so that nothing starts or stops between the look and the stop.
        leaveOutBrowsersWithAPrivateWindow(sources.privateWindowBrowsers(), lookedAt: sources.hostTime())
        self.run = nil
        checkTask?.cancel()
        checkTask = nil
        privacyTask?.cancel()
        privacyTask = nil
        stopObservingDevicesAndProcesses()
        tap.stop()
        for microphone in microphones.values { microphone.stop() }
        microphones = [:]
        microphonesLeftOutSince = nil
        finishing = recorder.finishRecording()
    }

    /// Makes the tap again, with the excluded apps of the moment.
    private func startTap() {
        guard let run else { return }
        do {
            try tap.start(
                excluding: leftOutBundleIDs,
                sink: run.sink(for: .system, recorder: recorder),
                onChange: { [weak self] in
                    guard let self, self.run === run else { return }
                    self.startTap()
                }
            )
        } catch {
            logger.error("Could not record the Mac's sound: \(String(describing: error))")
        }
    }

    /// Leaves out of the running tap the processes of the excluded apps of the moment. A tap
    /// that cannot be changed is made again.
    private func excludeFromTap() {
        do {
            try tap.exclude(leftOutBundleIDs)
        } catch {
            logger.error("Could not change what the recording of the Mac's sound leaves out: \(String(describing: error))")
            startTap()
        }
    }

    /// Leaves out of the tap the browsers that have a private window now. When one is
    /// added, the Mac's sound is left out from the last look before, through the moment the
    /// tap leaves it out.
    private func updatePrivateWindowBrowsers() async {
        guard let run else { return }
        let look = sources.hostTime()
        // Reading every window of the browsers takes a few milliseconds, and waits on them
        // without the Screen Recording permission: not on the main thread.
        let read = sources.privateWindowBrowsers
        let browsers = await Task.detached(priority: .utility) { read() }.value
        guard self.run === run else { return }
        leaveOutBrowsersWithAPrivateWindow(browsers, lookedAt: look)
    }

    private func leaveOutBrowsersWithAPrivateWindow(_ browsers: Set<String>, lookedAt look: UInt64) {
        if browsers != privateWindowBrowsers {
            let isAdding = !browsers.isSubset(of: privateWindowBrowsers)
            if isAdding { recorder.leaveOut(.system, from: lastPrivateWindowLook) }
            privateWindowBrowsers = browsers
            excludeFromTap()
            if isAdding { recorder.keep(.system, from: sources.hostTime()) }
        }
        lastPrivateWindowLook = look
    }

    /// Opens the microphones that are chosen now, and closes the others. While an excluded
    /// app listens, none is open, and the microphone track is left out back to the last
    /// look that found none listening, since the app may have begun at any time after it.
    private func updateMicrophones() {
        guard let run else { return }
        let look = (hostTime: sources.hostTime(), date: Date())
        let choice = permissions.isGranted(.microphone) ? sources.microphoneChoice(leftOutBundleIDs) : .record([])
        let chosen: [MicrophoneDevice]
        switch choice {
        case .leftOut:
            chosen = []
            if microphonesLeftOutSince == nil {
                recorder.leaveOut(.microphone, from: lastClearLook.hostTime)
                microphonesLeftOutSince = lastClearLook.date
            }
        case .record(let devices):
            chosen = devices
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

    private func publishStatus() {
        let current = SoundCaptureStatus(
            isOn: isRunning, microphones: microphones.values.map(\.device).sorted { $0.uid < $1.uid },
            microphonesLeftOutSince: microphonesLeftOutSince,
            microphonePermission: permissions.state(of: .microphone), systemSoundPermission: permissions.state(of: .systemAudio)
        )
        let before = status.current
        guard status.set(current) else { return }
        // A tap made before the permission was given hears nothing, so it is made again.
        if isRunning, before.isOn, before.systemSoundPermission != .allowed, current.systemSoundPermission == .allowed { startTap() }
        onStatusChange()
        NotificationCenter.default.post(name: .soundStatusDidChange, object: self)
    }
}
