import Foundation

/// Two ways to resize, each the same arithmetic as the published processor of the model it feeds.
nonisolated enum Resampling {
    // MARK: For the finder: OpenCV's INTER_CUBIC, as the model's published processor calls it

    /// Resizes the whole image to `width` × `height` with Keys' cubic kernel (a = −0.75) over four by four source pixels,
    /// pixel centres matched (source x = (x + 0.5) × scale − 0.5) and the edge pixels repeated where the taps leave the image.
    /// The kernel does not widen when the image gets smaller. Both passes are summed in 32-bit floats and the result is
    /// rounded to 8 bits once, a half to the even value.
    static func cubic(_ source: PixelImage, width: Int, height: Int) -> PixelImage {
        // For each position of the result, its four source pixels and their weights. Each part of a pass writes only its
        // own rows, and the second pass starts when the first has ended, so the passes read and write through pointers.
        func taps(_ count: Int, _ sourceCount: Int) -> (index: UnsafeMutablePointer<SIMD4<Int32>>, weight: UnsafeMutablePointer<SIMD4<Float>>) {
            let scale = Double(sourceCount) / Double(count)
            let index = UnsafeMutablePointer<SIMD4<Int32>>.allocate(capacity: count), weight = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: count)
            for position in 0..<count {
                let center = (Double(position) + 0.5) * scale - 0.5
                let start = Int(center.rounded(.down))
                let t = Float(center - Double(start))
                let a: Float = -0.75
                func near(_ x: Float) -> Float { ((a + 2) * x - (a + 3)) * x * x + 1 }
                func far(_ x: Float) -> Float { ((a * x - 5 * a) * x + 8 * a) * x - 4 * a }
                weight[position] = SIMD4(far(t + 1), near(t), near(1 - t), far(2 - t))
                index[position] = SIMD4((0..<4).map { Int32(min(max(start - 1 + $0, 0), sourceCount - 1)) })
            }
            return (index, weight)
        }
        nonisolated(unsafe) let columns = taps(width, source.width)
        nonisolated(unsafe) let rows = taps(height, source.height)
        defer {
            columns.index.deallocate(); columns.weight.deallocate()
            rows.index.deallocate(); rows.weight.deallocate()
        }
        // The first pass makes only the source rows that the second reads.
        let firstRow = Int(rows.index[0].min()), lastRow = Int(rows.index[height - 1].max()) + 1
        var across = [SIMD4<Float>](repeating: .zero, count: (lastRow - firstRow) * width)
        var result = [UInt8](repeating: 0, count: width * height * 4)
        source.bytes.withUnsafeBytes { pixels in
            across.withUnsafeMutableBufferPointer { across in
                result.withUnsafeMutableBytes { result in
                    nonisolated(unsafe) let pixels = pixels.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
                    nonisolated(unsafe) let across = across.baseAddress!
                    nonisolated(unsafe) let result = result.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
                    inParts(lastRow - firstRow) { part in
                        for row in part {
                            let line = pixels + (firstRow + row) * source.width, target = across + row * width
                            for column in 0..<width {
                                let i = columns.index[column], w = columns.weight[column]
                                var sum = float(line[Int(i[0])]) * w[0]
                                sum += float(line[Int(i[1])]) * w[1]
                                sum += float(line[Int(i[2])]) * w[2]
                                sum += float(line[Int(i[3])]) * w[3]
                                target[column] = sum
                            }
                        }
                    }
                    inParts(height) { part in
                        for row in part {
                            let i = rows.index[row], w = rows.weight[row]
                            let l0 = across + (Int(i[0]) - firstRow) * width, l1 = across + (Int(i[1]) - firstRow) * width
                            let l2 = across + (Int(i[2]) - firstRow) * width, l3 = across + (Int(i[3]) - firstRow) * width
                            let target = result + row * width
                            for column in 0..<width {
                                var sum = l0[column] * w[0]
                                sum += l1[column] * w[1]
                                sum += l2[column] * w[2]
                                sum += l3[column] * w[3]
                                let value = sum.rounded(.toNearestOrEven).clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 255))
                                target[column] = SIMD4(UInt8(value.x), UInt8(value.y), UInt8(value.z), 255)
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
            let scale = Double(sourceCount) / Double(size)
            let filterScale = max(scale, 1)
            let support = filterScale
            let most = Int(support.rounded(.up)) * 2 + 1
            var result = Taps(start: [], count: [], weights: [Float](repeating: 0, count: size * most), most: most)
            for position in 0..<size {
                let center = (Double(position) + 0.5) * scale
                let start = max(0, Int(center - support + 0.5))
                let end = min(sourceCount, Int(center + support + 0.5))
                var values = [Double](repeating: 0, count: end - start)
                var sum = 0.0
                for tap in 0..<(end - start) {
                    let distance = abs((Double(tap + start) - center + 0.5) / filterScale)
                    values[tap] = distance < 1 ? 1 - distance : 0
                    sum += values[tap]
                }
                for tap in 0..<(end - start) { result.weights[position * most + tap] = Float(values[tap] / sum) }
                result.start.append(start)
                result.count.append(end - start)
            }
            return result
        }
        let columns = taps(partWidth)
        let rows = taps(partHeight)
        // Across: only the rows that the second pass reads.
        let firstRow = rows.start.first!, lastRow = rows.start.last! + rows.count.last!
        var across = [UInt8](repeating: 0, count: (lastRow - firstRow) * size * 3)
        source.bytes.withUnsafeBufferPointer { bytes in
            columns.weights.withUnsafeBufferPointer { weights in
                across.withUnsafeMutableBufferPointer { across in
                    for row in firstRow..<lastRow {
                        let base = bytes.baseAddress! + ((y + row) * source.width + x) * 4
                        let target = across.baseAddress! + (row - firstRow) * size * 3
                        for position in 0..<size {
                            var red: Float = 0, green: Float = 0, blue: Float = 0
                            let weight = weights.baseAddress! + position * columns.most
                            var pixel = base + columns.start[position] * 4
                            for tap in 0..<columns.count[position] {
                                red += Float(pixel[0]) * weight[tap]
                                green += Float(pixel[1]) * weight[tap]
                                blue += Float(pixel[2]) * weight[tap]
                                pixel += 4
                            }
                            target[position * 3] = UInt8(max(0, min(255, (red + 0.5).rounded(.down))))
                            target[position * 3 + 1] = UInt8(max(0, min(255, (green + 0.5).rounded(.down))))
                            target[position * 3 + 2] = UInt8(max(0, min(255, (blue + 0.5).rounded(.down))))
                        }
                    }
                }
            }
        }
        // Down.
        var result = [UInt8](repeating: 255, count: size * size * 4)
        var sums = [Float](repeating: 0, count: size * 3)
        for position in 0..<size {
            for index in sums.indices { sums[index] = 0 }
            for tap in 0..<rows.count[position] {
                let weight = rows.weights[position * rows.most + tap]
                let line = (rows.start[position] + tap - firstRow) * size * 3
                for index in 0..<(size * 3) { sums[index] += Float(across[line + index]) * weight }
            }
            for column in 0..<size {
                for channel in 0..<3 {
                    result[(position * size + column) * 4 + channel] = UInt8(max(0, min(255, (sums[column * 3 + channel] + 0.5).rounded(.down))))
                }
            }
        }
        return PixelImage(width: size, height: size, bytes: result)
    }

    // MARK: Helpers

    /// Runs `body` on parts of `0..<count` at once, one part for each of the processor's active cores, and returns when all have ended.
    private static func inParts(_ count: Int, _ body: @Sendable (Range<Int>) -> Void) {
        let parts = max(1, min(count, ProcessInfo.processInfo.activeProcessorCount))
        DispatchQueue.concurrentPerform(iterations: parts) { part in
            body((count * part / parts)..<(count * (part + 1) / parts))
        }
    }

    @inline(__always) private static func float(_ pixel: SIMD4<UInt8>) -> SIMD4<Float> {
        SIMD4(Float(pixel.x), Float(pixel.y), Float(pixel.z), 0)
    }
}
