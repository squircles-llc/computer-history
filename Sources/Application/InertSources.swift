import CoreAudio
import AVFoundation
import Foundation

// The parts of a Mac that record nothing: the stage's, so that a look at the interface never
// records the user's screen, sound or activity, and the unit tests'.

/// A source with no state to report.
struct NoStates: StateSource {
    let kinds: Set<String>

    func read() async -> [StateReading] { [] }
}

/// Input that never comes.
@MainActor final class NoInput: InputEventSource {
    func start(handler: @escaping (InputEvent, Date) -> Void) {}
    func restart() {}
    func stop() {}
}

/// A Mac that plays nothing.
@MainActor final class NoSystemSound: SystemSoundInput {
    func start(_ processes: [SoundSource: [AudioObjectID]], sink: @escaping Sink, onChange: @escaping @MainActor () -> Void) throws {}
    func assign(_ processes: [SoundSource: [AudioObjectID]]) {}
    func stop() {}
}

/// A microphone that hears nothing.
@MainActor final class NoMicrophone: MicrophoneRecording {
    let device: MicrophoneDevice

    init(device: MicrophoneDevice) {
        self.device = device
    }

    func start(sink: @escaping AudioDeviceInput.Sink, onInterruption: @escaping @MainActor () -> Void) throws {}
    func stop() {}
}

/// An output that hears nothing: it never has room for sound, so a player makes none for it.
nonisolated final class NoSoundOutput: SoundOutput {
    func start() throws {}
    func stop() {}
    func flush() {}
    func enqueue(_ samples: [Float]) {}
    var waitingSampleCount: Int { .max }
    func heardSampleCount(at hostTime: TimeInterval) -> Double { 0 }
    func takePlayed() -> [PlayedSound] { [] }
}

extension NowPlayingSource.Methods {
    /// A Mac on which nothing plays and no helper starts.
    static var none: Self {
        Self(startHelper: { _, _ in nil }, askScript: { nil }, soundPlayers: { [] }, uptime: { SuspendingClock().now })
    }
}

extension SystemSources {
    /// These sources with nothing to record: no display to take images of, no sound in or
    /// out, no window, input or state of the Mac, no announcement of the system's (apps that
    /// launch or quit, sleep, displays), and none of the system's records of the user's
    /// devices. The rest (the permissions, the apps, the clock, the interface) is kept.
    func recordingNothing() -> SystemSources {
        var system = self
        system.announcements = SystemAnnouncements(application: NotificationCenter(), workspace: NotificationCenter(), distributed: NotificationCenter())
        system.screen = ScreenSource(displays: { _ in [] }, areDisplaysAsleep: { false })
        let hostTime = sound.hostTime
        system.sound = SoundSources(
            makeSystemSoundInput: { NoSystemSound() }, processes: { [] }, microphoneChoice: { _ in .record([]) },
            makeMicrophoneInput: { NoMicrophone(device: $0) }, listen: { _, _ in nil },
            makeSoundOutput: { NoSoundOutput() }, hostTime: hostTime
        )
        system.activity = {
            ActivitySources(
                session: SessionStateSource(isScreenLocked: { false }, areDisplaysAsleep: { false }),
                windows: NoStates(kinds: [SpanRecord.windowKind]), others: [], nowPlaying: .none, input: NoInput(),
                inputContext: InputContext(
                    frontBundleID: { nil }, isSecureInputOn: { false }, excludedProcesses: { _ in [] },
                    keyboard: { _ in Pending(.answered(.value(KeyboardTarget()))) }, element: { _, _ in Pending(.answered(.value(nil))) }
                )
            )
        }
        system.biomeStore = BiomeStore(directory: nil)
        return system
    }
}
