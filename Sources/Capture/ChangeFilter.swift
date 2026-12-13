import CoreGraphics
import Foundation

/// Decides which images of a display to keep: each state the screen settles in, once.
///
/// Each image is compared with the last kept one, pixel by pixel (frame differencing), so
/// changes add up across images that were not kept. A change as large as a word, a
/// tooltip or a moved window is kept at once. A smaller one (one typed letter, a ticked
/// checkbox, a digit that changed) is kept once it persists: once some pixel that differs
/// from the last kept image has had the same value in `persistenceImageCount` images in a
/// row. This is temporal persistence (debouncing), the usual way change detection rejects
/// changes that come and go. What keeps changing in place (an insertion point that blinks or
/// fades, a spinner, text that shimmers while an app waits) does not persist, and is not
/// kept until it adds up to a large change. The count comes from the insertion point: it
/// fades through several shades about once a second, so images 2 s apart often catch it in
/// the same shade twice in a row (a caret-only frame about twice a minute on a still screen
/// with a text field in focus), and three times in a row rarely (about once in four minutes).
///
/// The last kept image is the filter's own copy (`KeptImage`); an image that is not kept is let
/// go as soon as it is compared.
nonisolated struct ChangeFilter {
    /// A change that covers at least this many square points outside the menu bar is kept at
    /// once: about a word of text. It is far larger than an insertion point.
    static let largeChangeArea = 250.0
    /// A smaller change is kept once a pixel of it has had the same value in this many images in a row.
    static let persistenceImageCount = 3

    /// A pixel that differs from the last kept image: its place, counted in pixels from the
    /// top left row by row, and its value.
    struct ChangedPixel: Equatable {
        let offset: Int
        let value: UInt32
    }

    /// Rows at the top of the image whose changes do not count.
    private let menuBarHeight: Int
    /// `largeChangeArea` in pixels of this display.
    private let largeChangePixelCount: Int
    /// The last image kept: the display as the newest frame shows it.
    private(set) var lastKept: KeptImage?
    /// For the latest images that were not kept, oldest first, the pixels in which each
    /// differed from the last kept image. A small change has few pixels, so this is small.
    private var recentChanges: [[ChangedPixel]] = []

    /// - Parameters:
    ///   - menuBarHeight: Rows of pixels at the top whose changes do not count.
    ///   - scale: Pixels per point.
    init(menuBarHeight: Int, scale: Double) {
        self.menuBarHeight = menuBarHeight
        largeChangePixelCount = max(1, Int((Self.largeChangeArea * scale * scale).rounded()))
    }

    /// The image as kept when the filter keeps it, nil when not. What is returned is the
    /// filter's own copy, and holds this image only until the next is given to the filter.
    /// After a failed submission, replace every row with the fresh image. Reuse
    /// the surface, but ignore both the old pixels and any partial changes.
    mutating func keep(_ image: ScreenImage, replacingFailedSample: Bool = false) throws -> KeptImage? {
        // The rows below the menu bar in which the image differs from the last kept one, where the comparison counted them all.
        var changedRows: [Int]?
        // Equal RGB components can describe different colors after a profile switch.
        if !replacingFailedSample, let lastKept, lastKept.colorSpace == image.colorSpace,
           let changed = Self.changedPixels(from: lastKept, to: image, below: menuBarHeight, fewerThan: largeChangePixelCount) {
            let earlier = recentChanges.suffix(Self.persistenceImageCount - 1)
            if earlier.count < Self.persistenceImageCount - 1 || Self.persisting(changed, through: earlier).isEmpty {
                recentChanges = Array((earlier + [changed]).suffix(Self.persistenceImageCount - 1))
                return nil
            }
            changedRows = changed.map { $0.offset / image.width }
        }
        if let lastKept, lastKept.width == image.width, lastKept.height == image.height {
            let menuBar = 0..<min(menuBarHeight, image.height)
            if let changedRows {
                lastKept.replaceRows(with: image, among: Array(menuBar) + Set(changedRows).sorted())
            } else {
                lastKept.replaceRows(with: image, among: 0..<image.height)
            }
        } else {
            lastKept = try KeptImage(image)
        }
        recentChanges = []
        return lastKept
    }

    /// The pixels of `changed` that had the same value in each of the `earlier` images.
    static func persisting(_ changed: [ChangedPixel], through earlier: some Collection<[ChangedPixel]>) -> [ChangedPixel] {
        earlier.reduce(changed) { persisting, image in
            // Both lists are in the order of the pixels, so one pass over each finds the common ones.
            var common: [ChangedPixel] = []
            var index = image.startIndex
            for pixel in persisting {
                while index < image.endIndex, image[index].offset < pixel.offset { index += 1 }
                if index < image.endIndex, image[index] == pixel { common.append(pixel) }
            }
            return common
        }
    }

    /// The pixels in which `new` differs from `old` below the first `top` rows, in order, or
    /// nil once there are `limit` of them. Images of different shapes differ in every pixel.
    static func changedPixels(from old: some ScreenPixels, to new: some ScreenPixels, below top: Int, fewerThan limit: Int) -> [ChangedPixel]? {
        guard old.width == new.width, old.height == new.height else { return nil }
        let width = new.width
        let oldMask = old.opaqueMask, newMask = new.opaqueMask
        return old.withPixels { oldBytes in
            new.withPixels { newBytes in
                guard let oldBase = oldBytes.baseAddress, let newBase = newBytes.baseAddress else { return nil }
                var changed: [ChangedPixel] = []
                for row in min(max(0, top), new.height)..<new.height {
                    let oldRow = oldBase + row * old.bytesPerRow, newRow = newBase + row * new.bytesPerRow
                    // Most rows of most images are the same; those are settled without looking at pixels.
                    if KeptImage.samePixels(oldRow, newRow, width: width, oldMask: oldMask, newMask: newMask) { continue }
                    guard collectChangedPixels(
                        from: oldRow, to: newRow, oldMask: oldMask, newMask: newMask,
                        in: 0..<width, firstOffset: row * width, into: &changed, fewerThan: limit
                    ) else { return nil }
                }
                return changed
            }
        }
    }

    /// Adds the pixels in `columns` of a row in which `new` differs from `old`, in order,
    /// to `changed`; false once there are `limit` of them. The span is halved until the halves
    /// that differ are short, so most of a row with a few changed pixels is settled
    /// a span at a time instead of a pixel at a time.
    private static func collectChangedPixels(
        from old: UnsafeRawPointer, to new: UnsafeRawPointer, oldMask: UInt32, newMask: UInt32,
        in columns: Range<Int>, firstOffset: Int,
        into changed: inout [ChangedPixel], fewerThan limit: Int
    ) -> Bool {
        guard columns.count > 16 else {
            for x in columns {
                let value = new.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self) | newMask
                guard (old.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self) | oldMask) != value else { continue }
                changed.append(ChangedPixel(offset: firstOffset + x, value: value))
                if changed.count >= limit { return false }
            }
            return true
        }
        let middle = (columns.lowerBound + columns.upperBound) / 2
        func collect(_ half: Range<Int>) -> Bool {
            if KeptImage.samePixels(
                old + half.lowerBound * 4, new + half.lowerBound * 4, width: half.count, oldMask: oldMask, newMask: newMask
            ) { return true }
            return collectChangedPixels(
                from: old, to: new, oldMask: oldMask, newMask: newMask,
                in: half, firstOffset: firstOffset, into: &changed, fewerThan: limit
            )
        }
        return collect(columns.lowerBound..<middle) && collect(middle..<columns.upperBound)
    }
}
