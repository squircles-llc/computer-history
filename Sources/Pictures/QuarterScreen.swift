import Foundation
import simd

/// A screen at a quarter of its width and height, each pixel the sum of 4 × 4 pixels of the screen, from which its large
/// parts are cut for the image encoder: each pixel of the screen is read once, however many large parts there are.
///
/// Cutting the whole of a 5,120 × 2,880 screen from its own pixels takes 75 ms, and a large picture on it about 44 ms; from this copy it is 13 ms
/// with the copy, and about 5 ms for each further one. The weights are `Resampling.triangle`'s, those of the four pixels of a block
/// added up and given to the block's mean, so a part's pixels differ from that cut's by little, and its vector was at least 0.998
/// alike (cosine) on 448 pictures of 9 recordings.
nonisolated struct QuarterScreen {
    private static let block = 4
    /// A part is cut from this copy when a pixel of the result covers at least this many pixels of the screen each way.
    private static let leastScale = 8

    private let width: Int
    private let height: Int
    /// The sums of each block, row after row. A block that the screen's edge cuts repeats the last pixel.
    private let sums: [SIMD4<UInt16>]
    private let order: PixelImage.ChannelOrder

    /// Whether a part is large enough to be cut from this copy into a square of this side.
    static func serves(_ part: PixelRegion, side: Int) -> Bool {
        min(part.width, part.height) >= leastScale * side
    }

    init(_ screen: PixelImage) {
        let block = Self.block, rowLength = screen.bytesPerRow
        let wholeAcross = screen.width / block, wholeDown = screen.height / block
        let width = (screen.width + block - 1) / block, height = (screen.height + block - 1) / block
        self.width = width
        self.height = height
        order = screen.order
        sums = [SIMD4<UInt16>](unsafeUninitializedCapacity: width * height) { sums, count in
            screen.bytes.withUnsafeBytes { bytes in
                let bytes = bytes.baseAddress!, sums = sums.baseAddress!
                for row in 0..<wholeDown {
                    let line = bytes + row * block * rowLength
                    for column in 0..<wholeAcross {
                        // Four rows of four pixels: two pixels at a time, then the two together.
                        var pair = SIMD8<UInt16>.zero
                        for inner in 0..<block {
                            let pixels = line.loadUnaligned(fromByteOffset: inner * rowLength + column * 16, as: SIMD16<UInt8>.self)
                            pair = pair &+ SIMD8<UInt16>(truncatingIfNeeded: pixels.lowHalf) &+ SIMD8<UInt16>(truncatingIfNeeded: pixels.highHalf)
                        }
                        sums[row * width + column] = pair.lowHalf &+ pair.highHalf
                    }
                }
                func addEdge(_ column: Int, _ row: Int) {
                    var sum = SIMD4<UInt16>.zero
                    for y in row * block..<(row + 1) * block {
                        for x in column * block..<(column + 1) * block {
                            let place = min(y, screen.height - 1) * rowLength + min(x, screen.width - 1) * 4
                            sum = sum &+ SIMD4<UInt16>(truncatingIfNeeded: bytes.loadUnaligned(fromByteOffset: place, as: SIMD4<UInt8>.self))
                        }
                    }
                    sums[row * width + column] = sum
                }
                if width > wholeAcross { for row in 0..<height { addEdge(width - 1, row) } }
                if height > wholeDown { for column in 0..<width { addEdge(column, height - 1) } }
            }
            count = width * height
        }
    }

    /// The blocks that each pixel of a cut reads along one side, and the share of each.
    private struct Taps {
        var start: [Int] = []
        var count: [Int] = []
        /// The shares of each pixel, `most` places apart.
        var weights: [Float]
        let most: Int

        /// - Parameters:
        ///   - first: The part's first pixel on this side of the screen.
        ///   - length: How many pixels of the screen it takes.
        init(first: Int, length: Int, size: Int) {
            let block = QuarterScreen.block
            most = (length / size + 2) * 2 / block + 2
            weights = [Float](repeating: 0, count: size * most)
            for position in 0..<size {
                let (start, shares) = Resampling.triangleWeights(at: position, of: size, over: length)
                let from = (first + start) / block, count = (first + start + shares.count - 1) / block - from + 1
                var blocks = [Double](repeating: 0, count: count)
                for (tap, share) in shares.enumerated() { blocks[(first + start + tap) / block - from] += share }
                for (tap, share) in blocks.enumerated() { weights[position * most + tap] = Float(share) }
                self.start.append(from)
                self.count.append(count)
            }
        }
    }

    /// A part of the screen, given in the screen's pixels, resized to a square as `Resampling.triangle` does.
    func triangle(_ part: PixelRegion, to size: Int) -> PixelImage {
        let columns = Taps(first: part.x, length: part.width, size: size), rows = Taps(first: part.y, length: part.height, size: size)
        let firstRow = rows.start[0], lastRow = rows.start[size - 1] + rows.count[size - 1]
        let swapsEnds = order == .blueFirst, mean = 1 / Float(Self.block * Self.block)
        var across = [SIMD4<Float>](repeating: .zero, count: (lastRow - firstRow) * size)
        var line = [SIMD4<Float>](repeating: .zero, count: size)
        var result = [UInt8](repeating: 0, count: size * size * 4)
        sums.withUnsafeBufferPointer { sums in
            across.withUnsafeMutableBufferPointer { across in
                columns.weights.withUnsafeBufferPointer { weights in
                    columns.start.withUnsafeBufferPointer { start in
                        columns.count.withUnsafeBufferPointer { count in
                            for row in firstRow..<lastRow {
                                let source = sums.baseAddress! + row * width, target = across.baseAddress! + (row - firstRow) * size
                                for position in 0..<size {
                                    let blocks = source + start[position], weight = weights.baseAddress! + position * columns.most
                                    var sum = SIMD4<Float>.zero
                                    for tap in 0..<count[position] { sum += simd_float(blocks[tap]) * weight[tap] }
                                    target[position] = sum * mean
                                }
                            }
                        }
                    }
                }
            }
        }
        across.withUnsafeBufferPointer { across in
            line.withUnsafeMutableBufferPointer { line in
                result.withUnsafeMutableBytes { result in
                    let result = result.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
                    for position in 0..<size {
                        for column in 0..<size { line[column] = .zero }
                        for tap in 0..<rows.count[position] {
                            let weight = rows.weights[position * rows.most + tap]
                            let source = across.baseAddress! + (rows.start[position] + tap - firstRow) * size
                            for column in 0..<size { line[column] += source[column] * weight }
                        }
                        for column in 0..<size {
                            result[position * size + column] = Resampling.bytes((line[column] + 0.5).rounded(.down), swapsEnds: swapsEnds)
                        }
                    }
                }
            }
        }
        return PixelImage(width: size, height: size, bytes: result)
    }
}
