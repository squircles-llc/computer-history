import AppKit
import CryptoKit
import Testing
@testable import App

struct ModelStatusViewTests {
    private func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    private func parts(of view: ModelStatusView) throws -> (note: NSTextField, button: NSButton) {
        (try #require(descendants(of: view).compactMap { $0 as? NSTextField }.first), try #require(descendants(of: view).compactMap { $0 as? NSButton }.first))
    }

    /// What the row in Settings says in each state a store can be in. Images go to the
    /// preview folder when one is given (`TEST_RUNNER_PREVIEW_DIRECTORY`).
    @Test func theRowSaysWhatIsTrueOfTheModel() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ModelStatusViewTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = LibraryLocation(directory: directory)
        let server = try await TestHTTPServer()
        defer { server.stop() }

        // A model no source has: nothing to press.
        let sourceless = ModelStore(package: PictureModel.standard.package, location: location, onInstalled: { _ in }, onDeleted: {})
        let pictures = ModelStatusView(store: sourceless, wording: .pictures, width: 380, offersDeletion: true)
        #expect(try parts(of: pictures).note.stringValue == "The picture model, which finds pictures by what they show, is not available to download.")
        #expect(try parts(of: pictures).button.isHiddenOrHasHiddenAncestor)

        // A model a source has, whose download fails and then succeeds.
        let contents = Data("words".utf8)
        let download = ModelPackage.Download(
            source: server.baseURL,
            files: [ModelPackage.File(path: "tokenizer.json", byteCount: Int64(contents.count), sha256: SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined())],
            products: [ModelPackage.Product(name: "tokenizer.json", path: "tokenizer.json", isCompiled: false)]
        )
        let store = ModelStore(
            package: ModelPackage(identifier: "test-model", productNames: ["tokenizer.json"], download: download), location: location,
            onInstalled: { _ in }, onDeleted: {}
        )
        let search = ModelStatusView(store: store, wording: .search, width: 380, offersDeletion: true)
        #expect(try parts(of: search).note.stringValue == "Search finds the words you type. To also find text with a similar meaning, download the search model (5 bytes).")
        #expect(try parts(of: search).button.title == "Download")
        #expect(try !parts(of: search).button.isHiddenOrHasHiddenAncestor)

        store.download()
        while store.state != .notDownloaded { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try parts(of: search).note.stringValue.hasPrefix("The search model could not be downloaded. Please try again later.\n\n"))
        #expect(try parts(of: search).button.title == "Download")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let stack = NSStackView(views: [search, pictures])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = stack
        window.layoutIfNeeded()
        if let preview = ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"] {
            for (name, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let appearance = try #require(NSAppearance(named: appearanceName))
                window.appearance = appearance
                window.displayIfNeeded()
                let bitmap = try #require(stack.bitmapImageRepForCachingDisplay(in: stack.bounds))
                appearance.performAsCurrentDrawingAppearance { stack.cacheDisplay(in: stack.bounds, to: bitmap) }
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: preview).appending(path: "model-status-\(name).png"))
            }
        }

        server.setFile(contents, at: "tokenizer.json")
        store.download()
        while store.state != .installed { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try parts(of: search).note.stringValue == "Search finds the words you type and text with a similar meaning.")
        #expect(try parts(of: search).button.title == "Delete Search Model")
        #expect(try !parts(of: search).button.isHiddenOrHasHiddenAncestor)
    }
}
