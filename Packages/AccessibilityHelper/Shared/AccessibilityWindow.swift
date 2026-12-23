import Foundation

/// The focused window of a process, by what tells it from the process's other windows and
/// what tells one page or tab it shows from the next.
nonisolated struct AccessibilityWindow: Codable, Sendable, Equatable {
    /// A number of the window's element.
    let id: UInt
    var title: String? = nil
    /// The address or the file that the window says it shows.
    var document: String? = nil
    /// The address that the web page in the window says it has.
    var page: String? = nil

    /// The address of the web page the window shows. The page is asked before the window's
    /// document: a browser can go on naming the page before as its document for seconds
    /// after another one is there. While a page loads, its element can be missing or say no
    /// address, and the document is then all that tells it.
    var address: String? { page ?? Self.webAddress(document) }

    /// A document that is a web page's address.
    static func webAddress(_ document: String?) -> String? {
        document.flatMap { ["http", "https"].contains(URL(string: $0)?.scheme?.lowercased()) ? $0 : nil }
    }

    /// The document when it is not the address of a page, such as the file of an editor.
    private var file: String? { Self.webAddress(document) == nil ? document : nil }

    /// Whether the window went on to another page since it was `earlier`. A title can also
    /// change while the page stays, as a clock or a count of messages in it does, so it is
    /// asked only of a window that says no document. It is asked beside the address of a web
    /// page, for an app built on one can show everything at one address.
    func showsOtherPage(than earlier: AccessibilityWindow) -> Bool {
        if (document == nil) != (earlier.document == nil) || file != earlier.file { return true }
        if let address, let earlierAddress = earlier.address, address != earlierAddress { return true }
        return document == nil && title != earlier.title
    }

    /// Whether what the window went on to is another document or web page, which can still be
    /// loading. A page that is gone counts, since the next one is not there yet. A title
    /// alone can change all the time, as that of a terminal at work does.
    func showsOtherDocument(than earlier: AccessibilityWindow) -> Bool {
        file != nil && file != earlier.file || address != earlier.address
    }
}
