import Foundation
import Testing

/// The search for the web page in a window, on elements of the test's own.
struct PageSearchTests {
    private struct Window {
        var nodes: [Int: PageSearch.Node<Int>]
        /// Elements whose app does not answer.
        var silent: Set<Int> = []

        func search(limit: Date = .distantFuture, now: () -> Date = Date.init) -> (url: String?, isWhole: Bool, asked: [Int]) {
            var asked: [Int] = []
            let found = PageSearch.address(from: 0, limit: limit, now: now) { element in
                asked.append(element)
                if silent.contains(element) { return .notAnswering }
                return nodes[element].map { .value($0) } ?? .none
            }
            return (found.url, found.isWhole, asked)
        }
    }

    /// A window with a toolbar before its page.
    private let window = Window(nodes: [
        0: .init(role: "AXWindow", children: [1, 2]),
        1: .init(role: "AXToolbar", children: [3]),
        2: .init(role: "AXGroup", children: [4]),
        3: .init(role: "AXButton", children: []),
        4: .init(role: "AXWebArea", children: [5], url: "https://example.com/"),
        5: .init(role: "AXStaticText", children: []),
    ])

    @Test func thePageIsFoundLevelByLevel() {
        let found = window.search()
        #expect(found.url == "https://example.com/" && found.isWhole)
        #expect(found.asked == [0, 1, 2, 3, 4])
    }

    /// An element that does not answer is passed by: the page beside it is found.
    @Test func anElementThatDoesNotAnswerDoesNotEndTheSearch() {
        var slow = window
        slow.silent = [1]
        let found = slow.search()
        #expect(found.url == "https://example.com/" && found.isWhole)
        #expect(found.asked == [0, 1, 2, 4])
    }

    /// When no page was found and an element did not answer, the page may be under that
    /// element: the search did not come to its end. Without such an element it did.
    @Test func aSearchThatPassedAnElementByIsNotWhole() {
        var hidden = window
        hidden.silent = [2]
        let found = hidden.search()
        #expect(found.url == nil && !found.isWhole)
        var none = window
        none.nodes[4] = .init(role: "AXGroup", children: [5])
        let whole = none.search()
        #expect(whole.url == nil && whole.isWhole && whole.asked == [0, 1, 2, 3, 4, 5])
    }

    /// The search gives up at its time limit, and is then not whole.
    @Test func theSearchEndsAtItsTimeLimit() {
        let start = Date()
        var asked = 0
        // Each look at the clock is a quarter of a second later: an app that does not answer.
        let found = window.search(limit: start.addingTimeInterval(PageSearch.timeLimit)) {
            asked += 1
            return start.addingTimeInterval(Double(asked) * 0.3)
        }
        #expect(found.url == nil && !found.isWhole && found.asked == [0, 1, 2])
    }

    /// A window of more elements than are asked has been searched as far as a search goes.
    @Test func theSearchEndsAfterItsElements() {
        var wide = Window(nodes: [0: .init(role: "AXWindow", children: Array(1...PageSearch.elementLimit + 50))])
        for element in 1...PageSearch.elementLimit + 50 { wide.nodes[element] = .init(role: "AXGroup", children: []) }
        let found = wide.search()
        #expect(found.url == nil && found.isWhole && found.asked.count == PageSearch.elementLimit)
    }
}
