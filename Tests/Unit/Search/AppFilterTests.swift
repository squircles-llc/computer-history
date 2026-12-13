import AppKit
import Testing
@testable import App

@Suite @MainActor struct AppFilterTests {
    private let applications = [
        (bundleID: "com.apple.Safari", name: "Safari"), (bundleID: "com.apple.mail", name: "Mail"),
        (bundleID: "com.apple.finder", name: "Finder"),
    ]

    private func makeFilter(
        selection: Set<String>, applications: [(bundleID: String, name: String)]? = nil
    ) throws -> (AppFilterViewController, NSTableView, NSWindow) {
        let controller = AppFilterViewController(applications: applications ?? self.applications, selection: selection, catalog: AppCatalog())
        let window = ViewTestWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(controller.preferredContentSize)
        window.layoutIfNeeded()
        _ = controller.view
        let table: NSTableView = controller.tableView
        return (controller, table, window)
    }

    private func checkbox(in table: NSTableView, row: Int) throws -> NSButton {
        let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true))
        return try #require(cell.subviews.first?.subviews.compactMap { $0 as? NSButton }.first)
    }

    /// Ticking apps adds and removes them one by one, the list staying as it is; the first
    /// row stands for all apps and clears the choice.
    @Test func tickingRowsChangesTheChoice() throws {
        let (controller, table, window) = try makeFilter(selection: ["com.apple.mail"])
        defer { window.close() }
        var reported: [Set<String>] = []
        controller.onChange = { reported.append($0) }
        #expect(table.numberOfRows == 4)
        #expect(try checkbox(in: table, row: 0).state == .off)
        #expect(try checkbox(in: table, row: 2).state == .on)

        try checkbox(in: table, row: 1).performClick(nil)
        #expect(reported.last == ["com.apple.mail", "com.apple.Safari"])
        try checkbox(in: table, row: 2).performClick(nil)
        #expect(reported.last == ["com.apple.Safari"])
        try checkbox(in: table, row: 0).performClick(nil)
        #expect(reported.last == [])
        #expect(try checkbox(in: table, row: 0).state == .on)
        #expect(try checkbox(in: table, row: 1).state == .off)
    }

    /// The space above the first row equals the space below the last.
    @Test func theListIsPaddedEvenlyAboveAndBelow() throws {
        let (controller, table, window) = try makeFilter(selection: [])
        defer { window.close() }
        let view = controller.scrollView
        let first = table.convert(table.rect(ofRow: 0), to: view)
        let last = table.convert(table.rect(ofRow: table.numberOfRows - 1), to: view)
        let above = view.isFlipped ? first.minY - view.bounds.minY : view.bounds.maxY - first.maxY
        let below = view.isFlipped ? view.bounds.maxY - last.maxY : last.minY - view.bounds.minY
        #expect(above > 0)
        #expect(abs(above - below) < 0.5, "above \(above), below \(below)")
    }

    /// A list too long to fit has the same space above its first row, scrolled to the
    /// top, as below its last row, scrolled to the end.
    @Test func aLongListIsPaddedEvenlyAtBothEnds() throws {
        let many = (0..<30).map { (bundleID: "app.\($0)", name: "App \($0)") }
        let (controller, table, window) = try makeFilter(selection: [], applications: many)
        defer { window.close() }
        let scrollView = controller.scrollView
        let clip = scrollView.contentView
        let above = table.rect(ofRow: 0).minY - clip.bounds.minY
        table.scrollToEndOfDocument(nil)
        window.layoutIfNeeded()
        #expect(clip.bounds.minY > 0)
        let below = clip.bounds.maxY - table.rect(ofRow: table.numberOfRows - 1).maxY
        #expect(above > 0)
        #expect(abs(above - below) < 0.5, "above \(above), below \(below)")
    }

    /// A short list has no search field. A long one has one, which keeps the apps whose name
    /// holds the words typed; Space ticks the selected row and leaves the list as it is.
    @Test func aLongListIsNarrowedByTypingAndSpaceTicksARow() throws {
        let (short, _, shortWindow) = try makeFilter(selection: [])
        defer { shortWindow.close() }
        #expect(short.searchField == nil)
        let many = (0..<30).map { (bundleID: "app.\($0)", name: "App \($0)") } + [(bundleID: "com.apple.Notes", name: "Notes")]
        let (controller, table, window) = try makeFilter(selection: [], applications: many)
        defer { window.close() }
        var reported: Set<String>?
        controller.onChange = { reported = $0 }
        #expect(controller.searchField != nil)
        controller.narrow(to: "not")
        #expect(table.numberOfRows == 2)
        table.selectRowIndexes([1], byExtendingSelection: false)
        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        table.keyDown(with: space)
        #expect(reported == ["com.apple.Notes"])
        #expect(table.selectedRow == 1)
        #expect(try checkbox(in: table, row: 1).state == .on)
        controller.narrow(to: "")
        #expect(table.numberOfRows == 32)
    }

    /// Escape in the list is Cancel, sent up the chain of responders, and never reaches the
    /// windows behind as a key press: there Escape closes the overlay, not the popover.
    @Test func escapeInTheListIsCancel() throws {
        let (_, table, window) = try makeFilter(selection: [])
        defer { window.close() }
        let spy = ResponderSpy()
        table.nextResponder = spy
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        table.keyDown(with: escape)
        #expect(spy.cancelled == 1)
        #expect(spy.keyPresses == 0)
    }

    private final class ResponderSpy: NSResponder {
        var cancelled = 0
        var keyPresses = 0
        override func cancelOperation(_ sender: Any?) { cancelled += 1 }
        override func keyDown(with event: NSEvent) { keyPresses += 1 }
    }

    /// Writes images of the list to the preview folder, when one is given
    /// (`TEST_RUNNER_PREVIEW_DIRECTORY`), under the light and the dark appearance.
    @Test func preview() throws {
        guard let directory = ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"] else { return }
        let (controller, _, window) = try makeFilter(selection: ["com.apple.mail"])
        defer { window.close() }
        let view = controller.view
        for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let appearance = try #require(NSAppearance(named: appearanceName))
            window.appearance = appearance
            window.displayIfNeeded()
            let scale = 2
            let bitmap = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * scale, pixelsHigh: Int(view.bounds.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ))
            bitmap.size = view.bounds.size
            let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            appearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill()
                view.displayIgnoringOpacity(view.bounds, in: context)
            }
            NSGraphicsContext.restoreGraphicsState()
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appending(path: "app-filter-\(name).png"))
        }
    }
}
