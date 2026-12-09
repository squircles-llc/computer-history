import Foundation

/// The finders' boxes made into the list of regions that get a vector.
nonisolated enum RegionList {
    /// The least side of a region: 32 pixels of a screen 1440 pixels high.
    static let leastSide = 32.0 / 1440.0
    static let mostRegions = 48
    static let addedShare = 0.05

    /// Cuts each box at the screen's edges, drops the fractions, drops small boxes and equal boxes, and keeps the largest.
    /// Of the finders' lists together, only boxes that are equal after this step are dropped.
    static func join(_ lists: [[PixelBox]], screenWidth: Int, screenHeight: Int) -> [PixelRegion] {
        let least = Int((leastSide * Double(screenHeight)).rounded())
        var seen = Set<PixelRegion>()
        var regions: [PixelRegion] = []
        for box in lists.joined() {
            let left = max(0, box.x), top = max(0, box.y)
            let right = min(Double(screenWidth), box.x + box.width), bottom = min(Double(screenHeight), box.y + box.height)
            guard right - left >= Double(least), bottom - top >= Double(least) else { continue }
            let region = PixelRegion(x: Int(left), y: Int(top), width: Int(right - left), height: Int(bottom - top))
            if seen.insert(region).inserted { regions.append(region) }
        }
        let largestFirst = regions.enumerated().sorted { a, b in
            let areaA = a.element.width * a.element.height, areaB = b.element.width * b.element.height
            return areaA != areaB ? areaA > areaB : a.offset < b.offset
        }.map(\.element)
        return Array(largestFirst.prefix(mostRegions))
    }

    /// The part of the screen that is cut for a region: 5% added on each side, inside the screen, to whole pixels as Pillow's `crop` rounds.
    static func cut(for region: PixelRegion, screenWidth: Int, screenHeight: Int) -> PixelRegion {
        let left = PixelBox.roundedHalfToEven(max(0, Double(region.x) - Double(region.width) * addedShare))
        let top = PixelBox.roundedHalfToEven(max(0, Double(region.y) - Double(region.height) * addedShare))
        let right = PixelBox.roundedHalfToEven(min(Double(screenWidth), Double(region.x) + Double(region.width) * (1 + addedShare)))
        let bottom = PixelBox.roundedHalfToEven(min(Double(screenHeight), Double(region.y) + Double(region.height) * (1 + addedShare)))
        return PixelRegion(x: left, y: top, width: right - left, height: bottom - top)
    }
}
