import CoreAudio

/// The Mac's sound as `AudioCaptureController` records it and as `SoundPlayer` plays into
/// it. The app runs with `real`; a test gives its own, so that nothing it makes opens a
/// microphone, taps the Mac's sound or plays any.
struct SoundSources {
    var makeSystemSoundInput: () -> any SystemSoundInput
    /// The microphones to record now, or that they are left out for an excluded app.
    var microphoneChoice: (_ excludedBundleIDs: Set<String>) -> MicrophoneChoice.Choice
    var makeMicrophoneInput: (MicrophoneDevice) -> any MicrophoneRecording
    /// Has `action` called on the main queue whenever a property of Core Audio's system
    /// object changes. Returns the way to stop, or `nil` when the property cannot be listened to.
    var listen: (_ selector: AudioObjectPropertySelector, _ action: @escaping @MainActor @Sendable () -> Void) -> (() -> Void)?
    /// Where recorded sound is played back.
    var makeSoundOutput: () -> any SoundOutput
    /// The host's clock now, in the ticks that devices stamp their samples with.
    var hostTime: @Sendable () -> UInt64
    /// The browsers whose sound is left out for a private window: those with a private
    /// window open, and those of which it cannot be told (`PrivateWindows`).
    var privateWindowBrowsers: @Sendable () -> Set<String>

    static func real(privateWindows: PrivateWindows) -> SoundSources {
        SoundSources(
        makeSystemSoundInput: { SystemSoundTap() },
        microphoneChoice: MicrophoneChoice.current(excluding:),
        makeMicrophoneInput: { MicrophoneInput(device: $0) },
        listen: { selector, action in
            var address = AudioObjectProperty.address(selector)
            let system = AudioObjectID(kAudioObjectSystemObject)
            let listener: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { action() } }
            guard AudioObjectAddPropertyListenerBlock(system, &address, .main, listener) == noErr else { return nil }
            return {
                var address = AudioObjectProperty.address(selector)
                AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
            }
        },
        makeSoundOutput: { EngineSoundOutput(destination: .device) },
        hostTime: { mach_absolute_time() },
        privateWindowBrowsers: { privateWindows.browsersLeftOut() }
        )
    }
}
