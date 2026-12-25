import Foundation
import simd

/// Two ways to resize, each the same arithmetic as the published processor of the model it feeds.
///
/// Both work on a pixel's four bytes at once, as four 32-bit floats, in the order of the source's bytes, and put the
/// result red first as they store it. The sums of a value are made in one order, tap after tap, so a result does not
/// depend on how the work is laid out. Each runs on the thread that calls it: the work is short, and spreading it over
/// the cores cost several times its processor time in starting and stopping threads.
nonisolated enum Resampling {
    // MARK: For the finder: OpenCV's INTER_CUBIC, as the model's published processor calls it

    /// Resizes the whole image to `width` × `height` with Keys' cubic kernel (a = −0.75) over four by four source pixels,
    /// pixel centres matched (source x = (x + 0.5) × scale − 0.5) and the edge pixels repeated where the taps leave the image.
    /// The kernel does not widen when the image gets smaller. Both passes are summed in 32-bit floats and the result is
    /// rounded to 8 bits once, a half to the even value.
    static func cubic(_ source: PixelImage, width: Int, height: Int) -> PixelImage {
        // For each position of the result, its four source pixels and their weights.
        func taps(_ count: Int, _ sourceCount: Int) -> (index: [SIMD4<Int32>], weight: [SIMD4<Float>]) {
            let scale = Double(sourceCount) / Double(count)
            var index = [SIMD4<Int32>](), weight = [SIMD4<Float>]()
            index.reserveCapacity(count)
            weight.reserveCapacity(count)
            for position in 0..<count {
                let center = (Double(position) + 0.5) * scale - 0.5
                let start = Int(center.rounded(.down))
                let t = Float(center - Double(start))
                let a: Float = -0.75
                func near(_ x: Float) -> Float { ((a + 2) * x - (a + 3)) * x * x + 1 }
                func far(_ x: Float) -> Float { ((a * x - 5 * a) * x + 8 * a) * x - 4 * a }
                weight.append(SIMD4(far(t + 1), near(t), near(1 - t), far(2 - t)))
                index.append(SIMD4((0..<4).map { Int32(min(max(start - 1 + $0, 0), sourceCount - 1)) }))
            }
            return (index, weight)
        }
        let columns = taps(width, source.width), rows = taps(height, source.height)
        let swapsEnds = source.order == .blueFirst
        var result = [UInt8](repeating: 0, count: width * height * 4)
        // A row of the result reads four source rows resized across. They are four rows in a row, so each has its own
        // place among four kept, and a row that the next row of the result reads again is not made again.
        var kept = [SIMD4<Float>](repeating: .zero, count: 4 * width)
        var keptRow = [Int](repeating: -1, count: 4)
        source.bytes.withUnsafeBytes { pixels in
            let pixels = pixels.baseAddress!
            columns.index.withUnsafeBufferPointer { columnIndex in
                columns.weight.withUnsafeBufferPointer { columnWeight in
                    kept.withUnsafeMutableBufferPointer { kept in
                        result.withUnsafeMutableBytes { result in
                            let kept = kept.baseAddress!, result = result.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
                            for row in 0..<height {
                                let i = rows.index[row], w = rows.weight[row]
                                for tap in 0..<4 {
                                    let sourceRow = Int(i[tap])
                                    guard keptRow[sourceRow & 3] != sourceRow else { continue }
                                    keptRow[sourceRow & 3] = sourceRow
                                    let line = (pixels + sourceRow * source.bytesPerRow).assumingMemoryBound(to: SIMD4<UInt8>.self), target = kept + (sourceRow & 3) * width
                                    for column in 0..<width {
                                        let i = columnIndex[column], w = columnWeight[column]
                                        var sum = float(line[Int(i[0])]) * w[0]
                                        sum += float(line[Int(i[1])]) * w[1]
                                        sum += float(line[Int(i[2])]) * w[2]
                                        sum += float(line[Int(i[3])]) * w[3]
                                        target[column] = sum
                                    }
                                }
                                let l0 = kept + (Int(i[0]) & 3) * width, l1 = kept + (Int(i[1]) & 3) * width
                                let l2 = kept + (Int(i[2]) & 3) * width, l3 = kept + (Int(i[3]) & 3) * width
                                let target = result + row * width
                                for column in 0..<width {
                                    var sum = l0[column] * w[0]
                                    sum += l1[column] * w[1]
                                    sum += l2[column] * w[2]
                                    sum += l3[column] * w[3]
                                    target[column] = bytes(sum.rounded(.toNearestOrEven), swapsEnds: swapsEnds)
                                }
                            }
                        }
                    }
                }
            }
        }
        return PixelImage(width: width, height: height, bytes: result)
    }

    // MARK: For the embedding model: Pillow's BILINEAR, as the model's published processor calls it

    /// Resizes a part of the image with a triangle filter that widens when the image gets smaller, so that every source pixel counts.
    /// Pixels outside the part are not read. The result of each of the two passes is rounded to 8 bits, as Pillow does.
    static func triangle(_ source: PixelImage, x: Int, y: Int, width partWidth: Int, height partHeight: Int, to size: Int) -> PixelImage {
        struct Taps {
            var start: [Int]
            var count: [Int]
            var weights: [Float]
            var most: Int
        }
        func taps(_ sourceCount: Int) -> Taps {
            let most = Int(max(Double(sourceCount) / Double(size), 1).rounded(.up)) * 2 + 1
            var result = Taps(start: [], count: [], weights: [Float](repeating: 0, count: size * most), most: most)
            for position in 0..<size {
                let (start, weights) = triangleWeights(at: position, of: size, over: sourceCount)
                for (tap, weight) in weights.enumerated() { result.weights[position * most + tap] = Float(weight) }
                result.start.append(start)
                result.count.append(weights.count)
            }
            return result
        }
        let columns = taps(partWidth)
        let rows = taps(partHeight)
        let swapsEnds = source.order == .blueFirst
        // Across: only the rows that the second pass reads.
        let firstRow = rows.start.first!, lastRow = rows.start.last! + rows.count.last!
        var across = [SIMD4<UInt8>](repeating: .zero, count: (lastRow - firstRow) * size)
        var result = [UInt8](repeating: 0, count: size * size * 4)
        var sums = [SIMD4<Float>](repeating: .zero, count: size)
        source.bytes.withUnsafeBytes { pixels in
            let pixels = pixels.baseAddress!
            columns.weights.withUnsafeBufferPointer { columnWeights in
                columns.start.withUnsafeBufferPointer { columnStart in
                    columns.count.withUnsafeBufferPointer { columnCount in
                        across.withUnsafeMutableBufferPointer { across in
                            let across = across.baseAddress!
                            for row in firstRow..<lastRow {
                                let line = (pixels + (y + row) * source.bytesPerRow).assumingMemoryBound(to: SIMD4<UInt8>.self) + x
                                let target = across + (row - firstRow) * size
                                for position in 0..<size {
                                    let weight = columnWeights.baseAddress! + position * columns.most
                                    let pixel = line + columnStart[position]
                                    var sum = SIMD4<Float>.zero
                                    for tap in 0..<columnCount[position] { sum += float(pixel[tap]) * weight[tap] }
                                    target[position] = bytes((sum + 0.5).rounded(.down), swapsEnds: false)
                                }
                            }
                        }
                    }
                }
            }
        }
        // Down.
        across.withUnsafeBufferPointer { across in
            sums.withUnsafeMutableBufferPointer { sums in
                result.withUnsafeMutableBytes { result in
                    let across = across.baseAddress!, sums = sums.baseAddress!
                    let result = result.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
                    for position in 0..<size {
                        for column in 0..<size { sums[column] = .zero }
                        for tap in 0..<rows.count[position] {
                            let weight = rows.weights[position * rows.most + tap]
                            let line = across + (rows.start[position] + tap - firstRow) * size
                            for column in 0..<size { sums[column] += float(line[column]) * weight }
                        }
                        let target = result + position * size
                        for column in 0..<size { target[column] = bytes((sums[column] + 0.5).rounded(.down), swapsEnds: swapsEnds) }
                    }
                }
            }
        }
        return PixelImage(width: size, height: size, bytes: result)
    }

    /// The source pixels that a pixel of the result reads along one side, from the first on, and the share of each.
    static func triangleWeights(at position: Int, of size: Int, over sourceCount: Int) -> (start: Int, weights: [Double]) {
        let scale = Double(sourceCount) / Double(size), support = max(scale, 1)
        let center = (Double(position) + 0.5) * scale
        let start = max(0, Int(center - support + 0.5)), end = min(sourceCount, Int(center + support + 0.5))
        let weights = (start..<end).map { max(0, 1 - abs((Double($0) - center + 0.5) / support)) }
        let sum = weights.reduce(0, +)
        return (start, weights.map { $0 / sum })
    }

    // MARK: Helpers

    @inline(__always) private static func float(_ pixel: SIMD4<UInt8>) -> SIMD4<Float> {
        simd_float(simd_int(pixel))
    }

    /// A pixel of whole values as bytes, each kept within 0...255, its fourth byte 255, and its first and third
    /// changed over when the values are blue first.
    @inline(__always) static func bytes(_ values: SIMD4<Float>, swapsEnds: Bool) -> SIMD4<UInt8> {
        var pixel = simd_uchar_sat(simd_int(values))
        if swapsEnds { pixel = SIMD4(pixel.z, pixel.y, pixel.x, pixel.w) }
        pixel.w = 255
        return pixel
    }
}
