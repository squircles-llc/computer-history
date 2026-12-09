import AppKit
import Testing
@testable import App

@Suite @MainActor struct SearchPanelLayoutTests {
    /// A search panel inside a window that is never shown. Auto Layout only resolves
    /// fully for views that are in a window.
    private func makePanel() throws -> (SearchPanelView, NSWindow) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LibraryTests-\(UUID().uuidString)")
        let location = LibraryLocation(directory: directory)
        let library = try Library(location: location)
        let index = SemanticIndex(library: library)
        let panel = SearchPanelView(
            library: library, imageProvider: FrameImageProvider(location: location),
            semanticIndex: index, pictureSearch: PictureSearch(library: library, encoder: nil),
            searchModel: EmbeddingModelStore(location: location, index: index)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(panel)
        panel.anchor = CGPoint(x: 600, y: 600)
        window.contentView?.layoutSubtreeIfNeeded()
        return (panel, window)
    }

    /// Dragged near its home position (centered, top edge at 78% of the height), the panel
    /// sits on the guide lines, which are shown for as long as the drag lasts.
    @Test func aDraggedPanelSnapsToItsGuideLines() throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        // The guide view of the drag in progress; one that is fading out no longer counts.
        func guides() -> SearchPanelGuideView? {
            window.contentView?.subviews.compactMap { $0 as? SearchPanelGuideView }.first { $0.alphaValue > 0 }
        }
        var saved: CGPoint?
        panel.onAnchorChange = { saved = $0 }
        // The anchor starts at (600, 600); home is (600, 624) in this 1200 × 800 window.
        panel.mouseDown(with: try event(.leftMouseDown, x: 600, y: 590))
        #expect(guides() == nil)
        panel.mouseDragged(with: try event(.leftMouseDragged, x: 500, y: 500))
        #expect(panel.anchor == CGPoint(x: 500, y: 510))
        // The lines continue the home frame's sides (340 wide, centered) and its top edge.
        #expect(guides()?.homeFrame.minX == 430 && guides()?.homeFrame.maxX == 770 && guides()?.homeFrame.maxY == 624)
        #expect(guides()?.snappedAxes == [])
        // Within 10 points of the center line: centered. The height is still free.
        panel.mouseDragged(with: try event(.leftMouseDragged, x: 593, y: 500))
        #expect(panel.anchor == CGPoint(x: 600, y: 510))
        #expect(guides()?.snappedAxes == [.horizontal])
        // Near both lines: home.
        panel.mouseDragged(with: try event(.leftMouseDragged, x: 606, y: 620))
        #expect(panel.anchor == CGPoint(x: 600, y: 624))
        #expect(guides()?.snappedAxes == [.horizontal, .vertical])
        panel.mouseUp(with: try event(.leftMouseUp, x: 606, y: 620))
        #expect(guides() == nil)
        #expect(saved == CGPoint(x: 600, y: 624))
    }

    /// Reopening the overlay while the panel is still shrinking into the search button must
    /// show the panel whole, and the abandoned transition must not hide it afterwards.
    @Test func showingAtRestAbandonsATransitionInProgress() async throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        let restingSize = panel.frame.size
        #expect(restingSize.width == 340 && restingSize.height > 80)

        panel.collapse(to: NSRect(x: 16, y: 80, width: 90, height: 24)) {}
        panel.showAtRest()
        #expect(panel.frame.size == restingSize)
        #expect(!panel.isHidden)

        // The abandoned collapse finishes its animation about now; it must change nothing.
        try await Task.sleep(for: .milliseconds(500))
        #expect(panel.frame.size == restingSize)
        #expect(!panel.isHidden)
    }

    /// The panel grows out of the search button's frame, and its glass is the panel's size
    /// whenever a transition has ended, however transitions interrupted one another. The
    /// window is on screen (all but transparent), since animations only run there.
    @Test func panelGrowsFromTheButtonAndItsGlassStaysInStep() async throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        window.alphaValue = 0.02
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(200))
        let resting = panel.frame
        let button = NSRect(x: 16, y: 80, width: 90, height: 24)
        let glass = try #require(panel.subviews.first)

        panel.collapse(to: button) {}
        try await Task.sleep(for: .milliseconds(500))
        panel.expand(from: button)
        // What is on screen starts at the button, not at the panel's last resting place.
        #expect(panel.layer?.presentation()?.frame == button)
        try await Task.sleep(for: .milliseconds(600))
        #expect(panel.frame == resting && glass.frame.size == resting.size)

        // Expanding again while the panel is still shrinking.
        panel.collapse(to: button) {}
        try await Task.sleep(for: .milliseconds(100))
        panel.expand(from: button)
        try await Task.sleep(for: .milliseconds(600))
        #expect(panel.frame == resting && glass.frame.size == resting.size)
        #expect(!panel.isHidden)
    }

    /// While a change of filter resizes the panel, its glass is the panel's size at every
    /// moment, so the top edge stays exactly where it is and nothing slides inside.
    @Test func thePanelAndItsGlassResizeAsOne() async throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        window.alphaValue = 0.02
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(200))
        let glass = try #require(panel.subviews.first)
        let compact = panel.frame
        let starred = try #require(panel.descendants(ofType: NSButton.self).first { $0.title == "Starred" })
        var sizes: Set<CGFloat> = []
        for _ in 0..<2 {
            starred.performClick(nil)
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(15))
                let drawn = try #require(panel.layer?.presentation()?.frame)
                let drawnGlass = try #require(glass.layer?.presentation()?.frame)
                #expect(abs(drawn.maxY - compact.maxY) <= 1 && abs(drawn.midX - compact.midX) <= 1)
                #expect(abs(drawnGlass.width - drawn.width) <= 1 && abs(drawnGlass.height - drawn.height) <= 1)
                sizes.insert(drawn.height)
            }
        }
        #expect(sizes.contains(500) && panel.frame == compact)
    }

    /// The list of apps stays attached to the Apps button while a change of filter resizes
    /// the panel: at every moment of the animation it is where the panel is drawn.
    @Test func theAppListFollowsThePanelAsItResizes() async throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        window.alphaValue = 0.02
        window.orderFrontRegardless()
        let buttons = panel.descendants(ofType: NSButton.self)
        try #require(buttons.first { $0.title == "Apps" }).performClick(nil)
        var list: NSWindow?
        for _ in 0..<100 where list == nil {
            try await Task.sleep(for: .milliseconds(10))
            list = NSApp.windows.first { $0.contentViewController is AppFilterViewController && $0.isVisible }
        }
        let popover = try #require(list)
        try await Task.sleep(for: .milliseconds(300))
        // From the top-left corner of the panel as drawn to that of the list.
        func offset() throws -> CGVector {
            let drawn = try #require(panel.layer?.presentation()?.frame)
            return CGVector(dx: popover.frame.minX - drawn.minX, dy: drawn.maxY - popover.frame.maxY)
        }
        let attached = try offset()
        let compact = panel.frame

        // Starred alone is a query, so the panel grows to show results; off again, it shrinks.
        let starred = try #require(buttons.first { $0.title == "Starred" })
        for _ in 0..<2 {
            starred.performClick(nil)
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(15))
                let current = try offset()
                #expect(abs(current.dx - attached.dx) <= 1 && abs(current.dy - attached.dy) <= 1)
            }
        }
        #expect(panel.frame == compact)
    }

    /// The collapse symbol's drawn shape is as far from the panel's top edge as from its
    /// right edge. Measured on rendered pixels, since a symbol's frame includes padding.
    @Test func collapseSymbolIsEquallyFarFromTopAndRight() throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        panel.layoutSubtreeIfNeeded()

        let button = try #require(panel.descendants(ofType: NSButton.self).first { $0.image?.accessibilityDescription == "Collapse" })
        // Draw the button alone at 4x, then find the box around the pixels the symbol covers.
        let scale = 4
        let size = button.bounds.size
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = size
        button.cacheDisplay(in: button.bounds, to: bitmap)
        var minX = Int.max, maxX = -1, minRow = Int.max, maxRow = -1
        for row in 0..<bitmap.pixelsHigh {
            for column in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: column, y: row)?.alphaComponent ?? 0) > 0.3 {
                minX = min(minX, column); maxX = max(maxX, column)
                minRow = min(minRow, row); maxRow = max(maxRow, row)
            }
        }
        try #require(maxX >= 0, "the symbol drew something")
        // Rows count from the top of the button.
        let inkTopInButton = CGFloat(minRow) / CGFloat(scale)
        let inkRightInButton = size.width - CGFloat(maxX + 1) / CGFloat(scale)
        let frame = button.convert(button.bounds, to: panel)
        let top = panel.bounds.maxY - frame.maxY + inkTopInButton
        let right = panel.bounds.maxX - frame.maxX + inkRightInButton
        #expect(abs(top - 16) < 0.3, "symbol is \(top) from the top; the panel's padding is 16")
        #expect(abs(top - right) < 0.3, "symbol is \(top) from the top and \(right) from the right")
    }

    /// The filter buttons keep the same distance from the panel's left edge as from its
    /// bottom edge while the panel is compact.
    @Test func filterButtonsHaveEqualLeftAndBottomPadding() throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        panel.layoutSubtreeIfNeeded()

        let buttons = panel.descendants(ofType: NSButton.self).filter { ["Apps", "Starred"].contains($0.title) }
        #expect(buttons.count == 2)
        for button in buttons {
            // Alignment rectangles are the buttons' visible bounds, without bezel shadow.
            let rect = button.convert(button.alignmentRect(forFrame: button.bounds), to: panel)
            #expect(abs(rect.minY - 16) < 0.5, "bottom padding of \(button.title) is \(rect.minY)")
        }
        let apps = try #require(buttons.first { $0.title == "Apps" })
        let appsRect = apps.convert(apps.alignmentRect(forFrame: apps.bounds), to: panel)
        #expect(abs(appsRect.minX - appsRect.minY) < 0.5, "left \(appsRect.minX) and bottom \(appsRect.minY) padding differ")
    }

    /// While the index of words lacks passages, a line along the panel's bottom edge says
    /// so and the results end above it. An image goes to the preview folder when one is
    /// given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
    @Test func theIndexingLineStandsBelowTheResults() async throws {
        let (panel, window) = try makePanel()
        defer { window.close() }
        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
        let field = try #require(descendants(of: panel).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        field.stringValue = "budget"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await Task.sleep(for: .milliseconds(600))
        let scrollView = try #require(descendants(of: panel).compactMap { $0 as? NSScrollView }.first)
        let bar = try #require(descendants(of: panel).compactMap { $0 as? NSProgressIndicator }.first)
        #expect(bar.isHiddenOrHasHiddenAncestor)

        panel.showAtRest()
        #expect(panel.frame.width == 900)
        panel.showIndexing(WordIndex.Progress(addedCount: 40, totalCount: 100))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(!bar.isHiddenOrHasHiddenAncestor)
        #expect(bar.doubleValue == 0.4)
        let barFrame = bar.convert(bar.bounds, to: panel)
        let resultsFrame = scrollView.convert(scrollView.bounds, to: panel)
        #expect(panel.bounds.contains(barFrame))
        // The bar ends as far from the right edge as the words start from the left.
        let filter = try #require(descendants(of: panel).compactMap { $0 as? NSButton }.first { $0.title == "Apps" })
        #expect(abs((panel.bounds.maxX - barFrame.maxX) - filter.convert(filter.bounds, to: panel).minX) < 0.5)
        #expect(!resultsFrame.intersects(barFrame))

        if let directory = ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"] {
            for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let appearance = try #require(NSAppearance(named: appearanceName))
                window.appearance = appearance
                window.displayIfNeeded()
                let bitmap = try #require(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
                appearance.performAsCurrentDrawingAppearance { panel.cacheDisplay(in: panel.bounds, to: bitmap) }
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appending(path: "search-indexing-\(name).png"))
            }
        }

        panel.showIndexing(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(bar.isHiddenOrHasHiddenAncestor)
        let restored = scrollView.convert(scrollView.bounds, to: panel)
        #expect(restored.minY == panel.bounds.minY || restored.maxY == panel.bounds.maxY)
    }
}

private extension NSView {
    func descendants<T: NSView>(ofType type: T.Type) -> [T] {
        subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + $0.descendants(ofType: type) }
    }
}
