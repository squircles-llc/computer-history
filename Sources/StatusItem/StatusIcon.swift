import AppKit

/// The menu bar icon: the app's symbol, crossed out while the screen is not recorded, with a
/// badge when something needs the user, and a waveform beside it while sound is
/// recorded. It is a template image, so the menu bar gives it its colour in light and
/// dark, with Increase Contrast and with a tinted menu bar.
nonisolated struct StatusIcon: Equatable, Sendable {
    /// Whether the screen is being recorded now.
    var isRecording: Bool
    /// Whether sound is being recorded now.
    var isRecordingAudio: Bool
    /// Whether something needs the user: a permission, or recording that cannot go on.
    var needsAttention: Bool

    private static let symbolName = "backward.fill"

    /// What the icon says, for VoiceOver.
    var accessibilityDescription: String {
        let state = switch (isRecording, isRecordingAudio) {
        case (true, true): "Recording screen and sound"
        case (true, false): "Recording"
        case (false, _): "Not recording"
        }
        return needsAttention ? "\(state), needs attention" : state
    }

    var image: NSImage {
        let base = Self.symbol(Self.symbolName)
        let waveform = isRecordingAudio ? Self.symbol("waveform") : nil
        let spacing: CGFloat = 4
        // Room around the symbol for the badge, which stands out past its corner. It is
        // there in every state, so that the symbol does not move when the badge comes.
        let margin = Self.badgeOverhang
        let size = NSSize(
            width: base.size.width + 2 * margin + (waveform.map { spacing + $0.size.width } ?? 0),
            height: base.size.height + 2 * margin
        )
        let image = NSImage(size: size, flipped: false) { [self] _ in
            let symbolRect = NSRect(origin: NSPoint(x: margin, y: margin), size: base.size)
            // The symbol on a layer of its own, so that cutting the slash and the badge's
            // ring out of it leaves the waveform whole.
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            base.draw(in: symbolRect)
            if !isRecording { Self.drawSlash(in: symbolRect) }
            if needsAttention { Self.drawBadge(in: symbolRect) }
            context.endTransparencyLayer()
            if let waveform {
                waveform.draw(in: NSRect(x: symbolRect.maxX + margin + spacing, y: (size.height - waveform.size.height) / 2,
                                         width: waveform.size.width, height: waveform.size.height))
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func symbol(_ name: String) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) ?? NSImage()
    }

    /// A slash from the top left to the bottom right, as the system's crossed-out symbols
    /// draw it: a line with a gap cut on each side, so it stands apart from the symbol.
    private static func drawSlash(in rect: NSRect) {
        let lineWidth: CGFloat = 1.5
        let gap: CGFloat = 1.5
        // Corner to corner of the symbol, a little past its top and bottom.
        let square = rect.insetBy(dx: 1, dy: -1)
        let line = NSBezierPath()
        line.move(to: NSPoint(x: square.minX, y: square.maxY))
        line.line(to: NSPoint(x: square.maxX, y: square.minY))
        line.lineCapStyle = .round
        line.lineWidth = lineWidth + 2 * gap
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        line.stroke()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        line.lineWidth = lineWidth
        NSColor.black.setStroke()
        line.stroke()
    }

    private static let badgeDiameter: CGFloat = 8
    private static let badgeOverhang: CGFloat = 2

    /// A round badge with "!" at the top right, where a slash leaves room, standing out a
    /// little past the symbol's corner, as the system's badged symbols do, and cut free of
    /// the symbol by a ring.
    private static func drawBadge(in rect: NSRect) {
        let diameter = badgeDiameter
        let badge = NSRect(x: rect.maxX + badgeOverhang - diameter, y: rect.maxY + badgeOverhang - diameter, width: diameter, height: diameter)
        let ring: CGFloat = 1.5
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSBezierPath(ovalIn: badge.insetBy(dx: -ring, dy: -ring)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        NSColor.black.setFill()
        NSBezierPath(ovalIn: badge).fill()
        // The mark is cut out of the disc, so it shows the menu bar through it.
        let mark = NSImage(systemSymbolName: "exclamationmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: diameter * 0.75, weight: .black))
        if let mark {
            let markRect = NSRect(x: badge.midX - mark.size.width / 2, y: badge.midY - mark.size.height / 2,
                                  width: mark.size.width, height: mark.size.height)
            mark.draw(in: markRect, from: .zero, operation: .destinationOut, fraction: 1)
        }
    }
}
