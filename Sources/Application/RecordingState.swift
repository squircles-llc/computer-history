import Foundation

/// What the app records on this Mac now: the Recording switch, and what each recorder reports
/// of itself. The menu bar icon, its VoiceOver description, the menu's status line, Audio's
/// subtitle and the question before quitting all read this one value, so that none of them
/// can say that nothing is recorded while something is.
nonisolated struct RecordingState: Equatable, Sendable {
    /// The Recording switch.
    var isRecordingEnabled: Bool
    /// What screen capture reports.
    var screen: CaptureController.State
    /// What sound capture reports.
    var sound: SoundCaptureStatus
    /// Whether the activity log writes: the windows in front, clicks, keys, typed text, what is
    /// copied, apps launched and quit.
    var isLogging: Bool
    /// Whether every display sleeps as the activity log last read them: nothing on the screen,
    /// such as the text of windows, is read.
    var displaysAreAsleep = false

    /// Whether images of the screen are taken now.
    var recordsScreen: Bool { screen == .capturing }
    /// Whether the sound the Mac plays is recorded now.
    var recordsMacSound: Bool { sound.isOn && sound.isTappingMacSound && sound.systemSoundPermission == .allowed }
    /// Whether a microphone is recorded now.
    var recordsMicrophone: Bool { sound.isOn && !sound.microphones.isEmpty }
    var recordsSound: Bool { recordsMacSound || recordsMicrophone }
    /// Whether anything at all is recorded now.
    var recordsAnything: Bool { recordsScreen || recordsSound || isLogging }
}
