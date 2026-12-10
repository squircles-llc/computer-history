import AppKit
import Testing
@testable import App

@Suite(.temporaryFolder) @MainActor struct AppCatalogTests {
    private func makeLibrary(recording bundleIDs: [String]) async throws -> Library {
        let directory = TemporaryFolder.current.appending(path: "LibraryTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        for (index, bundleID) in bundleIDs.enumerated() {
            try await library.insert(frontWindow(
                id: Int64(index + 1), bundleID: bundleID, appName: bundleID, windowTitle: nil, url: nil, displayID: 1,
                startDate: Date(timeIntervalSince1970: 0), endDate: Date(timeIntervalSince1970: 10)
            ))
        }
        return library
    }

    /// A plain red square as PNG data, standing in for a saved icon.
    private func redSquare() throws -> Data {
        // Drawn in sRGB like the app's own icons: `NSBitmapImageRep.setColor(_:atX:y:)` with a system
        // color such as `.red` logs "Unrecognized colorspace number -1" for every pixel.
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    /// An installed app is shown with its own icon, and that look ends up in the library,
    /// but only for apps that have recordings.
    @Test(.timeLimit(.minutes(1))) func theLookOfAnInstalledAppIsSaved() async throws {
        let library = try await makeLibrary(recording: ["com.apple.finder"])
        let catalog = AppCatalog()
        await catalog.restore(from: library)
        _ = catalog.icon(for: "com.apple.finder")
        _ = catalog.icon(for: "com.apple.Safari")

        var saved: [String: ApplicationAppearance] = [:]
        for _ in 0..<200 where saved.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            saved = try await library.applicationAppearances()
        }
        try await Task.sleep(for: .milliseconds(100))
        saved = try await library.applicationAppearances()
        #expect(Array(saved.keys) == ["com.apple.finder"])
        let finder = try #require(saved["com.apple.finder"])
        #expect(NSBitmapImageRep(data: finder.icon)?.pixelsWide == 128)
        let color = try #require(catalog.color(for: "com.apple.finder").usingColorSpace(.sRGB))
        #expect(abs(color.redComponent - finder.red) < 0.001 && abs(color.blueComponent - finder.blue) < 0.001)

        // The same look again is the same data, so the library has nothing to write.
        let again = AppCatalog()
        await again.restore(from: library)
        _ = again.icon(for: "com.apple.finder")
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await library.applicationAppearances() == saved)
    }

    /// An app that is not installed is shown with the look saved for it; without one, with
    /// the generic app icon.
    @Test(.timeLimit(.minutes(1))) func anAppThatIsGoneIsShownWithItsSavedLook() async throws {
        let library = try await makeLibrary(recording: ["com.example.gone", "com.example.unknown"])
        try await library.save(
            ApplicationAppearance(icon: try redSquare(), red: 0.9, green: 0.2, blue: 0.1), forApplication: "com.example.gone"
        )
        let catalog = AppCatalog()
        await catalog.restore(from: library)

        let color = try #require(catalog.color(for: "com.example.gone").usingColorSpace(.sRGB))
        #expect(abs(color.redComponent - 0.9) < 0.001 && abs(color.greenComponent - 0.2) < 0.001)
        let icon = try #require(catalog.icon(for: "com.example.gone").representations.first)
        #expect(icon.pixelsWide == 8)
        #expect(catalog.icon(for: "com.example.unknown").representations.count > 1)
    }

    /// A look is kept for as long as the app has recordings, and a changed one replaces it.
    @Test(.timeLimit(.minutes(1))) func savedLooksFollowTheRecordings() async throws {
        let library = try await makeLibrary(recording: ["com.example.gone"])
        let first = ApplicationAppearance(icon: try redSquare(), red: 0.9, green: 0.2, blue: 0.1)
        try await library.save(first, forApplication: "com.example.gone")
        try await library.save(first, forApplication: "com.example.never-recorded")
        #expect(try await library.applicationAppearances() == ["com.example.gone": first])

        let second = ApplicationAppearance(icon: try redSquare(), red: 0.1, green: 0.2, blue: 0.9)
        try await library.save(second, forApplication: "com.example.gone")
        #expect(try await library.applicationAppearances() == ["com.example.gone": second])

        // Once the app's windows are older than what is kept, they go, and the look with them.
        try await library.purge(before: Date(timeIntervalSince1970: 100))
        #expect(try await library.applicationAppearances().isEmpty)
    }
}
