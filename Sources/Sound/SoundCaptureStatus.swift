import Foundation
import Synchronization

/// What sound capture records at the moment, for the menu and the activity log.
nonisolated struct SoundCaptureStatus: Sendable, Equatable {
    /// Whether the user has sound recorded: Audio Capture is on and capture is not paused.
    var isOn = false
    /// The microphones being recorded.
    var microphones: [MicrophoneDevice] = []
    /// Since when no microphone is recorded because an excluded app is listening.
    var microphonesLeftOutSince: Date?
    var microphonePermission = SoundPermission.notDecided
    var systemSoundPermission = SoundPermission.notDecided
}

/// The latest `SoundCaptureStatus`, shared by the part that records sound and the parts
/// that report it.
nonisolated final class SoundCaptureStatusBox: Sendable {
    private let status = Mutex(SoundCaptureStatus())

    var current: SoundCaptureStatus { status.withLock { $0 } }

    /// Stores a status and returns whether it differs from the one before.
    func set(_ newStatus: SoundCaptureStatus) -> Bool {
        status.withLock { status in
            defer { status = newStatus }
            return status != newStatus
        }
    }
}
