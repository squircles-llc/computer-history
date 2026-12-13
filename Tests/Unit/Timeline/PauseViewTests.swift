import AppKit
import Testing
@testable import App

@MainActor @Suite struct PauseViewTests {
    private func picture(_ color: NSColor) -> CGImage {
        let context = CGContext(
            data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 200, y: 150, width: 900, height: 600))
        return context.makeImage()!
    }

    /// The blurred picture of a frame is small and keeps the frame's shape.
    @Test func theBlurredPictureIsSmall() throws {
        let blurred = try #require(PauseView.blurred(picture(.systemBlue)))
        #expect(blurred.width == 480 && blurred.height == 300)
    }

    @Test func aTheaterPauseKeepsItsCaptionAboveTheControlsAfterResizing() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), motion: .test)
        view.configureTheater(enabled: true, controlsInset: 120, animated: false)
        view.show(before: nil, after: nil, duration: 300)
        let caption = try #require(view.subviews.compactMap { $0 as? NSStackView }.first)
        let screen = try #require(view.subviews.first)
        for width in [900, 1280] {
            view.setFrameSize(CGSize(width: width, height: 600))
            view.layoutSubtreeIfNeeded()
            #expect(screen.frame.minY > 120)
            #expect(abs(screen.frame.midY - caption.frame.midY) < 1)
            #expect(screen.frame.midX == view.bounds.midX)
            #expect(screen.frame.contains(caption.frame))
        }
        view.configureTheater(enabled: false, controlsInset: 120, animated: false)
        view.layoutSubtreeIfNeeded()
        #expect(screen.frame == view.bounds)
    }

    /// The pictures cover the whole view wherever the playhead is when the view is laid out.
    @Test func thePicturesCoverTheViewAtAnyProgress() throws {
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 400, height: 250), motion: .test)
        for progress in [0.9, 0.1, 0.5] {
            view.progress = progress
            view.setFrameSize(NSSize(width: 800, height: 500))
            view.layoutSubtreeIfNeeded()
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            let pictures = try #require(view.subviews.first?.layer?.sublayers)
            #expect(pictures.count == 3)
            for picture in pictures {
                #expect(picture.frame.minX <= 0 && picture.frame.minY <= 0 && picture.frame.maxX >= 800 && picture.frame.maxY >= 500)
            }
        }
    }

    /// Writes pictures of the view at three points of a pause when a folder is given.
    @Test func preview() throws {
        guard let folder = ProcessInfo.processInfo.environment["PAUSE_PREVIEW"] else { return }
        let view = PauseView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), motion: .test)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView?.addSubview(view)
        view.show(before: PauseView.blurred(picture(.systemBlue)), after: PauseView.blurred(picture(.systemOrange)), duration: 22_440)
        for progress in [0.05, 0.5, 0.95] {
            view.progress = progress
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/pause-\(progress).png"))
        }
    }
}
