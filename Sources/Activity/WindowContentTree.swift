import Foundation

/// The tree of elements a window is made of, as the reading of its content needs it.
/// The live tree is another app's accessibility tree; tests give a tree of their own.
nonisolated protocol WindowContentTree {
    associatedtype Element: Hashable

    /// What each element says, in the order given, with the neighbours asked for.
    func attributes(ofEach elements: [Element], with relation: WindowContentRelation) -> [WindowContentAnswer<WindowContentAttributes<Element>>]

    /// Every element inside a web page, in document order. Some trees give the page
    /// itself as the first element.
    func descendants(ofWebArea element: Element) -> WindowContentAnswer<[Element]>
}

/// Which neighbours of an element are asked for along with what it says.
nonisolated enum WindowContentRelation: Sendable {
    case children, parent
}

nonisolated enum WindowContentAnswer<Value> {
    case value(Value)
    /// The tree has no answer to this question; other questions may still be answered.
    case none
    /// The app did not answer in time. It is not asked again in this read.
    case notAnswering
}

extension WindowContentAnswer: Sendable where Value: Sendable {}

nonisolated struct WindowContentAttributes<Element> {
    var role: String?
    var subrole: String?
    var title: String?
    var value: String?
    var description: String?
    var children: [Element] = []
    var parent: Element?
}

extension WindowContentAttributes: Sendable where Element: Sendable {}
