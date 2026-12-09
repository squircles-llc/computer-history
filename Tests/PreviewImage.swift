import AppKit

/// Images of views for review, written to the folder that `TEST_RUNNER_PREVIEW_DIRECTORY`
/// names; nothing is written without it.
@MainActor enum PreviewImage {
    static var directory: URL? {
        ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"].map { URL(fileURLWithPath: $0) }
    }

    /// Draws a view in an appearance over the background it stands on, which the view
    /// itself does not draw, and writes it as a PNG named `name`.
    static func write(_ view: NSView, appearance appearanceName: NSAppearance.Name, background: NSColor = .windowBackgroundColor, name: String) throws {
        guard let directory, let appearance = NSAppearance(named: appearanceName) else { return }
        view.window?.appearance = appearance
        view.window?.layoutIfNeeded()
        view.window?.displayIfNeeded()
        guard let content = view.bitmapImageRepForCachingDisplay(in: view.bounds),
              let canvas = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        appearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: content) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
        appearance.performAsCurrentDrawingAppearance {
            background.setFill()
            view.bounds.fill()
        }
        content.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        try canvas.representation(using: .png, properties: [:])?.write(to: directory.appending(path: "\(name).png"))
    }
}
