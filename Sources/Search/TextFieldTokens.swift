import AppKit
import OSLog

/// The tokens of a text field, as AppKit keeps them for SwiftUI's searchable tokens: an
/// array of `NSTextToken` in front of the text typed, drawn and edited by the field itself.
/// The delete key removes a token, the arrow keys move over them, and the field's delegate
/// hears of each change. The interface is private, so it is looked up by name; while it is
/// missing the field takes no tokens and the log names what is missing.
@MainActor
enum TextFieldTokens {
    /// One token: what tells it apart, its words and its picture.
    struct Token {
        let key: String
        let title: String
        let image: NSImage?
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

    /// Gives the field these tokens, in this order, in front of the text it holds.
    static func set(_ tokens: [Token], in field: NSTextField) {
        guard isAvailable, let tokenClass else { return }
        let objects = tokens.map { token -> NSObject in
            let object = tokenClass.init()
            object.setValue(token.key, forKey: "representedObject")
            object.setValue(token.title, forKey: "title")
            object.setValue(token.image, forKey: "image")
            return object
        }
        field.setValue(objects, forKey: tokensKey)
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
    }
}
