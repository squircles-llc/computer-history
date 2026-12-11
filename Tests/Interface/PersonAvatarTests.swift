import AppKit
import Testing
@testable import App

@MainActor struct PersonAvatarTests {
    /// The avatar drawn at `pixels` square.
    private func bitmap(_ image: NSImage, pixels: Int = 64) throws -> NSBitmapImageRep {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        if let folder = ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"] {
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appending(path: "PersonAvatar-\(UUID().uuidString.prefix(4)).png"))
        }
        return bitmap
    }

    private func square(_ color: NSColor, side: CGFloat = 32) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    /// A person is a circle: their card's picture, else a monogram, else a silhouette; the
    /// app is a badge at the lower right with a clear gap around it, never the picture.
    @Test func aPersonIsACircleWithTheAppAsABadge() throws {
        let picture = try #require(square(.red).tiffRepresentation)
        let withPicture = try bitmap(PersonAvatar.image(picture: picture, name: "Sam Rivera", badge: square(.blue), side: 32))
        // Top left is outside the circle; the middle is the picture; the lower right the badge.
        #expect(withPicture.colorAt(x: 2, y: 2)?.alphaComponent == 0)
        let middle = try #require(withPicture.colorAt(x: 24, y: 24))
        #expect(middle.redComponent > 0.9 && middle.blueComponent < 0.1)
        let badge = try #require(withPicture.colorAt(x: 58, y: 58))
        #expect(badge.blueComponent > 0.9 && badge.redComponent < 0.1)

        // The system's monogram is a gray-blue circle, never the generic app icon.
        let monogram = try bitmap(PersonAvatar.image(picture: nil, name: "Sam Rivera", badge: nil, side: 32))
        #expect(monogram.colorAt(x: 2, y: 2)?.alphaComponent == 0)
        let fill = try #require(monogram.colorAt(x: 32, y: 6))
        #expect(fill.alphaComponent > 0.9 && fill.blueComponent > fill.redComponent)
        // Without a name, the person symbol: a circle too.
        let symbol = try bitmap(PersonAvatar.image(picture: nil, name: nil, badge: nil, side: 32))
        #expect(symbol.colorAt(x: 2, y: 2)?.alphaComponent == 0)
        #expect(try #require(symbol.colorAt(x: 32, y: 6)).alphaComponent > 0)
    }
}
