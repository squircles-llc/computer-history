import AppKit

/// The menu bar icon: the app's symbol, crossed out while the screen is not recorded, with a
/// waveform badge while sound is recorded, and a badge with "!" when something needs the
/// user. Each state is one symbol in the asset catalog (`Scripts/MakeStatusSymbols.swift`
/// makes them). It is a template image, so the menu bar gives it its colour in light and
/// dark, with Increase Contrast and with a tinted menu bar.
nonisolated struct StatusIcon: Equatable, Sendable {
    /// Whether the screen is being recorded now.
    var isRecording: Bool
    /// Whether sound is being recorded now.
    var isRecordingAudio: Bool
    /// Whether something needs the user: a permission, or recording that cannot go on.
    var needsAttention: Bool

    /// What the icon says, for VoiceOver.
    var accessibilityDescription: String {
        let state = switch (isRecording, isRecordingAudio) {
        case (true, true): "Recording screen and sound"
        case (true, false): "Recording"
        case (false, _): "Not recording"
        }
        return needsAttention ? "\(state), needs attention" : state
    }

    /// The symbol of this state, from the app's asset catalog. Sound is recorded only while
    /// the screen is.
    var symbolName: String {
        switch (isRecording, isRecordingAudio && isRecording, needsAttention) {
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
