import AppKit
import AVFAudio
@testable import App

extension PermissionSystem {
    /// Permissions that `isGranted` decides. Nothing asks the system or the user.
    @MainActor static func test(isGranted: @escaping (Permission) -> Bool) -> PermissionSystem {
        PermissionSystem(
            state: { isGranted($0) ? .allowed : .refused }, ask: { _ in }, openSettings: { _ in }, isSettingsOpen: { false },
            askToControl: { _ in }, openControlSettings: {}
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
                hostTime: { UInt64(clock.hostTime / AVAudioTime.seconds(forHostTime: 1)) },
                privateWindowBrowsers: { [] }
            ),
            privateWindows: .none,
            activity: {
                ActivitySources(
                    session: SessionStateSource(isScreenLocked: { false }, areDisplaysAsleep: { false }),
                    windows: NoStates(kinds: [SpanRecord.windowKind]), others: [], nowPlaying: { _ in .none }, input: NoInput(),
                    inputContext: InputContext(front: { .init() }, bundleID: { _ in nil }, isSecureEntry: { false }, element: { _ in nil })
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
