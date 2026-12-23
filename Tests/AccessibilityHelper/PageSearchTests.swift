import Foundation
import Testing

/// The search for the web page in a window, on elements of the test's own.
struct PageSearchTests {
    private struct Window {
        var nodes: [Int: PageSearch.Node<Int>]
        /// Elements whose app does not answer.
        var silent: Set<Int> = []

        func node(_ element: Int, asked: inout [Int]) -> WindowContentAnswer<PageSearch.Node<Int>> {
            asked.append(element)
            if silent.contains(element) { return .notAnswering }
            return nodes[element].map { .value($0) } ?? .none
        }

        func search(limit: Date = .distantFuture, now: () -> Date = Date.init) -> (url: String?, path: [Int]?, asked: [Int]) {
            var asked: [Int] = []
            let found = PageSearch.search(from: 0, limit: limit, now: now) { node($0, asked: &asked) }
            return (found?.url, found?.path, asked)
        }

        /// One read of the window, with what the reads before left.
        func read(
            _ root: Int = 0, title: String? = "Title", observation: Int? = 0, memory: inout PageSearch.Memory<Int>,
            at date: Date = Date(timeIntervalSince1970: 0), now: (() -> Date)? = nil
        ) -> (url: String?, asked: [Int]) {
            var asked: [Int] = []
            let url = memory.address(in: root, title: title, observation: observation, now: now ?? { date }) { node($0, asked: &asked) }
            return (url, asked)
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
        #expect(found.url == "https://example.com/" && found.path == [1, 0])
        #expect(found.asked == [0, 1, 2, 3, 4])
    }

    /// A window that names a web page's address as its document has that address also while
    /// no page is found in it. A file is no page.
    @Test func aDocumentThatIsAWebAddressIsTheAddress() {
        #expect(AccessibilityWindow.webAddress("https://example.com/a") == "https://example.com/a")
        #expect(AccessibilityWindow.webAddress("HTTP://example.com") == "HTTP://example.com")
        for other in ["file:///tmp/a.txt", "/tmp/a.txt", "", "about:blank", nil] { #expect(AccessibilityWindow.webAddress(other) == nil) }
    }

    /// While a browser goes on to another page it can have no element for one. The window is
    /// searched again soon then, and not after the time that a window without a page waits.
    @Test func aPageThatIsGoneIsSearchedForAgainSoon() {
        let start = Date(timeIntervalSince1970: 0)
        var between = window
        between.nodes[4] = .init(role: "AXGroup", children: [])
        var memory = PageSearch.Memory<Int>()
        #expect(window.read(title: "First", memory: &memory, at: start).url == "https://example.com/")
        #expect(between.read(title: "Second", memory: &memory, at: start + 5).url == nil)
        #expect(between.read(title: "Second", memory: &memory, at: start + 10).asked.count > 1)
        #expect(window.read(title: "Second", memory: &memory, at: start + 15).url == "https://example.com/")
        // One that stays without a page is left alone after a while.
        #expect(between.read(title: "Third", memory: &memory, at: start + 20).url == nil)
        #expect(!between.read(title: "Third", memory: &memory, at: start + 34).asked.isEmpty)
        #expect(between.read(title: "Third", memory: &memory, at: start + 36).asked.isEmpty)
    }

    /// A question that is of no observation of its own uses what is known, and drops nothing.
    @Test func aQuestionOfNoObservationKeepsWhatIsKnown() {
        var memory = PageSearch.Memory<Int>()
        #expect(window.read(observation: 3, memory: &memory).asked == [0, 1, 2, 3, 4])
        #expect(window.read(observation: nil, memory: &memory).asked == [0, 2, 4])
        #expect(window.read(observation: 3, memory: &memory).asked == [0, 2, 4])
    }

    /// An element that does not answer is passed by: the page beside it is found.
    @Test func anElementThatDoesNotAnswerDoesNotEndTheSearch() {
        var slow = window
        slow.silent = [1]
        let found = slow.search()
        #expect(found.url == "https://example.com/")
        #expect(found.asked == [0, 1, 2, 4])
    }

    /// A page under an element that does not answer is not found, and a window without a
    /// page is asked to its last element.
    @Test func aWindowWithoutAPageInReachHasNoAddress() {
        var hidden = window
        hidden.silent = [2]
        let found = hidden.search()
        #expect(found.url == nil && found.path == nil && found.asked == [0, 1, 2, 3])
        var none = window
        none.nodes[4] = .init(role: "AXGroup", children: [5])
        let whole = none.search()
        #expect(whole.url == nil && whole.asked == [0, 1, 2, 3, 4, 5])
    }

    /// The search gives up at its time limit.
    @Test func theSearchEndsAtItsTimeLimit() {
        let start = Date()
        var asked = 0
        // Each look at the clock is a quarter of a second later: an app that does not answer.
        let found = window.search(limit: start.addingTimeInterval(PageSearch.timeLimit)) {
            asked += 1
            return start.addingTimeInterval(Double(asked) * 0.3)
        }
        #expect(found.url == nil && found.asked == [0, 1, 2])
    }

    /// A window of more elements than are asked has been searched as far as a search goes.
    @Test func theSearchEndsAfterItsElements() {
        var wide = Window(nodes: [0: .init(role: "AXWindow", children: Array(1...PageSearch.elementLimit + 50))])
        for element in 1...PageSearch.elementLimit + 50 { wide.nodes[element] = .init(role: "AXGroup", children: []) }
        let found = wide.search()
        #expect(found.url == nil && found.asked.count == PageSearch.elementLimit)
    }

    private static let start = Date(timeIntervalSince1970: 0)

    /// Two tabs can have the same title. The next read asks the place where the page was,
    /// not the whole window, and gives the address that is there now.
    @Test func theNextReadAsksOnlyTheWayToThePage() {
        var memory = PageSearch.Memory<Int>()
        #expect(window.read(memory: &memory) == ("https://example.com/", [0, 1, 2, 3, 4]))
        var other = window
        other.nodes[4]?.url = "https://example.org/"
        #expect(other.read(memory: &memory) == ("https://example.org/", [0, 2, 4]))
        // A page without an address is a page: nothing found before stands for it.
        other.nodes[4]?.url = nil
        #expect(other.read(memory: &memory) == (nil, [0, 2, 4]))
    }

    /// When the page is no longer where it was, the window is searched again at once, and
    /// each window has a place of its own.
    @Test func aPageThatMovedIsSearchedFor() {
        var memory = PageSearch.Memory<Int>()
        _ = window.read(memory: &memory)
        var moved = window
        moved.nodes[2] = .init(role: "AXGroup", children: [])
        moved.nodes[1] = .init(role: "AXToolbar", children: [3, 4])
        #expect(moved.read(memory: &memory) == ("https://example.com/", [0, 2, 0, 1, 2, 3, 4]))
        #expect(moved.read(memory: &memory) == ("https://example.com/", [0, 1, 4]))
        #expect(moved.read(1, memory: &memory) == ("https://example.com/", [1, 3, 4]))
        #expect(moved.read(memory: &memory) == ("https://example.com/", [0, 1, 4]))
    }

    /// A window that changed its title is searched as one never seen: the first page in it
    /// is its page, also while a page is still at the place known.
    @Test func aWindowThatChangedItsTitleIsSearched() {
        var memory = PageSearch.Memory<Int>()
        _ = window.read(memory: &memory)
        var two = window
        two.nodes[3] = .init(role: "AXWebArea", children: [], url: "https://example.org/")
        #expect(two.read(memory: &memory) == ("https://example.com/", [0, 2, 4]))
        #expect(two.read(title: "Other", memory: &memory) == ("https://example.org/", [0, 1, 2, 3]))
        #expect(two.read(title: "Other", memory: &memory) == ("https://example.org/", [0, 1, 3]))
    }

    /// A window without a page is not searched at every read: again when its title changed,
    /// and every 30 s while it did not.
    @Test func aWindowWithoutAPageIsSearchedAgainAtItsPace() {
        var none = window
        none.nodes[4] = .init(role: "AXGroup", children: [5])
        var memory = PageSearch.Memory<Int>()
        let start = Self.start
        #expect(none.read(memory: &memory, at: start).asked.count == 6)
        #expect(none.read(memory: &memory, at: start.addingTimeInterval(29)).asked.isEmpty)
        #expect(none.read(title: "Other", memory: &memory, at: start.addingTimeInterval(29)).asked.count == 6)
        #expect(none.read(title: "Other", memory: &memory, at: start.addingTimeInterval(31)).asked.isEmpty)
        // Another window in between does not bring the search forward.
        #expect(none.read(5, memory: &memory, at: start.addingTimeInterval(32)).asked == [5])
        #expect(none.read(title: "Other", memory: &memory, at: start.addingTimeInterval(33)).asked.isEmpty)
        // The page that came since is found by the search that is due.
        #expect(window.read(title: "Other", memory: &memory, at: start.addingTimeInterval(59)).url == "https://example.com/")
    }

    /// What was found before a pause or an exclusion says nothing of the time after it.
    @Test func anotherObservationSearchesAgain() {
        var none = window
        none.nodes[4] = .init(role: "AXGroup", children: [5])
        var memory = PageSearch.Memory<Int>()
        #expect(none.read(memory: &memory).asked.count == 6)
        #expect(none.read(memory: &memory).asked.isEmpty)
        #expect(window.read(observation: 1, memory: &memory) == ("https://example.com/", [0, 1, 2, 3, 4]))
    }

    /// The app that is asked pays for a search, so a slow one is not made again sooner than
    /// 40 times as long as it took, whatever changed. Until then the page at the place
    /// known is the window's.
    @Test func aSearchWaitsFortyTimesAsLongAsTheLastTook() {
        #expect(!PageSearch.isDue(sinceLastSearch: 39, lastDuration: 1, isSameTitle: false))
        #expect(PageSearch.isDue(sinceLastSearch: 40, lastDuration: 1, isSameTitle: false))
        #expect(!PageSearch.isDue(sinceLastSearch: 29, lastDuration: 0.01, isSameTitle: true))
        #expect(PageSearch.isDue(sinceLastSearch: 30, lastDuration: 0.01, isSameTitle: true))
        #expect(!PageSearch.isDue(sinceLastSearch: 30, lastDuration: 1, isSameTitle: true))

        var memory = PageSearch.Memory<Int>()
        var time = Self.start
        // Each look at the clock is 50 ms later, so the search takes a while.
        _ = window.read(memory: &memory, now: { time += 0.05; return time })
        let soon = time.addingTimeInterval(1)
        #expect(window.read(title: "Other", memory: &memory, at: soon) == ("https://example.com/", [0, 2, 4]))
        var gone = window
        gone.nodes[4] = .init(role: "AXGroup", children: [5])
        #expect(gone.read(memory: &memory, at: soon) == (nil, [0, 2, 4]))
        #expect(window.read(title: "Other", memory: &memory, at: soon.addingTimeInterval(60)).asked == [0, 1, 2, 3, 4])
    }

    /// The way to the place known and the search after it share one time limit.
    @Test func theWayToThePageCountsTowardsTheTimeLimit() {
        var memory = PageSearch.Memory<Int>()
        _ = window.read(memory: &memory)
        var gone = window
        gone.nodes[4] = .init(role: "AXGroup", children: [5])
        var time = Self.start.addingTimeInterval(100)
        // Each look at the clock is 0.3 s later: an app that does not answer.
        let read = gone.read(memory: &memory, now: { time += 0.3; return time })
        #expect(read.url == nil && read.asked == [0, 2, 4])
    }
}
