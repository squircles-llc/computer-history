import AppKit
import Testing
@testable import App

@MainActor struct ToastPresenterTests {
    /// A window keeps what it last drew until it is drawn again, and the window server can show
    /// it before the new content is drawn: a toast ordered in on an earlier toast's window
    /// shows the earlier one for a frame.
    @Test func noToastIsShownOnAWindowThatShowedAnother() throws {
        var shown: [NSWindow] = []
        let presenter = ToastPresenter(motion: .test, screen: { nil }, orderIn: { shown.append($0) })
        presenter.show(symbol: MarkerSymbol.delete, title: "Deleted")
        presenter.show(symbol: MarkerSymbol.add, title: "Added")
        try #require(shown.count == 2)
        #expect(shown[0] !== shown[1])
        #expect(!shown[0].isVisible)
        let labels = shown.map { window in
            window.contentView.map { allSubviews(of: $0).compactMap { ($0 as? NSTextField)?.stringValue } } ?? []
        }
        #expect(labels == [["Deleted"], ["Added"]])
    }

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(allSubviews(of:))
    }
}
