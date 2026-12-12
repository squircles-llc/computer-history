import AppKit
import OSLog

/// The tokens of a text field, as AppKit keeps them for SwiftUI's searchable tokens: an
/// array of `NSTextToken` in front of the text typed, drawn and edited by the field itself.
/// The delete key removes a token, the arrow keys move over them, and the field's delegate
/// hears of each change. The interface is private, so it is looked up by name; while it is
/// missing the field takes no tokens and the log names what is missing.
///
/// The field gives each token's cell only the token's title: the token's image is not drawn,
/// and an image given to the cell makes it an image cell, which drops the title. So each
/// cell's title is made the image followed by the words, as an attributed string.
@MainActor
enum TextFieldTokens {
    /// One token: what tells it apart, its words, its picture, and what VoiceOver says of it.
    struct Token {
        let key: String
        let title: String
        let image: NSImage?
        let accessibilityLabel: String
    }

    private static let tokenClass = NSClassFromString("NSTextToken") as? NSObject.Type
    private static let tokensKey = "__tokensObjectiveC"
    private static let textKey = "__untokenizedTextObjectiveC"
    private static let logger = Logger(subsystem: "Search", category: "Tokens")

    /// Whether this macOS has the interface; checked once, and logged when it does not.
    static let isAvailable: Bool = {
        var missing: [String] = []
        if let tokenClass {
            for name in ["setRepresentedObject:", "setTitle:", "setImage:", "representedObject"] where !tokenClass.instancesRespond(to: NSSelectorFromString(name)) {
                missing.append("-[NSTextToken \(name)]")
            }
        } else {
            missing.append("NSTextToken")
        }
        for name in ["set\(tokensKey):", textKey, "set\(textKey):"] where !NSTextField.instancesRespond(to: NSSelectorFromString(name)) {
            missing.append("-[NSTextField \(name)]")
        }
        for name in missing { logger.fault("Search tokens are off: \(name, privacy: .public) is missing.") }
        return missing.isEmpty
    }()

    /// Puts the title of each token on the baseline of the text beside it, at every font size.
    ///
    /// The field draws a token with `NSSegmentedTokenAttachmentCell`, which sizes itself to
    /// the field's font and centres its title in its height, but inherits
    /// `NSTokenAttachmentCell`'s baseline offset, a fixed 3 points below the baseline. The two
    /// agree only near 13 points: in the 20-point search field the title stood 2 points above
    /// the typed text. So the cell is given the offset its own title implies. The cell centres
    /// the line box of its title, whose ascent and descent are whole points, at a whole point,
    /// so the title's baseline is that far below the cell's top. The method is added to the
    /// subclass, which does not define it: nothing of AppKit's is replaced, and a later macOS
    /// whose cell defines it keeps its own.
    private static let placesTitlesOnBaseline: Bool = {
        let selector = NSSelectorFromString("cellBaselineOffset")
        guard let cellClass = NSClassFromString("AppKit.NSSegmentedTokenAttachmentCell"),
              let inherited = class_getInstanceMethod(cellClass, selector) else {
            logger.fault("Search tokens are drawn off the baseline: AppKit.NSSegmentedTokenAttachmentCell is missing.")
            return false
        }
        // A function pointer into AppKit, the same on every thread.
        nonisolated(unsafe) let inheritedOffset = unsafeBitCast(
            method_getImplementation(inherited), to: (@convention(c) (AnyObject, Selector) -> NSPoint).self
        )
        let offset: @convention(block) (NSTextAttachmentCell) -> NSPoint = { cell in
            MainActor.assumeIsolated {
                guard let font = cell.font else { return inheritedOffset(cell, selector) }
                let height = cell.cellSize().height
                let ascent = font.ascender.rounded(), descent = (-font.descender).rounded()
                let titleBaseline = ((height - ascent - descent) / 2).rounded(.down) + ascent
                return NSPoint(x: 0, y: titleBaseline - height)
            }
        }
        return class_addMethod(cellClass, selector, imp_implementationWithBlock(offset), method_getTypeEncoding(inherited))
    }()

    /// Gives the field these tokens, in this order, in front of the text it holds.
    static func set(_ tokens: [Token], in field: NSTextField) {
        guard isAvailable, let tokenClass else { return }
        _ = placesTitlesOnBaseline
        let objects = tokens.map { token -> NSObject in
            let object = tokenClass.init()
            object.setValue(token.key, forKey: "representedObject")
            object.setValue(token.title, forKey: "title")
            object.setValue(token.image, forKey: "image")
            return object
        }
        field.setValue(objects, forKey: tokensKey)
        objc_setAssociatedObject(field, &shownKey, tokens.map(Shown.init), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        showPictures(in: field)
    }

    /// The tokens last given to a field, kept on it: the field makes its cells again from the
    /// tokens' titles whenever its tokens or its text are set, and they are given their
    /// pictures again then. Editing keeps the cells.
    private final class Shown: NSObject {
        let token: Token
        init(_ token: Token) { self.token = token }
    }
    nonisolated(unsafe) private static var shownKey: UInt8 = 0

    /// Gives the field's cells their tokens' pictures and labels. A cell holds its token as a
    /// Swift value that cannot be read from here, so the cells are matched to the tokens by
    /// their order, which is the field's.
    private static func showPictures(in field: NSTextField) {
        let tokens = (objc_getAssociatedObject(field, &shownKey) as? [Shown] ?? []).map(\.token)
        for cells in cells(in: field) {
            for (cell, token) in zip(cells, tokens) { show(token, in: cell) }
        }
    }

    /// The cells that draw the field's tokens, in their order: those of the text it holds,
    /// and while it is edited those of its field editor's text.
    private static func cells(in field: NSTextField) -> [[NSTextAttachmentCell]] {
        var texts = [field.attributedStringValue]
        if let editor = field.currentEditor() as? NSTextView, let storage = editor.textStorage { texts.append(storage) }
        return texts.map { text in
            var cells: [NSTextAttachmentCell] = []
            text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let cell = (value as? NSTextAttachment)?.attachmentCell as? NSTextAttachmentCell { cells.append(cell) }
            }
            return cells
        }
    }

    /// The space between a token's picture and its words.
    private static let imageSpacing: CGFloat = 4

    /// Draws the token's picture before its words in the cell, centred on the words' capital
    /// letters as a symbol beside text is, and gives the cell its VoiceOver label.
    private static func show(_ token: Token, in cell: NSTextAttachmentCell) {
        cell.setAccessibilityLabel(token.accessibilityLabel)
        guard let image = token.image else { return }
        let current = cell.attributedStringValue
        var attributes = current.length > 0 ? current.attributes(at: 0, effectiveRange: nil) : [:]
        // A cell given its picture before is given it again from the words' own attributes.
        attributes.removeValue(forKey: .attachment)
        let font = attributes[.font] as? NSFont ?? cell.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(
            x: 0, y: ((font.capHeight - image.size.height) / 2).rounded(), width: image.size.width, height: image.size.height
        )
        // The cell leaves out kerning, and measures an attachment by its image, not its
        // bounds, so the space after the picture is an empty image of its width.
        let space = NSTextAttachment()
        space.image = NSImage(size: NSSize(width: imageSpacing, height: 1))
        space.bounds = NSRect(x: 0, y: 0, width: imageSpacing, height: 1)
        let title = NSMutableAttributedString(attachment: attachment)
        title.append(NSAttributedString(attachment: space))
        title.addAttributes(attributes, range: NSRange(location: 0, length: title.length))
        title.append(NSAttributedString(string: token.title, attributes: attributes))
        cell.attributedStringValue = title
    }

    /// The keys of the field's tokens, in their order.
    static func keys(in field: NSTextField) -> [String] {
        guard isAvailable else { return [] }
        return (field.value(forKey: tokensKey) as? [NSObject] ?? []).compactMap { $0.value(forKey: "representedObject") as? String }
    }

    /// The text typed after the tokens.
    static func text(in field: NSTextField) -> String {
        guard isAvailable else { return field.stringValue }
        return field.value(forKey: textKey) as? String ?? ""
    }

    /// Replaces the text typed after the tokens; the tokens stay.
    static func setText(_ text: String, in field: NSTextField) {
        guard isAvailable else { return field.stringValue = text }
        field.setValue(text, forKey: textKey)
        showPictures(in: field)
    }
}
