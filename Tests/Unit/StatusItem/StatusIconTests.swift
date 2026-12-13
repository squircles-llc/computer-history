import AppKit
import CoreImage
import Testing
@testable import App

/// The menu bar icon in every state. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite struct StatusIconTests {
    /// Every symbol there is. Sound recorded is something recorded: a pause stops both.
    private static let states: [(name: String, icon: StatusIcon)] = [
        ("Recording", StatusIcon(isRecording: true, isRecordingScreen: true, isRecordingAudio: false, needsAttention: false)),
        ("Recording, with sound", StatusIcon(isRecording: true, isRecordingScreen: true, isRecordingAudio: true, needsAttention: false)),
        ("Recording, needs attention", StatusIcon(isRecording: true, isRecordingScreen: true, isRecordingAudio: false, needsAttention: true)),
        ("Recording, with sound, needs attention", StatusIcon(isRecording: true, isRecordingScreen: true, isRecordingAudio: true, needsAttention: true)),
        ("Not recording", StatusIcon(isRecording: false, isRecordingScreen: false, isRecordingAudio: false, needsAttention: false)),
        ("Not recording, needs attention", StatusIcon(isRecording: false, isRecordingScreen: false, isRecordingAudio: false, needsAttention: true)),
    ]

    /// A state of the recorders: the switch on, and what each records.
    private static func recording(
        screen: CaptureController.State, macSound: Bool = false, microphone: Bool = false, isLogging: Bool = true, isRecordingEnabled: Bool = true
    ) -> RecordingState {
        RecordingState(
            isRecordingEnabled: isRecordingEnabled, screen: screen,
            sound: SoundCaptureStatus(
                isOn: macSound || microphone, isTappingMacSound: macSound, microphones: microphone ? [MicrophoneDevice(id: 1, uid: "built-in", name: "MacBook Pro Microphone", transport: "bltn")] : [],
                systemSoundPermission: macSound ? .allowed : .refused
            ),
            isLogging: isLogging
        )
    }

    @Test func theDescriptionSaysTheState() {
        #expect(StatusIcon(Self.recording(screen: .capturing), needsAttention: false).accessibilityDescription == "Recording")
        #expect(StatusIcon(Self.recording(screen: .capturing, macSound: true), needsAttention: false).accessibilityDescription == "Recording screen and audio")
        #expect(StatusIcon(Self.recording(screen: .paused, isLogging: false, isRecordingEnabled: false), needsAttention: true).accessibilityDescription == "Not recording, needs attention")
    }

    /// The icon follows everything that records, not the screen alone. Without the Screen
    /// Recording permission, the log and sound go on: the symbol is not crossed out, VoiceOver
    /// does not say "Not recording", and the waveform shows while sound is recorded.
    @Test func theIconFollowsEveryRecorder() {
        let logOnly = StatusIcon(Self.recording(screen: .needsPermission), needsAttention: true)
        #expect(logOnly.symbolName == "backward.badge.exclamationmark.fill")
        #expect(logOnly.accessibilityDescription == "Recording, needs attention")

        let soundWithoutScreen = StatusIcon(Self.recording(screen: .needsPermission, microphone: true), needsAttention: true)
        #expect(soundWithoutScreen.symbolName == "backward.badge.waveform.badge.exclamationmark.fill")
        #expect(soundWithoutScreen.accessibilityDescription == "Recording audio, needs attention")
        let soundWhileDisplaysSleep = StatusIcon(Self.recording(screen: .displaysAsleep, macSound: true), needsAttention: false)
        #expect(soundWhileDisplaysSleep.symbolName == "backward.badge.waveform.fill")
        #expect(soundWhileDisplaysSleep.accessibilityDescription == "Recording audio")

        // Crossed out only while nothing records.
        let paused = StatusIcon(Self.recording(screen: .paused, isLogging: false, isRecordingEnabled: false), needsAttention: false)
        #expect(paused.symbolName == "backward.slash.fill")
        #expect(paused.accessibilityDescription == "Not recording")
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

    /// The menu bar centres the image in the item. Each state's optical centre is the centre
    /// of the blob its image becomes when blurred; the image's left edge is placed so that the
    /// two states shown most, recording and recording with sound, have their optical centres
    /// as far on either side of the item's centre. Measured on the outlines as drawn at 8×:
    /// at 1× and 2× AppKit aligns a symbol's drawing to the pixels, which moves it by up to a
    /// fifth of a point.
    @Test func theStatesShownMostAreOpticallyCentred() throws {
        let offsets = try Self.states[0...1].map { try Self.blobOffset($0.icon, scale: 8).x }
        #expect(abs(offsets.reduce(0, +) / 2) <= 0.05, "\(offsets)")
    }

    /// The centre of the blob a state's image becomes when blurred, as the menu bar draws it
    /// at the scale given: its pixels' mean position weighted by their opacity, in points from
    /// the image's centre, x to the right and y up.
    private static func blobOffset(_ icon: StatusIcon, scale: Int, blur: CGFloat = 2) throws -> CGPoint {
        let image = icon.image
        // Room around the image for the blur to spread into, so that none of it is cut off.
        let margin = Int((4 * blur * CGFloat(scale)).rounded(.up))
        let width = Int(image.size.width) * scale + 2 * margin, height = Int(image.size.height) * scale + 2 * margin
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = NSSize(width: CGFloat(width) / CGFloat(scale), height: CGFloat(height) / CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let inset = CGFloat(margin) / CGFloat(scale)
        image.draw(in: NSRect(origin: NSPoint(x: inset, y: inset), size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        let sharp = try #require(CIImage(bitmapImageRep: bitmap))
        let blurred = sharp.clampedToExtent().applyingGaussianBlur(sigma: Double(blur) * Double(scale)).cropped(to: sharp.extent)
        let output = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: output)
        NSGraphicsContext.current?.ciContext?.draw(blurred, in: CGRect(x: 0, y: 0, width: width, height: height), from: sharp.extent)
        NSGraphicsContext.restoreGraphicsState()
        var mass: CGFloat = 0, sum = CGPoint.zero
        for row in 0..<height {
            for column in 0..<width {
                let alpha = try #require(output.colorAt(x: column, y: row)).alphaComponent
                mass += alpha
                sum.x += alpha * (CGFloat(column) + 0.5)
                // The bitmap's first row is its top.
                sum.y += alpha * (CGFloat(height - row) - 0.5)
            }
        }
        return CGPoint(x: (sum.x / mass - CGFloat(width) / 2) / CGFloat(scale), y: (sum.y / mass - CGFloat(height) / 2) / CGFloat(scale))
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
    /// one-pixel outline of the image's bounds, which every state shares, ticks at the
    /// image's centre and a cross at the state's optical centre. The menu bar draws a
    /// template image in its label colour; the preview does the same. Each state's optical
    /// centre, as offsets from the image's centre in points at 1×, 2× and 8× (the outlines as
    /// they are), goes to `status-icon-centres.txt`.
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
        var lines = ["Optical centre of each state, in points from the image's centre (x to the right, y up)"]
        for state in Self.states {
            let offsets = try [1, 2, 8].map { scale in
                let offset = try Self.blobOffset(state.icon, scale: scale)
                return String(format: "%d×: x %+.2f, y %+.2f", scale, offset.x, offset.y)
            }
            lines.append("\(state.name): " + offsets.joined(separator: "; "))
        }
        try (lines.joined(separator: "\n") + "\n").write(to: directory.appending(path: "status-icon-centres.txt"), atomically: true, encoding: .utf8)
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
            let centre = try Self.blobOffset(state.icon, scale: Int(scale))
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
                // Ticks above and below at the image's centre, and a cross at the optical centre.
                let marks = NSBezierPath()
                for (from, to) in [(rect.maxY + 1, rect.maxY + 3), (rect.minY - 3, rect.minY - 1)] {
                    marks.move(to: NSPoint(x: rect.midX, y: from))
                    marks.line(to: NSPoint(x: rect.midX, y: to))
                }
                marks.lineWidth = 1 / scale
                marks.stroke()
                let cross = NSPoint(x: rect.midX + centre.x, y: rect.midY + centre.y), arm: CGFloat = 2
                let mark = NSBezierPath()
                mark.move(to: NSPoint(x: cross.x - arm, y: cross.y))
                mark.line(to: NSPoint(x: cross.x + arm, y: cross.y))
                mark.move(to: NSPoint(x: cross.x, y: cross.y - arm))
                mark.line(to: NSPoint(x: cross.x, y: cross.y + arm))
                mark.lineWidth = 1 / scale
                NSColor.systemBlue.setStroke()
                mark.stroke()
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
