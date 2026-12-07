import ApplicationServices
import Foundation

/// Reads what the focused window of an app shows, from its accessibility tree, as lines
/// of text. The app being read pays for each question, so a read has limits on time and
/// on the number of elements.
nonisolated struct WindowContentReader: Sendable {
    struct Content: Sendable, Equatable {
        var lines: [String]
        var elementCount: Int
        /// Whether a limit ended the read before the whole tree was seen.
        var isTruncated: Bool
    }

    static let maximumElementCount = 20_000
    static let maximumDuration: TimeInterval = 2
    static let maximumCharacterCount = 1_000_000
    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXChildrenAttribute,
    ]

    func read(pid: pid_t) -> Content? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let start = Date()
        var content = Content(lines: [], elementCount: 0, isTruncated: false)
        var characterCount = 0
        // Depth first, so the lines come in the order the window is read.
        var stack: [(element: AXUIElement, depth: Int)] = [(focused as! AXUIElement, 0)]
        while let (element, depth) = stack.popLast() {
            let isOverLimit = content.elementCount >= Self.maximumElementCount || characterCount >= Self.maximumCharacterCount
                || Date().timeIntervalSince(start) >= Self.maximumDuration
            if isOverLimit {
                content.isTruncated = true
                break
            }
            content.elementCount += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, [], &values) == .success,
                  let values = values as? [AnyObject], values.count == 6 else { continue }
            let lines = Self.lines(
                role: values[0] as? String, subrole: values[1] as? String, title: values[2] as? String,
                value: values[3] as? String, description: values[4] as? String, depth: depth
            )
            characterCount += lines.reduce(0) { $0 + $1.count }
            content.lines += lines
            if let children = values[5] as? [AXUIElement] {
                stack.append(contentsOf: children.reversed().map { ($0, depth + 1) })
            }
        }
        return content
    }

    /// The lines that stand for one element: its role and what it says, indented by its
    /// depth. An element that says nothing gives no line. What a password field holds is
    /// left out.
    static func lines(role: String?, subrole: String?, title: String?, value: String?, description: String?, depth: Int) -> [String] {
        let isSecure = subrole == (kAXSecureTextFieldSubrole as String)
        var texts: [String] = []
        for text in [title, isSecure ? nil : value, description] {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, !texts.contains(text) else { continue }
            texts.append(text)
        }
        guard !texts.isEmpty else { return [] }
        let indent = String(repeating: " ", count: min(depth, 24))
        let name = role.map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 } ?? "Unknown"
        // A long value, such as the text of a document, is one line per line of its own,
        // so that a change in it touches few lines.
        var lines = texts.joined(separator: " | ").split(whereSeparator: \.isNewline).map { indent + " " + $0 }
        lines[0] = indent + name + ": " + lines[0].dropFirst(indent.count + 1)
        return lines
    }
}
