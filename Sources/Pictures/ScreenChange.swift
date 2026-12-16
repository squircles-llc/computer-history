import Foundation

/// What changed on a screen since a frame before it, as cells of a grid, so that the pictures of that frame, the
/// regions the finder found and the whole screen, can be kept for this one when nothing near the regions changed and
/// little changed elsewhere. Measured on 16 recordings, the whole screen's vector of a frame kept this way was at least
/// 0.995 alike (cosine) to the frame's own.
///
/// The finder is the costly model of a frame: about 0.15 s of an efficiency core, most of the time a frame takes. Most
/// frames of a recording repeat the one before in all but a few places (a cursor, a clock, a line typed), and there
/// its regions are the same. Measured on 12 recordings, 6 of a day's ordinary use and 6 busy ones made for testing (reading,
/// a feed, code, writing, a video, switching apps): the regions were kept for 90% to 97% of the ordinary frames and for
/// 0% to 74% of the busy ones. Of 560 frames whose regions were kept, the finder would have found other regions for
/// 23, each time by its own flicker on pixels that had not changed: a small box found on one frame and not on the
/// next, or the whole screen's box a pixel larger.
nonisolated struct ScreenChange: Sendable {
    static let columns = 32
    static let rows = 18
    /// Every third pixel of every third row is compared.
    static let step = 3
    /// A cell changed when its samples differ by more than this on average, in levels of green: a little above
    /// what the video encoding alone changes on a screen that stayed.
    static let leastDifference = 2.0
    /// The share of the screen that may change, away from the regions, for them to be kept.
    static let largestChange = 0.05

    /// The green level of the samples of each cell, cell by cell.
    private let samples: [[UInt8]]
    let width: Int
    let height: Int

    /// The samples of a screen.
    init(_ screen: PixelImage) {
        width = screen.width
        height = screen.height
        // Green is at the same place in both orders.
        samples = screen.bytes.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return (0..<Self.rows * Self.columns).map { cell in
                let (row, column) = cell.quotientAndRemainder(dividingBy: Self.columns)
                let x0 = column * screen.width / Self.columns, x1 = (column + 1) * screen.width / Self.columns
                let y0 = row * screen.height / Self.rows, y1 = (row + 1) * screen.height / Self.rows
                var cellSamples: [UInt8] = []
                cellSamples.reserveCapacity(((x1 - x0) / Self.step + 1) * ((y1 - y0) / Self.step + 1))
                for y in stride(from: y0, to: y1, by: Self.step) {
                    for x in stride(from: x0, to: x1, by: Self.step) { cellSamples.append(bytes[y * screen.bytesPerRow + x * 4 + 1]) }
                }
                return cellSamples
            }
        }
    }

    /// The cells that changed from `earlier` to this screen; every cell when the two differ in size.
    func changedCells(since earlier: ScreenChange) -> Set<Int> {
        guard earlier.width == width, earlier.height == height else { return Set(0..<Self.rows * Self.columns) }
        return Set(samples.indices.filter { cell in
            let these = samples[cell], those = earlier.samples[cell]
            guard !these.isEmpty else { return false }
            var sum = 0
            for index in these.indices { sum += abs(Int(these[index]) - Int(those[index])) }
            return Double(sum) / Double(these.count) > Self.leastDifference
        })
    }

    /// Whether the regions found on `earlier` hold for this screen: no changed cell touches one of them or a cell
    /// beside it, and the changed cells are at most `largestChange` of the screen.
    func keepsRegions(_ regions: [PixelRegion], of earlier: ScreenChange) -> Bool {
        let changed = changedCells(since: earlier)
        guard Double(changed.count) <= Self.largestChange * Double(Self.rows * Self.columns) else { return false }
        return !regions.contains { region in
            let left = max(0, region.x * Self.columns / width - 1), right = min(Self.columns - 1, (region.x + region.width) * Self.columns / width + 1)
            let top = max(0, region.y * Self.rows / height - 1), bottom = min(Self.rows - 1, (region.y + region.height) * Self.rows / height + 1)
            return (top...bottom).contains { row in (left...right).contains { changed.contains(row * Self.columns + $0) } }
        }
    }
}
