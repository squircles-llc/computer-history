import AppKit
import Testing
@testable import App

/// When the app quits, AppKit closes every window in `NSApp.windows`, and warns when one of
/// them is not the app's own: the window AppKit makes for the system's AutoFill when it takes
/// a text field for a form is one. The app turns that guessing off, so a field that takes
/// focus makes no such window. (A window closed by a test does not warn; only AppKit's
/// closing at quit does, so the test looks for the window itself.)
@Suite(.temporaryFolder) @MainActor struct OwnWindowsTests {
    @Test func aFieldTakingFocusMakesNoAutoFillWindow() async throws {
        let directory = TemporaryFolder.current.appending(path: "OwnWindowsTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let panel = SearchPanelView(
            library: library, imageProvider: FrameImageProvider(location: library.location),
            semanticIndex: SemanticIndex(library: library), pictureSearch: PictureSearch(library: library, encoder: nil),
            searchModel: ModelStore(package: EmbeddingModel.standard.package, location: library.location, onInstalled: { _ in }, onDeleted: {})
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(panel)
        // Text that can be selected, as in the moment info.
        let label = NSTextField(wrappingLabelWithString: "Selectable text")
        label.isSelectable = true
        window.contentView?.addSubview(label)
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))

        panel.focus()
        try await Task.sleep(for: .milliseconds(300))
        window.makeFirstResponder(label)
        try await Task.sleep(for: .milliseconds(300))

        let added = NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0 !== window }
        let autoFill = added.filter { Bundle(for: type(of: $0)).bundlePath.contains("SafariPlatformSupport") }
        #expect(autoFill.isEmpty, "\(autoFill.map { "\(type(of: $0))" })")
        window.contentView = NSView()
        window.close()
    }
}
