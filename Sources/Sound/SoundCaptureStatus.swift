import Foundation

/// What sound capture records at the moment, for the menu and the activity log.
nonisolated struct SoundCaptureStatus: Sendable, Equatable {
    /// Whether the user has sound recorded: Audio is on and recording is not paused.
    var isOn = false
    /// Whether the Mac's sound is tapped: the tap started, and stays until it is closed.
    var isTappingMacSound = false
    /// Whether a microphone was found, even if opening it failed. Unknown before the first
    /// look or while the microphones are left out.
    var hasMicrophone: Bool?
    /// The microphones being recorded.
    var microphones: [MicrophoneDevice] = []
    /// Since when no microphone is recorded because an excluded app is listening.
    var microphonesLeftOutSince: Date?
    var microphonePermission = PermissionState.notDecided
    var systemSoundPermission = PermissionState.notDecided
    /// Whether what is heard is saved, and why not.
    var storage = CapturePipeline.Storage.storing
}
