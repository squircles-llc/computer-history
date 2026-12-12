import AppKit
import AVFAudio
@testable import App

extension PermissionSystem {
    /// Permissions that `isGranted` decides. Nothing asks the system or the user.
    @MainActor static func test(isGranted: @escaping (Permission) -> Bool) -> PermissionSystem {
        PermissionSystem(
            state: { isGranted($0) ? .allowed : .refused }, ask: { _ in }, openSettings: { _ in }, isSettingsOpen: { false }
        )
    }
}

extension SystemSources {
    /// A Mac with nothing on it, for services made in a test: no display, no sound, no
    /// window, no input and no network, text read without Vision, announcements only from the test, a clock that
    /// moves only when the test moves it, and changes of the interface that do not wait on
    /// the displays. Nothing of the Mac that runs the test is read or asked.
    @MainActor static func test(isGranted: @escaping (Permission) -> Bool = { _ in true }, clock: TestClock = TestClock()) -> SystemSources {
        SystemSources(
            permissions: .test(isGranted: isGranted),
            announcements: SystemAnnouncements(application: NotificationCenter(), workspace: NotificationCenter(), distributed: NotificationCenter()),
            screen: ScreenSource(displays: { _ in [] }, areDisplaysAsleep: { false }),
            sound: SoundSources(
                makeSystemSoundInput: { NoSystemSound() }, microphoneChoice: { _ in .record([]) },
                makeMicrophoneInput: { NoMicrophone(device: $0) }, listen: { _, _ in nil },
                makeSoundOutput: { NoSoundOutput() },
                // The host's clock is the test's: its time passes only when the test moves it.
                hostTime: { UInt64(clock.hostTime / AVAudioTime.seconds(forHostTime: 1)) }
            ),
            activity: {
                ActivitySources(
                    session: SessionStateSource(isScreenLocked: { false }, areDisplaysAsleep: { false }),
                    windows: NoStates(kinds: [SpanRecord.windowKind]), others: [], nowPlaying: { _ in .none }, input: NoInput(),
                    inputContext: InputContext(frontBundleID: { nil }, isSecureEntry: { false }, element: { _ in nil })
                )
            },
            siteIcons: { SiteIcons(library: $0, networkStates: { AsyncStream { $0.yield(.none) } }) { _ in nil } },
            // A socket's path holds about 100 characters, so it is kept short.
            agentSocketPath: NSTemporaryDirectory() + "agents-\(UUID().uuidString.prefix(8))",
            biomeStore: BiomeStore(directory: nil),
            contacts: .empty,
            applications: .none,
            modelDownloads: .test(network: .none),
            clock: clock,
            textReader: TestReader(),
            readPictureText: { _ in nil },
            motion: .test,
            settings: SettingsSystem(opensAtLogin: { false }, setOpensAtLogin: { _ in }),
            openSystemSettings: { _ in }
        )
    }
}

extension Motion {
    /// Each change made at once, and ended on a later turn of the main actor, after what
    /// the caller does next: a change can still be interrupted by the next, as on a Mac, and
    /// it ends whether or not the displays are awake.
    static var test: Motion {
        Motion { _, changes, completion in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                changes()
            }
            Task { @MainActor in completion() }
        }
    }
}

extension NowPlayingSource.Methods {
    /// A Mac on which nothing plays and no helper starts.
    static var none: Self {
        Self(startHelper: { _, _ in nil }, askScript: { nil }, soundPlayers: { [] }, knownPlayers: { [] })
    }
}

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
    func start(excluding excludedBundleIDs: Set<String>, sink: @escaping AudioDeviceInput.Sink, onChange: @escaping @MainActor () -> Void) throws {}
    func stop() {}
    func exclude(_ excludedBundleIDs: Set<String>) {}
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
}

extension ModelDownloader.Conditions {
    /// A Mac whose network stays in one state, whose disk has the room given (or says
    /// nothing of it), and which does not wait between tries but notes each wait it was asked
    /// for, taken whole.
    static func test(
        network: NetworkState = .unlimited, availableSpace: Int64? = nil, onPause: @escaping @Sendable (Duration) -> Void = { _ in }
    ) -> ModelDownloader.Conditions {
        test(networkStates: { AsyncStream { $0.yield(network) } }, availableSpace: availableSpace, onPause: onPause)
    }

    /// The same with the network's states given by a stream made for each wait.
    static func test(
        networkStates: @escaping @Sendable () -> AsyncStream<NetworkState>, availableSpace: Int64? = nil,
        onPause: @escaping @Sendable (Duration) -> Void = { _ in }
    ) -> ModelDownloader.Conditions {
        ModelDownloader.Conditions(
            availableSpace: { _ in availableSpace }, networkStates: networkStates, pause: { onPause($0) }, jitter: { $0 }
        )
    }
}
