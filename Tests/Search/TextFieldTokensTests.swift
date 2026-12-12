import AppKit
import Testing
@testable import App

/// The tokens of a text field, measured from the field as it draws: each token's title on the
/// baseline of the text typed beside it.
@Suite @MainActor struct TextFieldTokensTests {
    /// What a token may show beside its title, as the search panel gives them.
    private static let images: [String: NSImage?] = [
        "none": nil,
        "symbol": NSImage(systemSymbolName: "calendar", accessibilityDescription: nil),
        "picture": NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        },
    ]

    /// The pixels of a drawing, this many to the point.
    private static let scale = 4

    @Test(arguments: [11, 13, 17, 20, 24, 28, 34] as [CGFloat], ["none", "symbol", "picture"])
    func aTokensTitleSitsOnTheTypedTextsBaseline(fontSize: CGFloat, image: String) throws {
        try #require(TextFieldTokens.isAvailable)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: fontSize * 16, height: fontSize * 2))
        field.font = .systemFont(ofSize: fontSize)
        field.isBordered = false
        field.drawsBackground = true
        field.backgroundColor = .white
        field.usesSingleLineMode = true
        let window = NSWindow(contentRect: field.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView?.addSubview(field)
        defer {
            window.contentView = NSView()
            window.close()
        }
        // One capital letter a word, whose ink ends on the baseline and has no gap inside.
        let tokens = ["H", "H"].enumerated().map { TextFieldTokens.Token(key: "\($0.offset)", title: $0.element, image: Self.images[image] ?? nil) }
        TextFieldTokens.set(tokens, in: field)
        TextFieldTokens.setText("H", in: field)

        // Drawn by the field itself, and by its field editor while it is typed in.
        for editing in [false, true] {
            if editing { #expect(window.makeFirstResponder(field)) }
            let baselines = try Self.baselines(of: field)
            try #require(baselines.count == 3, "editing \(editing): \(baselines.count) words found")
            for (index, token) in baselines.dropLast().enumerated() {
                #expect(abs(token - baselines[2]) <= 0.25, "editing \(editing): token \(index) at \(token), typed text at \(baselines[2])")
            }
        }
    }

    /// The baseline of each word the field shows, left to right, in points from its top: the
    /// lowest row of each run of columns with ink.
    private static func baselines(of field: NSTextField) throws -> [CGFloat] {
        field.window?.contentView?.layoutSubtreeIfNeeded()
        let bounds = field.bounds
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width) * scale, pixelsHigh: Int(bounds.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        image.size = bounds.size
        field.cacheDisplay(in: bounds, to: image)
        let ink = (0..<image.pixelsWide).map { x in
            (0..<image.pixelsHigh).filter { y in
                let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) ?? .white
                return color.redComponent + color.greenComponent + color.blueComponent < 1.3
            }
        }
        // Words are more than 3 points apart.
        var words: [[Int]] = [], lastInk: Int?
        for (x, rows) in ink.enumerated() where !rows.isEmpty {
            if lastInk.map({ x - $0 > 3 * scale }) ?? true { words.append([]) }
            words[words.count - 1].append(contentsOf: rows)
            lastInk = x
        }
        return words.map { CGFloat($0.max()! + 1) / CGFloat(scale) }
    }
}
