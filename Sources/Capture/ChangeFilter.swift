import CoreGraphics
import Foundation

/// Decides whether a display has changed enough since the last kept frame to keep another.
///
/// A blinking insertion point or the menu bar clock redraws a few pixels every second;
/// keeping a frame for each would fill the library with identical images. Each image is
/// compared with the last kept one, pixel by pixel (frame differencing), so slow changes
/// add up across skipped images (typing a line one letter at a time) while something that
/// changes and changes back (a blinking insertion point) never does.
nonisolated struct ChangeFilter: Sendable {
    /// A frame is kept once at least this many pixels differ outside the menu bar.
    static let minimumChangedPixelCount = 1000

    /// Rows at the top of the image whose changes do not count.
    private let menuBarHeight: Int
    private var lastKept: ScreenImage?

    init(menuBarHeight: Int) {
        self.menuBarHeight = menuBarHeight
    }

    mutating func shouldKeepFrame(_ image: ScreenImage) -> Bool {
        if let lastKept, Self.changedPixelCount(from: lastKept, to: image, below: menuBarHeight, atLeast: Self.minimumChangedPixelCount) == nil {
            return false
        }
        lastKept = image
        return true
    }

    /// Whether at least `threshold` pixels differ between the two images below the first
    /// `top` rows: the count reached when they do (counting stops there), `nil` when they
    /// do not. Images of different shapes differ in every pixel.
    static func changedPixelCount(from old: ScreenImage, to new: ScreenImage, below top: Int, atLeast threshold: Int) -> Int? {
        guard old.width == new.width, old.height == new.height else { return max(threshold, new.width * new.height) }
        let width = new.width
        return old.pixels.withUnsafeBytes { oldBytes in
            new.pixels.withUnsafeBytes { newBytes in
                guard let oldBase = oldBytes.baseAddress, let newBase = newBytes.baseAddress else { return max(threshold, width * new.height) }
                var count = 0
                for row in min(max(0, top), new.height)..<new.height {
                    let oldRow = oldBase + row * old.bytesPerRow, newRow = newBase + row * new.bytesPerRow
                    // Most rows of most images are the same; those are settled without looking at pixels.
                    guard memcmp(oldRow, newRow, width * 4) != 0 else { continue }
                    for x in 0..<width where oldRow.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self) != newRow.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self) {
                        count += 1
                    }
                    if count >= threshold { return count }
                }
                return nil
            }
        }
    }
}
