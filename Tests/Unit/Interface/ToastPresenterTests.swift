import AppKit
import Testing
@testable import App

@MainActor struct ToastPresenterTests {
    /// A window keeps what it last drew until it is drawn again, and the window server can show
    /// it before the new content is drawn: a toast ordered in on an earlier toast's window
    /// shows the earlier one for a frame.
    @Test func noToastIsShownOnAWindowThatShowedAnother() throws {
        var shown: [NSWindow] = []
        let presenter = ToastPresenter(motion: .test, display: { nil }, orderIn: { shown.append($0) })
        presenter.show(symbol: MarkerSymbol.delete, title: "Deleted")
        presenter.show(symbol: MarkerSymbol.marker, title: "Added")
        try #require(shown.count == 2)
        #expect(shown[0] !== shown[1])
        #expect(!shown[0].isVisible)
        let labels = shown.map { window in
            window.contentView.map { allSubviews(of: $0).compactMap { ($0 as? NSTextField)?.stringValue } } ?? []
        }
        #expect(labels == [["Deleted"], ["Added"]])
    }

    /// A title longer than the square's width makes the toast wider, then wraps onto a second
    /// line; every word stays inside the toast. A short title keeps the square.
    @Test func theToastGrowsToHoldItsTitle() throws {
        var shown: [NSWindow] = []
        let presenter = ToastPresenter(motion: .test, display: { nil }, orderIn: { shown.append($0) })
        let titles = ["Copied", "Markierung hinzugefügt", "Добавлена метка на временной шкале для этого момента записи"]
        for title in titles { presenter.show(symbol: MarkerSymbol.marker, title: title) }
        try #require(shown.count == titles.count)
        for (window, title) in zip(shown, titles) {
            let content = try #require(window.contentView)
            content.layoutSubtreeIfNeeded()
            let label = try #require(allSubviews(of: content).compactMap { $0 as? NSTextField }.first)
            let frame = label.convert(label.bounds, to: content)
            #expect(content.bounds.contains(frame), "\(title): \(frame) outside \(content.bounds)")
            // The text needs no more room than the label has.
            let needed = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: .greatestFiniteMagnitude))
            #expect(needed.height <= label.bounds.height + 0.5, "\(title) needs \(needed.height) in \(label.bounds.height)")
            #expect(window.frame.width >= 132 && window.frame.height >= 132)
        }
        #expect(shown[0].frame.size == NSSize(width: 132, height: 132))
        #expect(shown[1].frame.width > 132)
        #expect(shown[2].frame.height > 132)
    }

    /// A toast that confirms a command given in a window stands in the middle of that window's
    /// screen, wherever the pointer is.
    @Test func aToastStandsOnTheScreenOfItsWindow() throws {
        var shown: [NSWindow] = []
        let presenter = ToastPresenter(motion: .test, display: { nil }, orderIn: { shown.append($0) })
        let screen = try #require(NSScreen.screens.first)
        let window = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        presenter.show(symbol: MarkerSymbol.marker, title: "Added", over: window)
        let toast = try #require(shown.first)
        #expect(abs(toast.frame.midX - screen.frame.midX) <= 1 && abs(toast.frame.midY - screen.frame.midY) <= 1)
    }

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(allSubviews(of:))
    }
}
