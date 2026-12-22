import Foundation

/// The focused window of a process, by what tells it from the process's other windows and
/// what tells one page or tab it shows from the next.
nonisolated struct AccessibilityWindow: Codable, Sendable, Equatable {
    /// A number of the window's element.
    let id: UInt
    var title: String? = nil
    /// The address or the file that the window says it shows.
    var document: String? = nil

    /// Whether the window went on to another page since it was `earlier`. A title can also
    /// change while the page stays, as a clock or a count of messages in it does, so it is
    /// asked only of a window that says no document.
    func showsOtherPage(than earlier: AccessibilityWindow) -> Bool {
        if document != earlier.document { return true }
        return document == nil && title != earlier.title
    }
}
