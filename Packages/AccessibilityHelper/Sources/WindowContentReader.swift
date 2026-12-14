import Foundation

/// Reads what the focused window of an app shows, from its accessibility tree, as lines
/// of text. The app being read pays for each question, so a read has limits on time and
/// on the number of elements, and ends when the app stops answering.
///
/// The window is walked from its root: each element is asked what it says and what its
/// children are. Each element is read once, however many paths lead to it: a tree can
/// hold an element twice, and even hold an element inside itself. A web page is not
/// walked. It is asked once for all of its elements, and those are asked what they say
/// from several threads, which takes a half to a quarter of the time of a walk for the
/// same lines. A page that does not know that question is walked.
enum WindowContentReader {
    static let maximumElementCount = 20_000
    /// How many elements of a page are asked for their attributes between two looks at the limits.
    static let batchSize = 500
    private static let webAreaRole = "AXWebArea"

    static func read<Tree: WindowContentTree>(from root: Tree.Element, in tree: Tree) -> WindowContent {
        let start = Date()
        var content = WindowContent(lines: [], elementCount: 0, isTruncated: false)
        var characterCount = 0, unitCount = 0
        /// Whether a line did not fit whole: the text is then at its limit.
        var isFull = false
        func isOverLimit() -> Bool {
            content.elementCount >= maximumElementCount || isFull || characterCount >= WindowContent.maximumCharacterCount
                || unitCount >= WindowContent.maximumUnitCount || Date().timeIntervalSince(start) >= WindowContent.maximumDuration
        }
        func add(_ attributes: WindowContentAttributes<Tree.Element>, depth: Int) {
            let lines = lines(
                role: attributes.role, subrole: attributes.subrole, isSubroleKnown: attributes.isSubroleKnown, title: attributes.title,
                value: attributes.value, description: attributes.description, depth: depth
            )
            // What one element says is cut where the window's text reaches its limit: a
            // read is never longer than that, whatever a single element holds. Every line
            // but the last is whole, and the answer says when the last is not.
            for line in lines {
                guard !isFull else { return }
                let start = TextCut.start(
                    of: line, characters: WindowContent.maximumCharacterCount - characterCount,
                    units: WindowContent.maximumUnitCount - unitCount - WindowContent.unitsPerLine
                )
                if start.isCut {
                    content.isTruncated = true
                    // Nothing is added after this line, whichever limit cut it.
                    isFull = true
                    guard !start.text.isEmpty else { return }
                    content.isLastLineCut = true
                }
                characterCount += start.text.count
                unitCount += start.text.utf16.count + WindowContent.unitsPerLine
                content.lines.append(String(start.text))
            }
        }
        var seen: Set<Tree.Element> = []
        // Depth first, so the lines come in the order the window is read.
        var stack: [(element: Tree.Element, depth: Int)] = [(root, 0)]
        walk: while let (element, depth) = stack.popLast() {
            guard !isOverLimit() else {
                content.isTruncated = true
                break
            }
            guard seen.insert(element).inserted else { continue }
            content.elementCount += 1
            let attributes: WindowContentAttributes<Tree.Element>
            switch tree.attributes(ofEach: [element], with: .children).first {
            case .value(let value): attributes = value
            case .notAnswering:
                content.isTruncated = true
                break walk
            case .none?, nil: continue
            }
            add(attributes, depth: depth)
            guard attributes.role == webAreaRole else {
                stack.append(contentsOf: attributes.children.reversed().map { ($0, depth + 1) })
                continue
            }
            var inside: [Tree.Element]
            switch tree.descendants(ofWebArea: element) {
            case .value(let found): inside = found
            case .notAnswering:
                content.isTruncated = true
                break walk
            case .none:
                stack.append(contentsOf: attributes.children.reversed().map { ($0, depth + 1) })
                continue
            }
            // The page itself may be among them, and so may elements already read.
            inside = inside.filter { seen.insert($0).inserted }
            // The elements come in document order, so an element's parent comes before
            // it, and its depth is its parent's plus one.
            var depths = [element: depth]
            var position = 0
            while position < inside.count {
                guard !isOverLimit() else {
                    content.isTruncated = true
                    break walk
                }
                let count = min(batchSize, maximumElementCount - content.elementCount, inside.count - position)
                let batch = Array(inside[position..<position + count])
                position += count
                content.elementCount += count
                for (member, answer) in zip(batch, tree.attributes(ofEach: batch, with: .parent)) {
                    switch answer {
                    case .value(let attributes):
                        let memberDepth = attributes.parent.flatMap { depths[$0] }.map { $0 + 1 } ?? depth + 1
                        depths[member] = memberDepth
                        add(attributes, depth: memberDepth)
                    case .notAnswering:
                        content.isTruncated = true
                        break walk
                    case .none: continue
                    }
                }
            }
        }
        return content
    }

    /// The lines that stand for one element: its role and what it says, indented by its
    /// depth. An element that says nothing gives no line. What a password field holds is
    /// left out, and so is what an element holds that did not tell whether it is one.
    static func lines(
        role: String?, subrole: String?, isSubroleKnown: Bool = true, title: String?, value: String?, description: String?, depth: Int
    ) -> [String] {
        let isSecure = !isSubroleKnown || subrole == AccessibilityFocus.secureTextFieldSubrole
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
