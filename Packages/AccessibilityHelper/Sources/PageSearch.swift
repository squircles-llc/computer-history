import Foundation

/// The search for the web page in a window. Every web engine presents a page as an element
/// with the web area role that carries its address, so the search needs no list of browsers
/// and also finds the page of an app that is built on a web view.
///
/// The search goes level by level. Each element costs one message to its app, and is asked
/// once however many paths lead to it. An element whose app does not answer is passed by,
/// and the search goes on with the others. It ends at the page, after `elementLimit`
/// elements, or at its time limit.
///
/// Two tabs can have the same title and different addresses, so a window is asked for its
/// address at every read. What is kept from one read to the next is only where the page was
/// (`Memory`): while the window keeps its title, the next read asks the elements on the way
/// to that place, and the window is searched again when no page is there or the title changed.
enum PageSearch {
    /// What an element tells the search.
    struct Node<Element> {
        var role: String?
        var children: [Element]
        var url: String?
    }

    /// What the reads of windows leave for the next ones. It holds no address and no file.
    struct Memory<Element: Hashable & Sendable>: Sendable {
        struct Known: Sendable {
            var title: String?
            /// Where the page was: at each element from the window down, which of its children.
            var path: [Int]?
            /// When the page that was known was gone, if no page was found since.
            var lost: Date?
            /// The last search: when it began, and how long it took.
            var search: (date: Date, duration: TimeInterval)
        }

        /// The uninterrupted observation the memory is of. What was found before a pause or
        /// an exclusion says nothing of the time after it.
        private(set) var observation = 0
        private(set) var windows: [Element: Known] = [:]

        /// The address of the page in a window, asked of the window now.
        /// - Parameters:
        ///   - observation: `nil` for the one the memory is of.
        ///   - node: Asks one element.
        mutating func address(
            in window: Element, title: String?, observation: Int?, now: () -> Date = Date.init,
            node: (Element) -> WindowContentAnswer<Node<Element>>
        ) -> String? {
            let start = now()
            if let observation, observation != self.observation {
                self.observation = observation
                windows.removeAll()
            }
            // A window that is not asked about for as long as a search is held back is not in use.
            windows = windows.filter { start.timeIntervalSince($0.value.search.date) < max(interval, $0.value.search.duration * pace) || $0.key == window }
            let limit = start.addingTimeInterval(timeLimit)
            if let known = windows[window] {
                let isSameTitle = known.title == title
                let isLoading = known.lost.map { start.timeIntervalSince($0) < loadingTime } ?? false
                let isDue = PageSearch.isDue(
                    sinceLastSearch: start.timeIntervalSince(known.search.date), lastDuration: known.search.duration,
                    isSameTitle: isSameTitle && known.path == nil && !isLoading
                )
                // A window that changed its title is searched as one never seen, so that the
                // page found is the first one in it. Until that search is due, the page at
                // the place known is the window's.
                if isSameTitle || !isDue, let path = known.path, let url = page(at: path, from: window, limit: limit, now: now, node: node) { return url }
                guard isDue else { return nil }
            }
            let found = search(from: window, limit: limit, now: now, node: node)
            let lost = found == nil ? windows[window].flatMap { $0.path == nil ? $0.lost : start } : nil
            windows[window] = Known(title: title, path: found?.path, lost: lost, search: (start, now().timeIntervalSince(start)))
            return found?.url
        }
    }

    static var elementLimit: Int { 400 }
    /// How long a search may take. A message that an app does not answer takes a quarter of
    /// a second of it.
    static var timeLimit: TimeInterval { 1 }
    /// A window is not searched again sooner than this many times as long as its last
    /// search took: the app that is asked pays for the search. It is the pace of reading a
    /// window's text.
    static var pace: Double { 40 }
    /// How often a window in which no page was found is searched while it keeps its title.
    static var interval: TimeInterval { 30 }
    /// For how long a window whose page is gone is searched at the pace alone: a browser can
    /// have no element for the page while it goes on to the next one.
    static var loadingTime: TimeInterval { 15 }

    /// Whether a window is searched again.
    /// - Parameter isSameTitle: Whether no page was found in it and it still has the title it had.
    static func isDue(sinceLastSearch: TimeInterval, lastDuration: TimeInterval, isSameTitle: Bool) -> Bool {
        guard sinceLastSearch >= lastDuration * pace else { return false }
        return !isSameTitle || sinceLastSearch >= interval
    }

    /// The address of the page at a place in a window; `nil` when no page is there, or the
    /// time was over on the way.
    static func page<Element>(
        at path: [Int], from window: Element, limit: Date, now: () -> Date = Date.init,
        node: (Element) -> WindowContentAnswer<Node<Element>>
    ) -> String?? {
        var element = window
        for index in path {
            guard now() < limit, case .value(let found) = node(element), found.role != "AXWebArea", found.children.indices.contains(index) else { return nil }
            element = found.children[index]
        }
        guard now() < limit, case .value(let found) = node(element), found.role == "AXWebArea" else { return nil }
        return .some(found.url)
    }

    /// - Parameter limit: When the search gives up.
    /// - Returns: The first page found and its place. A search that found none can have
    ///   passed the page by: an element did not answer, or the time was over.
    static func search<Element: Hashable>(
        from window: Element, limit: Date, now: () -> Date = Date.init, node: (Element) -> WindowContentAnswer<Node<Element>>
    ) -> (url: String?, path: [Int])? {
        var queue = [window]
        // For each element of the queue, the place of its parent in the queue and its own among the parent's children.
        var origins = [(parent: -1, child: 0)]
        var seen: Set<Element> = [window]
        var visited = 0
        while visited < queue.count, visited < elementLimit {
            guard now() < limit else { return nil }
            let place = visited
            visited += 1
            guard case .value(let found) = node(queue[place]) else { continue }
            if found.role == "AXWebArea" {
                var path: [Int] = []
                var at = place
                while origins[at].parent >= 0 {
                    path.append(origins[at].child)
                    at = origins[at].parent
                }
                return (found.url, path.reversed())
            }
            for (index, child) in found.children.enumerated() where seen.insert(child).inserted {
                queue.append(child)
                origins.append((place, index))
            }
        }
        return nil
    }
}
