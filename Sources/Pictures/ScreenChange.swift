import Foundation

/// What changed on a screen since a frame before it, as cells of a grid, so that the pictures of that frame, the
/// regions the finder found and the whole screen, can be kept for this one when nothing near the regions changed and
/// little changed elsewhere. Measured on 16 recordings, the whole screen's vector of a frame kept this way was at least
/// 0.995 alike (cosine) to the frame's own.
///
/// The finder is the costly model of a frame, most of the time a frame takes. Most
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

    /// The green level of the samples, row after row of the screen.
    private let samples: [UInt8]
    /// How many samples lie left of each column of cells, and above each row of them; last, how many there are across and down.
    private let columnStarts: [Int]
    private let rowStarts: [Int]
    let width: Int
    let height: Int

    /// The samples of a screen.
    init(_ screen: PixelImage) {
        /// The places sampled along one side of the screen, cell after cell.
        func places(_ cells: Int, _ length: Int) -> (places: [Int], starts: [Int]) {
            var places: [Int] = [], starts = [0]
            for cell in 0..<cells {
                places.append(contentsOf: stride(from: cell * length / cells, to: (cell + 1) * length / cells, by: Self.step))
                starts.append(places.count)
            }
            return (places, starts)
        }
        width = screen.width
        height = screen.height
        let across = places(Self.columns, screen.width), down = places(Self.rows, screen.height)
        columnStarts = across.starts
        rowStarts = down.starts
        samples = [UInt8](unsafeUninitializedCapacity: across.places.count * down.places.count) { samples, count in
            screen.bytes.withUnsafeBytes { bytes in
                across.places.withUnsafeBufferPointer { columns in
                    for (row, y) in down.places.enumerated() {
                        // Green is at the same place in both orders.
                        let line = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self) + y * screen.bytesPerRow + 1
                        let target = samples.baseAddress! + row * columns.count
                        for column in 0..<columns.count { target[column] = line[columns[column] * 4] }
                    }
                }
            }
            count = across.places.count * down.places.count
        }
    }

    /// The cells that changed from `earlier` to this screen; every cell when the two differ in size.
    func changedCells(since earlier: ScreenChange) -> Set<Int> {
        guard earlier.width == width, earlier.height == height else { return Set(0..<Self.rows * Self.columns) }
        var changed = Set<Int>()
        let across = columnStarts[Self.columns]
        samples.withUnsafeBufferPointer { these in
            earlier.samples.withUnsafeBufferPointer { those in
                for row in 0..<Self.rows {
                    for column in 0..<Self.columns {
                        let start = columnStarts[column], length = columnStarts[column + 1] - start
                        let count = length * (rowStarts[row + 1] - rowStarts[row])
                        guard count > 0 else { continue }
                        var sum: UInt32 = 0
                        for line in rowStarts[row]..<rowStarts[row + 1] {
                            let these = these.baseAddress! + line * across + start, those = those.baseAddress! + line * across + start
                            for index in 0..<length { sum &+= UInt32(max(these[index], those[index]) &- min(these[index], those[index])) }
                        }
                        if Double(sum) / Double(count) > Self.leastDifference { changed.insert(row * Self.columns + column) }
                    }
                }
            }
        }
        return changed
    }

    /// Whether the changed cells are few enough for a frame to keep the regions they are away from.
    static func isSmall(_ changed: Set<Int>) -> Bool {
        Double(changed.count) <= largestChange * Double(rows * columns)
    }

    /// Whether the regions found on an earlier screen of this size hold for this one: no changed cell touches one of them or a cell beside it.
    func keeps(_ regions: [PixelRegion], changed: Set<Int>) -> Bool {
        !regions.contains { region in
            let left = max(0, region.x * Self.columns / width - 1), right = min(Self.columns - 1, (region.x + region.width) * Self.columns / width + 1)
            let top = max(0, region.y * Self.rows / height - 1), bottom = min(Self.rows - 1, (region.y + region.height) * Self.rows / height + 1)
            return (top...bottom).contains { row in (left...right).contains { changed.contains(row * Self.columns + $0) } }
        }
    }
}
