import AppKit

/// The menu bar icon: the app's symbol, crossed out while the screen is not recorded, with a
/// waveform badge while sound is recorded, and a badge with "!" when something needs the
/// user. Each state is one symbol in the asset catalog (`Tools/MakeStatusSymbols.swift`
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

    /// The symbol of this state. Sound is recorded only while the screen is. A symbol has one
    /// badge at most, as the system's symbols do, and the "!" that asks for the user comes
    /// before the waveform.
    var symbolName: String {
        switch (isRecording, isRecordingAudio && isRecording, needsAttention) {
        case (true, false, false): "backward.fill"
        case (true, true, false): "backward.badge.waveform.fill"
        case (true, _, true): "backward.badge.exclamationmark.fill"
        case (false, _, false): "backward.slash.fill"
        case (false, _, true): "backward.badge.exclamationmark.slash.fill"
        }
    }

    var image: NSImage {
        let symbol = Self.symbol(symbolName)
        // Every state on one canvas, with the symbol's alignment rectangle at one place, so
        // that the symbol does not move when a badge or the slash comes or goes.
        let canvas = Self.canvas
        let image = NSImage(size: canvas.size, flipped: false) { _ in
            symbol.draw(in: NSRect(
                x: -canvas.minX - symbol.alignmentRect.minX, y: -canvas.minY - symbol.alignmentRect.minY,
                width: symbol.size.width, height: symbol.size.height
            ))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func symbol(_ name: String) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let image = NSImage(named: name) ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)
        return image?.withSymbolConfiguration(configuration) ?? NSImage()
    }

    /// The bounds of every state's symbol, measured from its alignment rectangle's origin.
    private static let canvas: NSRect = {
        let all = [false, true].flatMap { recording in [false, true].flatMap { sound in [false, true].map { attention in
            StatusIcon(isRecording: recording, isRecordingAudio: sound, needsAttention: attention).symbolName
        } } }
        return Set(all).map { name in
            let symbol = symbol(name)
            return NSRect(origin: NSPoint(x: -symbol.alignmentRect.minX, y: -symbol.alignmentRect.minY), size: symbol.size)
        }.reduce(NSRect.null) { $0.union($1) }
    }()
}
