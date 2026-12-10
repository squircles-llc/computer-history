import CoreAudio
import Foundation
import OSLog

extension Notification.Name {
    /// Posted by `AudioCaptureController` when what is recorded, or what cannot be, changed.
    static let soundStatusDidChange = Notification.Name("AudioCaptureController.statusDidChange")
}

/// Starts and stops the recording of sound in line with the preferences, the permissions
/// and the devices: the Mac's sound through `SystemSoundTap`, and the microphones that
/// `MicrophoneChoice` chooses, each through a `MicrophoneInput`. While Audio Capture is off
/// or capture is paused, nothing is open and nothing runs.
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
    private let recorder: SoundRecorder
    private let onStatusChange: () -> Void
    private let tap = SystemSoundTap()
    private var microphones: [String: MicrophoneInput] = [:]
    /// The last look that found no excluded app listening. What the microphones heard
    /// after it may already be the excluded app's.
    private var lastClearLook = (hostTime: mach_absolute_time(), date: Date())
    /// Since when the microphones are left out because an excluded app is listening.
    private var microphonesLeftOutSince: Date?
    private var isRunning = false
    private var excludedBundleIDs: Set<String> = []
    private var checkTask: Task<Void, Never>?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var processListener: AudioObjectPropertyListenerBlock?
    private let logger = Logger(subsystem: "Sound", category: "AudioCaptureController")

    /// - Parameters:
    ///   - onSoundWritten: Called each time more of a sound file is on disk: a fragment of it, or its end.
    ///   - onStatusChange: Called when what is recorded, or what cannot be, changed.
    init(
        library: Library, preferences: Preferences, status: SoundCaptureStatusBox,
        onSoundWritten: @escaping @Sendable () -> Void, onStatusChange: @escaping () -> Void
    ) {
        self.preferences = preferences
        self.status = status
        self.onStatusChange = onStatusChange
        recorder = SoundRecorder(library: library, onSoundWritten: onSoundWritten)
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.synchronize() }
        }
        // A permission given or taken away changes what can be recorded.
        NotificationCenter.default.addObserver(forName: .permissionsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publishStatus() }
        }
    }

    /// Whether sound is wanted: Audio Capture is on and capture is not paused.
    private var isWanted: Bool { preferences.isCaptureEnabled && preferences.isAudioCaptureEnabled }

    /// Brings the recording of sound in line with the preferences. Called at launch and
    /// whenever they change.
    func synchronize() {
        guard isWanted else {
            if isRunning { Task { await stop() } }
            publishStatus()
            return
        }
        if !isRunning {
            isRunning = true
            recorder.start()
            lastClearLook = (mach_absolute_time(), Date())
            excludedBundleIDs = preferences.excludedBundleIDs
            startTap()
            observeDevicesAndProcesses()
            checkTask = Task { [weak self] in
                // Asking for the microphone shows the system's request once.
                _ = await Permission.askForMicrophone()
                while !Task.isCancelled {
                    self?.updateMicrophones()
                    try? await Task.sleep(for: Self.microphoneCheckInterval, tolerance: Self.microphoneCheckTolerance)
                }
            }
        } else if excludedBundleIDs != preferences.excludedBundleIDs {
            excludedBundleIDs = preferences.excludedBundleIDs
            startTap()
            updateMicrophones()
        }
        publishStatus()
    }

    /// Stops recording sound and finishes the file being written. `synchronize` starts again.
    func stop() async {
        guard isRunning else { return }
        isRunning = false
        checkTask?.cancel()
        checkTask = nil
        stopObservingDevicesAndProcesses()
        tap.stop()
        for microphone in microphones.values { microphone.stop() }
        microphones = [:]
        microphonesLeftOutSince = nil
        await recorder.stop()
        publishStatus()
    }

    /// Makes the tap again, with the excluded apps of the moment.
    private func startTap() {
        let recorder = recorder
        do {
            try tap.start(
                excluding: excludedBundleIDs,
                sink: { samples, sampleRate, hostTime in recorder.submit(samples, from: .system, sampleRate: sampleRate, hostTime: hostTime) },
                onChange: { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.startTap()
                }
            )
        } catch {
            logger.error("Could not record the Mac's sound: \(String(describing: error))")
        }
    }

    /// Opens the microphones that are chosen now, and closes the others. While an excluded
    /// app listens, none is open, and the microphone track is left out back to the last
    /// look that found none listening, since the app may have begun at any time after it.
    private func updateMicrophones() {
        guard isRunning else { return }
        let look = (hostTime: mach_absolute_time(), date: Date())
        let choice = Permission.microphone.state == .allowed ? MicrophoneChoice.current(excluding: excludedBundleIDs) : .record([])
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
            let input = MicrophoneInput(device: device)
            let recorder = recorder
            let source = SoundSource.microphone(device.uid)
            do {
                try input.start(
                    sink: { samples, sampleRate, hostTime in recorder.submit(samples, from: source, sampleRate: sampleRate, hostTime: hostTime) },
                    onInterruption: { [weak self] in self?.restartMicrophone(device.uid) }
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

    /// The tap is made again when what it should hear changes. It stays with the output
    /// device it was made on, so a change of the Mac's output is one. A process comes into
    /// Core Audio's list when it first uses sound, which may be long after it launched, so
    /// a new process of an excluded app is another.
    private func observeDevicesAndProcesses() {
        outputListener = listen(to: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            guard let self, self.isRunning else { return }
            self.startTap()
        }
        processListener = listen(to: kAudioHardwarePropertyProcessObjectList) { [weak self] in
            guard let self, self.isRunning, SystemSoundTap.processes(excluding: self.excludedBundleIDs) != self.tap.excludedProcesses else { return }
            self.startTap()
        }
    }

    private func stopObservingDevicesAndProcesses() {
        for (selector, listener) in [(kAudioHardwarePropertyDefaultOutputDevice, outputListener), (kAudioHardwarePropertyProcessObjectList, processListener)] {
            guard let listener else { continue }
            var address = AudioObjectProperty.address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
        outputListener = nil
        processListener = nil
    }

    /// Calls `action` on the main queue whenever a property of the system object changes.
    private func listen(to selector: AudioObjectPropertySelector, action: @escaping () -> Void) -> AudioObjectPropertyListenerBlock? {
        var address = AudioObjectProperty.address(selector)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { action() } }
        return AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener) == noErr ? listener : nil
    }

    private func publishStatus() {
        let current = SoundCaptureStatus(
            isOn: isRunning, microphones: microphones.values.map(\.device).sorted { $0.uid < $1.uid },
            microphonesLeftOutSince: microphonesLeftOutSince,
            microphonePermission: Permission.microphone.state, systemSoundPermission: Permission.systemAudio.state
        )
        let before = status.current
        guard status.set(current) else { return }
        // A tap made before the permission was given hears nothing, so it is made again.
        if isRunning, before.isOn, before.systemSoundPermission != .allowed, current.systemSoundPermission == .allowed { startTap() }
        onStatusChange()
        NotificationCenter.default.post(name: .soundStatusDidChange, object: self)
    }
}
