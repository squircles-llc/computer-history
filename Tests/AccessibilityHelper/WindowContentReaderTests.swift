import ApplicationServices
import Foundation
import Testing

/// Reading a window's content from a tree of elements: the walk, the one question to a
/// web page, and what ends a read early.
@Suite struct WindowContentReaderTests {
    /// A tree held in memory. Elements are numbers; the root is 0.
    private final class Tree: WindowContentTree {
        struct Node {
            var role: String
            var title: String?
            var value: String?
            var subrole: String?
            var children: [Int] = []
        }

        enum Search {
            /// The page answers with its elements, with or without itself in front.
            case answers(includingPage: Bool)
            case unknown
            case notAnswering
        }

        var nodes: [Int: Node] = [:]
        var search = Search.answers(includingPage: false)
        /// Elements that do not answer in time, and elements that have no answer.
        var silent: Set<Int> = []
        var unreadable: Set<Int> = []
        private(set) var askedOneByOne = 0
        private(set) var askedInBatches = 0
        private(set) var searchCount = 0

        private lazy var parents: [Int: Int] = Dictionary(
            nodes.flatMap { parent, node in node.children.map { ($0, parent) } }, uniquingKeysWith: { first, _ in first }
        )

        private func parent(of element: Int) -> Int? {
            parents[element]
        }

        func attributes(ofEach elements: [Int], with relation: WindowContentRelation) -> [WindowContentAnswer<WindowContentAttributes<Int>>] {
            if relation == .children { askedOneByOne += elements.count } else { askedInBatches += elements.count }
            return elements.map { element in
                if silent.contains(element) { return .notAnswering }
                guard let node = nodes[element], !unreadable.contains(element) else { return .none }
                return .value(WindowContentAttributes(
                    role: node.role, subrole: node.subrole, title: node.title, value: node.value, description: nil,
                    children: relation == .children ? node.children : [], parent: relation == .parent ? parent(of: element) : nil
                ))
            }
        }

        func descendants(ofWebArea element: Int) -> WindowContentAnswer<[Int]> {
            searchCount += 1
            func inOrder(_ element: Int) -> [Int] { [element] + (nodes[element]?.children ?? []).flatMap(inOrder) }
            switch search {
            case .answers(let includingPage): return .value(Array(inOrder(element).dropFirst(includingPage ? 0 : 1)))
            case .unknown: return .none
            case .notAnswering: return .notAnswering
            }
        }
    }

    /// A window with a toolbar, a page that holds a heading, a form with a password field
    /// and a nested page, and a status line after the page.
    private func makeWindow() -> Tree {
        let tree = Tree()
        tree.nodes = [
            0: .init(role: "AXWindow", title: "Window", children: [1, 3, 12]),
            1: .init(role: "AXToolbar", children: [2]),
            2: .init(role: "AXButton", title: "Back"),
            3: .init(role: "AXWebArea", title: "Page", children: [4, 6, 9]),
            4: .init(role: "AXHeading", children: [5]),
            5: .init(role: "AXStaticText", value: "Zeppelins"),
            6: .init(role: "AXGroup", children: [7, 8]),
            7: .init(role: "AXTextField", title: "Name", value: "Ada"),
            8: .init(role: "AXTextField", title: "Password", value: "hunter2", subrole: "AXSecureTextField"),
            9: .init(role: "AXGroup", children: [10]),
            10: .init(role: "AXWebArea", title: "Frame", children: [11]),
            11: .init(role: "AXStaticText", value: "Inside the frame"),
            12: .init(role: "AXStaticText", value: "Done"),
        ]
        return tree
    }

    private let expectedLines = [
        "Window: Window", "  Button: Back", " WebArea: Page", "   StaticText: Zeppelins", "   TextField: Name | Ada",
        "   TextField: Password", "   WebArea: Frame", "    StaticText: Inside the frame", " StaticText: Done",
    ]

    @Test func aPageAskedForItsElementsGivesTheLinesOfAWalk() {
        let walked = makeWindow()
        walked.search = .unknown
        let walk = WindowContentReader.read(from: 0, in: walked)
        #expect(walk.lines == expectedLines)
        #expect(walk.elementCount == 13 && !walk.isTruncated)
        #expect(walked.askedInBatches == 0)

        // Whether the page gives itself among its elements or not, the lines are the same
        // and the page is read once.
        for includingPage in [false, true] {
            let tree = makeWindow()
            tree.search = .answers(includingPage: includingPage)
            let content = WindowContentReader.read(from: 0, in: tree)
            #expect(content == walk)
            // The window, the toolbar, its button, the page and the status line are walked;
            // what is inside the page is asked for at once, the nested page included.
            #expect(tree.askedOneByOne == 5 && tree.askedInBatches == 8 && tree.searchCount == 1)
        }
    }

    @Test func anElementWhoseParentIsNotKnownStandsOneLevelBelowThePage() {
        let tree = makeWindow()
        // The heading gives no answer, so the text inside it has a parent that was not seen.
        tree.unreadable = [4]
        let content = WindowContentReader.read(from: 0, in: tree)
        #expect(content.lines.contains("  StaticText: Zeppelins"))
        #expect(!content.isTruncated)
    }

    @Test func anElementIsReadOnceHoweverManyPathsLeadToIt() {
        // A table cell is reached through its row and through its column, in a walk and
        // in what a page gives.
        for search in [Tree.Search.unknown, .answers(includingPage: true)] {
            let tree = Tree()
            tree.search = search
            tree.nodes = [
                0: .init(role: "AXWebArea", title: "Page", children: [1, 2]),
                1: .init(role: "AXRow", children: [3]),
                2: .init(role: "AXColumn", children: [3]),
                3: .init(role: "AXCell", value: "42"),
            ]
            let content = WindowContentReader.read(from: 0, in: tree)
            // The cell's depth follows the parent it names, which this tree does not fix.
            #expect(content.lines.first == "WebArea: Page" && content.lines.count == 2)
            #expect(content.lines.last?.trimmingCharacters(in: .whitespaces) == "Cell: 42")
            #expect(content.elementCount == 4 && !content.isTruncated)
            #expect(tree.askedOneByOne + tree.askedInBatches == 4)
        }

        // The lock screen's app gives itself as its focused window and lists itself among
        // its children; a walk that followed it would read it until a limit.
        let looped = Tree()
        looped.nodes = [
            0: .init(role: "AXApplication", title: "loginwindow", children: [0, 1]),
            1: .init(role: "AXGroup", children: [2, 0]),
            2: .init(role: "AXStaticText", value: "Enter Password", children: [1]),
        ]
        let content = WindowContentReader.read(from: 0, in: looped)
        #expect(content.lines == ["Application: loginwindow", "  StaticText: Enter Password"])
        #expect(content.elementCount == 3 && !content.isTruncated)
        #expect(looped.askedOneByOne == 3)
    }

    @Test func aReadEndsWhenTheAppStopsAnswering() {
        // A page that does not answer the one question is not walked instead.
        let hung = makeWindow()
        hung.search = .notAnswering
        let first = WindowContentReader.read(from: 0, in: hung)
        #expect(first.lines == ["Window: Window", "  Button: Back", " WebArea: Page"])
        #expect(first.isTruncated)
        #expect(hung.askedOneByOne == 4 && hung.askedInBatches == 0)

        // An element that does not answer ends the read, in the walk and inside a page.
        let walked = makeWindow()
        walked.silent = [1]
        let second = WindowContentReader.read(from: 0, in: walked)
        #expect(second.lines == ["Window: Window"] && second.isTruncated)
        let inPage = makeWindow()
        inPage.silent = [7]
        let third = WindowContentReader.read(from: 0, in: inPage)
        #expect(third.lines == ["Window: Window", "  Button: Back", " WebArea: Page", "   StaticText: Zeppelins"])
        #expect(third.isTruncated)

        // An element with no answer is passed over, and the read goes on.
        let partly = makeWindow()
        partly.unreadable = [2, 7]
        let fourth = WindowContentReader.read(from: 0, in: partly)
        #expect(fourth.lines == expectedLines.filter { $0 != "  Button: Back" && $0 != "   TextField: Name | Ada" })
        #expect(!fourth.isTruncated)
    }

    @Test func theLimitOnElementsHoldsInsideAPage() {
        let tree = Tree()
        let count = WindowContentReader.maximumElementCount + 700
        tree.nodes[0] = .init(role: "AXWindow", children: [1])
        tree.nodes[1] = .init(role: "AXWebArea", children: Array(2..<count))
        for element in 2..<count { tree.nodes[element] = .init(role: "AXStaticText", value: "text \(element)") }
        let content = WindowContentReader.read(from: 0, in: tree)
        #expect(content.elementCount == WindowContentReader.maximumElementCount)
        #expect(content.isTruncated)
        #expect(content.lines.count == WindowContentReader.maximumElementCount - 2)
        #expect(content.lines.last == "  StaticText: text \(WindowContentReader.maximumElementCount - 1)")
    }

    @Test func theLimitOnCharactersIsLookedAtBetweenBatches() {
        let tree = Tree()
        let long = String(repeating: "x", count: 5_000)
        tree.nodes[0] = .init(role: "AXWebArea", children: Array(1...2_000))
        for element in 1...2_000 { tree.nodes[element] = .init(role: "AXStaticText", value: long) }
        let content = WindowContentReader.read(from: 0, in: tree)
        #expect(content.isTruncated)
        // A million characters are 200 of these elements; the read ends at the batch that passes them.
        #expect(content.elementCount == 1 + WindowContentReader.batchSize)
    }

    /// What one element says is cut where the text of the window reaches its limit: one
    /// very long value does not make the read longer than a read may be, and what was
    /// read before it is kept.
    @Test func oneLongElementIsCutAtTheLimitOfTheWindow() {
        let tree = Tree()
        let long = String(repeating: "a", count: WindowContent.maximumCharacterCount + 100_000)
        tree.nodes = [
            0: .init(role: "AXWindow", title: "Window", children: [1, 2]),
            1: .init(role: "AXTextArea", value: long),
            2: .init(role: "AXStaticText", value: "After"),
        ]
        let content = WindowContentReader.read(from: 0, in: tree)
        #expect(content.isTruncated)
        #expect(content.lines.count == 2 && content.lines.first == "Window: Window")
        #expect(content.lines.reduce(0) { $0 + $1.count } == WindowContent.maximumCharacterCount)
        // The answer says that its last line is not whole, so that the start of a secret
        // at its end is not taken for text.
        #expect(content.isLastLineCut)
    }

    /// Every line but one that was cut is whole, and a read that ends between two lines
    /// says that no line was cut.
    @Test func aLineThatDoesNotFitAtAllIsLeftOut() {
        let tree = Tree()
        // As many characters as the first line may have after its role.
        let head = WindowContentReader.lines(role: "AXTextArea", subrole: nil, title: nil, value: "x", description: nil, depth: 1)[0].count - 1
        let fills = String(repeating: "a", count: WindowContent.maximumCharacterCount - head)
        tree.nodes = [
            0: .init(role: "AXWindow", children: [1, 2]),
            1: .init(role: "AXTextArea", value: fills + "\nsk-abcdefghijklmnopqrstuvwxyz"),
            2: .init(role: "AXStaticText", value: "After"),
        ]
        let content = WindowContentReader.read(from: 0, in: tree)
        #expect(content.lines.count == 1 && content.isTruncated && !content.isLastLineCut)
    }

    /// Characters of many code units each are counted by their units too: the answer fits
    /// a message whatever the characters are.
    @Test func theTextOfAWindowFitsAMessageWhateverItsCharacters() throws {
        let tree = Tree()
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let wide = String(repeating: family, count: 900_000)
        tree.nodes = [
            0: .init(role: "AXWindow", title: "Window", children: [1, 2]),
            1: .init(role: "AXTextArea", value: wide),
            2: .init(role: "AXStaticText", value: "After"),
        ]
        let content = WindowContentReader.read(from: 0, in: tree)
        #expect(content.isTruncated && content.isLastLineCut && content.lines.count == 2)
        #expect(content.lines.reduce(0) { $0 + $1.utf16.count } <= WindowContent.maximumUnitCount)
        #expect(content.lines.last?.last == Character(family))
        let reply = AccessibilityChannel.Reply(number: 1, outcome: .answer(.windowContent(content, tree: nil)))
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        #expect(try encoder.encode(reply).count <= AccessibilityChannel.maximumLength)
    }

    @Test func anElementBecomesALineWithItsRoleAndText() {
        #expect(WindowContentReader.lines(role: "AXButton", subrole: nil, title: "Send", value: nil, description: "Send message", depth: 2)
            == ["  Button: Send | Send message"])
        #expect(WindowContentReader.lines(role: "AXGroup", subrole: nil, title: "", value: nil, description: nil, depth: 1).isEmpty)
        // The same words in title and value are said once.
        #expect(WindowContentReader.lines(role: "AXStaticText", subrole: nil, title: "Inbox", value: "Inbox", description: nil, depth: 0)
            == ["StaticText: Inbox"])
    }

    @Test func aLongValueIsOneLinePerLine() {
        #expect(WindowContentReader.lines(role: "AXTextArea", subrole: nil, title: nil, value: "first\nsecond\n\nthird", description: nil, depth: 1)
            == [" TextArea: first", "  second", "  third"])
    }

    @Test func whatAPasswordFieldHoldsIsLeftOut() throws {
        // An element that did not tell whether it is a password field: its label is read, what it holds is not.
        #expect(WindowContentReader.lines(role: "AXTextField", subrole: nil, isSubroleKnown: false, title: "Password", value: "hunter2", description: nil, depth: 0)
            == ["TextField: Password"])
        var failed = AXError.cannotComplete, absent = AXError.noValue
        #expect(AccessibilityTree.isFailure(try #require(AXValueCreate(.axError, &failed))))
        #expect(!AccessibilityTree.isFailure(try #require(AXValueCreate(.axError, &absent))))
        #expect(!AccessibilityTree.isFailure("AXSecureTextField" as CFString))
        #expect(WindowContentReader.lines(role: "AXTextField", subrole: "AXSecureTextField", title: "Password", value: "hunter2", description: nil, depth: 0)
            == ["TextField: Password"])
    }
}
