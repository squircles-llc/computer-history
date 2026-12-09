import CoreAudio
import Foundation
import OSLog

/// Starts and stops the recording of sound in line with the preferences, the permissions
/// and the devices: the Mac's sound through `SystemSoundTap`, and the microphones that
/// `MicrophoneChoice` chooses, each through a `MicrophoneInput`. While Audio Capture is off
/// or capture is paused, nothing is open and nothing runs.
final class AudioCaptureController {
    /// How often the microphones in use are looked up while sound is recorded. Of a
    /// process's running state Core Audio announces only whether it runs at all, not in
    /// which direction, so an app that plays sound and then opens a microphone would go
    /// unseen; it is asked instead. One look takes about 5 ms and 0.6 ms of processor time.
    private static let microphoneCheckInterval: Duration = .seconds(2)

    let status: SoundCaptureStatusBox
    private let preferences: Preferences
    private let recorder: SoundRecorder
    private let onStatusChange: () -> Void
    private let tap = SystemSoundTap()
    private var microphones: [String: MicrophoneInput] = [:]
    private var isRunning = false
    private var excludedBundleIDs: Set<String> = []
    private var checkTask: Task<Void, Never>?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var processListener: AudioObjectPropertyListenerBlock?
    private let logger = Logger(subsystem: "Sound", category: "AudioCaptureController")

    /// - Parameters:
    ///   - onSoundEnded: Called after a sound file is complete on disk.
    ///   - onStatusChange: Called when what is recorded, or what cannot be, changed.
    init(
        library: Library, preferences: Preferences, status: SoundCaptureStatusBox,
        onSoundEnded: @escaping @Sendable () -> Void, onStatusChange: @escaping () -> Void
    ) {
        self.preferences = preferences
        self.status = status
        self.onStatusChange = onStatusChange
        recorder = SoundRecorder(library: library, onSoundEnded: onSoundEnded)
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.synchronize() }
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
            excludedBundleIDs = preferences.excludedBundleIDs
            startTap()
            observeDevicesAndProcesses()
            checkTask = Task { [weak self] in
                // Asking for the microphone shows the system's request once.
                _ = await SoundPermission.requestMicrophone()
                while !Task.isCancelled {
                    self?.updateMicrophones()
                    try? await Task.sleep(for: Self.microphoneCheckInterval, tolerance: .milliseconds(500))
                }
            }
        } else if excludedBundleIDs != preferences.excludedBundleIDs {
            excludedBundleIDs = preferences.excludedBundleIDs
            startTap()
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
        await recorder.stop()
        publishStatus()
    }

    /// Makes the tap again, with the excluded apps of the moment.
    private func startTap() {
        let recorder = recorder
        do {
            try tap.start(excluding: excludedBundleIDs) { samples, sampleRate, hostTime in
                recorder.submit(samples, from: .system, sampleRate: sampleRate, hostTime: hostTime)
            }
        } catch {
            logger.error("Could not record the Mac's sound: \(String(describing: error))")
        }
    }

    /// Opens the microphones that are chosen now, and closes the others.
    private func updateMicrophones() {
        guard isRunning else { return }
        let chosen = SoundPermission.microphone == .allowed ? MicrophoneChoice.current() : []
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

    /// A microphone's engine stopped because its device or format changed: it is opened
    /// again at once, if it is still chosen.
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
            microphonePermission: SoundPermission.microphone, systemSoundPermission: SoundPermission.systemSound
        )
        let before = status.current
        guard status.set(current) else { return }
        // A tap made before the permission was given hears nothing, so it is made again.
        if isRunning, before.isOn, before.systemSoundPermission != .allowed, current.systemSoundPermission == .allowed { startTap() }
        onStatusChange()
    }
}
