import AppKit

/// The menu bar icon: the app's symbol, crossed out while nothing is recorded, with a
/// waveform badge while sound is recorded, and a badge with "!" when something needs the
/// user. Each state is one symbol in the asset catalog (`Scripts/MakeSymbols.swift`
/// makes them). It is a template image, so the menu bar gives it its colour in light and
/// dark, with Increase Contrast and with a tinted menu bar.
nonisolated struct StatusIcon: Equatable, Sendable {
    /// Whether anything is being recorded now: the screen, sound or the activity log.
    var isRecording: Bool
    /// Whether the screen is being recorded now.
    var isRecordingScreen: Bool
    /// Whether sound is being recorded now.
    var isRecordingAudio: Bool
    /// Whether something needs the user: a permission, or recording that cannot go on.
    var needsAttention: Bool

    /// What the icon says, for VoiceOver: whether anything is recorded, and whether the
    /// screen, sound or both.
    var accessibilityDescription: String {
        switch (isRecording, isRecordingScreen, isRecordingAudio, needsAttention) {
        case (false, _, _, false): String(localized: "Not recording", comment: "What VoiceOver says of the app's icon in the menu bar.")
        case (false, _, _, true): String(localized: "Not recording, needs attention", comment: "What VoiceOver says of the app's icon in the menu bar when a permission is missing or recording failed.")
        case (true, true, true, false): String(localized: "Recording screen and audio", comment: "What VoiceOver says of the app's icon in the menu bar.")
        case (true, true, true, true): String(localized: "Recording screen and audio, needs attention", comment: "What VoiceOver says of the app's icon in the menu bar when a permission is missing or recording failed.")
        case (true, false, true, false): String(localized: "Recording audio", comment: "What VoiceOver says of the app's icon in the menu bar while sound is recorded and the screen is not.")
        case (true, false, true, true): String(localized: "Recording audio, needs attention", comment: "What VoiceOver says of the app's icon in the menu bar while sound is recorded and the screen is not, and a permission is missing or recording failed.")
        case (true, _, false, false): String(localized: "Recording", comment: "The app records: the status under the app's name in its menu, and what VoiceOver says of its icon in the menu bar.")
        case (true, _, false, true): String(localized: "Recording, needs attention", comment: "What VoiceOver says of the app's icon in the menu bar when a permission is missing or recording failed.")
        }
    }

    /// The symbol of this state, from the app's asset catalog. Sound recorded is something
    /// recorded, so the waveform never stands on the crossed-out symbol.
    var symbolName: String {
        switch (isRecording || isRecordingAudio, isRecordingAudio, needsAttention) {
        case (true, false, false): "backward.fill"
        case (true, true, false): "backward.badge.waveform.fill"
        case (true, false, true): "backward.badge.exclamationmark.fill"
        case (true, true, true): "backward.badge.waveform.badge.exclamationmark.fill"
        case (false, _, false): "backward.slash.fill"
        case (false, _, true): "backward.badge.exclamationmark.slash.fill"
        }
    }

    /// Every state's symbol spans the bounds of them all, with the base at one place in it,
    /// so the base does not move when a badge or the slash comes or goes.
    var image: NSImage {
        let image = Self.symbol(symbolName)
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    /// The state's image in colour: the base, which is the secondary layer under a badge or
    /// the whole symbol where there is none, in one colour and the rest in another. For tests.
    func image(base: NSColor, rest: NSColor) -> NSImage {
        let colors = symbolName == "backward.fill" ? [base] : [rest, base]
        return Self.symbol(symbolName).withSymbolConfiguration(.init(paletteColors: colors)) ?? NSImage()
    }

    private static func symbol(_ name: String) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        return NSImage(named: name)?.withSymbolConfiguration(configuration) ?? NSImage()
    }
}

extension StatusIcon {
    /// The icon of what is recorded.
    init(_ state: RecordingState, needsAttention: Bool) {
        self.init(
            isRecording: state.recordsAnything, isRecordingScreen: state.recordsScreen, isRecordingAudio: state.recordsSound,
            needsAttention: needsAttention
        )
    }
}
