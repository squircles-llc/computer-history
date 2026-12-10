import AppKit
import Testing
@testable import App

/// The menu bar icon in every state. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite struct StatusIconTests {
    /// Every state there is. Sound is recorded only while the screen is: a pause stops both.
    private static let states: [(name: String, icon: StatusIcon)] = [
        ("Recording", StatusIcon(isRecording: true, isRecordingAudio: false, needsAttention: false)),
        ("Recording, with sound", StatusIcon(isRecording: true, isRecordingAudio: true, needsAttention: false)),
        ("Recording, needs attention", StatusIcon(isRecording: true, isRecordingAudio: false, needsAttention: true)),
        ("Recording, with sound, needs attention", StatusIcon(isRecording: true, isRecordingAudio: true, needsAttention: true)),
        ("Not recording", StatusIcon(isRecording: false, isRecordingAudio: false, needsAttention: false)),
        ("Not recording, needs attention", StatusIcon(isRecording: false, isRecordingAudio: false, needsAttention: true)),
    ]

    @Test func theDescriptionSaysTheState() {
        #expect(StatusIcon(isRecording: true, isRecordingAudio: false, needsAttention: false).accessibilityDescription == "Recording")
        #expect(StatusIcon(isRecording: true, isRecordingAudio: true, needsAttention: false).accessibilityDescription == "Recording screen and sound")
        #expect(StatusIcon(isRecording: false, isRecordingAudio: false, needsAttention: true).accessibilityDescription == "Not recording, needs attention")
    }

    /// Each state is drawn from a symbol the app or the system has, on one canvas, so that
    /// the symbol does not move when the state changes.
    @Test func everyStateHasItsSymbolAndOneSize() {
        for state in Self.states {
            let name = state.icon.symbolName
            #expect(NSImage(named: name) != nil || NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
            #expect(state.icon.image.isTemplate)
        }
        #expect(Set(Self.states.map { "\($0.icon.image.size)" }).count == 1)
    }

    /// The base stands at one place in every state, and the image has one size: nothing
    /// moves in the menu bar when a badge or the slash comes or goes. Measured on the pixels
    /// of each state drawn at 1× and 2× with the base in its own colour, against the plain
    /// symbol: nowhere does a state have more of the base than the plain symbol has (a cut-out
    /// may take some away), so the base has not moved by as little as half a pixel.
    @Test func theBaseDoesNotMoveBetweenStates() throws {
        for scale in [1, 2] {
            let plain = try Self.baseCoverage(Self.states[0].icon, scale: scale)
            for state in Self.states.dropFirst() {
                let coverage = try Self.baseCoverage(state.icon, scale: scale)
                #expect(coverage.count == plain.count, "\(state.name) at \(scale)×")
                guard coverage.count == plain.count else { continue }
                let excess = zip(coverage, plain).map { $0 - $1 }.max() ?? 0
                #expect(excess < 0.2, "\(state.name) at \(scale)×: \(excess) more of the base at a pixel")
            }
        }
    }

    /// How much of each pixel the base covers, row by row, with the image's size.
    private static func baseCoverage(_ icon: StatusIcon, scale: Int) throws -> [CGFloat] {
        let image = icon.image(base: .red, rest: .blue)
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * scale, pixelsHigh: Int(image.size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        var coverage: [CGFloat] = []
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let color = try #require(bitmap.colorAt(x: x, y: y))
                // The share of the pixel's colour that is the base's red, times its coverage.
                let total = color.redComponent + color.blueComponent
                coverage.append(total > 0 ? color.alphaComponent * color.redComponent / total : 0)
            }
        }
        return coverage
    }

    /// Every state on light and dark menu bars, and with Increase Contrast, where the menu
    /// bar is solid and the icon is drawn in full black or white, at 1×, 2× and 4×, with a
    /// one-pixel outline of the image's bounds, which every state shares. The menu bar draws
    /// a template image in its label colour; the preview does the same.
    @Test func previews() throws {
        guard let directory = PreviewImage.directory else { return }
        let bars: [(name: String, background: NSColor, foreground: NSColor)] = [
            ("light", NSColor(white: 0.93, alpha: 1), NSColor(white: 0, alpha: 0.85)),
            ("dark", NSColor(white: 0.16, alpha: 1), NSColor(white: 1, alpha: 0.85)),
            ("light, more contrast", .white, .black),
            ("dark, more contrast", .black, .white),
        ]
        for scale: CGFloat in [1, 2, 4] {
            try preview(bars: bars, scale: scale, to: directory.appending(path: "status-icon-\(Int(scale))x.png"))
        }
    }

    private func preview(bars: [(name: String, background: NSColor, foreground: NSColor)], scale: CGFloat, to file: URL) throws {
        let rowHeight: CGFloat = 24, labelWidth: CGFloat = 240, columnWidth: CGFloat = 60
        let size = NSSize(width: labelWidth + columnWidth * CGFloat(bars.count), height: rowHeight * CGFloat(Self.states.count + 1))
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        let font = NSFont.systemFont(ofSize: 11)
        for (column, bar) in bars.enumerated() {
            let x = labelWidth + CGFloat(column) * columnWidth
            NSAttributedString(string: bar.name, attributes: [.font: NSFont.systemFont(ofSize: 8)])
                .draw(in: NSRect(x: x + 2, y: size.height - rowHeight + 2, width: columnWidth - 4, height: rowHeight - 4))
            bar.background.setFill()
            NSRect(x: x, y: 0, width: columnWidth, height: size.height - rowHeight).fill()
        }
        for (row, state) in Self.states.enumerated() {
            let y = size.height - rowHeight * CGFloat(row + 2)
            NSAttributedString(string: state.name, attributes: [.font: font])
                .draw(at: NSPoint(x: 6, y: y + (rowHeight - font.capHeight) / 2 - 3))
            let image = state.icon.image
            for (column, bar) in bars.enumerated() {
                let rect = NSRect(
                    x: labelWidth + CGFloat(column) * columnWidth + (columnWidth - image.size.width) / 2,
                    y: y + (rowHeight - image.size.height) / 2, width: image.size.width, height: image.size.height
                )
                Self.tinted(image, bar.foreground).draw(in: rect)
                NSColor.systemRed.withAlphaComponent(0.8).setStroke()
                let outline = NSBezierPath(rect: rect.insetBy(dx: -0.5 / scale, dy: -0.5 / scale))
                outline.lineWidth = 1 / scale
                outline.stroke()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try bitmap.representation(using: .png, properties: [:])?.write(to: file)
    }

    private static func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}
