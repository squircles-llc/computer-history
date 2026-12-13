import AppKit
import Testing
@testable import App

/// The tokens of a text field, measured from the field as it draws: each token's picture
/// before its title, and its title on the baseline of the text typed beside it.
@Suite @MainActor struct TextFieldTokensTests {
    /// What a token may show beside its title, as the search panel gives them.
    private static let images: [String: NSImage?] = [
        "none": nil,
        "symbol": NSImage(systemSymbolName: "calendar", accessibilityDescription: nil),
        // Dark, so that it counts as ink.
        "picture": NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemIndigo.shadow(withLevel: 0.6)?.setFill()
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
        let window = FieldEditorTestWindow(contentRect: field.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView?.addSubview(field)
        defer {
            window.contentView = NSView()
            window.close()
        }
        // One capital letter a word, whose ink ends on the baseline and has no gap inside.
        // A picture at the size the search panel gives one beside its text: 16 points at 20.
        let picture = (Self.images[image] ?? nil).map { image in
            guard !image.isTemplate, let sized = image.copy() as? NSImage else { return image }
            sized.size = NSSize(width: fontSize * 0.8, height: fontSize * 0.8)
            return sized
        }
        let tokens = ["H", "H"].enumerated().map {
            TextFieldTokens.Token(key: "\($0.offset)", title: $0.element, image: picture, accessibilityLabel: $0.element)
        }
        TextFieldTokens.set(tokens, in: field)
        TextFieldTokens.setText("H", in: field)

        // Drawn by the field itself, and by its field editor while it is typed in.
        for editing in [false, true] {
            if editing { #expect(window.makeFirstResponder(field)) }
            // Each token with a picture shows it before its title: a run of ink of its own.
            let runs = try Self.baselines(of: field)
            let hasImage = Self.images[image] ?? nil != nil
            try #require(runs.count == (hasImage ? 5 : 3), "editing \(editing): \(runs.count) runs of ink found")
            let baselines = hasImage ? [runs[1], runs[3], runs[4]] : runs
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

    @Test func aLongNameEndsInAnEllipsisAndKeepsItsFullAccessibilityLabel() throws {
        try #require(TextFieldTokens.isAvailable)
        let field = SearchPanelView.makeField()
        field.frame = NSRect(x: 0, y: 0, width: 400, height: 30)
        let name = "Mira Catherine Chen Smith"
        TextFieldTokens.set([.init(key: "person", title: name, image: Self.images["picture"] ?? nil, accessibilityLabel: name)], in: field)
        let text = field.attributedStringValue
        let attachment = try #require(text.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
        let cell = try #require(attachment.attachmentCell as? NSTextAttachmentCell)
        let title = cell.attributedStringValue
        let paragraph = try #require(title.attribute(.paragraphStyle, at: title.length - 1, effectiveRange: nil) as? NSParagraphStyle)
        #expect(paragraph.lineBreakMode == .byTruncatingTail)
        #expect(cell.accessibilityLabel() == name)
        #expect(TextFieldTokens.keys(in: field) == ["person"])
    }

    /// VoiceOver hears each token with the kind of thing it keeps the search to, while the
    /// field is shown and while it is typed in.
    @Test func eachTokenHasItsKindInItsAccessibilityLabel() throws {
        try #require(TextFieldTokens.isAvailable)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
        let window = FieldEditorTestWindow(contentRect: field.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(field)
        defer {
            window.contentView = NSView()
            window.close()
        }
        let kinds: [SearchToken.Kind] = [.app, .site, .period, .person]
        let tokens = kinds.map { kind in
            TextFieldTokens.Token(key: "\(kind)", title: "Title", image: nil, accessibilityLabel: SearchPanelView.accessibilityLabel(of: kind, title: "Title"))
        }
        #expect(tokens.map(\.accessibilityLabel) == ["App: Title", "Website: Title", "Date: Title", "Person: Title"])
        for editing in [false, true] {
            if editing { #expect(window.makeFirstResponder(field)) }
            TextFieldTokens.set(tokens, in: field)
            var labels: [String] = []
            let text = (field.currentEditor() as? NSTextView)?.textStorage ?? field.attributedStringValue
            text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let label = ((value as? NSTextAttachment)?.attachmentCell as? NSCell)?.accessibilityLabel() { labels.append(label) }
            }
            #expect(labels == tokens.map(\.accessibilityLabel), "editing \(editing)")
        }
    }
}
