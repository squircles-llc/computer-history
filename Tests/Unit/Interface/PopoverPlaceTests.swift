import AppKit
import Testing
@testable import App

/// A popover keeps its window in `NSApp.windows` for as long as the popover exists, and AppKit
/// closes that window when the app quits, with a warning that the app did not own it. So each
/// showing has a popover of its own, let go when it closes, and the app's views keep no popover
/// of their own. (Unit tests show nothing: a popover's showing is refused, so the popover
/// itself is what is watched.)
@MainActor @Suite(.temporaryFolder) struct PopoverPlaceTests {
    private func content() -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        return controller
    }

    @Test func aPopoverIsLetGoWhenItCloses() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = try #require(window.contentView)
        let place = PopoverPlace()
        weak var first: NSPopover?
        weak var second: NSPopover?
        WindowsStayOffScreen.recordsIssues = false
        autoreleasepool {
            place.show(content(), relativeTo: .zero, of: view, preferredEdge: .maxY)
            first = place.popover
        }
        WindowsStayOffScreen.recordsIssues = true
        #expect(first != nil && first?.delegate === place && first?.behavior == .transient)

        // Closed by the system, as when the user clicks outside it.
        autoreleasepool {
            place.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: first))
        }
        #expect(place.popover == nil && first == nil)

        // The next showing has a popover of its own; closed without animation, as before
        // quitting, it is let go at once.
        WindowsStayOffScreen.recordsIssues = false
        autoreleasepool {
            place.show(content(), relativeTo: .zero, of: view, preferredEdge: .maxY)
            second = place.popover
        }
        WindowsStayOffScreen.recordsIssues = true
        #expect(second != nil)
        autoreleasepool { place.close(animated: false) }
        #expect(place.popover == nil && second == nil)
        window.close()
    }

    /// The search panel's popovers are shown through places of their own; it keeps no popover.
    @Test func theSearchPanelKeepsNoPopover() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "PopoverPlaceTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let panel = SearchPanelView(
            library: library, spelling: services.spelling, people: services.people, imageProvider: services.imageProvider, semanticIndex: services.semanticIndex,
            pictureSearch: services.pictureSearch, reranker: services.reranker, searchModel: services.searchModel, recentIndexing: services.recentIndexing,
            offersTokens: true, motion: services.motion, clock: services.clock
        )
        let stored = Mirror(reflecting: panel).children.map(\.value)
        #expect(!stored.contains { $0 is NSPopover })
        #expect(stored.filter { $0 is PopoverPlace }.count == panel.popoverPlaces.count)
    }
}
