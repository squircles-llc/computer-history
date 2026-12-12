import Foundation

/// What sound capture records at the moment, for the menu and the activity log.
nonisolated struct SoundCaptureStatus: Sendable, Equatable {
    /// Whether the user has sound recorded: Audio is on and recording is not paused.
    var isOn = false
    /// The microphones being recorded.
    var microphones: [MicrophoneDevice] = []
    /// Since when no microphone is recorded because an excluded app is listening.
    var microphonesLeftOutSince: Date?
    var microphonePermission = PermissionState.notDecided
    var systemSoundPermission = PermissionState.notDecided
}
