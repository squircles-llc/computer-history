import Foundation

/// The search for the web page in a window. Every web engine presents a page as an element
/// with the web area role that carries its address, so the search needs no list of browsers
/// and also finds the page of an app that is built on a web view.
///
/// The search goes level by level. Each element costs one message to its app, and is asked
/// once however many paths lead to it. An element whose app does not answer is passed by,
/// and the search goes on with the others. It ends at the page, after `elementLimit`
/// elements, or at its time limit.
enum PageSearch {
    /// What an element tells the search.
    struct Node<Element> {
        var role: String?
        var children: [Element]
        var url: String?
    }

    static var elementLimit: Int { 400 }
    /// How long a search may take. A message that an app does not answer takes a quarter of
    /// a second of it.
    static var timeLimit: TimeInterval { 1 }

    /// - Parameters:
    ///   - limit: When the search gives up.
    ///   - node: Asks one element.
    /// - Returns: The address of the first page found. `isWhole` is `false` when no page was
    ///   found and the search did not come to its end: an element did not answer, or the
    ///   time was over. A page may then be there all the same.
    static func address<Element: Hashable>(
        from window: Element, limit: Date, now: () -> Date = Date.init, node: (Element) -> WindowContentAnswer<Node<Element>>
    ) -> (url: String?, isWhole: Bool) {
        var queue = [window]
        var seen: Set<Element> = [window]
        var visited = 0
        var isWhole = true
        while !queue.isEmpty, visited < elementLimit {
            guard now() < limit else { return (nil, false) }
            let element = queue.removeFirst()
            visited += 1
            switch node(element) {
            case .value(let found):
                if found.role == "AXWebArea" { return (found.url, true) }
                queue.append(contentsOf: found.children.filter { seen.insert($0).inserted })
            case .notAnswering: isWhole = false
            case .none: continue
            }
        }
        return (nil, isWhole)
    }
}
