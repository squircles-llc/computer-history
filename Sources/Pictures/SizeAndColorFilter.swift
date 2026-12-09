import Foundation

/// Keeps a segmenter's boxes that can be pictures: by size and shape, and by not being flat color.
///
/// A segmenter returns every part of a screen, most of them panels, buttons and blocks of text. A picture has many colors.
nonisolated enum SizeAndColorFilter {
    static let heightShare = 0.04...0.7
    static let widthShare = 0.02...0.7
    static let shape = 0.25...4.0
    static let samplesPerSide = 32
    static let leastColors = 24
    static let nearEqualOverlap = 0.8

    /// 32 places from `start` to `start + length - 1`, evenly spread (NumPy's `linspace`, cut to whole numbers), kept inside the screen.
    private static func places(_ start: Double, _ length: Double, limit: Int) -> [Int] {
        let stop = start + length - 1
        let step = (stop - start) / Double(samplesPerSide - 1)
        return (0..<samplesPerSide).map { index in
            let value = index == samplesPerSide - 1 ? stop : start + Double(index) * step
            return min(max(Int(value), 0), limit - 1)
        }
    }

    /// How many of the 4,096 coarse colors (16 levels of each of red, green and blue) are among 32 x 32 samples of the box.
    static func coarseColorCount(of box: PixelBox, in screen: PixelImage) -> Int {
        let rows = places(box.y, box.height, limit: screen.height), columns = places(box.x, box.width, limit: screen.width)
        var seen = Set<Int>()
        for row in rows {
            for column in columns {
                let offset = (row * screen.width + column) * 4
                seen.insert(Int(screen.bytes[offset] / 16) * 256 + Int(screen.bytes[offset + 1] / 16) * 16 + Int(screen.bytes[offset + 2] / 16))
            }
        }
        return seen.count
    }

    /// - Parameter boxes: The segmenter's boxes in screen pixels.
    /// - Returns: The boxes kept, the largest first.
    static func keep(_ boxes: [PixelBox], in screen: PixelImage) -> [PixelBox] {
        let width = Double(screen.width), height = Double(screen.height)
        var kept: [PixelBox] = []
        // A sort that keeps the given order among boxes of equal area.
        let largestFirst = boxes.enumerated().sorted { $0.element.area != $1.element.area ? $0.element.area > $1.element.area : $0.offset < $1.offset }.map(\.element)
        for box in largestFirst {
            guard box.height >= heightShare.lowerBound * height, box.height <= heightShare.upperBound * height,
                  box.width >= widthShare.lowerBound * width, box.width <= widthShare.upperBound * width,
                  shape.contains(box.width / box.height) else { continue }
            guard coarseColorCount(of: box, in: screen) >= leastColors else { continue }
            if kept.allSatisfy({ box.intersectionOverUnion($0) < nearEqualOverlap }) { kept.append(box) }
        }
        return kept
    }
}
